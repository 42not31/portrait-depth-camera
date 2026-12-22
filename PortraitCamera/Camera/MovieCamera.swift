import AVFoundation
import CoreImage
import Photos
import UIKit
import Combine

enum FilmDepth: String, CaseIterable {
    case shallow = "Shallow", natural = "Natural", deep = "Deep", off = "Off"
    var aperture: Float {
        switch self {
        case .shallow: return 2
        case .natural: return 4
        case .deep: return 8
        case .off: return 0
        }
    }
}

struct FilmLook: Equatable {
    var lens: CinematicLensEffect = .classic
    var strength = 0.75
    var scope = false
    var style = false
    var flares = true
}

// One writer per take. Audio and video use the capture session's common clock.
// Always start on an accepted video frame, never on a pre-roll microphone sample.
private final class FilmTake {
    let url: URL
    let writer: AVAssetWriter
    let video: AVAssetWriterInput
    let audio: AVAssetWriterInput?
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    var first: CMTime?
    var last: CMTime?
    var lastSecond = -1

    init(directory: URL, width: Int, height: Int, sound: Bool) throws {
        url = directory.appendingPathComponent(UUID().uuidString + ".mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 18_000_000, AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30, AVVideoAllowFrameReorderingKey: false
            ]
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw FilmError.encoder }
        writer.add(video)
        if sound {
            let track = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128000
            ])
            track.expectsMediaDataInRealTime = true
            guard writer.canAdd(track) else { throw FilmError.encoder }
            writer.add(track)
            audio = track
        } else { audio = nil }
        guard writer.startWriting() else { throw writer.error ?? FilmError.encoder }
    }
}

private enum FilmError: LocalizedError {
    case camera, encoder, storage
    var errorDescription: String? {
        switch self {
        case .camera: return "Video unavailable. Try the other camera or turn Depth off."
        case .encoder: return "Couldn’t record the clip. Try again."
        case .storage: return "Free up space before recording."
        }
    }
}

