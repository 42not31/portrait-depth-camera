import Combine
import AVFoundation
import CoreImage
import ImageIO
import Vision
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum CinematicLensEffect: String, CaseIterable, Identifiable {
    case off = "Off"
    case classic = "Classic"
    case portrait = "Portrait"
    case anamorphic = "Anamorphic"
    case dream = "Dream"

    var id: String { rawValue }

    // Amount of blur behind the foreground mask.
    var depthBlurRadius: Float {
        switch self {
        case .off: return 0
        case .classic: return 9
        case .portrait: return 13
        case .anamorphic: return 18
        case .dream: return 22
        }
    }

    var detail: String {
        switch self {
        case .off: return "No added depth blur"
        case .classic: return "Muted colour, deeper contrast and soft edges"
        case .portrait: return "Warm skin tones and a soft vignette"
        case .anamorphic: return "Horizontal light streaks and oval background blur"
        case .dream: return "Diffused highlights and a luminous finish"
        }
    }
}

enum SurfaceLook: String, CaseIterable {
    case standard = "Natural", soft = "Soft", glow = "Glow", film = "Film"
    var symbol: String {
        switch self {
        case .standard: return "circle"
        case .soft: return "drop"
        case .glow: return "sun.max"
        case .film: return "film"
        }
    }
}

struct PhotoStyleAdjustment: Equatable {
    var cube: ColorCube?
    var mix: Double = 1
    var look: SurfaceLook = .standard
    var intensity: Double = 0.5
    var grain: Double = 0
    var tone: Double = 0       // -100...100, shadow/highlight balance
    var color: Double = 0      // -100...100, warm/cool tint
    var palette: Double = 50   // 0...100, hue rotation (50 = neutral)

    static let neutral = PhotoStyleAdjustment()

    var isNeutral: Bool {
        (cube == nil || mix == 0) && (look == .standard || intensity == 0) && grain == 0 && abs(tone) < 0.5 && abs(color) < 0.5 && abs(palette - 50) < 0.5
    }
}

final class CameraModel: NSObject, ObservableObject {
    let session = AVCaptureSession()

    @Published private(set) var isConfigured = false
    @Published private(set) var isRunning = false
    @Published private(set) var isCapturing = false
    @Published private(set) var zoomFactor: CGFloat = 1.0
    @Published private(set) var deviceZoomFactor: CGFloat = 1.0
    @Published private(set) var captureMode: CaptureMode = .portrait
    @Published private(set) var photoLens: PhotoLens = .wide
    @Published private(set) var photoFlashMode: PhotoFlashMode = .off
    @Published private(set) var photoAspectRatio: PhotoAspectRatio = .fourThree
    @Published private(set) var manualFocusAvailable = false
    @Published private(set) var manualControlsEnabled = false
    @Published private(set) var manualFocusPosition: Float = 0.5
    @Published private(set) var exposureBias: Float = 0.0
    @Published private(set) var videoOrientation: AVCaptureVideoOrientation = .portrait
    @Published private(set) var latestPhotoImage: UIImage?
    @Published private(set) var latestPhotoAssetIdentifier: String?
    @Published private(set) var successfulCaptureID = UUID()
    @Published private(set) var depthCaptureAvailable = false
    @Published private(set) var portraitMatteAvailable = false
    @Published private(set) var isUsingFrontCamera = false
    @Published var permissionDenied = false
    @Published var statusMessage: String?
    @Published private(set) var portraitAperture: CGFloat = 2.8
    @Published private(set) var styleAdjustment = PhotoStyleAdjustment()
    @Published private(set) var selectedPhotoStyle: PhotoStylePreset?
    @Published private(set) var cinematicLensEffect: CinematicLensEffect = .off
    @Published var includeApplePhotoMetadata = true
    @Published var includeSemanticMattes = true
    @Published var includeDepthData = true
    @Published var includePortraitMatte = true

    @Published private(set) var autoPortrait = false
    private var autoPortraitInput = false
    @Published private(set) var livePhotosEnabled = false
    @Published private(set) var configuring = false
    @Published var preferQuality = false
    @Published var styleLiveMotion = false
    private var liveRequested = false
    private var lensRecipe: CinematicLensEffect = .off
    private var styleThisMovie = false
    private var captureWarning: String?

    func setAutoPortrait(_ enabled: Bool) {
        selectPhotoPipeline(auto: enabled, live: false, effect: .off)
    }

    func setLive(_ enabled: Bool) {
        if enabled && customExposure { adjustExposure(false) }
        selectPhotoPipeline(auto: false, live: enabled, effect: .off)
    }

    private func selectPhotoPipeline(auto: Bool, live: Bool, effect: CinematicLensEffect) {
        guard !isCapturing, !configuring, captureMode == .photo else { return }
        configuring = true
        sessionQueue.async {
            let previous = (self.autoPortraitInput, self.liveRequested, self.lensRecipe)
            self.autoPortraitInput = auto
            self.liveRequested = live
            self.lensRecipe = effect
            do {
                try self.replaceCameraInput(for: .photo, lens: .wide)
                self.configurePhotoOutput(for: .photo)
                self.softwareZoomFactor = 1
                let available = self.photoOutput.isLivePhotoCaptureEnabled
                self.liveRequested = live && available
                DispatchQueue.main.async {
                    self.photoLens = .wide
                    self.zoomFactor = 1
                    self.autoPortrait = auto
                    self.livePhotosEnabled = live && available
                    self.cinematicLensEffect = effect
                    if live {
                        self.photoAspectRatio = .fourThree
                        self.styleAdjustment = .neutral
                        self.selectedPhotoStyle = nil
                    }
                    self.statusMessage = live && !available ? "Live Photo unavailable on this camera" : nil
                    self.configuring = false
                }
            } catch {
                (self.autoPortraitInput, self.liveRequested, self.lensRecipe) = previous
                DispatchQueue.main.async {
                    self.configuring = false
                    self.statusMessage = "Camera switch failed"
                }
            }
        }
    }

    @Published private(set) var liveSupported = false
    private var liveID: Int64?
    private var liveStill: Data?
    @Published private(set) var rawAvailable = false
    @Published var rawEnabled = false
    private var pendingRaw: Data?
    private var requestedRaw = false
    private var pendingStill: Data?
    private let saveQueue = DispatchQueue(label: "camera.still-save", qos: .userInitiated)
    private var savesInProgress = 0
    @Published private(set) var saveQueueFull = false
    private var liveMovie: URL?
    var liveFramingAvailable: Bool {
        liveSupported && captureMode == .photo && zoomFactor <= 1.01 && photoAspectRatio == .fourThree
            && styleAdjustment.isNeutral && cinematicLensEffect == .off
    }
    @Published var eyeFocusEnabled = true
    @Published var portraitWarningsEnabled = true
    @Published private(set) var portraitHint: String?
    let effectDisplay = EffectDisplay()
    @Published var comparing = false
    @Published var economical = false
    var settingsVisible = false
    @Published var lensStrength = 0.75
    private var shotStrength = 0.75
    private var shotVertical = false
    private let visionQueue = DispatchQueue(label: "camera.faces", qos: .utility)
    private let analysisSlot = DispatchSemaphore(value: 1)
    @Published var hideGrade = false
    @Published var peaking = false
    @Published var meter = false
    let readings = PassthroughSubject<[Int], Never>()
    private var lastMeter = -Double.infinity

    private func measure(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPlaneCount(buffer) > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let strideBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var bins = [Int](repeating: 0, count: 64)
        for y in stride(from: 0, to: CVPixelBufferGetHeightOfPlane(buffer, 0), by: 16) {
            let line = base.advanced(by: y * strideBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: CVPixelBufferGetWidthOfPlane(buffer, 0), by: 16) {
                bins[Int(line[x]) >> 2] += 1
            }
        }
        readings.send(bins)
    }

    var showsEffects: Bool {
        !livePhotosEnabled && !comparing && (peaking || (!hideGrade && (!styleAdjustment.isNeutral || cinematicLensEffect != .off)))
    }
    private let guideOutput = AVCaptureVideoDataOutput()
    private let guideQueue = DispatchQueue(label: "camera.portrait-guides", qos: .userInitiated)
    private var lastAnalysis = -Double.infinity
    private var lastPreview = -Double.infinity
    private var lastEye: CGPoint?
    private var touchFocusUntil: TimeInterval = 0

    private let sessionQueue = DispatchQueue(label: "com.privateportrait.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var videoInput: AVCaptureDeviceInput?
    private let maxPhotoSoftwareZoomFactor: CGFloat = 5.0
    private var isSessionConfigured = false
    private var captureInFlight = false
    private var softwareZoomFactor: CGFloat = 1.0
    private var activeCaptureZoomFactor: CGFloat = 1.0
    private var activeCaptureMode: CaptureMode = .portrait
    private var activeCaptureAspectRatio: PhotoAspectRatio = .fourThree
    private var activeCaptureFlashMode: PhotoFlashMode = .off
    private var activeCaptureAperture: CGFloat = 2.8
    private var activeCaptureStyle = PhotoStyleAdjustment()
    private var activeCinematicLensEffect: CinematicLensEffect = .off
    private var activeVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var activeCameraPosition: AVCaptureDevice.Position = .back
    private var mirrorFrontCamera = true
    private var orientationObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    override init() {
        super.init()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        updateOrientation(for: UIDevice.current.orientation)
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateOrientation(for: UIDevice.current.orientation)
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.stop() }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.start() }
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        if let orientationObserver { NotificationCenter.default.removeObserver(orientationObserver) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private var wantsCamera = false
    private var lastRecovery = -Double.infinity
    private var observers: [NSObjectProtocol] = []

    private func observeSession() {
        let center = NotificationCenter.default
        for event in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.interruptionEndedNotification,
                      AVCaptureSession.runtimeErrorNotification, AVCaptureSession.didStopRunningNotification,
                      AVCaptureSession.didStartRunningNotification] {
            observers.append(center.addObserver(forName: event, object: session, queue: nil) { [weak self] note in
                let reset = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code == AVError.Code.mediaServicesWereReset.rawValue
                DispatchQueue.main.async {
                    guard let self, self.wantsCamera, !self.settingsVisible else { return }
                    if event == AVCaptureSession.wasInterruptedNotification {
                        self.isRunning = false
                        self.statusMessage = "Camera interrupted"
                    } else if event == AVCaptureSession.interruptionEndedNotification || reset {
                        guard UIApplication.shared.applicationState == .active else { return }
                        let now = CACurrentMediaTime()
                        if reset && now - self.lastRecovery < 5 {
                            self.isRunning = false
                            self.statusMessage = "Camera paused"
                            return
                        }
                        self.lastRecovery = now
                        self.start()
                    } else if event == AVCaptureSession.runtimeErrorNotification {
                        self.isRunning = false
                        self.statusMessage = "Camera paused"
                    } else {
                        self.isRunning = event == AVCaptureSession.didStartRunningNotification
                    }
                }
            })
        }
    }

