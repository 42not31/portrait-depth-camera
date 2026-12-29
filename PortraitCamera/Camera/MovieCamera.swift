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

struct FilmLook: Equatable {
    var lens: CinematicLensEffect = .off
    var strength = 0.75
    var frame: FilmFrame = .full
    var print: FilmPrint = .clean
    var density = 1.0
    var style = false
    var flares = true
}

// One writer per take. Sound takes use the audio clock for both tracks.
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
    var audioResult = MovieAudio.Result()
    var clocks: (video: CMClock, audio: CMClock)?
    var frames = 0
    let slowFactor: Int
    let rate: Int
    var lastWrite = CACurrentMediaTime()

    init(directory: URL, width: Int, height: Int, fps: Int, factor: Int, sound: Bool) throws {
        slowFactor = factor
        rate = fps
        url = directory.appendingPathComponent(UUID().uuidString + ".mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        let ultra = max(width, height) >= 3840
        let codec: AVVideoCodecType = fps > 60 || ultra ? .hevc : .h264
        let bitrate = ultra ? max(45_000_000, fps * 1_400_000) :
            min(100_000_000, max(18_000_000, fps * 500_000))
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps, AVVideoAllowFrameReorderingKey: false
            ]
        ])
        video.expectsMediaDataInRealTime = true
        video.mediaTimeScale = 120_000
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
    case setup(String)
    var errorDescription: String? {
        switch self {
        case .setup(let reason): return reason
        case .camera: return "Video unavailable. Try the other camera or turn Depth off."
        case .encoder: return "Couldn’t record the clip. Try again."
        case .storage: return "Free up space before recording."
        }
    }
}