final class MovieCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                         AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Phase { case opening, ready, recording, saving, unavailable }
    @Published private(set) var phase: Phase = .opening
    @Published private(set) var seconds = 0
    @Published private(set) var message: String?
    @Published private(set) var aperture: Float = 0
    @Published private(set) var sound = false
    @Published private(set) var retryAvailable = false
    @Published private(set) var aspect: CGFloat = 9.0 / 16
    @Published private(set) var dim = false
    let display = AVSampleBufferDisplayLayer()
    private let renderer: AVSampleBufferVideoRenderer
    private let camera: CameraModel
    private let options: CameraTests
    private let style: PhotoStyleAdjustment
    var hasStyle: Bool { !style.isNeutral }
    var allowsLens: Bool { options.allows(.lens) }
    var allowsDepth: Bool { options.allows(.depthBlur) }
    var allowsFlares: Bool { options.allows(.streaks) }

    // The same serial queue stops the still session before claiming its cameras,
    // then serializes movie configuration, focus, frame delivery and writer state.
    private let queue: DispatchQueue
    private var session: AVCaptureSession?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var mic: AVCaptureAudioDataOutput?
    private var look = FilmLook()
    private var front = false
    private var depth = FilmDepth.natural
    private var wantsSound = true
    private var orientation: AVCaptureVideoOrientation = .portrait
    private var pendingOrientation: AVCaptureVideoOrientation = .portrait
    private var pool: CVPixelBufferPool?
    private var outputSize = CGSize.zero
    private var frameDescription: CMVideoFormatDescription?
    private var take: FilmTake?
    private var saving = false
    private var active = false
    private var firstFrame = false
    private var observers: [NSObjectProtocol] = []
    private var lastLights: [SIMD4<Float>] = []
    private var lastScan = -Double.infinity
    private var lastCheck = -Double.infinity
    private var lowLight = false
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colour = CGColorSpace(name: CGColorSpace.sRGB)!
    private var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingMovies", isDirectory: true)
    }

    init(camera: CameraModel) {
        self.camera = camera
        options = camera.tests
        style = camera.tests.adjusted(camera.styleAdjustment)
        queue = camera.sessionQueue
        renderer = display.sampleBufferRenderer
        super.init()
        display.videoGravity = .resizeAspect
    }

    func start(front: Bool, depth: FilmDepth, audio: Bool, look: FilmLook, orientation: AVCaptureVideoOrientation) {
        phase = .opening
        message = nil
        queue.async {
            self.active = true
            self.front = front
            self.depth = depth
            self.wantsSound = audio
            self.look = look
            self.pendingOrientation = orientation
            self.orientation = orientation
            self.open()
        }
    }

    func stop() {
        queue.async {
            self.active = false
            self.finish()
            self.close()
        }
    }

    private func close() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        output?.setSampleBufferDelegate(nil, queue: nil)
        mic?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
        session = nil
        input = nil
        output = nil
        mic = nil
        renderer.flush()
        resetFrames()
    }

    private func resetFrames() {
        pool = nil
        frameDescription = nil
        outputSize = .zero
        firstFrame = false
        lastScan = -.infinity
        lastCheck = -.infinity
        lastLights = []
        lowLight = false
    }

    private func open() {
        guard active, take == nil, !saving else { return }
        close()
        if wantsSound && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.session == nil else { return }
                    self.open()
                }
            }
            return
        }
        do {
            let capture = AVCaptureSession()
            session = capture
            try configure(capture)
            for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: capture, queue: nil) {
                    [weak self, weak capture] _ in
                    self?.queue.async { [weak self, weak capture] in
                        guard let self, let capture, self.session === capture else { return }
                        self.finish()
                        self.close()
                        DispatchQueue.main.async {
                            self.phase = .unavailable
                            self.message = "Video interrupted. Resume when ready."
                        }
                    }
                })
            }
            capture.startRunning()
            guard capture.isRunning else { throw FilmError.camera }
            let hasAudio = mic != nil
            let pending = pendingMovie() != nil
            var f: Float = 0
            if #available(iOS 26.0, *), let input, input.isCinematicVideoCaptureEnabled {
                f = input.simulatedAperture
            }
            let actual = f
            DispatchQueue.main.async {
                self.aperture = actual
                self.sound = hasAudio
                self.retryAvailable = pending
                self.dim = false
            }
            queue.asyncAfter(deadline: .now() + 6) { [weak self, weak capture] in
                guard let self, let capture, self.session === capture, !self.firstFrame else { return }
                self.close()
                DispatchQueue.main.async {
                    self.phase = .unavailable
                    self.message = FilmError.camera.localizedDescription
                }
            }
        } catch {
            close()
            DispatchQueue.main.async {
                self.phase = .unavailable
                self.message = error.localizedDescription
            }
        }
    }

    private func configure(_ capture: AVCaptureSession) throws {
        capture.beginConfiguration()
        defer { capture.commitConfiguration() }
        let position: AVCaptureDevice.Position = front ? .front : .back
        let type: AVCaptureDevice.DeviceType = front ? .builtInTrueDepthCamera : .builtInDualWideCamera
        guard let device = AVCaptureDevice.default(type, for: .video, position: position)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        else { throw FilmError.camera }
        let source = try AVCaptureDeviceInput(device: device)
        guard capture.canAddInput(source) else { throw FilmError.camera }
        capture.addInput(source)
        input = source
        let formats = device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width == 1920 && size.height == 1080 &&
                format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        var selected = formats.first
        var cinematic = false
        if #available(iOS 26.0, *), depth != .off, allowsDepth,
           let supported = formats.first(where: {
               guard $0.isCinematicVideoCaptureSupported, let rate = $0.videoFrameRateRangeForCinematicVideo else { return false }
               return rate.minFrameRate <= 30 && rate.maxFrameRate >= 30
           }) {
            selected = supported
            cinematic = true
        }
        guard let selected else { throw FilmError.camera }
        try device.lockForConfiguration()
        device.activeFormat = selected
        let step = CMTime(value: 1, timescale: 30)
        device.activeVideoMinFrameDuration = step
        device.activeVideoMaxFrameDuration = step
        device.unlockForConfiguration()

        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        guard capture.canAddOutput(video) else { throw FilmError.camera }
        capture.addOutput(video)
        // Prefer 8-bit bi-planar SDR for the Rec.709 movie and luma-based flares.
        let formats420 = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        if let pixelFormat = formats420.first(where: { video.availableVideoPixelFormatTypes.contains($0) }) {
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        }
        output = video
        video.setSampleBufferDelegate(self, queue: queue)
        if wantsSound, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let microphone = AVCaptureDevice.default(for: .audio),
           let audio = try? AVCaptureDeviceInput(device: microphone), capture.canAddInput(audio) {
            capture.addInput(audio)
            let samples = AVCaptureAudioDataOutput()
            if capture.canAddOutput(samples) {
                capture.addOutput(samples)
                samples.setSampleBufferDelegate(self, queue: queue)
                mic = samples
            } else { capture.removeInput(audio) }
        }
        if #available(iOS 26.0, *), cinematic, source.isCinematicVideoCaptureSupported {
            source.isCinematicVideoCaptureEnabled = true
            let format = device.activeFormat
            let lower = format.minSimulatedAperture, upper = format.maxSimulatedAperture
            if lower > 0 && upper >= lower {
                source.simulatedAperture = min(upper, max(lower, depth.aperture))
            }
        }
        guard let connection = video.connection(with: .video), connection.isVideoOrientationSupported else {
            throw FilmError.camera
        }
        connection.videoOrientation = orientation
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = front && camera.mirrorFrontCamera
        }
        if connection.isVideoStabilizationSupported && device.activeFormat.isVideoStabilizationModeSupported(.standard) {
            connection.preferredVideoStabilizationMode = .standard
        }
    }

    func rotate(_ value: AVCaptureVideoOrientation) {
        queue.async {
            self.pendingOrientation = value
            self.applyOrientation()
        }
    }

    private func applyOrientation() {
        guard take == nil, orientation != pendingOrientation else { return }
        orientation = pendingOrientation
        output?.connection(with: .video)?.videoOrientation = orientation
        resetFrames()
    }

    func setLook(_ value: FilmLook) {
        queue.async {
            guard self.take == nil else { return }
            if self.look.scope != value.scope { self.resetFrames() }
            self.look = value
        }
    }

    func focus(_ point: CGPoint, track: Bool) {
        queue.async {
            guard self.options.allows(.tapFocus), let device = self.input?.device,
                  let output = self.output, self.outputSize != .zero else { return }
            let native = self.orientation == .portrait ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080)
            let x = (native.width - self.outputSize.width) / 2 + self.outputSize.width * point.x
            let y = (native.height - self.outputSize.height) / 2 + self.outputSize.height * point.y
            let sensor = output.metadataOutputRectConverted(fromOutputRect: CGRect(x: x, y: y, width: 1, height: 1))
            let target = CGPoint(x: min(1, max(0, sensor.midX)), y: min(1, max(0, sensor.midY)))
            guard target.x.isFinite, target.y.isFinite, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if #available(iOS 26.0, *), self.input?.isCinematicVideoCaptureEnabled == true {
                device.setCinematicVideoTrackingFocus(at: target, focusMode: track ? .strong : .weak)
            } else if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = target
                device.focusMode = .continuousAutoFocus
            }
        }
    }

    // Output and preview consume the very same rendered pixel buffer.
    func captureOutput(_ sender: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard active, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isNumeric else { return }
        if sender === mic {
            if let take, let first = take.first, time >= first, let audio = take.audio,
               take.writer.status == .writing, audio.isReadyForMoreMediaData,
               !audio.append(sampleBuffer) { finish() }
            return
        }
        guard sender === output, let source = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        autoreleasepool { render(source, at: time) }
    }

    private func render(_ source: CVPixelBuffer, at time: CMTime) {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        let vertical = orientation == .portrait
        guard (h > w) == vertical, min(w,h) == 1080, max(w,h) == 1920 else { return }
        let width = look.scope && vertical ? 804 : w
        let height = look.scope && !vertical ? 804 : h
        let size = CGSize(width: width, height: height)
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return }
            outputSize = size
        }
        if let take, take.writer.status == .failed { finish() }
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard let pool, renderer.isReadyForMoreMediaData || take != nil else { return }
        var buffer: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 9] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &buffer) == kCVReturnSuccess,
              let buffer else { return }
        let crop = CGRect(x: (w - width)/2, y: (h - height)/2, width: width, height: height)
        let image = CIImage(cvPixelBuffer: source).cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let lens: CinematicLensEffect = allowsLens ? look.lens : .off
        var points: [SIMD4<Float>] = []
        if lens == .anamorphic && look.flares && allowsFlares && look.strength > 0 {
            points = lights(source, crop: crop, now: time.seconds)
        }
        let result = camera.gradedImage(image, lens: lens, strength: look.strength,
            style: look.style ? style : .neutral, lights: points, orientation: 1)
        context.render(result, to: buffer, bounds: image.extent, colorSpace: colour)
        if renderer.isReadyForMoreMediaData {
            if frameDescription == nil {
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                             formatDescriptionOut: &frameDescription)
            }
            if let frameDescription {
                var preview: CMSampleBuffer?
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
                if CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                    formatDescription: frameDescription, sampleTiming: &timing, sampleBufferOut: &preview) == noErr,
                   let preview {
                    // Capture timestamps belong to the encoder. The finder shows the latest frame.
                    if let attachments = CMSampleBufferGetSampleAttachmentsArray(preview, createIfNecessary: true),
                       CFArrayGetCount(attachments) > 0 {
                        let item = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                        CFDictionarySetValue(item,
                            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                    }
                    renderer.enqueue(preview)
                }
            }
        }
        if !firstFrame {
            firstFrame = true
            DispatchQueue.main.async {
                self.dim = false
                self.aspect = size.width / size.height
                if self.phase == .opening { self.phase = .ready }
            }
        }
        if time.seconds - lastCheck >= 1 {
            lastCheck = time.seconds
            if #available(iOS 26.0, *), let input, input.isCinematicVideoCaptureEnabled {
                let dark = !input.device.cinematicVideoCaptureSceneMonitoringStatuses.isEmpty
                if dark != lowLight {
                    lowLight = dark
                    DispatchQueue.main.async { self.dim = dark }
                }
            }
            if take != nil && (ProcessInfo.processInfo.thermalState == .critical || !hasRoom()) {
                finish(note: "Recording stopped for heat or low storage.")
                return
            }
        }
        guard let take, take.writer.status == .writing, take.video.isReadyForMoreMediaData else { return }
        if let last = take.last, time <= last { return }
        if take.first == nil { take.writer.startSession(atSourceTime: time) }
        guard take.adaptor.append(buffer, withPresentationTime: time) else { finish(); return }
        take.last = time
        if take.first == nil { take.first = time }
        let elapsed = Int(time.seconds - (take.first?.seconds ?? time.seconds))
        if elapsed != take.lastSecond {
            take.lastSecond = elapsed
            DispatchQueue.main.async {
                self.seconds = elapsed
                if self.phase == .opening { self.phase = .recording }
            }
        }
    }

    // Sample the camera's luma plane directly. Only compact highlights produce a streak.
    private func lights(_ buffer: CVPixelBuffer, crop: CGRect, now: Double) -> [SIMD4<Float>] {
        if now - lastScan < 0.06 { return lastLights }
        lastScan = now
        guard CVPixelBufferGetPlaneCount(buffer) > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let x0 = Int(crop.minX), y0 = Int(crop.minY)
        let points = PointLights.find(width: Int(crop.width)/6, height: Int(crop.height)/6) { x, y in
            pixels[(y0 + y*6 + 3)*stride + x0 + x*6 + 3]
        }
        let previous = lastLights
        lastLights = points.map { p in
            let next = SIMD4<Float>(p.x, 1 - p.y, p.z, 0)
            guard let old = previous.first(where: { abs($0.x-next.x) < 0.04 && abs($0.y-next.y) < 0.025 }) else { return next }
            return old * 0.35 + next * 0.65
        }
        return lastLights
    }

    private func hasRoom() -> Bool {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return (values?.volumeAvailableCapacityForImportantUsage ?? Int64.max) > 100_000_000
    }

    func record() {
        guard phase == .ready else { return }
        phase = .opening
        seconds = 0
        message = nil
        queue.async {
            guard self.active, self.take == nil, !self.saving, self.firstFrame, self.session?.isRunning == true else {
                DispatchQueue.main.async { self.phase = .ready }
                return
            }
            do {
                try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
                guard self.hasRoom() else { throw FilmError.storage }
                let film = try FilmTake(directory: self.folder, width: Int(self.outputSize.width),
                                        height: Int(self.outputSize.height), sound: self.mic != nil)
                self.take = film
                self.queue.asyncAfter(deadline: .now() + 4) { [weak self, weak film] in
                    guard let self, let film, self.take === film, film.first == nil else { return }
                    self.finish()
                }
            } catch {
                DispatchQueue.main.async {
                    self.phase = .ready
                    self.message = error.localizedDescription
                }
            }
        }
    }

    func endTake() {
        guard phase == .recording else { return }
        phase = .saving
        queue.async { self.finish() }
    }

    private func finish(note: String? = nil) {
        guard let film = take else { return }
        take = nil
        saving = true
        applyOrientation()
        DispatchQueue.main.async { self.phase = .saving }
        guard film.first != nil, film.writer.status == .writing else {
            if film.writer.status == .writing { film.writer.cancelWriting() }
            try? FileManager.default.removeItem(at: film.url)
            completed(film.writer.error?.localizedDescription ?? FilmError.encoder.localizedDescription)
            return
        }
        film.video.markAsFinished()
        film.audio?.markAsFinished()
        film.writer.finishWriting {
            self.queue.async {
                guard film.writer.status == .completed else {
                    self.completed(film.writer.error?.localizedDescription ?? FilmError.encoder.localizedDescription)
                    return
                }
                self.save(film.url, note: note)
            }
        }
    }

    private func pendingMovie() -> URL? {
        let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return files?.first { $0.pathExtension == "mov" && $0 != take?.url }
    }

    func retry() {
        guard phase == .ready else { return }
        phase = .saving
        queue.async {
            guard let url = self.pendingMovie() else { self.completed("No pending clips."); return }
            self.saving = true
            self.save(url, note: nil)
        }
    }

    private func save(_ url: URL, note: String?) {
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
        }) { success, error in
            self.queue.async {
                if success { try? FileManager.default.removeItem(at: url) }
                self.completed(success ? (note ?? "Saved to Photos") : "Clip kept in CamPro. Check Photos access and retry.")
            }
        }
    }

    private func completed(_ status: String) {
        saving = false
        let pending = pendingMovie() != nil
        let restart = active && session == nil
        DispatchQueue.main.async {
            self.phase = restart ? .opening : .ready
            self.message = status
            self.retryAvailable = pending
        }
        if restart { open() }
    }
}