    private func publishRunningState() {
        let ready = session.isRunning && !session.isInterrupted
        DispatchQueue.main.async {
            guard self.wantsCamera else { return }
            self.isRunning = ready
            if ready && ["Camera interrupted", "Camera paused", "Camera setup failed"].contains(self.statusMessage ?? "") {
                self.statusMessage = nil
            }
        }
    }

    func start() {
        guard !settingsVisible else { return }
        wantsCamera = true
        if observers.isEmpty { observeSession() }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permissionDenied = false
            configureIfNeeded()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    DispatchQueue.main.async {
                        guard let self, self.wantsCamera else { return }
                        self.start()
                    }
                } else {
                    DispatchQueue.main.async { self?.permissionDenied = true }
                }
            }
        default:
            DispatchQueue.main.async { self.permissionDenied = true }
        }
    }

    func stop() {
        wantsCamera = false
        isRunning = false
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func capturePhoto() {
        guard isConfigured, isRunning, !isCapturing, !configuring, !saveQueueFull else { return }
        isCapturing = true
        statusMessage = nil
        let requestedMode = captureMode
        let requestedAspectRatio = photoAspectRatio
        let requestedFlashMode = photoFlashMode
        let requestedDepthAperture: CGFloat = portraitAperture
        let requestedStyle: PhotoStyleAdjustment = styleAdjustment
        // Cinematic Lens is available only in Photos mode.
        let requestedCinematicEffect = requestedMode == .photo ? cinematicLensEffect : .off

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning else {
                self.finishCapture(with: "Camera is not ready")
                return
            }
            guard self.photoOutput.captureReadiness == .ready else {
                self.finishCapture(with: "Camera is preparing")
                return
            }
            guard !self.captureInFlight else { return }

            self.captureInFlight = true
            self.pendingStill = nil
            self.pendingRaw = nil
            self.requestedRaw = self.rawEnabled && requestedMode == .photo && !self.liveRequested
                && !self.autoPortraitInput && self.lensRecipe == .off && self.activeCameraPosition == .back
            self.captureWarning = nil
            self.styleThisMovie = self.styleLiveMotion
            self.applyVideoOrientation()
            self.activeCaptureZoomFactor = self.softwareZoomFactor
            self.activeCaptureMode = requestedMode
            self.activeCaptureAspectRatio = requestedAspectRatio
            self.activeCaptureFlashMode = requestedFlashMode
            self.activeCaptureAperture = requestedDepthAperture
            self.activeCaptureStyle = requestedStyle
            self.activeCinematicLensEffect = requestedCinematicEffect
            self.shotStrength = self.lensStrength
            self.shotVertical = self.activeVideoOrientation == .portrait || self.activeVideoOrientation == .portraitUpsideDown

            self.captureSinglePhoto(
                includePortraitData: requestedMode == .portrait
                    || (self.autoPortraitInput && !self.liveRequested)
                    || (requestedMode == .photo
                        && requestedCinematicEffect != .off
                        && self.activeCameraPosition == .back),
                flashMode: requestedFlashMode
            )
        }
    }

    private func makePhotoSettings(
        includePortraitData: Bool,
        flashMode: PhotoFlashMode
    ) -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        if requestedRaw, let format = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) {
            let codec: AVVideoCodecType = photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
            settings = AVCapturePhotoSettings(rawPixelFormatType: format, processedFormat: [AVVideoCodecKey: codec])
            settings.photoQualityPrioritization = .speed
        } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            if let codec = settings.availableEmbeddedThumbnailPhotoCodecTypes.first {
                settings.embeddedThumbnailPhotoFormat = [AVVideoCodecKey: codec, AVVideoWidthKey: 512, AVVideoHeightKey: 512]
            }
        } else {
            settings = AVCapturePhotoSettings()
        }
        if !requestedRaw && photoOutput.maxPhotoQualityPrioritization == .quality {
            settings.photoQualityPrioritization = preferQuality && !liveRequested ? .quality : .balanced
        }
        let locked = videoInput?.device.exposureMode == .custom
        if locked { settings.photoQualityPrioritization = .speed }
        let requestedFlash: AVCaptureDevice.FlashMode = locked ? .off : flashMode.captureMode
        if photoOutput.supportedFlashModes.contains(requestedFlash) {
            settings.flashMode = requestedFlash
            if requestedFlash == .on {
                settings.isAutoStillImageStabilizationEnabled = false
            }
        } else if photoOutput.supportedFlashModes.contains(.off) {
            settings.flashMode = .off
        }

        let useDepth = includePortraitData
            && includeDepthData
            && photoOutput.isDepthDataDeliverySupported
            && photoOutput.isDepthDataDeliveryEnabled
        if useDepth {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
        }

        let usePortraitMatte = useDepth
            && includePortraitMatte
            && photoOutput.isPortraitEffectsMatteDeliverySupported
            && photoOutput.isPortraitEffectsMatteDeliveryEnabled
        if usePortraitMatte {
            settings.isPortraitEffectsMatteDeliveryEnabled = true
            settings.embedsPortraitEffectsMatteInPhoto = true
        }

        // Include all semantic mattes supported by the current camera.
        if includeSemanticMattes && useDepth && !photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
            settings.embedsSemanticSegmentationMattesInPhoto = true
        }
        return settings
    }

    private func captureSinglePhoto(
        includePortraitData: Bool,
        flashMode: PhotoFlashMode
    ) {
        let settings = makePhotoSettings(includePortraitData: includePortraitData, flashMode: flashMode)
        if liveRequested && activeCaptureMode == .photo && photoOutput.isLivePhotoCaptureEnabled {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            settings.livePhotoMovieFileURL = url
            liveID = settings.uniqueID
            liveMovie = url
            liveStill = nil
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func setCaptureMode(_ mode: CaptureMode) {
        guard !configuring, !isCapturing else { return }
        configuring = true
        sessionQueue.async { [weak self] in
            defer { DispatchQueue.main.async { [weak self] in self?.configuring = false } }
            guard let self, self.isSessionConfigured, !self.captureInFlight, self.captureMode != mode else { return }
            do {
                try self.replaceCameraInput(for: mode)
                if mode == .portrait {
                    self.lensRecipe = .off
                    self.liveRequested = false
                }
                self.configurePhotoOutput(for: mode)

                if mode == .portrait {
                    self.softwareZoomFactor = min(
                        self.softwareZoomFactor,
                        self.maximumSoftwareZoomFactor(for: mode)
                    )
                }

                DispatchQueue.main.async {
                    self.captureMode = mode
                    if mode == .portrait {
                        self.cinematicLensEffect = .off
                        self.livePhotosEnabled = false
                    }
                    self.zoomFactor = self.softwareZoomFactor
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = mode == .photo
                        ? "Photo lens is unavailable"
                        : "Portrait camera is unavailable"
                }
            }
        }
    }

    func setPhotoLens(_ lens: PhotoLens) {
        guard captureMode == .photo, !isUsingFrontCamera else { return }
        guard !configuring, !isCapturing else { return }
        configuring = true
        sessionQueue.async { [weak self] in
            defer { DispatchQueue.main.async { [weak self] in self?.configuring = false } }
            guard let self, self.isSessionConfigured, !self.captureInFlight, self.photoLens != lens else { return }
            do {
                try self.replaceCameraInput(for: .photo, lens: lens)
                self.configurePhotoOutput(for: .photo)
                self.softwareZoomFactor = 1.0
                DispatchQueue.main.async {
                    self.photoLens = lens
                    self.zoomFactor = self.softwareZoomFactor
                }
            } catch {
                DispatchQueue.main.async { self.statusMessage = "This lens is unavailable" }
            }
        }
    }

    func setPhotoFlashMode(_ mode: PhotoFlashMode) {
        DispatchQueue.main.async { [weak self] in self?.photoFlashMode = mode }
    }

    func setPhotoAspectRatio(_ ratio: PhotoAspectRatio) {
        guard captureMode == .photo else { return }
        DispatchQueue.main.async { [weak self] in self?.photoAspectRatio = ratio }
    }

    func toggleCamera() {
        guard !configuring, !isCapturing else { return }
        configuring = true
        sessionQueue.async { [weak self] in
            defer { DispatchQueue.main.async { [weak self] in self?.configuring = false } }
            guard let self, self.isSessionConfigured, !self.captureInFlight else { return }
            let previousPosition = self.activeCameraPosition
            self.activeCameraPosition = previousPosition == .back ? .front : .back

            do {
                try self.replaceCameraInput(for: self.captureMode)
                self.configurePhotoOutput(for: self.captureMode)
                if self.activeCameraPosition == .front {
                    self.lensRecipe = .off
                    DispatchQueue.main.async { self.cinematicLensEffect = .off }
                }
                self.softwareZoomFactor = 1.0

                DispatchQueue.main.async {
                    self.isUsingFrontCamera = self.activeCameraPosition == .front
                    self.zoomFactor = self.softwareZoomFactor
                    self.deviceZoomFactor = 1.0
                    self.statusMessage = nil
                }
            } catch {
                self.activeCameraPosition = previousPosition
                DispatchQueue.main.async {
                    self.statusMessage = self.captureMode == .portrait
                        ? "Front Portrait camera is unavailable"
                        : "Front camera is unavailable"
                }
            }
        }
    }

    func setFrontCameraMirroring(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.mirrorFrontCamera = enabled
            self.applyPhotoOutputMirroring()
        }
    }

    func setManualControlsEnabled(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if enabled {
                    let canLockPhotoFocus = self.captureMode == .photo
                        && self.photoLens == .wide
                        && device.isLockingFocusWithCustomLensPositionSupported
                    if canLockPhotoFocus {
                        device.setFocusModeLocked(lensPosition: self.manualFocusPosition, completionHandler: nil)
                    }
                    if device.minExposureTargetBias < device.maxExposureTargetBias {
                        device.setExposureTargetBias(min(device.maxExposureTargetBias, max(device.minExposureTargetBias, self.exposureBias)), completionHandler: nil)
                    }
                } else {
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                    if device.exposureMode != .custom && device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.manualControlsEnabled = enabled }
            } catch {
                DispatchQueue.main.async { self.statusMessage = "Manual controls are unavailable" }
            }
        }
    }

    func setManualFocusPosition(_ position: Float) {
        let clamped = min(max(position, 0), 1)
        DispatchQueue.main.async { [weak self] in self?.manualFocusPosition = clamped }
        guard manualControlsEnabled, captureMode == .photo, photoLens == .wide else { return }
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured, let device = self.videoInput?.device,
                  device.isLockingFocusWithCustomLensPositionSupported else { return }
            do {
                try device.lockForConfiguration()
                device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async { self.statusMessage = "Manual focus is unavailable" }
            }
        }
    }

    @Published private(set) var exposureSupported = false
    @Published private(set) var customExposure = false
    @Published var isoValue = 100.0
    @Published var shutterRate = 125.0
    @Published private(set) var sensitivity = 25.0...800.0
    @Published private(set) var rates = 30.0...2000.0

    func adjustExposure(_ manual: Bool, initialize: Bool = false) {
        let iso = isoValue
        let rate = shutterRate
        sessionQueue.async { [weak self] in
            guard let self, let d = self.videoInput?.device, !self.captureInFlight else { return }
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if manual {
                    guard d.isExposureModeSupported(.custom), !self.liveRequested else { return }
                    let f = d.activeFormat
                    let low = max(4.0, 1 / f.maxExposureDuration.seconds)
                    let high = min(8000.0, 1 / f.minExposureDuration.seconds)
                    guard high > low, f.maxISO > f.minISO else { return }
                    let value = min(f.maxISO, max(f.minISO, initialize ? d.iso : Float(iso)))
                    let speed = min(high, max(low, initialize ? 1 / d.exposureDuration.seconds : rate))
                    let t = CMTimeMakeWithSeconds(1 / speed, preferredTimescale: 1000000000)
                    let duration = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(t, f.maxExposureDuration))
                    d.setExposureModeCustom(duration: duration, iso: value, completionHandler: nil)
                    if initialize {
                        DispatchQueue.main.async {
                            self.sensitivity = Double(f.minISO)...Double(f.maxISO)
                            self.rates = low...high
                            self.isoValue = Double(value)
                            self.shutterRate = speed
                            self.customExposure = true
                        }
                    }
                } else if d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposureMode = .continuousAutoExposure
                    DispatchQueue.main.async { self.customExposure = false }
                }
            } catch {
                DispatchQueue.main.async { self.statusMessage = "Exposure control unavailable" }
            }
        }
    }

    func setExposureBias(_ bias: Float) {
        let clamped = min(max(bias, -2.0), 2.0)
        DispatchQueue.main.async { [weak self] in self?.exposureBias = clamped }
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured, let device = self.videoInput?.device,
                  device.minExposureTargetBias < device.maxExposureTargetBias else { return }
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(min(device.maxExposureTargetBias, max(device.minExposureTargetBias, clamped)), completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async { self.statusMessage = "Manual exposure is unavailable" }
            }
        }
    }

    func setCinematicLensEffect(_ effect: CinematicLensEffect) {
        guard effect != cinematicLensEffect, !configuring, !isCapturing else { return }
        // Recipes share the same dual-wide input. Replacing it interrupts the viewfinder.
        if cinematicLensEffect != .off && effect != .off {
            cinematicLensEffect = effect
            sessionQueue.async { self.lensRecipe = effect }
        } else {
            selectPhotoPipeline(auto: false, live: false, effect: effect)
        }
    }

    func setCube(_ cube: ColorCube?) {
        updateTexture {
            $0.cube = cube
            $0.mix = 1
        }
    }

    func updateTexture(_ change: (inout PhotoStyleAdjustment) -> Void) {
        var value = styleAdjustment
        change(&value)
        styleAdjustment = value
    }

    func setStyleAdjustment(tone: Double? = nil, color: Double? = nil, palette: Double? = nil) {
        guard !livePhotosEnabled else { return }
        var updated = styleAdjustment
        if let tone { updated.tone = min(max(tone, -100), 100) }
        if let color { updated.color = min(max(color, -100), 100) }
        if let palette { updated.palette = min(max(palette, 0), 100) }
        let apply = { [weak self] in
            self?.styleAdjustment = updated
            self?.selectedPhotoStyle = nil
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func resetStyleAdjustment() {
        DispatchQueue.main.async { [weak self] in
            self?.styleAdjustment = .neutral
            self?.selectedPhotoStyle = nil
        }
    }

    enum PhotoStylePreset: String, CaseIterable, Identifiable {
        case naturalBright = "Natural Bright"
        case warmSkin = "Warm Skin"
        case richColor = "Rich Color"
        case golden = "Golden"
        case dramatic = "Dramatic"
        case coolContrast = "Cool Contrast"
        case monochrome = "Monochrome"
        case cinematic = "Cinematic"
        case vivid = "Vivid"
        case soft = "Soft"
        case noir = "Noir"

        var id: String { rawValue }

        var adjustment: PhotoStyleAdjustment {
            switch self {
            case .naturalBright: return PhotoStyleAdjustment(tone: 16, color: 4, palette: 52)
            case .warmSkin: return PhotoStyleAdjustment(tone: 10, color: 24, palette: 58)
            case .richColor: return PhotoStyleAdjustment(tone: 6, color: 8, palette: 70)
            case .golden: return PhotoStyleAdjustment(tone: 12, color: 34, palette: 74)
            case .dramatic: return PhotoStyleAdjustment(tone: -18, color: -6, palette: 60)
            case .coolContrast: return PhotoStyleAdjustment(tone: -8, color: -30, palette: 40)
            case .monochrome: return PhotoStyleAdjustment(tone: 0, color: 0, palette: 0)
            case .cinematic: return PhotoStyleAdjustment(tone: -22, color: 12, palette: 68)
            case .vivid: return PhotoStyleAdjustment(tone: 8, color: 10, palette: 86)
            case .soft: return PhotoStyleAdjustment(tone: 22, color: 16, palette: 56)
            case .noir: return PhotoStyleAdjustment(tone: -30, color: -4, palette: 0)
            }
        }
    }

    func applyStylePreset(_ preset: PhotoStylePreset) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var adjusted = preset.adjustment
            adjusted.cube = self.styleAdjustment.cube
            adjusted.mix = self.styleAdjustment.mix
            adjusted.look = self.styleAdjustment.look
            adjusted.intensity = self.styleAdjustment.intensity
            adjusted.grain = self.styleAdjustment.grain
            self.styleAdjustment = adjusted
            self.selectedPhotoStyle = preset
        }
    }


    func setPortraitAperture(_ aperture: CGFloat) {
        let clamped = min(max(aperture, 1.4), 16.0)
        DispatchQueue.main.async { [weak self] in self?.portraitAperture = clamped }
    }

    func setZoomFactor(_ requestedFactor: CGFloat) {
        guard !livePhotosEnabled else { return }
        let maximum = maximumSoftwareZoomFactor(for: captureMode)
        let desired = min(max(requestedFactor, 1.0), maximum)

        // Keep the crop software-based so the preview and saved image stay aligned.
        sessionQueue.async { [weak self] in
            guard let self, !self.liveRequested else { return }
            self.softwareZoomFactor = desired
            DispatchQueue.main.async {
                self.zoomFactor = desired
                self.deviceZoomFactor = 1.0
            }
        }
    }

    func focus(at devicePoint: CGPoint) {
        if manualControlsEnabled { return }
        let point = CGPoint(
            x: min(max(devicePoint.x, 0), 1),
            y: min(max(devicePoint.y, 0), 1)
        )

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                self.touchFocusUntil = CACurrentMediaTime() + 4
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = point
                    device.focusMode = .continuousAutoFocus
                }
                if device.exposureMode != .custom && device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = "Focus is temporarily unavailable"
                }
            }
        }
    }

    private func updateOrientation(for deviceOrientation: UIDeviceOrientation) {
        let mappedOrientation: AVCaptureVideoOrientation
        switch deviceOrientation {
        case .landscapeLeft:
            // UIDevice orientation is viewed from the back of the phone;
            // capture orientation is therefore the opposite landscape side.
            mappedOrientation = .landscapeRight
        case .landscapeRight:
            mappedOrientation = .landscapeLeft
        case .portraitUpsideDown:
            mappedOrientation = .portraitUpsideDown
        case .portrait:
            mappedOrientation = .portrait
        default:
            return
        }

        guard videoOrientation != mappedOrientation else { return }
        videoOrientation = mappedOrientation
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.activeVideoOrientation = mappedOrientation
            self.applyVideoOrientation()
        }
    }

    private func applyVideoOrientation() {
        guard let connection = photoOutput.connection(with: .video),
              connection.isVideoOrientationSupported else { return }
        connection.videoOrientation = activeVideoOrientation
    }

    private func applyPhotoOutputMirroring() {
        if let connection = guideOutput.connection(with: .video) {
            if connection.isVideoOrientationSupported { connection.videoOrientation = .portrait }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        guard let connection = photoOutput.connection(with: .video),
              connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = activeCameraPosition == .front && mirrorFrontCamera
    }

    private func configurePhotoOutput(
        for mode: CaptureMode,
        withinExistingSessionConfiguration: Bool = false
    ) {
        if !withinExistingSessionConfiguration {
            session.beginConfiguration()
        }
        let wantsLive = mode == .photo && liveRequested
        if wantsLive && session.outputs.contains(guideOutput) {
            DispatchQueue.main.async {
                self.portraitHint = nil
            }
            session.removeOutput(guideOutput)
        }
        if !wantsLive && !session.outputs.contains(guideOutput) && session.canAddOutput(guideOutput) {
            session.addOutput(guideOutput)
            guideOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            guideOutput.alwaysDiscardsLateVideoFrames = true
            guideOutput.setSampleBufferDelegate(self, queue: guideQueue)
        }
        if wantsLive && !photoOutput.isLivePhotoCaptureSupported {
            liveRequested = false
            DispatchQueue.main.async { self.livePhotosEnabled = false }
            configurePhotoOutput(for: mode, withinExistingSessionConfiguration: true)
            if !withinExistingSessionConfiguration { session.commitConfiguration() }
            return
        }
        let live = wantsLive && photoOutput.isLivePhotoCaptureSupported
        if photoOutput.isLivePhotoCaptureEnabled != live { photoOutput.isLivePhotoCaptureEnabled = live }
        DispatchQueue.main.async { self.liveSupported = live }
        if !live { configureDepthDelivery(for: mode) }
        let depth = photoOutput.isDepthDataDeliveryEnabled && photoOutput.isDepthDataDeliverySupported
        let canCaptureRaw = mode == .photo && !live && !autoPortraitInput && lensRecipe == .off
            && activeCameraPosition == .back && photoOutput.availableRawPhotoPixelFormatTypes.contains {
                AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }
        let manualOK = !wantsLive && mode == .photo && videoInput?.device.isExposureModeSupported(.custom) == true
        let focusAvailable = videoInput?.device.isLockingFocusWithCustomLensPositionSupported == true
        DispatchQueue.main.async {
            self.manualFocusAvailable = focusAvailable
            self.exposureSupported = manualOK
            self.depthCaptureAvailable = depth
            self.rawAvailable = canCaptureRaw
            if !canCaptureRaw { self.rawEnabled = false }
        }
        applyVideoOrientation()
        applyPhotoOutputMirroring()
        if !withinExistingSessionConfiguration {
            session.commitConfiguration()
        }
    }

    private func configureDepthDelivery(for mode: CaptureMode) {
        // Negotiate delivery against the newly connected input.
        if photoOutput.isDepthDataDeliverySupported {
            photoOutput.isDepthDataDeliveryEnabled = true
        }
        if photoOutput.isDepthDataDeliveryEnabled,
           photoOutput.isPortraitEffectsMatteDeliverySupported {
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
        }

        if photoOutput.isDepthDataDeliveryEnabled && !photoOutput.availableSemanticSegmentationMatteTypes.isEmpty {
            photoOutput.enabledSemanticSegmentationMatteTypes =
                photoOutput.availableSemanticSegmentationMatteTypes
        }
    }

    private func maximumSoftwareZoomFactor(for mode: CaptureMode) -> CGFloat {
        if activeCameraPosition == .front {
            return mode == .portrait ? 1.5 : 2.0
        }
        return mode == .photo ? maxPhotoSoftwareZoomFactor : 105.0 / 26.0
    }

    private func configureIfNeeded() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isSessionConfigured {
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                self.publishRunningState()
                return
            }

            self.session.beginConfiguration()
            guard self.session.canSetSessionPreset(.photo) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.statusMessage = "Photo capture is unavailable" }
                return
            }
            self.session.sessionPreset = .photo

            do {
                // Use the dual-wide rear camera for the best native Portrait framing.
                let camera = try self.makeCamera(for: .portrait)
                let input = try AVCaptureDeviceInput(device: camera)
                guard self.session.canAddInput(input) else { throw CameraError.unavailable }
                self.session.addInput(input)
                self.videoInput = input

                guard self.session.canAddOutput(self.photoOutput) else { throw CameraError.unavailable }
                self.session.addOutput(self.photoOutput)
                if self.session.canAddOutput(self.guideOutput) {
                    self.session.addOutput(self.guideOutput)
                    self.guideOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                    self.guideOutput.alwaysDiscardsLateVideoFrames = true
                    self.guideOutput.setSampleBufferDelegate(self, queue: self.guideQueue)
                }
                self.applyVideoOrientation()
                self.applyPhotoOutputMirroring()
                self.photoOutput.maxPhotoQualityPrioritization = .quality

                self.configurePhotoOutput(
                    for: .portrait,
                    withinExistingSessionConfiguration: true
                )

                self.isSessionConfigured = true
            } catch {
                for output in self.session.outputs { self.session.removeOutput(output) }
                for input in self.session.inputs { self.session.removeInput(input) }
                self.session.commitConfiguration()
                self.videoInput = nil
                DispatchQueue.main.async {
                    self.statusMessage = "Camera setup failed"
                }
                return
            }

            self.session.commitConfiguration()
            self.session.startRunning()
            self.publishRunningState()
            DispatchQueue.main.async {
                self.isConfigured = true
                self.deviceZoomFactor = 1.0
                self.zoomFactor = 1.0
                self.isUsingFrontCamera = false
            }
        }
    }

    private func makeCamera(for mode: CaptureMode, lens: PhotoLens? = nil) throws -> AVCaptureDevice {
        if activeCameraPosition == .front,
           (mode == .portrait || autoPortraitInput),
           let trueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) {
            return trueDepth
        }

        if activeCameraPosition == .front,
           let frontCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
            return frontCamera
        }

        if (mode == .portrait || ((autoPortraitInput || lensRecipe != .off) && (lens ?? photoLens) == .wide)),
           let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            return dualWide
        }

        let requestedType = lens?.deviceType ?? photoLens.deviceType
        if let camera = AVCaptureDevice.default(requestedType, for: .video, position: .back) {
            return camera
        }
        throw CameraError.unavailable
    }

    private func replaceCameraInput(for mode: CaptureMode, lens: PhotoLens? = nil) throws {
        let camera = try makeCamera(for: mode, lens: lens)
        let newInput = try AVCaptureDeviceInput(device: camera)

        let oldInput = videoInput

        session.beginConfiguration()
        if photoOutput.isLivePhotoCaptureEnabled { photoOutput.isLivePhotoCaptureEnabled = false }
        if !photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty { photoOutput.enabledSemanticSegmentationMatteTypes = [] }
        if photoOutput.isPortraitEffectsMatteDeliveryEnabled { photoOutput.isPortraitEffectsMatteDeliveryEnabled = false }
        if photoOutput.isDepthDataDeliveryEnabled { photoOutput.isDepthDataDeliveryEnabled = false }
        if let oldInput { session.removeInput(oldInput) }
        guard session.canAddInput(newInput) else {
            if let oldInput { session.addInput(oldInput) }
            configurePhotoOutput(for: captureMode, withinExistingSessionConfiguration: true)
            session.commitConfiguration()
            throw CameraError.unavailable
        }
        session.addInput(newInput)
        session.commitConfiguration()
        if let old = oldInput?.device, old.exposureMode == .custom,
           old.isExposureModeSupported(.continuousAutoExposure), (try? old.lockForConfiguration()) != nil {
            old.exposureMode = .continuousAutoExposure
            old.unlockForConfiguration()
        }
        videoInput = newInput
        lastEye = nil
        DispatchQueue.main.async {
            self.manualControlsEnabled = false
            self.customExposure = false
            self.exposureBias = camera.exposureTargetBias
        }
    }

    private func saveToPhotos(data original: Data, motion: Data? = nil, liveFallback: Bool = false, queuedStill: Bool = false, warning: String? = nil, raw: Data? = nil) {

        var pairedMotion = motion
        let data: Data
        let styleWarning: String?
        do {
            // Our zoom and aspect-ratio crops can have nonstandard dimensions.
            // Fit the style map to that image while retaining its depth items.
            let options = StylePortOptions(livePhoto: motion != nil, sdr: true, converted: true)
            data = try StylePorter().patch(original, options: options).data
            styleWarning = liveFallback ? "Live motion unavailable. Still photo saved." : nil
        } catch StylePortError.alreadyHasTexture {
            data = original
            styleWarning = liveFallback ? "Live motion unavailable. Still photo saved." : nil
        } catch {
            data = original
            pairedMotion = nil
            styleWarning = "Photo saved. Editable Styles unavailable."
        }
        writeAsset(data, video: pairedMotion, styleWarning: warning ?? styleWarning, queuedStill: queuedStill, raw: raw)
    }

    private func writeAsset(_ data: Data, video: Data?, styleWarning: String?, queuedStill: Bool = false, raw: Data? = nil) {
        let latestThumbnail = makeLatestThumbnail(from: data)
        let complete: (String?, String?) -> Void = { identifier, message in
            self.sessionQueue.async {
                if queuedStill { self.savesInProgress -= 1 }
                else { self.captureInFlight = false }
                DispatchQueue.main.async {
                    if queuedStill { self.saveQueueFull = false }
                    else { self.isCapturing = false }
                    if let identifier {
                        self.latestPhotoImage = latestThumbnail
                        self.latestPhotoAssetIdentifier = identifier
                        self.successfulCaptureID = UUID()
                    }
                    self.statusMessage = message
                }
            }
        }
        let save: (PHAuthorizationStatus) -> Void = { authorization in
            guard authorization == .authorized || authorization == .limited else {
                complete(nil, "Photos permission is required")
                return
            }
            var identifier: String?
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                identifier = request.placeholderForCreatedAsset?.localIdentifier
                request.addResource(with: .photo, data: data, options: nil)
                if let raw {
                    let options = PHAssetResourceCreationOptions()
                    options.uniformTypeIdentifier = "com.adobe.raw-image"
                    options.originalFilename = "CamPro-\(UUID().uuidString).dng"
                    request.addResource(with: .alternatePhoto, data: raw, options: options)
                }
                if let video {
                    let options = PHAssetResourceCreationOptions()
                    options.uniformTypeIdentifier = UTType.quickTimeMovie.identifier
                    request.addResource(with: .pairedVideo, data: video, options: options)
                }
            }) { success, error in
                if !success, let raw {
                    self.writeAsset(raw, video: nil, styleWarning: "Pair rejected. Saved DNG only.", queuedStill: queuedStill)
                } else if !success && video != nil {
                    self.writeAsset(data, video: nil, styleWarning: "Motion unavailable. Still saved.")
                } else {
                    complete(success ? identifier : nil, success ? styleWarning : (error?.localizedDescription ?? "Save failed"))
                }
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly, handler: save)
        } else { save(status) }
    }

    private func makeLatestThumbnail(from data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 200
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            return UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 320, height: 320))
        }
        return UIImage(cgImage: image)
    }

    func openLatestPhotoInPhotos() {
        // There is no documented public API to deep-link to one PHAsset in Photos.
        // Avoid the unstable photos-navigation asset URLs: on some iOS builds they
        // can make Photos terminate while transitioning. Open Photos itself only.
        guard let photosURL = URL(string: "photos-redirect://") else { return }

        DispatchQueue.main.async { [weak self] in
            UIApplication.shared.open(photosURL, options: [:]) { opened in
                if !opened {
                    self?.statusMessage = "Photos could not be opened"
                }
            }
        }
    }

    private func finishCapture(with message: String) {
        sessionQueue.async { [weak self] in
            self?.captureInFlight = false
        }
        DispatchQueue.main.async { [weak self] in
            self?.isCapturing = false
            self?.statusMessage = message
        }
    }

    private func cinematicDepthEffectImage(
        from image: CGImage,
        photo: AVCapturePhoto,
        effect: CinematicLensEffect
    ) -> CGImage {
        let separated = separatedBackground(image, photo: photo, radius: CGFloat(effect.depthBlurRadius) * shotStrength)
        if separated == nil { captureWarning = "Lens look saved without depth separation." }
        let input = CIImage(cgImage: separated ?? image)
        let result = lensLook(input, effect: effect, vertical: shotVertical, strength: shotStrength)
        return ciContext.createCGImage(result, from: input.extent) ?? image
    }

    // Shared optical treatment. Full resolution capture also composites the depth mask.
    private func lensLook(_ input: CIImage, effect: CinematicLensEffect, vertical: Bool, strength: Double) -> CIImage {
        let bounds = input.extent
        let size = min(bounds.width, bounds.height)
        let result: CIImage
        switch effect {
        case .off: return input
        case .classic:
            result = input.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.12, kCIInputSaturationKey: 0.88
            ]).applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.65, kCIInputRadiusKey: 1.5])
        case .portrait:
            result = input.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 5800, y: 0), "inputTargetNeutral": CIVector(x: 6500, y: 4)
            ]).applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.05, kCIInputRadiusKey: 1.3])
        case .dream:
            result = input.clampedToExtent().applyingFilter("CIBloom", parameters: [
                kCIInputRadiusKey: size / 48, kCIInputIntensityKey: 0.82
            ]).cropped(to: bounds)
        case .anamorphic:
            // Isolate highlights on a small canvas so the horizontal streak stays affordable.
            let scale = min(1, 384 / max(bounds.width, bounds.height))
            let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let luma = CIVector(x: 0.64, y: 2.15, z: 0.21, w: 0)
            let lights = small.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": luma, "inputGVector": luma, "inputBVector": luma,
                "inputBiasVector": CIVector(x: -1.85, y: -1.85, z: -1.85, w: 0)
            ]).applyingFilter("CIColorClamp")
            let flare = lights.applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: (vertical ? small.extent.height : small.extent.width) * 0.14,
                kCIInputAngleKey: vertical ? Double.pi / 2 : 0
            ]).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.14, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.56, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1.4, w: 0)
            ]).transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            let base = input.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.16, kCIInputSaturationKey: 0.86
            ])
            result = flare.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: base])
        }
        return input.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: result.cropped(to: bounds), kCIInputTimeKey: strength
        ]).cropped(to: bounds)
    }

    private func separatedBackground(_ image: CGImage, photo: AVCapturePhoto, radius: CGFloat, teleZoom: CGFloat = 1) -> CGImage? {
        let input = CIImage(cgImage: image)
        let mask: CIImage
        if let matte = photo.portraitEffectsMatte {
            mask = depthImage(matching: input, from: matte.mattingImage, zoom: teleZoom)
        } else if let depth = photo.depthData {
            let map = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
            var samples: [Float] = []
            let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
            if let base = CVPixelBufferGetBaseAddress(map) {
                let dx = max(1, Int(CGFloat(width) / (6 * teleZoom)))
                let dy = max(1, Int(CGFloat(height) / (6 * teleZoom)))
                for y in stride(from: height/2 - dy, to: height/2 + dy, by: 4) {
                    let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to: Float.self)
                    for x in stride(from: width/2 - dx, to: width/2 + dx, by: 4) where row[x].isFinite && row[x] > 0 {
                        samples.append(row[x])
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(map, .readOnly)
            guard !samples.isEmpty else { return nil }
            samples.sort()
            let gain = 6 / CGFloat(samples[samples.count * 2 / 3])
            let channel = CIVector(x: gain, y: 0, z: 0, w: 0)
            mask = depthImage(matching: input, from: map, zoom: teleZoom).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": channel, "inputGVector": channel, "inputBVector": channel,
                "inputBiasVector": CIVector(x: -5, y: -5, z: -5, w: 0)
            ]).applyingFilter("CIColorClamp").applyingGaussianBlur(sigma: 3)
        } else { return nil }
        if teleZoom > 1 {
            // Render round defocus highlights at bounded resolution. Keep subject detail at capture resolution.
            let scale = min(1, 960 / max(input.extent.width, input.extent.height))
            let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let background = small.clampedToExtent()
                .applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: radius * scale])
                .cropped(to: small.extent)
                .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            let edge = mask.clampedToExtent().applyingGaussianBlur(sigma: 0.8).cropped(to: input.extent)
            let composite = input.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputMaskImageKey: edge, kCIInputBackgroundImageKey: background
            ])
            return ciContext.createCGImage(composite, from: input.extent)
        }
        let oval = activeCinematicLensEffect == .anamorphic
        let upright = shotVertical
        let squeeze = CGAffineTransform(scaleX: oval && upright ? 0.55 : 1, y: oval && !upright ? 0.55 : 1)
        let background = input.transformed(by: squeeze).clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius)).transformed(by: squeeze.inverted())
        let result = input.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: mask, kCIInputBackgroundImageKey: background
        ])
        return ciContext.createCGImage(result, from: input.extent)
    }

    private func applyStyleAdjustment(_ adjustment: PhotoStyleAdjustment, to image: CGImage) -> CGImage {
        guard !adjustment.isNeutral else { return image }
        let source = CIImage(cgImage: image)
        let styled = styleImage(adjustment, source: source)
        return ciContext.createCGImage(styled, from: source.extent) ?? image
    }

    private func styleImage(_ adjustment: PhotoStyleAdjustment, source: CIImage) -> CIImage {
        guard !adjustment.isNeutral else { return source }
        var output = source
        if abs(adjustment.tone) > 0.5, let curve = CIFilter(name: "CIToneCurve") {
            let t = CGFloat(adjustment.tone / 100.0)
            curve.setValue(output, forKey: kCIInputImageKey)
            curve.setValue(CIVector(x: 0, y: max(0, 0 - t * 0.04)), forKey: "inputPoint0")
            curve.setValue(CIVector(x: 0.25, y: 0.25 + t * 0.05), forKey: "inputPoint1")
            curve.setValue(CIVector(x: 0.5, y: 0.5 + t * 0.08), forKey: "inputPoint2")
            curve.setValue(CIVector(x: 0.75, y: 0.75 + t * 0.05), forKey: "inputPoint3")
            curve.setValue(CIVector(x: 1, y: min(1, 1 + t * 0.04)), forKey: "inputPoint4")
            if let toneOutput = curve.outputImage { output = toneOutput }
        }

        if abs(adjustment.color) > 0.5 {
            let tempFilter = CIFilter(name: "CITemperatureAndTint")
            tempFilter?.setValue(output, forKey: kCIInputImageKey)
            let neutralTemp: CGFloat = 6500
            let shift = CGFloat(adjustment.color / 100.0) * 900
            tempFilter?.setValue(CIVector(x: neutralTemp - shift, y: 0), forKey: "inputNeutral")
            tempFilter?.setValue(CIVector(x: neutralTemp, y: 0), forKey: "inputTargetNeutral")
            if let tempOutput = tempFilter?.outputImage { output = tempOutput }
        }

        if adjustment.palette == 0 {
            output = output.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        }
        let paletteOffset = adjustment.palette == 0 ? 0 : adjustment.palette - 50
        if abs(paletteOffset) > 0.5, let matrix = CIFilter(name: "CIColorMatrix") {
            let strength = CGFloat(paletteOffset / 50.0) * 0.05
            matrix.setValue(output, forKey: kCIInputImageKey)
            matrix.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
            matrix.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: 1, w: 0), forKey: "inputBVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            matrix.setValue(
                CIVector(x: strength * 0.6, y: strength * 0.25, z: -strength * 0.6, w: 0),
                forKey: "inputBiasVector"
            )
            if let matrixOutput = matrix.outputImage { output = matrixOutput }
        }

        if let cube = adjustment.cube { output = cube.apply(to: output, amount: adjustment.mix) }
        let bounds = output.extent
        let strength = adjustment.intensity
        switch adjustment.look {
        case .standard: break
        case .soft:
            output = output.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": strength * 0.09, "inputSharpness": 0.15])
        case .glow:
            output = output.clampedToExtent().applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: bounds.width / 90, kCIInputIntensityKey: strength]).cropped(to: bounds)
        case .film:
            output = output.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + strength * 0.22, kCIInputSaturationKey: 1 - strength * 0.28])
        }
        if adjustment.grain > 0, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let amount = CGFloat(adjustment.grain * 0.32)
            let row = CIVector(x: amount, y: 0, z: 0, w: 0)
            let bias = 0.5 - amount / 2
            let grain = noise.cropped(to: bounds).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": row, "inputGVector": row, "inputBVector": row,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1)
            ])
            output = grain.applyingFilter("CIOverlayBlendMode", parameters: [kCIInputBackgroundImageKey: output])
        }
        return output.cropped(to: bounds)
    }

    private func softwareZoomedFileData(
        for photo: AVCapturePhoto,
        factor: CGFloat,
        includePortraitData: Bool,
        aspectRatio: PhotoAspectRatio,
        aperture: CGFloat,
        styleAdjustment: PhotoStyleAdjustment
    ) -> Data? {
        guard factor > 1.01
            || aspectRatio != .fourThree
            || includePortraitData
            || !styleAdjustment.isNeutral
            || activeCinematicLensEffect != .off
        else {
            return photo.fileDataRepresentation()
        }
        guard let primaryImage = photo.cgImageRepresentation() else {
            return includePortraitData
                ? (portraitEnabledFileData(for: photo, aperture: aperture) ?? photo.fileDataRepresentation())
                : photo.fileDataRepresentation()
        }

        let sourceAspectRatio = CGFloat(primaryImage.width) / CGFloat(primaryImage.height)
        // The primary image is landscape before its EXIF orientation is applied.
        // Crop Portrait to the established 4:3 sensor frame and Photo to the
        // selected sensor ratio, so an upright 9:16 Photo remains upright once
        // Photos applies the capture orientation metadata.
        let targetAspectRatio = includePortraitData
            ? PhotoAspectRatio.fourThree.value
            : aspectRatio.value
        var cropWidth = 1.0
        var cropHeight = 1.0
        if sourceAspectRatio > targetAspectRatio {
            cropWidth = targetAspectRatio / sourceAspectRatio
        } else if sourceAspectRatio < targetAspectRatio {
            cropHeight = sourceAspectRatio / targetAspectRatio
        }

        let processedImage: CGImage
        if activeCinematicLensEffect != .off {
            // Cinematic Lens takes priority in either capture mode. It uses the
            // same delivered depth map and leaves the image untouched when the
            // hardware could not provide depth for this photo.
            processedImage = cinematicDepthEffectImage(
                from: primaryImage,
                photo: photo,
                effect: activeCinematicLensEffect
            )
        } else if includePortraitData {
            processedImage = depthEffectImage(from: primaryImage, photo: photo, aperture: aperture) ?? primaryImage
        } else {
            processedImage = primaryImage
        }

        let zoomScale = max(1.0 / factor, 0.05)
        cropWidth *= zoomScale
        cropHeight *= zoomScale
        let cropOriginX = (1.0 - cropWidth) / 2.0
        let cropOriginY = (1.0 - cropHeight) / 2.0
        let normalizedCrop = CGRect(
            x: cropOriginX,
            y: cropOriginY,
            width: cropWidth,
            height: cropHeight
        )
        let cropRect = CGRect(
            x: CGFloat(primaryImage.width) * normalizedCrop.minX,
            y: CGFloat(primaryImage.height) * normalizedCrop.minY,
            width: CGFloat(primaryImage.width) * normalizedCrop.width,
            height: CGFloat(primaryImage.height) * normalizedCrop.height
        ).integral

        guard let croppedImage = processedImage.cropping(to: cropRect) else {
            return includePortraitData
                ? (portraitEnabledFileData(for: photo, aperture: aperture) ?? photo.fileDataRepresentation())
                : photo.fileDataRepresentation()
        }
        let styledImage = applyStyleAdjustment(activeCaptureStyle, to: croppedImage)

        var depthAuxiliaryInfo: (CFString, CFDictionary)?
        if let depth = photo.depthData {
            var depthType: NSString?
            if let originalInfo = depth.dictionaryRepresentation(forAuxiliaryDataType: &depthType),
               let depthType {
                depthAuxiliaryInfo = croppedAuxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: depthType,
                    map: depth.depthDataMap,
                    normalizedRect: normalizedCrop
                )
            }
        }

        var matteAuxiliaryInfo: (CFString, CFDictionary)?
        if let matte = photo.portraitEffectsMatte {
            var matteType: NSString?
            if let originalInfo = matte.dictionaryRepresentation(forAuxiliaryDataType: &matteType),
               let matteType {
                matteAuxiliaryInfo = croppedAuxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: matteType,
                    map: matte.mattingImage,
                    normalizedRect: normalizedCrop
                )
            }
        }

        let croppedMetadata = croppedMetadata(
            from: photo.metadata,
            width: styledImage.width,
            height: styledImage.height
        )
        let outputMetadata = includeApplePhotoMetadata
            ? portraitEnabledMetadata(from: croppedMetadata)
            : croppedMetadata

        guard let croppedData = packageImage(
            styledImage,
            metadata: outputMetadata,
            depthAuxiliaryInfo: depthAuxiliaryInfo,
            matteAuxiliaryInfo: matteAuxiliaryInfo,
            semanticAuxiliaryInfo: semanticSegmentationAuxiliaryInfo(
                for: photo,
                normalizedRect: normalizedCrop
            )
        ) else {
            // Never discard a genuine Portrait capture merely because a
            // derivative software crop could not be packaged on this OS.
            return includePortraitData
                ? (portraitEnabledFileData(for: photo, aperture: aperture) ?? photo.fileDataRepresentation())
                : photo.fileDataRepresentation()
        }
        return croppedData
    }

    private func croppedPortraitFileData(
        for photo: AVCapturePhoto,
        factor: CGFloat,
        styleAdjustment: PhotoStyleAdjustment,
        cinematicLensEffect: CinematicLensEffect
    ) -> Data? {
        guard factor > 1.01 || !styleAdjustment.isNeutral || cinematicLensEffect != .off else {
            return photo.fileDataRepresentation()
        }

        guard let primaryImage = photo.cgImageRepresentation() else {
            return photo.fileDataRepresentation()
        }

        let sourceAspectRatio = CGFloat(primaryImage.width) / CGFloat(primaryImage.height)
        let targetAspectRatio = PhotoAspectRatio.fourThree.value
        var cropWidth = 1.0
        var cropHeight = 1.0
        if sourceAspectRatio > targetAspectRatio {
            cropWidth = targetAspectRatio / sourceAspectRatio
        } else if sourceAspectRatio < targetAspectRatio {
            cropHeight = sourceAspectRatio / targetAspectRatio
        }

        let zoomScale = max(1.0 / factor, 0.05)
        cropWidth *= zoomScale
        cropHeight *= zoomScale
        let normalizedCrop = CGRect(
            x: (1.0 - cropWidth) / 2.0,
            y: (1.0 - cropHeight) / 2.0,
            width: cropWidth,
            height: cropHeight
        )
        let cropRect = CGRect(
            x: CGFloat(primaryImage.width) * normalizedCrop.minX,
            y: CGFloat(primaryImage.height) * normalizedCrop.minY,
            width: CGFloat(primaryImage.width) * normalizedCrop.width,
            height: CGFloat(primaryImage.height) * normalizedCrop.height
        ).integral

        guard let croppedImage = primaryImage.cropping(to: cropRect) else {
            return photo.fileDataRepresentation()
        }
        let depthProcessedImage: CGImage
        if cinematicLensEffect != .off {
            depthProcessedImage = cinematicDepthEffectImage(from: croppedImage, photo: photo, effect: cinematicLensEffect)
        } else if factor >= 1.8, activeCaptureAperture < 15.95 {
            let side = CGFloat(min(croppedImage.width, croppedImage.height))
            let amount = min(1, (16 - activeCaptureAperture) / 14.6)
            let radius = side * min(0.032, factor * 0.009) * amount
            if let separated = separatedBackground(croppedImage, photo: photo, radius: radius, teleZoom: factor) {
                depthProcessedImage = separated
            } else {
                depthProcessedImage = croppedImage
                captureWarning = "Tele crop saved without simulated blur"
            }
        } else {
            depthProcessedImage = croppedImage
        }
        let styledPortraitImage = applyStyleAdjustment(styleAdjustment, to: depthProcessedImage)

        var depthAuxiliaryInfo: (CFString, CFDictionary)?
        if let depth = photo.depthData {
            var depthType: NSString?
            if let originalInfo = depth.dictionaryRepresentation(forAuxiliaryDataType: &depthType),
               let depthType {
                depthAuxiliaryInfo = croppedAuxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: depthType,
                    map: depth.depthDataMap,
                    normalizedRect: normalizedCrop
                )
            }
        }

        var matteAuxiliaryInfo: (CFString, CFDictionary)?
        if let matte = photo.portraitEffectsMatte {
            var matteType: NSString?
            if let originalInfo = matte.dictionaryRepresentation(forAuxiliaryDataType: &matteType),
               let matteType {
                matteAuxiliaryInfo = croppedAuxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: matteType,
                    map: matte.mattingImage,
                    normalizedRect: normalizedCrop
                )
            }
        }

        let outputMetadata = includeApplePhotoMetadata
            ? portraitEnabledMetadata(
                from: croppedMetadata(from: photo.metadata, width: styledPortraitImage.width, height: styledPortraitImage.height)
            )
            : croppedMetadata(from: photo.metadata, width: styledPortraitImage.width, height: styledPortraitImage.height)

        guard let croppedData = packageImage(
            styledPortraitImage,
            metadata: outputMetadata,
            depthAuxiliaryInfo: depthAuxiliaryInfo,
            matteAuxiliaryInfo: matteAuxiliaryInfo,
            semanticAuxiliaryInfo: semanticSegmentationAuxiliaryInfo(
                for: photo,
                normalizedRect: normalizedCrop
            )
        ) else {
            // Never lose a genuine Portrait capture over a packaging
            // failure — fall back to the native, uncropped file.
            captureWarning = "Saved original Portrait without crop"
            return photo.fileDataRepresentation()
        }
        return croppedData
    }

    private func depthEffectImage(from image: CGImage, photo: AVCapturePhoto, aperture: CGFloat) -> CGImage? {
        guard aperture < 15.95 else { return nil }
        return separatedBackground(image, photo: photo, radius: (16 - aperture) * 1.2)
    }

    private func depthImage(matching image: CIImage, from pixelBuffer: CVPixelBuffer, zoom: CGFloat = 1) -> CIImage {
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        guard source.extent.width > 0, source.extent.height > 0 else { return source }
        let scaleX = image.extent.width / source.extent.width
        let scaleY = image.extent.height / source.extent.height
        return source
            .transformed(by: CGAffineTransform(scaleX: scaleX * zoom, y: scaleY * zoom))
            .transformed(by: CGAffineTransform(translationX: image.extent.midX * (1 - zoom),
                                              y: image.extent.midY * (1 - zoom)))
            .cropped(to: image.extent)
    }

    private func portraitEnabledFileData(for photo: AVCapturePhoto, aperture: CGFloat) -> Data? {
        guard let image = photo.cgImageRepresentation() else { return nil }
        let outputImage = depthEffectImage(from: image, photo: photo, aperture: aperture) ?? image
        let originalMetadata = photo.metadata
        let originalMakerApple = originalMetadata[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]
        if originalMakerApple?["25"] != nil, aperture >= 15.95 {
            return photo.fileDataRepresentation()
        }
        let metadata = includeApplePhotoMetadata
            ? portraitEnabledMetadata(from: originalMetadata)
            : originalMetadata

        var depthAuxiliaryInfo: (CFString, CFDictionary)?
        if let depth = photo.depthData {
            var depthType: NSString?
            if let originalInfo = depth.dictionaryRepresentation(forAuxiliaryDataType: &depthType),
               let depthType {
                depthAuxiliaryInfo = auxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: depthType,
                    map: depth.depthDataMap
                )
            }
        }

        var matteAuxiliaryInfo: (CFString, CFDictionary)?
        if let matte = photo.portraitEffectsMatte {
            var matteType: NSString?
            if let originalInfo = matte.dictionaryRepresentation(forAuxiliaryDataType: &matteType),
               let matteType {
                matteAuxiliaryInfo = auxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: matteType,
                    map: matte.mattingImage
                )
            }
        }

        guard depthAuxiliaryInfo != nil || matteAuxiliaryInfo != nil else { return nil }
        return packageImage(
            outputImage,
            metadata: metadata,
            depthAuxiliaryInfo: depthAuxiliaryInfo,
            matteAuxiliaryInfo: matteAuxiliaryInfo,
            semanticAuxiliaryInfo: semanticSegmentationAuxiliaryInfo(for: photo)
        )
    }

    private func auxiliaryInfo(
        from originalInfo: [AnyHashable: Any],
        auxiliaryType: NSString,
        map: CVPixelBuffer
    ) -> (CFString, CFDictionary)? {
        guard let mapData = pixelBufferData(map) else { return nil }
        let result = NSMutableDictionary(dictionary: originalInfo)
        result.setObject(mapData as NSData, forKey: kCGImageAuxiliaryDataInfoData as NSString)
        return (auxiliaryType as CFString, result as CFDictionary)
    }

    private func portraitEnabledMetadata(from original: [String: Any]) -> [String: Any] {
        var result = original
        var makerApple = (original[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]) ?? [:]
        // Apple’s native Portrait captures carry a nonzero SceneFlags value.
        // Preserve an existing value; otherwise use the conservative Portrait marker.
        if makerApple["25"] == nil {
            makerApple["25"] = 1
        }
        result[kCGImagePropertyMakerAppleDictionary as String] = makerApple
        return result
    }

    private func croppedAuxiliaryInfo(
        from originalInfo: [AnyHashable: Any],
        auxiliaryType: NSString,
        map source: CVPixelBuffer,
        normalizedRect: CGRect
    ) -> (CFString, CFDictionary)? {
        guard let croppedMap = cropPixelBuffer(source, normalizedRect: normalizedRect),
              let mapData = pixelBufferData(croppedMap) else { return nil }

        let result = NSMutableDictionary(dictionary: originalInfo)
        result.setObject(mapData as NSData, forKey: kCGImageAuxiliaryDataInfoData as NSString)

        if let originalDescription = originalInfo[kCGImageAuxiliaryDataInfoDataDescription] as? [AnyHashable: Any] {
            let description = NSMutableDictionary(dictionary: originalDescription)
            description.setObject(CVPixelBufferGetWidth(croppedMap), forKey: kCGImagePropertyWidth as NSString)
            description.setObject(CVPixelBufferGetHeight(croppedMap), forKey: kCGImagePropertyHeight as NSString)
            description.setObject(CVPixelBufferGetBytesPerRow(croppedMap), forKey: kCGImagePropertyBytesPerRow as NSString)
            description.setObject(CVPixelBufferGetPixelFormatType(croppedMap), forKey: kCGImagePropertyPixelFormat as NSString)
            result.setObject(description, forKey: kCGImageAuxiliaryDataInfoDataDescription as NSString)
        }

        return (auxiliaryType as CFString, result as CFDictionary)
    }

    private func pixelBufferData(_ pixelBuffer: CVPixelBuffer) -> Data? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let byteCount = CVPixelBufferGetBytesPerRow(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer)
        return Data(bytes: baseAddress, count: byteCount)
    }

    private func cropPixelBuffer(_ source: CVPixelBuffer, normalizedRect: CGRect) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width > 1, height > 1 else { return nil }

        let cropRect = CGRect(
            x: CGFloat(width) * normalizedRect.minX,
            y: CGFloat(height) * normalizedRect.minY,
            width: CGFloat(width) * normalizedRect.width,
            height: CGFloat(height) * normalizedRect.height
        ).integral
        guard cropRect.width > 1, cropRect.height > 1 else { return nil }

        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        let bytesPerPixel: Int
        switch pixelFormat {
        case kCVPixelFormatType_DepthFloat16,
             kCVPixelFormatType_DisparityFloat16,
             kCVPixelFormatType_OneComponent16Half:
            bytesPerPixel = 2
        case kCVPixelFormatType_DepthFloat32,
             kCVPixelFormatType_DisparityFloat32,
             kCVPixelFormatType_OneComponent32Float:
            bytesPerPixel = 4
        case kCVPixelFormatType_OneComponent8:
            bytesPerPixel = 1
        default:
            return nil
        }

        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var destination: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(cropRect.width),
            Int(cropRect.height),
            pixelFormat,
            attributes as CFDictionary,
            &destination
        )
        guard status == kCVReturnSuccess, let destination else { return nil }

        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }

        let sourceBytesPerRow = CVPixelBufferGetBytesPerRow(source)
        let destinationBytesPerRow = CVPixelBufferGetBytesPerRow(destination)
        let copyBytesPerRow = Int(cropRect.width) * bytesPerPixel
        let sourceBaseAddress = CVPixelBufferGetBaseAddress(source)
        let destinationBaseAddress = CVPixelBufferGetBaseAddress(destination)
        guard let sourceBaseAddress, let destinationBaseAddress,
              copyBytesPerRow <= sourceBytesPerRow,
              copyBytesPerRow <= destinationBytesPerRow else { return nil }

        let sourceStartX = Int(cropRect.minX) * bytesPerPixel
        let sourceStartY = Int(cropRect.minY)
        for row in 0..<Int(cropRect.height) {
            let sourceRow = sourceBaseAddress
                .advanced(by: (sourceStartY + row) * sourceBytesPerRow + sourceStartX)
            let destinationRow = destinationBaseAddress
                .advanced(by: row * destinationBytesPerRow)
            destinationRow.copyMemory(from: sourceRow, byteCount: copyBytesPerRow)
        }
        return destination
    }

    private func croppedMetadata(from original: [String: Any], width: Int, height: Int) -> [String: Any] {
        var result = original
        result[kCGImagePropertyPixelWidth as String] = width
        result[kCGImagePropertyPixelHeight as String] = height

        if let originalExif = original[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            var exif = originalExif
            exif[kCGImagePropertyExifPixelXDimension as String] = width
            exif[kCGImagePropertyExifPixelYDimension as String] = height
            result[kCGImagePropertyExifDictionary as String] = exif
        }
        return result
    }

    private func semanticSegmentationAuxiliaryInfo(
        for photo: AVCapturePhoto,
        normalizedRect: CGRect? = nil
    ) -> [(CFString, CFDictionary)] {
        guard includeSemanticMattes else { return [] }
        return photoOutput.enabledSemanticSegmentationMatteTypes.compactMap { matteType in
            guard let matte = photo.semanticSegmentationMatte(for: matteType) else { return nil }
            var auxiliaryType: NSString?
            guard let originalInfo = matte.dictionaryRepresentation(forAuxiliaryDataType: &auxiliaryType),
                  let auxiliaryType else { return nil }

            if let normalizedRect,
               let cropped = croppedAuxiliaryInfo(
                    from: originalInfo,
                    auxiliaryType: auxiliaryType,
                    map: matte.mattingImage,
                    normalizedRect: normalizedRect
               ) {
                return cropped
            }
            return auxiliaryInfo(
                from: originalInfo,
                auxiliaryType: auxiliaryType,
                map: matte.mattingImage
            )
        }
    }

    private func packageImage(
        _ image: CGImage,
        metadata: [String: Any],
        depthAuxiliaryInfo: (CFString, CFDictionary)?,
        matteAuxiliaryInfo: (CFString, CFDictionary)?,
        semanticAuxiliaryInfo: [(CFString, CFDictionary)] = []
    ) -> Data? {
        let data = NSMutableData()
        let imageType: CFString = UTType.heic.identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(data, imageType, 1, nil) else {
            return nil
        }

        var properties = metadata
        properties[kCGImageDestinationEmbedThumbnail as String] = true
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)

        if let depthAuxiliaryInfo {
            CGImageDestinationAddAuxiliaryDataInfo(
                destination,
                depthAuxiliaryInfo.0,
                depthAuxiliaryInfo.1
            )
        }

        if let matteAuxiliaryInfo {
            CGImageDestinationAddAuxiliaryDataInfo(
                destination,
                matteAuxiliaryInfo.0,
                matteAuxiliaryInfo.1
            )
        }

        for semanticInfo in semanticAuxiliaryInfo {
            CGImageDestinationAddAuxiliaryDataInfo(
                destination,
                semanticInfo.0,
                semanticInfo.1
            )
        }

        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