final class MovieCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Phase { case opening, ready, starting, recording, saving, unavailable }
    private enum Route { case cinematic, wide }
    @Published private(set) var microphone: MicrophoneState = .checking
    @Published private(set) var slowFactor = 1
    @Published private(set) var makingSlowMotion = false
    @Published private(set) var focusFixed = false
    private let audio = MovieAudio()
    var meter: RecordingLevel { audio.meter }
    var sound: Bool { microphone == .receiving }
    private var audioState: MicrophoneState = .checking
    private var audioTicket = 0
    private var micDetail = ""
    private static let audioStartError = "No current audio input. Tap the mic to retry."
    @Published private(set) var microphoneDetail = ""
    private var retried = false
    private var lastFailure: String?
    private var lastRecording: String?
    private var savedFormat: String?
    private var cadence = "Measuring"
    private var cadenceStart: Double?
    private var cadenceCount = 0
    private var formats: [String: MovieFormat.Catalog] = [:]
    private var spaceCheckPending = false
    private var previewFlushed = false
    private var lastPreviewTime = 0.0
    private var requestedSlow = false
    private var factor = 1
    private var lastDisplay = -Double.infinity
    private var restoreSmoothFocus: Bool?
    private var focusPoint: CGPoint?
    let readout = FocusReadout()
    @Published private(set) var canPull = false
    @Published private(set) var tracking = false
    @Published private(set) var trackLost = false
    @Published private(set) var canLockExposure = false
    @Published private(set) var exposureLocked = false
    @Published private(set) var exposureChoices: [MotionShutter] = []
    @Published private(set) var shutter = MotionShutter.auto
    @Published private(set) var sensitivity = 100.0
    @Published private(set) var isoBounds = 25.0...800.0
    @Published private(set) var ultraRates: [Int] = []
    @Published private(set) var isUHD = false
    private var manualShutter = MotionShutter.auto
    private var ultra = false
    private var heldExposure = false
    private var focusTicket = 0
    private lazy var follower = SubjectFollower(owner: queue)
    private var lastTrackedPoint: CGPoint?
    private var lastFocusUpdate = -Double.infinity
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
    @Published private(set) var phase: Phase = .opening
    @Published private(set) var seconds = 0
    @Published private(set) var message: String?
    @Published private(set) var aperture: Float = 0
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
    var allowsFilm: Bool { options.allows(.texture) }
    var allowsFlares: Bool { options.allows(.streaks) }

    deinit {
        if let lastClip { try? FileManager.default.removeItem(at: lastClip) }
    }

    // The same serial queue stops the still session before claiming its cameras,
    // then serializes movie configuration, focus, frame delivery and writer state.
    private let queue: DispatchQueue
    private var session: AVCaptureSession?
    private var input: AVCaptureDeviceInput?
    // During a speed change, route already describes the next session. Only the
    // attached input knows whether AVFoundation currently owns the focus mode.
    private var cinematicActive: Bool {
        if #available(iOS 26.0, *) { return input?.isCinematicVideoCaptureEnabled == true }
        return false
    }
    private var output: AVCaptureVideoDataOutput?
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
    private var rateChecked = false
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

    func start(front: Bool, depth: FilmDepth, audio: Bool, native: Bool, look: FilmLook, fps: Int, slow: Bool, uhd: Bool, orientation: AVCaptureVideoOrientation) {
        phase = .opening
        preparing = "Opening video…"
        balanceLocked = false
        portraitEffect = false
        aperture = 0
        microphone = audio ? .checking : .muted
        focusFixed = false
        dim = false
        message = nil
        queue.async {
            self.active = true
            self.ultra = uhd && !slow && fps <= 60
            self.route = native && !self.ultra && self.allowsDepth && depth != .off && fps <= 30 ? .cinematic : .wide
            self.retried = false
            self.requestedSlow = slow
            self.front = front
            self.depth = depth
            self.wantsSound = audio
            self.requestedRate = MovieFormat.speeds.contains(fps) && (slow || fps <= 60) ? fps : 30
            self.look = look
            self.pendingOrientation = orientation
            self.orientation = orientation
            self.open()
        }
    }

    func prepareReview() {
        queue.async {
            guard self.take == nil, !self.saving else { return }
            self.active = false
            self.close()
            self.audio.playback()
        }
    }

    func stop() {
        queue.async {
            self.active = false
            self.finish()
            self.close()
        }
    }

    private func close(keepingMic: Bool = false) {
        generation += 1
        cancelPull(clear: true)
        DispatchQueue.main.async {
            self.readout.reset()
            self.exposureLocked = false
            self.shutter = .auto
            self.exposureChoices = []
            self.canPull = false
        }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        output?.setSampleBufferDelegate(nil, queue: nil)
        if let session {
            session.stopRunning()
            // Do not carry a video white balance lock or EV offset back to stills.
            if let d = input?.device, (try? d.lockForConfiguration()) != nil {
                if !cinematicActive, let smooth = restoreSmoothFocus, d.isSmoothAutoFocusSupported {
                    d.isSmoothAutoFocusEnabled = smooth
                }
                if !cinematicActive && d.isFocusModeSupported(.continuousAutoFocus) {
                    if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                    d.focusMode = .continuousAutoFocus
                }
                if (heldExposure || manualShutter != .auto) && !cinematicActive && d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposureMode = .continuousAutoExposure
                }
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
        heldExposure = false
        manualShutter = .auto
        if !keepingMic {
            audioTicket &+= 1
            audio.close()
            audioState = .checking
        }
        restoreSmoothFocus = nil
        session = nil
        input = nil
        output = nil
        renderer.flush()
        resetFrames()
    }

    private func resetFrames() {
        endTracking()
        matte.invalidate()
        lastFrameTime = CACurrentMediaTime()
        lastPreviewTime = lastFrameTime
        previewFlushed = false
        cadenceStart = nil
        cadenceCount = 0
        cadence = "Measuring"
        sourceSize = .zero
        pool = nil
        frameDescription = nil
        outputSize = .zero
        firstFrame = false
        rateChecked = false
        lastDisplay = -.infinity
        focusPoint = nil
        lastScan = -.infinity
        lastCheck = -.infinity
        lastLights = []
        lowLight = false
    }

    // The video queue owns the request and ignores reports from earlier inputs.
    // Changing the microphone leaves the lens, focus marks, speed and crop intact.
    func setMicrophone(_ enabled: Bool, preferPhone: Bool = false) {
        queue.async {
            guard self.active, self.take == nil, !self.saving, self.session?.isRunning == true else { return }
            self.wantsSound = enabled
            self.connectMicrophone(preferPhone: preferPhone)
        }
    }

    private func connectMicrophone(preferPhone: Bool = false) {
        audioTicket &+= 1
        let ticket = audioTicket
        guard wantsSound else {
            audio.close()
            micState(.muted, detail: "Muted by user")
            return
        }
        micState(.checking, detail: "Opening microphone")
        audio.start(preferPhone: preferPhone) { [weak self] state, detail, stopTake in
            self?.queue.async { [weak self] in
                guard let self, self.active, self.audioTicket == ticket else { return }
                self.micState(state, detail: detail)
                if stopTake, self.take?.audio != nil {
                    self.finish(note: "Audio interrupted. Check the saved clip.")
                }
            }
        }
    }

    private func micState(_ state: MicrophoneState, detail: String) {
        audioState = state
        micDetail = detail
        DispatchQueue.main.async {
            if (state == .receiving || state == .muted) && self.message == Self.audioStartError { self.message = nil }
            if self.microphone != state { self.microphone = state }
            if self.microphoneDetail != detail { self.microphoneDetail = detail }
        }
    }

    // A failure can retry the same format once without stabilization. Only the
    // depth path can fall back automatically. Changing speed or size needs a tap.
    private func recover(_ reason: String, retryable: Bool = true) {
        guard active, session != nil else { return }
        lastFailure = reason
        if take != nil { finish(note: "Recording interrupted. Check the saved clip.") }
        close()
        // completed() reopens after a pending save. A failed writer may have
        // already completed synchronously, in which case recovery continues.
        guard !saving else { return }
        let retry: String
        if route == .cinematic {
            route = .wide
            retry = "Switching to wide camera…"
        } else if retryable && !retried {
            retried = true
            retry = "Retrying \(ultra ? "4K" : "HD") at \(requestedRate) fps…"
        } else {
            micState(wantsSound ? .unavailable : .muted, detail: "Camera paused")
            DispatchQueue.main.async {
                self.phase = .unavailable
                self.message = reason
            }
            return
        }
        DispatchQueue.main.async {
            self.phase = .opening
            self.preparing = retry
        }
        let ticket = generation
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.open()
        }
    }

    // Collected on demand. No per-frame SwiftUI publishing, image data or audio.
    func diagnostics(_ completion: @escaping (String) -> Void) {
        queue.async {
            var lines = ["Requested · \(self.front ? "Front" : "Rear") · \(self.ultra ? "4K" : "HD") · \(self.requestedRate) fps"]
            if let device = self.input?.device {
                let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                let span = device.activeVideoMinFrameDuration.seconds
                let rate = span.isFinite && span > 0 ? String(format: "%.2f", 1 / span) : "—"
                lines.append("Camera \(size.width)×\(size.height) · \(rate) fps")
            }
            if self.sourceSize != .zero {
                lines.append("Input \(Int(self.sourceSize.width))×\(Int(self.sourceSize.height)) · \(self.cadence)")
            }
            if let last = self.lastRecording { lines.append("Last take · " + last) }
            if let file = self.savedFormat { lines.append("File · " + file) }
            lines.append("Audio · " + self.micDetail)
            if let failure = self.lastFailure { lines.append("Last issue · " + failure) }
            let text = lines.joined(separator: "\n")
            DispatchQueue.main.async { completion(text) }
        }
    }

    private func monitor(_ capture: AVCaptureSession) {
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: capture, queue: nil) {
                [weak self, weak capture] note in
                let code = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let detail = error.map { "\($0.localizedDescription) (\($0.code))" }
                    ?? "Camera busy. Close other camera apps and retry. (\(code ?? 0))"
                self?.queue.async { [weak self, weak capture] in
                    guard let self, let capture, self.session === capture else { return }
                    // Short camera interruptions can end before the queued callback.
                    if error == nil && capture.isRunning && !capture.isInterrupted { return }
                    if error?.code == AVError.Code.mediaServicesWereReset.rawValue { self.formats.removeAll() }
                    self.recover(detail)
                }
            })
        }
        watchFrames(capture)
    }

    private func watchFrames(_ capture: AVCaptureSession) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak capture] in
            guard let self, let capture, self.session === capture, self.active else { return }
            let now = CACurrentMediaTime()
            if let take = self.take {
                if take.first != nil && now - take.lastWrite > 3 {
                    self.finish(note: "Encoder stalled. Check the saved clip.")
                } else if ProcessInfo.processInfo.thermalState == .critical {
                    self.finish(note: "Recording stopped to cool the phone.")
                } else {
                    self.checkSpace(for: take)
                }
            }
            guard self.session === capture else { return }
            if now - self.lastFrameTime > (self.firstFrame ? 3.0 : 4.0) {
                self.recover("No camera frames received. Check camera access or switch cameras.")
                return
            }
            // A busy display can refuse buffers even when capture is healthy.
            if now - self.lastPreviewTime > 2 {
                self.renderer.flush()
                self.frameDescription = nil
                self.lastDisplay = -.infinity
                self.lastPreviewTime = now
                if self.previewFlushed && self.take == nil && !self.saving {
                    self.recover("Frames received, but the viewfinder stalled.")
                    return
                }
                self.previewFlushed = true
            }
            self.watchFrames(capture)
        }
    }

    private func checkSpace(for film: FilmTake) {
        guard !spaceCheckPending else { return }
        spaceCheckPending = true
        let directory = film.url.deletingLastPathComponent()
        DispatchQueue.global(qos: .utility).async { [weak self, weak film] in
            let free = Self.hasRoom(in: directory)
            self?.queue.async { [weak self, weak film] in
                guard let self else { return }
                self.spaceCheckPending = false
                if !free, let film, self.take === film {
                    self.finish(note: "Recording stopped for low storage.")
                }
            }
        }
    }

    private func open() {
        guard active, take == nil, !saving else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            close()
            lastFailure = "Camera permission denied or restricted"
            micState(wantsSound ? .unavailable : .muted, detail: "Camera paused")
            DispatchQueue.main.async {
                self.phase = .unavailable
                self.message = "Allow camera access in Settings to record video."
            }
            return
        }
        let keepMic = wantsSound && audioState == .receiving &&
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        close(keepingMic: keepMic)
        let capture = AVCaptureSession()
        session = capture
        do {
            try configure(capture)
            guard let source = input else { throw FilmError.camera }
            let device = source.device
            let clean = ultra
            let actualRate = captureRate
            factor = requestedSlow && [60,120,240].contains(actualRate) ? actualRate / 30 : 1
            let slow = factor
            if !cinematicActive && device.isFocusModeSupported(.continuousAutoFocus),
               (try? device.lockForConfiguration()) != nil {
                if device.isSmoothAutoFocusSupported {
                    restoreSmoothFocus = device.isSmoothAutoFocusEnabled
                    device.isSmoothAutoFocusEnabled = true
                }
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                device.focusMode = .continuousAutoFocus
                device.unlockForConfiguration()
            }
            let balance = device.isWhiteBalanceModeSupported(.locked) && device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance)
            let canRack = supportsPull(device)
            let activeFormat = device.activeFormat
            let shutterEnabled = !cinematicActive && slow == 1 && actualRate <= 60 &&
                device.isExposureModeSupported(.custom) && device.isExposureModeSupported(.continuousAutoExposure) &&
                activeFormat.minISO > 0 && activeFormat.maxISO > activeFormat.minISO
            let shutterModes: [MotionShutter] = shutterEnabled ? MotionShutter.allCases.filter {
                $0 == .auto || $0.exposure(activeFormat, fps: actualRate) != nil
            } : []
            let range = shutterEnabled ? (Double(activeFormat.minISO)...Double(activeFormat.maxISO)) : (25.0...800.0)
            let ae = !cinematicActive && device.isExposureModeSupported(.locked) && device.isExposureModeSupported(.continuousAutoExposure)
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
            lastPreviewTime = lastFrameTime
            if keepMic { micState(.receiving, detail: micDetail) }
            else { connectMicrophone() }
            let pending = pendingMovie() != nil
            var f: Float = 0
            var native = false
            if #available(iOS 26.0, *), let input, input.isCinematicVideoCaptureEnabled {
                native = true
                f = input.simulatedAperture
            }
            let actual = f
            let useMatte = !clean && !native && depth != .off && allowsDepth && actualRate <= 30
            personDepth = useMatte
            DispatchQueue.main.async {
                self.isUHD = clean
                self.isoBounds = range
                self.exposureChoices = shutterModes
                self.slowFactor = slow
                self.focusFixed = false
                self.fps = actualRate
                self.canPull = canRack
                self.canLockExposure = ae
                self.canLockBalance = balance
                self.balanceLocked = false
                self.canSetFocus = (actual > 0 || focus) && self.options.allows(.tapFocus)
                self.biasRange = minBias...maxBias
                self.portraitEffect = useMatte
                self.aperture = actual
                self.retryAvailable = pending
                self.dim = false
            }
        } catch FilmError.setup(let detail) {
            recover(detail, retryable: false)
        } catch {
            recover("\(error.localizedDescription) (\((error as NSError).code))")
        }
    }

    private func catalog(for device: AVCaptureDevice, native: Bool) -> MovieFormat.Catalog {
        let key = device.uniqueID + (native ? "/cinematic" : "/wide")
        if let cached = formats[key], cached.owner === device { return cached }
        let catalog = MovieFormat.Catalog(device, native: native)
        formats[key] = catalog
        return catalog
    }

    private func configure(_ capture: AVCaptureSession) throws {
        let position: AVCaptureDevice.Position = front ? .front : .back
        guard let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        else { throw FilmError.setup("Wide camera missing. Switch cameras.") }
        let choices = catalog(for: wide, native: false)
        let supported = choices.hd.keys.sorted()
        let fourK = choices.uhd.keys.sorted()
        DispatchQueue.main.async {
            if self.rates != supported { self.rates = supported }
            if self.ultraRates != fourK { self.ultraRates = fourK }
        }
        let native = route == .cinematic
        let device: AVCaptureDevice
        if native {
            let type: AVCaptureDevice.DeviceType = front ? .builtInTrueDepthCamera : .builtInDualWideCamera
            guard let depthCamera = AVCaptureDevice.default(type, for: .video, position: position) else {
                throw FilmError.camera
            }
            device = depthCamera
        } else { device = wide }
        let available = native ? catalog(for: device, native: true) : choices
        guard let format = (ultra ? available.uhd : available.hd)[requestedRate] else {
            throw FilmError.setup("This camera has no \(ultra ? "4K" : "HD") format at \(requestedRate) fps.")
        }
        let source = try AVCaptureDeviceInput(device: device)
        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        capture.beginConfiguration()
        defer { capture.commitConfiguration() }
        guard capture.canAddInput(source) else { throw FilmError.setup("Camera input busy. Retry or switch cameras.") }
        capture.addInput(source)
        input = source
        if capture.canSetSessionPreset(.inputPriority) { capture.sessionPreset = .inputPriority }
        guard capture.canAddOutput(video) else { throw FilmError.setup("Camera refused video output.") }
        capture.addOutput(video)
        output = video
        capture.automaticallyConfiguresCaptureDeviceForWideColor = false

        // Commit the format and both durations together after building the graph.
        // Do not infer failure from a pre-start read of activeVideoMinFrameDuration.
        try applyRate(to: device, format: format)
        if native {
            guard #available(iOS 26.0, *), source.isCinematicVideoCaptureSupported else { throw FilmError.camera }
            source.isCinematicVideoCaptureEnabled = true
            let lower = format.minSimulatedAperture, upper = format.maxSimulatedAperture
            if lower > 0 && upper >= lower {
                source.simulatedAperture = min(upper, max(lower, depth.aperture))
            }
        }

        // Use the device's own 8-bit YUV range when possible. Changing 420v to
        // 420f for every frame adds work at high resolutions and frame rates.
        let nativePixel = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let limited = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let preferred = nativePixel == limited ? [limited, full] : [full, limited]
        let pixelFormats = video.availableVideoPixelFormatTypes
        if let pixel = preferred.first(where: { pixelFormats.contains($0) }) {
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixel]
        }
        video.setSampleBufferDelegate(self, queue: queue)
        guard let connection = video.connection(with: .video), connection.isVideoOrientationSupported else {
            throw FilmError.setup("Cannot orient the video connection. Retry or switch cameras.")
        }
        connection.videoOrientation = orientation
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = front && camera.mirrorFrontCamera
        }
        if !retried && !native && requestedRate <= 60 && connection.isVideoStabilizationSupported &&
            format.isVideoStabilizationModeSupported(.standard) {
            connection.preferredVideoStabilizationMode = .standard
        }
    }

    private func applyRate(to device: AVCaptureDevice, format: AVCaptureDevice.Format? = nil) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        if let format { device.activeFormat = format }
        let native = route == .cinematic
        guard let step = MovieFormat.step(device.activeFormat, fps: requestedRate, native: native) else {
            throw FilmError.setup("Camera format changed before \(requestedRate) fps could be applied.")
        }
        if !native && device.exposureMode == .custom && device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if #available(iOS 18.0, *), device.isAutoVideoFrameRateEnabled {
            device.isAutoVideoFrameRateEnabled = false
        }
        if device.activeVideoMaxFrameDuration < step { device.activeVideoMaxFrameDuration = step }
        device.activeVideoMinFrameDuration = step
        device.activeVideoMaxFrameDuration = step
        captureRate = requestedRate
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
        cancelPull(clear: true)
        if let device = input?.device, !cinematicActive,
           device.isFocusModeSupported(.continuousAutoFocus), (try? device.lockForConfiguration()) != nil {
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            device.focusMode = .continuousAutoFocus
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.focusFixed = false }
        }
    }

    func setLook(_ value: FilmLook) {
        queue.async {
            guard self.take == nil else { return }
            if self.look.frame != value.frame && self.factor == 1 && !self.ultra { self.resetFrames() }
            self.look = value
        }
    }

    private func endTracking() {
        follower.stop()
        lastTrackedPoint = nil
        DispatchQueue.main.async {
            self.readout.target = nil
            self.tracking = false
            self.trackLost = false
        }
    }

    private func cancelPull(clear: Bool) {
        focusTicket &+= 1
        DispatchQueue.main.async {
            self.readout.pulling = false
            if clear { self.readout.lens = nil }
        }
    }

    private func supportsPull(_ d: AVCaptureDevice) -> Bool {
        !cinematicActive && d.isLockingFocusWithCustomLensPositionSupported &&
            d.isFocusModeSupported(.locked) && d.isFocusModeSupported(.continuousAutoFocus) &&
            d.isFocusPointOfInterestSupported && options.allows(.tapFocus)
    }

    func holdDistance() {
        queue.async {
            guard let device = self.input?.device, self.supportsPull(device) else { return }
            self.beginPull(to: device.lensPosition, seconds: 0, on: device)
        }
    }

    func pull(to value: Float, seconds: Double) {
        queue.async {
            guard let device = self.input?.device, self.supportsPull(device), value.isFinite else { return }
            self.beginPull(to: min(1, max(0, value)), seconds: min(5, max(0, seconds)), on: device)
        }
    }

    private func beginPull(to value: Float, seconds: Double, on device: AVCaptureDevice) {
        if follower.active { endTracking() }
        else { DispatchQueue.main.async { if self.trackLost { self.trackLost = false } } }
        focusTicket &+= 1
        let ticket = focusTicket
        let start = device.lensPosition
        let time = CACurrentMediaTime()
        guard start.isFinite, value.isFinite else { return }
        driveLens(device, from: start, to: value, duration: seconds, began: time, ticket: ticket)
    }

    // Sample a smoothstep ramp against elapsed time, without queuing all future
    // motor commands. Changing direction, tapping AF or switching cameras cancels it.
    private func driveLens(_ device: AVCaptureDevice, from: Float, to: Float,
                           duration: Double, began: Double, ticket: Int) {
        guard ticket == focusTicket, active, input?.device === device, supportsPull(device) else { return }
        let t = duration > 0 ? Float(min(1, max(0, (CACurrentMediaTime() - began) / duration))) : 1
        let pos = min(1, max(0, from + (to - from) * (t * t * (3 - 2 * t))))
        do {
            try device.lockForConfiguration()
            device.setFocusModeLocked(lensPosition: pos, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            cancelPull(clear: true)
            DispatchQueue.main.async { self.message = "Lens busy. Try focus again." }
            return
        }
        DispatchQueue.main.async {
            if !self.focusFixed { self.focusFixed = true }
            self.readout.lens = pos
            if self.readout.pulling != (t < 1) { self.readout.pulling = t < 1 }
        }
        guard t < 1 else { return }
        queue.asyncAfter(deadline: .now() + 1.0/30) { [weak self, weak device] in
            guard let self, let device else { return }
            self.driveLens(device, from: from, to: to, duration: duration, began: began, ticket: ticket)
        }
    }

    func resumeFocus() {
        focus(CGPoint(x: 0.5, y: 0.5), track: false, fixed: false)
        queue.async {
            self.focusPoint = nil
            self.matte.invalidate()
        }
    }

    func focus(_ point: CGPoint, track: Bool, fixed: Bool) {
        queue.async {
            guard self.options.allows(.tapFocus), self.outputSize != .zero else { return }
            self.cancelPull(clear: true)
            self.endTracking()
            if self.personDepth {
                self.focusPoint = point
                self.matte.invalidate()
            }
            let follow = track && !fixed && self.captureRate <= 60
            if self.setTarget(point, strong: follow, fixed: fixed), follow && !self.cinematicActive {
                self.follower.begin(point)
                self.lastTrackedPoint = point
                self.lastFocusUpdate = CACurrentMediaTime()
                DispatchQueue.main.async { self.tracking = true }
            }
        }
    }

    @discardableResult
    private func setTarget(_ point: CGPoint, strong: Bool, fixed: Bool) -> Bool {
        guard let device = input?.device, let output, outputSize != .zero,
              cinematicActive || (device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus))
        else { return false }
        let x = (sourceSize.width - outputSize.width) / 2 + outputSize.width * point.x
        let y = (sourceSize.height - outputSize.height) / 2 + outputSize.height * point.y
        let sensor = output.metadataOutputRectConverted(fromOutputRect: CGRect(x: x, y: y, width: 1, height: 1))
        guard sensor.midX.isFinite, sensor.midY.isFinite, (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        let target = CGPoint(x: min(1, max(0, sensor.midX)), y: min(1, max(0, sensor.midY)))
        if #available(iOS 26.0, *), cinematicActive {
            if fixed { device.setCinematicVideoFixedFocus(at: target, focusMode: .strong) }
            else { device.setCinematicVideoTrackingFocus(at: target, focusMode: strong ? .strong : .weak) }
            DispatchQueue.main.async { self.focusFixed = fixed }
        } else {
            let hold = fixed && device.isFocusModeSupported(.autoFocus)
            device.focusPointOfInterest = target
            device.focusMode = hold ? .autoFocus : .continuousAutoFocus
            DispatchQueue.main.async { if self.focusFixed != hold { self.focusFixed = hold } }
        }
        return true
    }

    private func follow(_ box: CGRect?) {
        guard let box else {
            focusPoint = nil
            matte.invalidate()
            setTarget(CGPoint(x: 0.5, y: 0.5), strong: false, fixed: false)
            DispatchQueue.main.async {
                self.readout.target = nil
                self.tracking = false
                self.trackLost = true
            }
            return
        }
        DispatchQueue.main.async { self.readout.target = box }
        let point = CGPoint(x: box.midX, y: box.midY)
        if personDepth { focusPoint = point }
        let now = CACurrentMediaTime()
        guard now - lastFocusUpdate > 0.16, input?.device.isAdjustingFocus != true else { return }
        if let old = lastTrackedPoint, hypot(old.x - point.x, old.y - point.y) < 0.035 { return }
        if setTarget(point, strong: false, fixed: false) {
            lastTrackedPoint = point
            lastFocusUpdate = now
        }
    }

    // Seed ISO from the metered exposure when setting a shutter. Leave it
    // fixed for the shot so a passing highlight cannot pump the exposure.
    func setShutter(_ selection: MotionShutter, iso: Double? = nil) {
        queue.async {
            guard !self.cinematicActive, self.factor == 1, self.captureRate <= 60,
                  let d = self.input?.device, d.isExposureModeSupported(.custom),
                  d.isExposureModeSupported(.continuousAutoExposure),
                  (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            let f = d.activeFormat
            if selection == .auto {
                d.exposureMode = .continuousAutoExposure
                self.manualShutter = .auto
                self.heldExposure = false
                DispatchQueue.main.async { self.shutter = .auto; self.exposureLocked = false }
                return
            }
            guard let duration = selection.exposure(f, fps: self.captureRate),
                  duration <= d.activeVideoMaxFrameDuration, f.minISO > 0, f.maxISO > f.minISO else { return }
            let proposed = iso ?? Double(d.iso) * d.exposureDuration.seconds / duration.seconds
            guard proposed.isFinite else { return }
            let value = min(f.maxISO, max(f.minISO, Float(proposed)))
            d.setExposureModeCustom(duration: duration, iso: value, completionHandler: nil)
            self.manualShutter = selection
            self.heldExposure = false
            DispatchQueue.main.async {
                if self.shutter != selection { self.shutter = selection }
                self.sensitivity = Double(value)
                if self.exposureLocked { self.exposureLocked = false }
            }
        }
    }

    func lockExposure(_ lock: Bool) {
        queue.async {
            let mode: AVCaptureDevice.ExposureMode = lock ? .locked : .continuousAutoExposure
            guard !self.cinematicActive, self.manualShutter == .auto, let d = self.input?.device,
                  d.isExposureModeSupported(mode), (try? d.lockForConfiguration()) != nil else { return }
            d.exposureMode = mode
            d.unlockForConfiguration()
            self.heldExposure = lock
            DispatchQueue.main.async { self.exposureLocked = lock }
        }
    }

    // Count input frames before display throttling. A slow viewfinder never
    // changes the recording rate or masquerades as a disconnected camera.
    func captureOutput(_ sender: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard active, sender === output, CMSampleBufferDataIsReady(sample),
              let source = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = sample.presentationTimeStamp
        guard time.isNumeric else { return }
        lastFrameTime = CACurrentMediaTime()
        if let start = cadenceStart, time.seconds > start {
            cadenceCount += 1
            let span = time.seconds - start
            if span >= 1 {
                cadence = String(format: "%.1f fps delivered", Double(cadenceCount) / span)
                cadenceStart = time.seconds
                cadenceCount = 0
            }
        } else {
            cadenceStart = time.seconds
            cadenceCount = 0
        }
        autoreleasepool { render(source, sample: sample, at: time) }
    }

    private func render(_ source: CVPixelBuffer, sample: CMSampleBuffer, at time: CMTime) {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard (h > w) == (orientation == .portrait), min(w,h) > 32 else { return }
        if ultra && (max(w, h) != 3840 || min(w, h) != 2160) {
            // A queued buffer from a previous format can arrive during startup.
            guard lastFrameTime - lastPreviewTime > 0.45 || firstFrame else { return }
            recover("4K requested. Camera delivered \(w)×\(h).")
            return
        }
        if !firstFrame && !rateChecked, let device = input?.device {
            rateChecked = true
            let spans = [device.activeVideoMinFrameDuration, device.activeVideoMaxFrameDuration]
            if spans.contains(where: { !$0.isNumeric || $0.seconds <= 0 || abs(1 / $0.seconds - Double(captureRate)) > 0.5 }) {
                // Some devices reset frame timing when the graph starts.
                do { try applyRate(to: device) }
                catch { recover(error.localizedDescription); return }
            }
        }
        let (width, height) = factor > 1 || ultra ? (w, h) : look.frame.pixels(w, h)
        let size = CGSize(width: width, height: height)
        if outputSize != .zero && size != outputSize {
            guard take == nil else { finish(note: "Frame size changed. Clip saved."); return }
            resetFrames()
        }
        sourceSize = CGSize(width: w, height: h)
        if let take, take.writer.status == .failed { finish(); return }
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        let displayRate = captureRate > 60 || ultra || ProcessInfo.processInfo.isLowPowerModeEnabled ? 30.0 : 60.0
        let show = (time.seconds < lastDisplay || time.seconds - lastDisplay >= 0.95 / displayRate)
            && renderer.isReadyForMoreMediaData
        let write = take?.video.isReadyForMoreMediaData == true
        guard show || write else { return }
        outputSize = size
        if follower.active {
            let crop = CGRect(x: (w - width)/2, y: (h - height)/2, width: width, height: height)
            follower.update(source, crop: crop) { [weak self] box in self?.follow(box) }
        }
        let passthrough = ultra || factor > 1 || (width == w && height == h && !personDepth &&
            (look.lens == .off || !allowsLens || look.strength == 0) &&
            (!look.style || style.isNeutral) && (look.print == .clean || look.density == 0 || !allowsFilm))
        let buffer: CVPixelBuffer
        if passthrough {
            buffer = source
        } else {
            guard let filtered = process(source, width: width, height: height, at: time) else { return }
            buffer = filtered
        }
        if show, let preview = passthrough ? sample : previewSample(buffer, at: time) {
            // The encoder uses only the pixel buffer and the original timestamp.
            // Mark the preview for immediate display without copying clean frames.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(preview, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let item = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(item,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            renderer.enqueue(preview)
            lastDisplay = time.seconds
            lastPreviewTime = lastFrameTime
            previewFlushed = false
            if !firstFrame {
                firstFrame = true
                DispatchQueue.main.async {
                    self.dim = false
                    self.quality = "\(width)×\(height)"
                    self.aspect = size.width / size.height
                    if self.phase == .opening { self.phase = .ready }
                }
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
        }
        guard write, let take, take.writer.status == .writing, take.video.isReadyForMoreMediaData else { return }
        let stamp: CMTime
        if let clocks = take.clocks {
            stamp = clocks.video.convertTime(time, to: clocks.audio)
        } else { stamp = time }
        guard stamp.isNumeric else { finish(note: "Audio clock interrupted. Check the clip."); return }
        if let last = take.last, stamp <= last { return }
        if take.first == nil { take.writer.startSession(atSourceTime: stamp) }
        guard take.adaptor.append(buffer, withPresentationTime: stamp) else { finish(); return }
        take.frames += 1
        take.last = stamp
        take.lastWrite = CACurrentMediaTime()
        if take.first == nil {
            take.first = stamp
            if let track = take.audio { audio.begin(track, at: stamp) }
        }
        let elapsed = Int(stamp.seconds - (take.first?.seconds ?? stamp.seconds))
        if elapsed != take.lastSecond {
            take.lastSecond = elapsed
            DispatchQueue.main.async {
                self.seconds = elapsed
                if self.phase == .starting { self.phase = .recording }
            }
        }
    }

    private func previewSample(_ buffer: CVPixelBuffer, at time: CMTime) -> CMSampleBuffer? {
        if frameDescription == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                         formatDescriptionOut: &frameDescription)
        }
        guard let frameDescription else { return nil }
        var preview: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescription: frameDescription, sampleTiming: &timing, sampleBufferOut: &preview) == noErr
        else { return nil }
        return preview
    }

    private func process(_ source: CVPixelBuffer, width: Int, height: Int, at time: CMTime) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 9] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let crop = CGRect(x: (w - width)/2, y: (h - height)/2, width: width, height: height)
        let image = CIImage(cvPixelBuffer: source).cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let lens: CinematicLensEffect = allowsLens && look.strength > 0 ? look.lens : .off
        var points: [SIMD4<Float>] = []
        if lens == .anamorphic && look.flares && allowsFlares && look.strength > 0 {
            points = lights(source, crop: crop, now: time.seconds)
        }
        let subject = personDepth ? matte.composite(image, depth: depth, focus: focusPoint, oval: lens == .anamorphic && look.strength > 0, now: CACurrentMediaTime()) : image
        var grade = look.style ? style : PhotoStyleAdjustment.neutral
        if allowsFilm && look.print != .clean {
            grade.print = look.print
            grade.density = look.density
        }
        let result = camera.gradedImage(subject, lens: lens, strength: look.strength,
            style: grade, lights: points, orientation: 1)
        context.render(result, to: buffer, bounds: image.extent, colorSpace: colour)
        return buffer
    }

    // Sample the camera's luma plane directly. Only compact highlights produce a streak.
    private func lights(_ buffer: CVPixelBuffer, crop: CGRect, now: Double) -> [SIMD4<Float>] {
        if now - lastScan < 0.06 { return lastLights }
        lastScan = now
        let pixel = CVPixelBufferGetPixelFormatType(buffer)
        guard pixel == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              pixel == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let x0 = Int(crop.minX), y0 = Int(crop.minY)
        let points = PointLights.find(width: Int(crop.width)/6, height: Int(crop.height)/6) { x, y in
            let value = pixels[(y0 + y*6 + 3)*stride + x0 + x*6 + 3]
            return pixel == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ? UInt8(clamping: (Int(value) - 16) * 255 / 219) : value
        }
        let previous = lastLights
        lastLights = points.map { p in
            let next = SIMD4<Float>(p.x, 1 - p.y, p.z, 0)
            guard let old = previous.first(where: { abs($0.x-next.x) < 0.04 && abs($0.y-next.y) < 0.025 }) else { return next }
            return old * 0.35 + next * 0.65
        }
        return lastLights
    }

    private static func hasRoom(in folder: URL) -> Bool {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return (values?.volumeAvailableCapacityForImportantUsage ?? Int64.max) > 100_000_000
    }

    func record() {
        guard phase == .ready, microphone == .muted || microphone == .receiving else { return }
        phase = .starting
        seconds = 0
        message = nil
        queue.async {
            guard self.active, self.take == nil, !self.saving, self.firstFrame, self.session?.isRunning == true else {
                DispatchQueue.main.async { self.phase = .ready }
                return
            }
            var clocks: (video: CMClock, audio: CMClock)?
            do {
                try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
                guard Self.hasRoom(in: self.folder) else { throw FilmError.storage }
                if self.wantsSound {
                    guard self.audioState == .receiving, let videoClock = self.session?.synchronizationClock,
                          let micClock = self.audio.arm() else {
                        DispatchQueue.main.async {
                            self.phase = .ready
                            self.message = Self.audioStartError
                        }
                        return
                    }
                    clocks = (videoClock, micClock)
                }
                let film = try FilmTake(directory: self.folder, width: Int(self.outputSize.width),
                                        height: Int(self.outputSize.height), fps: self.captureRate,
                                        factor: self.factor, sound: self.wantsSound)
                film.clocks = clocks
                self.take = film
                self.queue.asyncAfter(deadline: .now() + 4) { [weak self, weak film] in
                    guard let self, let film, self.take === film, film.first == nil else { return }
                    self.finish()
                }
            } catch {
                if clocks != nil { self.audio.finish() }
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
        if film.audio != nil { film.audioResult = audio.finish() }
        saving = true
        applyOrientation()
        DispatchQueue.main.async { self.phase = .saving }
        guard film.first != nil, film.writer.status == .writing else {
            if film.writer.status == .writing { film.writer.cancelWriting() }
            if film.frames == 0 { try? FileManager.default.removeItem(at: film.url) }
            completed(film.writer.error?.localizedDescription ?? FilmError.encoder.localizedDescription)
            return
        }
        if film.slowFactor > 1 {
            // Release high-speed capture and its mic while exporting to reduce heat.
            close()
            DispatchQueue.main.async { self.makingSlowMotion = true }
        }
        if let last = film.last, film.audio != nil {
            // Stabilization may delay video delivery. Trim the microphone tail
            // at the last accepted video frame before any slow-motion stretch.
            film.writer.endSession(atSourceTime: last + CMTime(value: 1, timescale: CMTimeScale(film.rate)))
        }
        film.video.markAsFinished()
        film.audio?.markAsFinished()
        film.writer.finishWriting {
            self.queue.async {
                guard film.writer.status == .completed else {
                    if film.frames == 0 { try? FileManager.default.removeItem(at: film.url) }
                    self.completed(film.writer.error?.localizedDescription ?? FilmError.encoder.localizedDescription)
                    return
                }
                self.finalize(film, note: note)
            }
        }
    }

    private func finalize(_ film: FilmTake, note: String?) {
        let expectsSound = film.audio != nil
        let signal = film.audioResult.signal
        var cadenceWarning: String?
        lastRecording = nil
        savedFormat = nil
        if let first = film.first, let last = film.last {
            let duration = (last - first).seconds
            if duration > 0 && duration.isFinite {
                lastRecording = String(format: "%.1f fps written", Double(film.frames - 1) / duration)
            }
            if duration > 1, Double(film.frames - 1) < Double(film.rate) * duration * 0.9 {
                cadenceWarning = "Frames dropped. Try a lower rate or a lighter look."
            }
        }
        let lostAudio = film.audioResult.gap || film.audioResult.failed
        let warning = note ?? (lostAudio ? "Microphone signal dropped. Review the sound." : cadenceWarning)
        // Only send the immutable file details to the export task. The writer
        // and its pool can be released before the second encoder starts.
        let url = film.url
        let factor = film.slowFactor
        let submit: (String?, String?) -> Void = { [self] status, fileInfo in
            queue.async {
                self.savedFormat = fileInfo
                self.save(url, note: status)
            }
        }
        Task.detached(priority: .userInitiated) {
            var status = warning
            if factor > 1 {
                do {
                    try await SlowMovie.render(url, factor: factor, expectAudio: expectsSound)
                } catch {
                    status = "Slow motion export failed. Kept the original high-speed clip."
                }
            }
            // Inspect the final MOV, including the retimed track when applicable.
            // Never discard a take just because its metadata could not be read.
            let asset = AVURLAsset(url: url)
            var fileInfo: String?
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize),
               let rate = try? await track.load(.nominalFrameRate),
               size.width.isFinite, size.height.isFinite, rate.isFinite {
                fileInfo = String(format: "%.0f×%.0f · %.2f fps", Double(size.width), Double(size.height), Double(rate))
            }
            if expectsSound {
                let tracks = try? await asset.loadTracks(withMediaType: .audio)
                if tracks?.isEmpty == true || !signal {
                    status = "No usable audio detected. Check microphone access and retry."
                }
            }
            submit(status, fileInfo)
        }
    }

    private func pendingMovie() -> URL? {
        let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return files?.filter { $0.pathExtension == "mov" && $0 != take?.url }.sorted { $0.lastPathComponent < $1.lastPathComponent }.first
    }

    func retry() {
        guard phase == .ready else { return }
        phase = .saving
        queue.async {
            guard let url = self.pendingMovie() else { self.completed("No pending clips."); return }
            self.saving = true
            // Broken files must never block retrying later recordings.
            Task { [self] in
                let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video)
                self.resumeSave(url, playable: tracks?.isEmpty == false)
            }
        }
    }

    private func resumeSave(_ url: URL, playable: Bool) {
        queue.async {
            if playable { self.save(url, note: nil); return }
            let other = url.deletingPathExtension().appendingPathExtension("incomplete")
            try? FileManager.default.moveItem(at: url, to: other)
            self.completed("Clip incomplete. File retained in CamPro.")
        }
    }

    private func save(_ url: URL, note: String?) {
        var identifier: String?
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            identifier = request.placeholderForCreatedAsset?.localIdentifier
            request.addResource(with: .video, fileURL: url, options: nil)
        }) { success, error in
            if success, let identifier { ShotIndex.add(identifier) }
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
            self.makingSlowMotion = false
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

    func composite(_ image: CIImage, depth: FilmDepth, focus: CGPoint?, oval: Bool, now: Double) -> CIImage {
        let bounds = image.extent
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .critical else { return image }
        let economy = thermal == .serious || ProcessInfo.processInfo.isLowPowerModeEnabled
        if !busy && now - lastRequest >= (economy ? 0.14 : 0.064) {
            busy = true
            lastRequest = now
            let generation = token
            let scale = (economy ? 320.0 : 448.0) / max(bounds.width, bounds.height)
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            worker.async { [self] in
                let next = autoreleasepool { segment(small, focus: focus) }
                owner.async { [self] in
                    busy = false
                    guard generation == token else { return }
                    // No chained CI blends. A stale result during motion is
                    // worse than the original image, especially around hair.
                    mask = next
                    lastResult = now
                }
            }
        }
        let age = now - lastResult
        let expiry: Double = economy ? 0.29 : 0.21
        guard let mask, age < expiry else { return image }
        let fade = min(1, (expiry - age) / 0.06)
        // Refine at mask resolution so a full-size blur isn't needed every frame.
        let refined = mask.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 0.8])
            .applyingGaussianBlur(sigma: 0.85).cropped(to: mask.extent)
        let full = refined.transformed(by: CGAffineTransform(scaleX: bounds.width / mask.extent.width,
                                                             y: bounds.height / mask.extent.height))
        let scale: CGFloat = economy ? 0.33 : 0.5
        let transform = CGAffineTransform(scaleX: scale, y: scale * (oval ? 0.60 : 1))
        let small = image.transformed(by: transform)
        let base: CGFloat = depth == .shallow ? 9.5 : (depth == .natural ? 5.6 : 2.6)
        let radius = base * min(1, max(bounds.width, bounds.height) / 1920) * CGFloat(fade)
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: radius * scale).cropped(to: small.extent)
            .transformed(by: transform.inverted())
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: full, kCIInputBackgroundImageKey: blurred
        ]).cropped(to: bounds)
    }

    private func segment(_ small: CIImage, focus: CGPoint?) -> CIImage? {
        let handler = VNImageRequestHandler(ciImage: small, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let pixels = request.results?.first?.pixelBuffer,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pixels)
        if let focus {
            let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
            guard w > 0 && h > 0 else { return nil }
            let x = min(w-1, max(0, Int(focus.x * CGFloat(w))))
            let y = min(h-1, max(0, Int(focus.y * CGFloat(h))))
            guard bytes[y * row + x] > 90 else { return nil }
        }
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
