import AVFoundation
import CoreImage
import Photos
import UIKit
import Vision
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

// Match the crop used for the finder, focus conversion, highlight scan and movie.
// Keep both dimensions even for H.264 and never upscale the camera image.
enum FilmFrame: String, CaseIterable {
    case full = "16:9", large = "1.43", wide = "1.90", scope = "2.39"
    var title: String {
        switch self {
        case .full: return "Standard"
        case .large: return "Large format"
        case .wide: return "Wide"
        case .scope: return "Scope"
        }
    }
    var ratio: Double {
        switch self {
        case .full: return 16.0 / 9
        case .large: return 1.43
        case .wide: return 1.90
        case .scope: return 2.39
        }
    }
    func pixels(_ w: Int, _ h: Int) -> (Int, Int) {
        let longer = max(w,h) / 2 * 2, shorter = min(w,h) / 2 * 2
        let a = min(longer, Int((Double(shorter) * ratio / 2).rounded()) * 2)
        let b = min(shorter, Int((Double(longer) / ratio / 2).rounded()) * 2)
        return w > h ? (a,b) : (b,a)
    }
}

// Original display-referred print curves. No random grain or time-varying LUTs.
enum FilmPrint: String, CaseIterable {
    case clean = "Clean", daylight = "Daylight", tungsten = "Tungsten", silver = "Silver"
    func render(_ input: CIImage) -> CIImage {
        guard self != .clean else { return input }
        let points: [CGFloat]
        let saturation: Double
        switch self {
        case .daylight: points = [0.022, 0.263, 0.536, 0.783, 0.976]; saturation = 0.93
        case .tungsten: points = [0.032, 0.233, 0.495, 0.769, 0.957]; saturation = 0.86
        case .silver: points = [0.013, 0.203, 0.516, 0.818, 0.989]; saturation = 0
        case .clean: return input
        }
        let curve = input.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0, y: points[0]), "inputPoint1": CIVector(x: 0.25, y: points[1]),
            "inputPoint2": CIVector(x: 0.5, y: points[2]), "inputPoint3": CIVector(x: 0.75, y: points[3]),
            "inputPoint4": CIVector(x: 1, y: points[4])
        ]).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation])
        guard self != .silver else { return curve }
        let warm = self == .daylight
        return curve.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: warm ? 1.035 : 1.018, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: warm ? 0.96 : 0.942, w: 0),
            "inputBiasVector": CIVector(x: warm ? 0.002 : 0, y: warm ? 0 : 0.004, z: warm ? 0 : 0.014, w: 0)
        ])
    }
}

struct FilmLook: Equatable {
    var lens: CinematicLensEffect = .classic
    var strength = 0.75
    var frame: FilmFrame = .full
    var print: FilmPrint = .clean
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
    var lastWrite = CACurrentMediaTime()