extension CameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if photo.isRawPhoto {
            pendingRaw = error == nil ? photo.fileDataRepresentation() : nil
            return
        }
        if photo.resolvedSettings.uniqueID == liveID {
            liveStill = error == nil ? photo.fileDataRepresentation() : nil
            return
        }
        if let error {
            captureWarning = error.localizedDescription
            return
        }

        if autoPortraitInput && activeCaptureMode == .photo && photo.depthData == nil {
            captureWarning = "Saved without depth"
        }
        let zoom = activeCaptureZoomFactor
        let includePortraitData = activeCaptureMode == .portrait

        if includePortraitData {
            // Crop to the selected zoom factor while preserving embedded
            // depth/matte data for Photos. At 1x this returns the native
            // AVFoundation representation unchanged (no crop needed).
            guard let data = croppedPortraitFileData(
                for: photo,
                factor: zoom,
                styleAdjustment: activeCaptureStyle,
                cinematicLensEffect: activeCinematicLensEffect
            ) else {
                captureWarning = "Could not create the Portrait photo file"
                return
            }
            pendingStill = data
            return
        }

        guard let data = softwareZoomedFileData(
            for: photo,
            factor: zoom,
            includePortraitData: false,
            aspectRatio: activeCaptureAspectRatio,
            aperture: activeCaptureAperture,
            styleAdjustment: activeCaptureStyle
        ) else {
            captureWarning = "Could not create the photo file"
            return
        }
        pendingStill = data
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime,
                     resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        // The final capture callback follows this callback and owns both resources.
        if error != nil { try? FileManager.default.removeItem(at: outputFileURL) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if resolvedSettings.uniqueID == liveID {
            let still = liveStill
            let url = liveMovie
            liveID = nil
            liveMovie = nil
            liveStill = nil
            guard let still, let url else {
                if let url { try? FileManager.default.removeItem(at: url) }
                finishCapture(with: "Live Photo capture failed")
                return
            }
            Task.detached(priority: .userInitiated) { [self] in
                let styled = url.deletingPathExtension().appendingPathExtension("styled.mov")
                defer {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.removeItem(at: styled)
                }
                do {
                    if let error { throw error }
                    if !styleThisMovie {
                        writeAsset(still, video: try Data(contentsOf: url), styleWarning: nil)
                        return
                    }
                    try await LivePhotoStyler.style(url, to: styled, texture: true)
                    saveToPhotos(data: still, motion: try Data(contentsOf: styled))
                } catch {
                    if let movie = try? Data(contentsOf: url), !movie.isEmpty {
                        writeAsset(still, video: movie, styleWarning: "Saved native Live Photo")
                    } else {
                        saveToPhotos(data: still, liveFallback: true)
                    }
                }
            }
            return
        }
        let raw = pendingRaw
        pendingRaw = nil
        guard let original = pendingStill else {
            if let raw {
                writeAsset(raw, video: nil, styleWarning: "Saved DNG only")
            } else {
                finishCapture(with: captureWarning ?? error?.localizedDescription ?? "Capture failed")
            }
            return
        }
        pendingStill = nil
        let warning = requestedRaw && raw == nil ? "DNG unavailable. Saved processed photo." : captureWarning
        sessionQueue.async {
            self.savesInProgress += 1
            self.captureInFlight = false
            let full = raw != nil || self.savesInProgress >= 2
            DispatchQueue.main.async {
                self.saveQueueFull = full
                self.isCapturing = false
            }
            self.saveQueue.async {
                autoreleasepool {
                    self.saveToPhotos(data: original, queuedStill: true, warning: warning, raw: raw)
                }
            }
        }
    }
}

enum CameraError: Error {
    case unavailable
}

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard showsEffects || meter || portraitWarningsEnabled || (eyeFocusEnabled && !manualControlsEnabled) else { return }
        let now = CACurrentMediaTime()
        let thermal = ProcessInfo.processInfo.thermalState
        let constrained = economical || thermal != .nominal || ProcessInfo.processInfo.isLowPowerModeEnabled
        let hot = thermal == .serious || thermal == .critical
        let interval = hot ? 1.0 / 10 : (constrained ? 1.0 / 15 : 1.0 / 30)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let tick = timestamp.isFinite ? timestamp : now
        if meter && !hot && !livePhotosEnabled && now - lastMeter > (constrained ? 0.6 : 0.2) {
            lastMeter = now
            measure(buffer)
        }
        if showsEffects && (tick < lastPreview || tick - lastPreview >= interval - 0.002) {
            lastPreview = tick
            let full = CIImage(cvPixelBuffer: buffer)
            let factor = max(1, zoomFactor / max(1, deviceZoomFactor))
            let rect = full.extent.insetBy(dx: full.extent.width * (1 - 1/factor) / 2,
                                           dy: full.extent.height * (1 - 1/factor) / 2)
            let input = full.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            let scale = min(1, (hot ? 352 : (constrained ? 448 : 704)) / max(input.extent.width, input.extent.height))
            let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let display = hideGrade ? small : lensLook(small, effect: cinematicLensEffect, vertical: false, strength: lensStrength)
            var result = hideGrade ? small : styleImage(styleAdjustment, source: display)
            if peaking {
                let edges = small.applyingFilter("CIEdges", parameters: ["inputIntensity": 3.0])
                    .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputContrast": 4])
                result = edges.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: result]).cropped(to: small.extent)
            }
            effectDisplay.draw(result)
        }
        let eyes = eyeFocusEnabled && !manualControlsEnabled
        let warnings = portraitWarningsEnabled
        guard !isCapturing, !configuring, !hot, eyes || warnings,
              now - lastAnalysis >= (constrained ? 1.3 : 0.5),
              analysisSlot.wait(timeout: .now()) == .success else { return }
        lastAnalysis = now
        visionQueue.async { [self] in
            defer { analysisSlot.signal() }
            autoreleasepool { analyze(buffer, output: output, eyes: eyes, warnings: warnings) }
        }
    }

    private func analyze(_ buffer: CVPixelBuffer, output: AVCaptureOutput, eyes: Bool, warnings: Bool) {
        let request = VNDetectFaceLandmarksRequest()

        if eyes || warnings {
            let requests: [VNRequest] = [request]
            try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:]).perform(requests)
        }

        let face = request.results?.max { $0.boundingBox.width < $1.boundingBox.width }
        var hint: String?
        if let face {
            let box = face.boundingBox
            let topDown = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            if warnings && clippedFace(in: buffer, region: topDown) {
                hint = "Face highlights clipping"
            } else if warnings && captureMode == .portrait && box.width > 0.64 {
                // Face size is a proximity cue, not a calibrated distance measurement.
                hint = "Step back for portrait depth"
            }
            if eyes, let eye = face.landmarks?.leftEye ?? face.landmarks?.rightEye, eye.pointCount > 0 {
                let points = eye.normalizedPoints
                let x = points.reduce(CGFloat.zero) { $0 + $1.x } / CGFloat(points.count)
                let y = points.reduce(CGFloat.zero) { $0 + $1.y } / CGFloat(points.count)
                let rect = CGRect(x: box.minX + x * box.width, y: 1 - box.minY - y * box.height,
                                  width: 0.001, height: 0.001)
                let sensor = output.metadataOutputRectConverted(fromOutputRect: rect.applying(CGAffineTransform(
                    scaleX: CGFloat(CVPixelBufferGetWidth(buffer)), y: CGFloat(CVPixelBufferGetHeight(buffer)))))
                let target = CGPoint(x: sensor.midX, y: sensor.midY)
                guard CGRect(x: 0, y: 0, width: 1, height: 1).contains(target) else { return }
                sessionQueue.async {
                    guard self.eyeFocusEnabled, !self.manualControlsEnabled, !self.captureInFlight,
                          CACurrentMediaTime() > self.touchFocusUntil,
                          let device = self.videoInput?.device,
                          device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus),
                          (try? device.lockForConfiguration()) != nil else { return }
                    defer { device.unlockForConfiguration() }
                    if let last = self.lastEye, hypot(last.x-target.x, last.y-target.y) < 0.035 { return }
                    device.focusPointOfInterest = target
                    device.focusMode = .continuousAutoFocus
                    self.lastEye = target
                }
            }
        } else {
            sessionQueue.async { self.lastEye = nil }
        }
        let message = hint
        DispatchQueue.main.async {
            if self.portraitHint != message { self.portraitHint = message }
        }
    }

    private func clippedFace(in buffer: CVPixelBuffer, region: CGRect) -> Bool {
        guard CVPixelBufferGetPlaneCount(buffer) >= 1,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return false }
        let pixels = address.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var clipped = 0
        for row in 0..<16 {
            for column in 0..<16 {
                let x = region.minX + region.width * (0.2 + CGFloat(column) / 25)
                let y = region.minY + region.height * (0.2 + CGFloat(row) / 25)
                if pixels[min(h-1,max(0,Int(y*CGFloat(h)))) * stride + min(w-1,max(0,Int(x*CGFloat(w))))] >= 250 {
                    clipped += 1
                }
            }
        }
        return clipped >= 12
    }
}