    init(directory: URL, width: Int, height: Int, fps: Int, sound: Bool) throws {
        url = directory.appendingPathComponent(UUID().uuidString + ".mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 18_000_000, AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps, AVVideoAllowFrameReorderingKey: false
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
    enum Phase { case opening, ready, starting, recording, saving, unavailable }
    private enum Route { case cinematic, wide, silent }
    private var route = Route.cinematic
    private var generation = 0
    private var lastFrameTime = 0.0
    private var sourceSize = CGSize.zero
    private var personDepth = false
    private lazy var matte = MovieMatte(owner: queue)
    @Published private(set) var rates = [Int]()
    @Published private(set) var fps = 30
    @Published private(set) var canSetFocus = false
    @Published private(set) var canLockBalance = false
    @Published private(set) var balanceLocked = false
    @Published private(set) var biasRange: ClosedRange<Double> = 0...0
    @Published private(set) var lastClip: URL?
    private var requestedRate = 30
    private var captureRate = 30
    private var restoreBias: Float?
    private var lockedBalance = false
    private var restoreBalance: AVCaptureDevice.WhiteBalanceMode?
    @Published private(set) var portraitEffect = false
    @Published private(set) var quality = "HD"
    @Published private(set) var preparing = "Opening video…"
    @Published private(set) var silentFallback = false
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

    deinit {
        if let lastClip { try? FileManager.default.removeItem(at: lastClip) }
    }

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

    func start(front: Bool, depth: FilmDepth, audio: Bool, native: Bool, look: FilmLook, fps: Int, orientation: AVCaptureVideoOrientation) {
        phase = .opening
        preparing = "Opening video…"
        balanceLocked = false
        portraitEffect = false
        aperture = 0
        silentFallback = false
        dim = false
        message = nil
        queue.async {
            self.active = true
            self.route = native && self.allowsDepth && depth != .off ? .cinematic : .wide
            self.front = front
            self.depth = depth
            self.wantsSound = audio
            self.requestedRate = fps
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
        generation += 1
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        output?.setSampleBufferDelegate(nil, queue: nil)
        mic?.setSampleBufferDelegate(nil, queue: nil)
        if let session {
            session.stopRunning()
            // Do not carry a video white balance lock or EV offset back to stills.
            if let d = input?.device, (try? d.lockForConfiguration()) != nil {
                if let mode = restoreBalance, lockedBalance, d.isWhiteBalanceModeSupported(mode) {
                    d.whiteBalanceMode = mode
                }
                if let bias = restoreBias, d.minExposureTargetBias < d.maxExposureTargetBias {
                    d.setExposureTargetBias(min(d.maxExposureTargetBias, max(d.minExposureTargetBias, bias)), completionHandler: nil)
                }
                d.unlockForConfiguration()
            }
            restoreBalance = nil
            restoreBias = nil
            lockedBalance = false
            session.beginConfiguration()
            for item in session.outputs { session.removeOutput(item) }
            for item in session.inputs { session.removeInput(item) }
            session.commitConfiguration()
        }
        session = nil
        input = nil
        output = nil
        mic = nil
        renderer.flush()
        resetFrames()
    }

    private func resetFrames() {
        matte.invalidate()
        lastFrameTime = CACurrentMediaTime()
        pool = nil
        frameDescription = nil
        outputSize = .zero
        firstFrame = false
        lastScan = -.infinity
        lastCheck = -.infinity
        lastLights = []
        lowLight = false
    }

    // Never repeat an unsupported format indefinitely. A failed native session
    // gets a physical wide camera, then a camera-only session for audio conflicts.
    private func recover(_ reason: String, audioConflict: Bool = false) {
        guard active, session != nil else { return }
        let hadTake = take != nil
        let exhausted = route == .silent || (route == .wide && !wantsSound)
        let next: Route = route == .cinematic && !audioConflict ? .wide : .silent
        close()
        route = next
        if hadTake {
            finish(note: "Recording interrupted. Clip saved.")
            return
        }
        guard !saving else { return }
        if exhausted {
            DispatchQueue.main.async {
                self.phase = .unavailable
                self.message = reason
            }
            return
        }
        DispatchQueue.main.async {
            self.phase = .opening
            self.preparing = next == .wide ? "Switching to wide camera…" : "Trying without microphone…"
        }
        let ticket = generation
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.open()
        }
    }

    private func monitor(_ capture: AVCaptureSession) {
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: capture, queue: nil) {
                [weak self, weak capture] note in
                let code = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let audioBusy = code == AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue
                let detail = error.map { "\($0.localizedDescription) (\($0.code))" }
                    ?? "Camera busy. Close other camera apps and retry. (\(code ?? 0))"
                self?.queue.async { [weak self, weak capture] in
                    guard let self, let capture, self.session === capture else { return }
                    // Short audio-route interruptions can end before the queued callback.
                    if error == nil && capture.isRunning && !capture.isInterrupted { return }
                    self.recover(detail, audioConflict: audioBusy)
                }
            })
        }
        watchFrames(capture)
    }

    private func watchFrames(_ capture: AVCaptureSession) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak capture] in
            guard let self, let capture, self.session === capture, self.active else { return }
            if let take = self.take, take.first != nil, CACurrentMediaTime() - take.lastWrite > 3 {
                self.finish(note: "Encoder stalled. Saved the playable part.")
            }
            if CACurrentMediaTime() - self.lastFrameTime > (self.firstFrame ? 3.0 : 4.0) {
                self.recover("No video frames received. Try again or switch cameras.")
            } else {
                self.watchFrames(capture)
            }
        }
    }

    private func open() {
        guard active, take == nil, !saving else { return }
        close()
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            DispatchQueue.main.async {
                self.phase = .unavailable
                self.message = "Allow camera access in Settings to record video."
            }
            return
        }
        let ticket = generation
        if wantsSound && route != .silent && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.generation == ticket else { return }
                    self.open()
                }
            }
            return
        }
        let capture = AVCaptureSession()
        session = capture
        do {
            try configure(capture)
            guard let source = input else { throw FilmError.camera }
            let device = source.device
            let supported = Self.supportedRates(source)
            applyRate(requestedRate, to: source, supported: supported)
            let actualRate = captureRate
            let balance = device.isWhiteBalanceModeSupported(.locked) && device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance)
            let focus = device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus)
            let minBias = min(0, max(-2, Double(device.minExposureTargetBias)))
            let maxBias = max(0, min(2, Double(device.maxExposureTargetBias)))
            restoreBias = device.exposureTargetBias
            restoreBalance = device.whiteBalanceMode
            if maxBias > minBias && device.exposureTargetBias != 0 { applyBias(0) }
            monitor(capture)
            capture.startRunning()
            if !capture.isRunning {
                // Let AVFoundation's runtime notification supply its real error first.
                queue.asyncAfter(deadline: .now() + 0.35) { [weak self, weak capture] in
                    guard let self, let capture, self.session === capture, !capture.isRunning else { return }
                    self.recover("Camera couldn’t start. Check camera access and retry.")
                }
                return
            }
            lastFrameTime = CACurrentMediaTime()
            let hasAudio = mic != nil
            let pending = pendingMovie() != nil
            var f: Float = 0
            var native = false
            if #available(iOS 26.0, *), let input, input.isCinematicVideoCaptureEnabled {
                native = true
                f = input.simulatedAperture
            }
            let actual = f
            let useMatte = !native && depth != .off && allowsDepth
            personDepth = useMatte
            let missingAudio = wantsSound && !hasAudio
            DispatchQueue.main.async {
                self.rates = supported.contains(actualRate) ? supported : []
                self.fps = actualRate
                self.canLockBalance = balance
                self.balanceLocked = false
                self.canSetFocus = (actual > 0 || focus) && self.options.allows(.tapFocus)
                self.biasRange = minBias...maxBias
                self.portraitEffect = useMatte
                self.aperture = actual
                self.sound = hasAudio
                self.silentFallback = missingAudio
                self.retryAvailable = pending
                self.dim = false
            }
        } catch {
            recover(error.localizedDescription)
        }
    }

    private func configure(_ capture: AVCaptureSession) throws {
        capture.beginConfiguration()
        defer { capture.commitConfiguration() }
        let position: AVCaptureDevice.Position = front ? .front : .back
        let type: AVCaptureDevice.DeviceType = route == .cinematic
            ? (front ? .builtInTrueDepthCamera : .builtInDualWideCamera) : .builtInWideAngleCamera
        guard let device = AVCaptureDevice.default(type, for: .video, position: position)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        else { throw FilmError.camera }
        let source = try AVCaptureDeviceInput(device: device)
        guard capture.canAddInput(source) else { throw FilmError.camera }
        capture.addInput(source)
        input = source
        if route == .cinematic {
            guard #available(iOS 26.0, *), let format = device.formats.first(where: { format in
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard size.width == 1920, size.height == 1080, format.isCinematicVideoCaptureSupported,
                      let rate = format.videoFrameRateRangeForCinematicVideo else { return false }
                return rate.minFrameRate <= 30 && rate.maxFrameRate >= 30
            }) else { throw FilmError.camera }
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
        } else {
            let preset: AVCaptureSession.Preset = capture.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .hd1280x720
            guard capture.canSetSessionPreset(preset) else { throw FilmError.camera }
            capture.sessionPreset = preset
        }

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
        if route != .silent, wantsSound, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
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
        if route == .cinematic {
            guard #available(iOS 26.0, *), source.isCinematicVideoCaptureSupported else { throw FilmError.camera }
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
        if route == .wide && connection.isVideoStabilizationSupported && device.activeFormat.isVideoStabilizationModeSupported(.standard) {
            connection.preferredVideoStabilizationMode = .standard
        }
    }

    private static func supportedRates(_ source: AVCaptureDeviceInput) -> [Int] {
        let format = source.device.activeFormat
        if #available(iOS 18.0, *), source.device.isAutoVideoFrameRateEnabled { return [] }
        return [24, 25, 30].filter { value in
            let duration = CMTime(value: 1, timescale: CMTimeScale(value))
            func matches(_ range: AVFrameRateRange) -> Bool {
                range.minFrameDuration <= duration && duration <= range.maxFrameDuration
            }
            guard format.videoSupportedFrameRateRanges.contains(where: matches) else { return false }
            if #available(iOS 26.0, *), source.isCinematicVideoCaptureEnabled {
                return format.videoFrameRateRangeForCinematicVideo.map(matches) == true
            }
            return true
        }
    }

    private func applyRate(_ requested: Int, to source: AVCaptureDeviceInput, supported: [Int]) {
        let device = source.device
        let rate = [requested, 30, 25, 24].first { supported.contains($0) }
        if let rate, (try? device.lockForConfiguration()) != nil {
            let step = CMTime(value: 1, timescale: CMTimeScale(rate))
            // Widen the old range first. Never create an inverted duration interval.
            if device.activeVideoMaxFrameDuration < step { device.activeVideoMaxFrameDuration = step }
            device.activeVideoMinFrameDuration = step
            device.activeVideoMaxFrameDuration = step
            device.unlockForConfiguration()
        }
        let seconds = device.activeVideoMinFrameDuration.seconds
        captureRate = seconds.isFinite && seconds > 0 ? Int((1 / seconds).rounded()) : 30
    }

    func setRate(_ value: Int) {
        queue.async {
            guard self.take == nil, let input = self.input else { return }
            let choices = Self.supportedRates(input)
            guard choices.contains(value) else { return }
            self.requestedRate = value
            self.applyRate(value, to: input, supported: choices)
            let rate = self.captureRate
            DispatchQueue.main.async {
                self.fps = rate
                if rate != value { self.message = "Frame rate unavailable on this camera" }
            }
        }
    }

    private func applyBias(_ value: Double) {
        guard let device = input?.device, device.minExposureTargetBias < device.maxExposureTargetBias,
              (try? device.lockForConfiguration()) != nil else { return }
        device.setExposureTargetBias(min(device.maxExposureTargetBias, max(device.minExposureTargetBias, Float(value))), completionHandler: nil)
        device.unlockForConfiguration()
    }

    func expose(_ value: Double) {
        queue.async { self.applyBias(value) }
    }

    func lockBalance(_ lock: Bool) {
        queue.async {
            let mode: AVCaptureDevice.WhiteBalanceMode = lock ? .locked : .continuousAutoWhiteBalance
            guard let d = self.input?.device, d.isWhiteBalanceModeSupported(mode),
                  (try? d.lockForConfiguration()) != nil else { return }
            d.whiteBalanceMode = mode
            d.unlockForConfiguration()
            self.lockedBalance = lock
            DispatchQueue.main.async { self.balanceLocked = lock }
        }
    }

    func adjustDepth(_ value: FilmDepth) {
        queue.async {
            guard self.take == nil, value != .off, self.depth != .off else { return }
            self.depth = value
            if #available(iOS 26.0, *), let input = self.input, input.isCinematicVideoCaptureEnabled {
                let format = input.device.activeFormat
                let lower = format.minSimulatedAperture, upper = format.maxSimulatedAperture
                guard lower > 0, upper >= lower else { return }
                input.simulatedAperture = min(upper, max(lower, value.aperture))
                let actual = input.simulatedAperture
                DispatchQueue.main.async { self.aperture = actual }
            }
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
            if self.look.frame != value.frame { self.resetFrames() }
            self.look = value
        }
    }

    func focus(_ point: CGPoint, track: Bool) {
        queue.async {
            guard self.options.allows(.tapFocus), let device = self.input?.device,
                  let output = self.output, self.outputSize != .zero else { return }
            let native = self.sourceSize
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
        guard (h > w) == vertical, min(w,h) > 32 else { return }
        sourceSize = CGSize(width: w, height: h)
        let (width, height) = look.frame.pixels(w, h)
        let size = CGSize(width: width, height: height)
        if pool != nil && size != outputSize {
            guard take == nil else { finish(note: "Frame size changed. Clip saved."); return }
            resetFrames()
        }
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
        let lens: CinematicLensEffect = allowsLens && look.strength > 0 ? look.lens : .off
        var points: [SIMD4<Float>] = []
        if lens == .anamorphic && look.flares && allowsFlares && look.strength > 0 {
            points = lights(source, crop: crop, now: time.seconds)
        }
        let subject = personDepth ? matte.composite(image, depth: depth, oval: lens == .anamorphic && look.strength > 0, now: CACurrentMediaTime()) : image
        let graded = camera.gradedImage(subject, lens: lens, strength: look.strength,
            style: look.style ? style : .neutral, lights: points, orientation: 1)
        let result = look.print.render(graded)
        context.render(result, to: buffer, bounds: image.extent, colorSpace: colour)
        var displayed = false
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
                    displayed = true
                }
            }
        }
        guard displayed || take != nil else { return }
        lastFrameTime = CACurrentMediaTime()
        if !firstFrame {
            firstFrame = true
            DispatchQueue.main.async {
                self.dim = false
                self.quality = "\(width)×\(height)"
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
        take.lastWrite = CACurrentMediaTime()
        if take.first == nil { take.first = time }
        let elapsed = Int(time.seconds - (take.first?.seconds ?? time.seconds))
        if elapsed != take.lastSecond {
            take.lastSecond = elapsed
            DispatchQueue.main.async {
                self.seconds = elapsed
                if self.phase == .starting { self.phase = .recording }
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
        phase = .starting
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
                                        height: Int(self.outputSize.height), fps: self.captureRate, sound: self.mic != nil)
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
                if success {
                    // Move, never copy, the last take for instant playback and sharing.
                    // A file still awaiting Photos authorization stays in PendingMovies.
                    let last = FileManager.default.temporaryDirectory.appendingPathComponent("CamPro-\(url.lastPathComponent)")
                    do {
                        try FileManager.default.moveItem(at: url, to: last)
                        DispatchQueue.main.async {
                            if let old = self.lastClip { try? FileManager.default.removeItem(at: old) }
                            self.lastClip = last
                        }
                    } catch { try? FileManager.default.removeItem(at: url) }
                }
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

// The fallback separates people only. There is at most one Vision job in flight.
// The camera queue owns the mask and drops it on crop, rotation, heat or timeout.
private final class MovieMatte {
    private let worker = DispatchQueue(label: "campro.video.people", qos: .userInitiated)
    private let owner: DispatchQueue
    private var token = 0
    private var busy = false
    private var lastRequest = -Double.infinity
    private var lastResult = -Double.infinity
    private var mask: CIImage?
    private let request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .fast
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()

    init(owner: DispatchQueue) { self.owner = owner }

    func invalidate() {
        token += 1
        mask = nil
        lastRequest = -.infinity
    }

    func composite(_ image: CIImage, depth: FilmDepth, oval: Bool, now: Double) -> CIImage {
        let bounds = image.extent
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .critical else { return image }
        let economy = thermal == .serious || ProcessInfo.processInfo.isLowPowerModeEnabled
        if !busy && now - lastRequest >= (economy ? 0.16 : 0.085) {
            busy = true
            lastRequest = now
            let generation = token
            let scale = (economy ? 320.0 : 448.0) / max(bounds.width, bounds.height)
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            worker.async { [self] in
                let next = autoreleasepool { segment(small) }
                owner.async { [self] in
                    busy = false
                    guard generation == token else { return }
                    mask = next
                    lastResult = now
                }
            }
        }
        guard let mask, now - lastResult < 0.28 else { return image }
        let full = mask.transformed(by: CGAffineTransform(scaleX: bounds.width / mask.extent.width,
                                                         y: bounds.height / mask.extent.height))
            .clampedToExtent().applyingGaussianBlur(sigma: 2.5).cropped(to: bounds)
        let scale: CGFloat = economy ? 0.33 : 0.5
        let transform = CGAffineTransform(scaleX: scale, y: scale * (oval ? 0.60 : 1))
        let small = image.transformed(by: transform)
        let radius: CGFloat = depth == .shallow ? 14 : (depth == .natural ? 9 : 4.8)
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: radius * scale).cropped(to: small.extent)
            .transformed(by: transform.inverted())
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: full, kCIInputBackgroundImageKey: blurred
        ]).cropped(to: bounds)
    }

    private func segment(_ small: CIImage) -> CIImage? {
        let handler = VNImageRequestHandler(ciImage: small, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let pixels = request.results?.first?.pixelBuffer,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pixels)
        // Empty masks must never turn the whole frame into a blur.
        var count = 0
        for y in stride(from: 0, to: CVPixelBufferGetHeight(pixels), by: 4) {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(pixels), by: 4) where bytes[y * row + x] > 190 {
                count += 1
                if count >= 12 { return CIImage(cvPixelBuffer: pixels, options: [.colorSpace: NSNull()]) }
            }
        }
        return nil
    }
}
