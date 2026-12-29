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
    case prime = "Prime"
    case mist = "Mist"
    case swirl = "Petzval"

    var id: String { rawValue }

    // Amount of blur behind the foreground mask.
    var depthBlurRadius: Float {
        switch self {
        case .off: return 0
        case .classic: return 9
        case .portrait: return 13
        case .anamorphic: return 16
        case .dream: return 22
        case .prime: return 8
        case .mist: return 12
        case .swirl: return 15
        }
    }

    var detail: String {
        switch self {
        case .off: return "No added depth blur"
        case .classic: return "Muted colour, deeper contrast and soft edges"
        case .portrait: return "Warm skin tones and a soft vignette"
        case .anamorphic: return "Blue streaks on isolated lights and oval depth blur"
        case .dream: return "Diffused highlights and a luminous finish"
        case .prime: return "Crisp fine detail with gentle corner falloff"
        case .mist: return "Warm diffusion around bright light sources"
        case .swirl: return "Radial falloff with swirling background highlights on depth capture"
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

// One print pipeline for Photo, Portrait, normal-speed Video and their finders.
// Each curve has a gentle highlight shoulder and a neutral midpoint for skin.
enum FilmPrint: String, CaseIterable {
    case clean = "Clean", daylight = "Daylight", tungsten = "Tungsten"
    case amber = "Amber", coast = "Coast", silver = "Silver"

    var description: String {
        switch self {
        case .clean: return "Keep the original colours."
        case .daylight: return "Open midtones and warm sunlight."
        case .tungsten: return "Cool shadows and gentle indoor highlights."
        case .amber: return "Soft contrast and amber highlights."
        case .coast: return "Muted greens, cool shadows and soft whites."
        case .silver: return "Monochrome with deep blacks and fine midtones."
        }
    }

    struct Parameters {
        let points: [CGFloat]
        let saturation: Double
        let gain: SIMD3<Double>
        let offset: SIMD3<Double>
    }

    // One set of controls for the lower-cost Metal preview and the full render.
    func parameters(amount: Double) -> Parameters? {
        guard amount > 0 else { return nil }
        let points: [CGFloat]
        let saturation: Double
        let gain: SIMD3<Double>
        let offset: SIMD3<Double>
        switch self {
        case .daylight:
            points = [0.016, 0.262, 0.525, 0.773, 0.979]; saturation = 0.96
            gain = SIMD3(1.025, 1, 0.965); offset = SIMD3(0.001, 0, 0)
        case .tungsten:
            points = [0.024, 0.235, 0.497, 0.765, 0.964]; saturation = 0.89
            gain = SIMD3(1.01, 1.006, 0.981); offset = SIMD3(0, 0.002, 0.009)
        case .amber:
            points = [0.042, 0.268, 0.526, 0.761, 0.956]; saturation = 0.87
            gain = SIMD3(1.074, 0.996, 0.886); offset = SIMD3(0.003, 0.001, 0.002)
        case .coast:
            points = [0.017, 0.232, 0.502, 0.759, 0.966]; saturation = 0.81
            gain = SIMD3(1.027, 0.991, 0.967); offset = SIMD3(0, 0.009, 0.014)
        case .silver:
            points = [0.013, 0.208, 0.518, 0.811, 0.985]; saturation = 0
            gain = SIMD3(repeating: 1); offset = .zero
        case .clean: return nil
        }
        // Interpolate parameters instead of rendering two full images for a mix.
        let t = min(1, amount)
        let tones = points.indices.map { index -> CGFloat in
            let x = CGFloat(index) * 0.25
            return x + (points[index] - x) * CGFloat(t)
        }
        let neutral = SIMD3<Double>(repeating: 1)
        return Parameters(points: tones, saturation: 1 + (saturation - 1) * t,
                          gain: neutral + (gain - neutral) * t, offset: offset * t)
    }

    func render(_ input: CIImage, amount: Double) -> CIImage {
        guard let values = parameters(amount: amount) else { return input }
        func point(_ index: Int) -> CIVector {
            CIVector(x: CGFloat(index) * 0.25, y: values.points[index])
        }
        let curve = input.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": point(0), "inputPoint1": point(1), "inputPoint2": point(2),
            "inputPoint3": point(3), "inputPoint4": point(4)
        ]).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: values.saturation])
        guard self != .silver else { return curve }
        let g = values.gain
        let o = values.offset
        return curve.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(g.x), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: CGFloat(g.y), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(g.z), w: 0),
            "inputBiasVector": CIVector(x: CGFloat(o.x), y: CGFloat(o.y), z: CGFloat(o.z), w: 0)
        ])
    }
}

struct PhotoStyleAdjustment: Equatable {
    var print: FilmPrint = .clean
    var density = 1.0
    var cube: ColorCube?
    var mix: Double = 1
    var look: SurfaceLook = .standard
    var intensity: Double = 0.5
    var grain: Double = 0
    var highlights: Double = 0
    var vibrance: Double = 0
    var tone: Double = 0       // -100...100, shadow/highlight balance
    var color: Double = 0      // -100...100, warm/cool tint
    var palette: Double = 50   // 0...100, hue rotation (50 = neutral)

    static let neutral = PhotoStyleAdjustment()

    var isNeutral: Bool {
        (print == .clean || density == 0) && (cube == nil || mix == 0) && (look == .standard || intensity == 0) && grain == 0 && highlights == 0 && vibrance == 0 && abs(tone) < 0.5 && abs(color) < 0.5 && abs(palette - 50) < 0.5
    }
}

// Only the editor observes continuous adjustments. The camera view updates when the effect surface changes.
final class StyleSession: ObservableObject {
    @Published var value = PhotoStyleAdjustment()
    @Published var preset: CameraModel.PhotoStylePreset?
    @Published var generating = false
    var generation: Task<Void, Never>?

    func cancelGeneration() {
        generation?.cancel()
        generation = nil
        if generating { generating = false }
    }
}

enum FlareMode { case auto, tap, off }

enum PortraitLight: String, CaseIterable {
    case natural = "Natural", fill = "Soft fill", studio = "Studio", stage = "Low key"
    // Lift the subject through the midtones while pinning black and white.
    // The background can be shaped independently, even when blur is off.
    func subject(_ source: CIImage) -> CIImage {
        guard self != .natural else { return source }
        let lift: CGFloat = self == .fill ? 0.083 : (self == .studio ? 0.054 : 0.025)
        return source.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 0.25, y: 0.25 + lift * 0.88),
            "inputPoint2": CIVector(x: 0.5, y: 0.5 + lift),
            "inputPoint3": CIVector(x: 0.75, y: 0.75 + lift * 0.38),
            "inputPoint4": CIVector(x: 1, y: 1)
        ])
    }
    func background(_ source: CIImage) -> CIImage {
        guard self == .studio || self == .stage else { return source }
        return source.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: self == .studio ? -0.45 : -1.35])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: self == .studio ? 0.91 : 0.64])
    }
}

enum PortraitBlur: String, CaseIterable, Identifiable {
    case auto = "Auto", off = "Off", soft = "Soft", balanced = "Balanced", strong = "Strong"
    var id: Self { self }
    var help: String {
        switch self {
        case .auto: return "Adds blur on capture with Cinema or 50–105 mm digital crops."
        case .off: return "Keeps available depth for editing in Photos without adding blur."
        case .soft, .balanced, .strong: return "Applies background blur on capture when depth is available."
        }
    }

    func amount(zoom: CGFloat, cinema: Bool) -> CGFloat {
        switch self {
        case .auto: return cinema || zoom >= 1.8 ? 1 : 0
        case .off: return 0
        case .soft: return 0.36
        case .balanced: return 0.67
        case .strong: return 1
        }
    }
}

// Persist only overrides. New stages default to the normal camera behaviour.
enum CameraStage: String, CaseIterable {
    case tone, colour, palette, highlights, vibrance, lut, texture, grain
    case lens, streaks, depthBlur, denoise, editable
    case stylePreview, lensPreview, redraw, analysis, histogram, peaking, eyeTracking, fastShader, nativeFPS
    case pinch, tapFocus, shutterFlash, shutterHaptic, motion
}

struct CameraTests {
    private static let key = "campro.testOverrides.v1"
    var disabled = Set<CameraStage>()
    var paused = false
    var active: Bool { !paused && !disabled.isEmpty }

    static func load() -> Self {
        let names = UserDefaults.standard.stringArray(forKey: key) ?? []
        return Self(disabled: Set(names.compactMap { CameraStage(rawValue: $0) }),
                    paused: UserDefaults.standard.bool(forKey: key + ".paused"))
    }

    func save() {
        UserDefaults.standard.set(disabled.map { $0.rawValue }.sorted(), forKey: Self.key)
        UserDefaults.standard.set(paused, forKey: Self.key + ".paused")
    }

    func allows(_ stage: CameraStage) -> Bool { paused || !disabled.contains(stage) }

    func adjusted(_ original: PhotoStyleAdjustment) -> PhotoStyleAdjustment {
        guard active else { return original }
        var style = original
        if !allows(.tone) { style.tone = 0 }
        if !allows(.colour) { style.color = 0 }
        if !allows(.palette) { style.palette = 50 }
        if !allows(.highlights) { style.highlights = 0 }
        if !allows(.vibrance) { style.vibrance = 0 }
        if !allows(.lut) { style.cube = nil }
        if !allows(.texture) { style.look = .standard; style.print = .clean }
        if !allows(.grain) { style.grain = 0 }
        return style
    }
}

struct PreviewState {
    var quality: FinderQuality = .balanced
    var portrait = true
    var flareMode: FlareMode = .auto
    var flarePoint = CGPoint(x: 0.5, y: 0.5)
    var mirrored = false
    var style = PhotoStyleAdjustment()
    var styleRevision: UInt64 = 0
    var lens: CinematicLensEffect = .off
    var lensStrength = 0.75
    var zoom: CGFloat = 1
    var editing = false
    var live = false
    var comparing = false
    var hidden = false
    var peaking = false
    var meter = false
    var economy = false
    var eyes = true
    var manual = false
    var warnings = true
    var busy = false
    var switching = false
    var visible = false

    var fastShader = true
    var nativeFPS = true
    var redraw = true
    var cachesPortraitFrame: Bool {
        redraw && nativeFPS && !economy && portrait && visible && editing && !live && !switching && !busy && !hidden
    }

    var effects: Bool {
        !live && !comparing && (peaking || (!hidden && (!style.isNeutral || lens != .off)))
    }
}

final class CameraModel: NSObject, ObservableObject {
    private let previewLock = NSLock()
    @Published var tests = CameraTests.load() {
        didSet {
            tests.save()
            syncTests()
        }
    }

    private func syncTests() {
        let options = tests
        if !options.allows(.analysis) { portraitHint = nil }
        updatePreview { _ in previewOptions = options }
    }

    // Keep unmodified choices so pausing a test restores the look immediately.
    private var previewOptions = CameraTests()
    private var originalPreview = PreviewState()
    private var previewState = PreviewState()
    private func updatePreview(_ change: (inout PreviewState) -> Void) {
        let releaseFrame = previewLock.withLock {
            let wasEditing = previewState.cachesPortraitFrame
            change(&originalPreview)
            previewState = originalPreview
            let options = previewOptions
            if options.active {
                previewState.style = options.allows(.stylePreview) ? options.adjusted(originalPreview.style) : .neutral
                if !options.allows(.lens) || !options.allows(.lensPreview) { previewState.lens = .off }
                if !options.allows(.streaks) { previewState.flareMode = .off }
                if !options.allows(.analysis) { previewState.warnings = false }
                if !options.allows(.eyeTracking) { previewState.eyes = false }
                previewState.fastShader = options.allows(.fastShader)
                previewState.nativeFPS = options.allows(.nativeFPS)
                if !options.allows(.peaking) { previewState.peaking = false }
                if !options.allows(.histogram) { previewState.meter = false }
                previewState.redraw = options.allows(.redraw)
            }
            return wasEditing && !previewState.cachesPortraitFrame
        }
        if releaseFrame {
            guideQueue.async { [weak self] in self?.editingFrame = nil }
        }
    }

    func editingStyles(_ active: Bool) {
        updatePreview { $0.editing = active }
    }

    let session = AVCaptureSession()

    @Published private(set) var isConfigured = false
    @Published private(set) var isRunning = false {
        didSet { updatePreview { $0.visible = isRunning } }
    }
    @Published private(set) var isCapturing = false {
        didSet { updatePreview { $0.busy = isCapturing } }
    }
    @Published private(set) var zoomFactor: CGFloat = 1.0 {
        didSet { updatePreview { $0.zoom = zoomFactor } }
    }
    @Published private(set) var deviceZoomFactor: CGFloat = 1.0
    @Published private(set) var captureMode: CaptureMode = .portrait {
        didSet { updatePreview { $0.portrait = captureMode == .portrait } }
    }
    @Published private(set) var photoLens: PhotoLens = .wide
    @Published private(set) var photoFlashMode: PhotoFlashMode = .off
    @Published private(set) var photoAspectRatio: PhotoAspectRatio = .fourThree
    @Published private(set) var manualFocusAvailable = false
    @Published private(set) var manualControlsEnabled = false {
        didSet { updatePreview { $0.manual = manualControlsEnabled } }
    }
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
    @Published var portraitBlur: PortraitBlur = .auto
    @Published var portraitLight: PortraitLight = .natural
    @Published var keepOriginal = UserDefaults.standard.bool(forKey: "keepUneditedPhoto") {
        didSet { UserDefaults.standard.set(keepOriginal, forKey: "keepUneditedPhoto") }
    }
    private var activeLight: PortraitLight = .natural
    private var shotKeepOriginal = false
    private var pendingOriginal: Data?
    private var shotHasFocusSelection = false
    private var shotFocus = CGPoint(x: 0.5, y: 0.5)
    private var beforeLive: (style: PhotoStyleAdjustment, preset: PhotoStylePreset?, ratio: PhotoAspectRatio, zoom: CGFloat)?
    private func resumeStillLook() {
        guard let saved = beforeLive else { return }
        beforeLive = nil
        styleAdjustment = saved.style
        selectedPhotoStyle = saved.preset
        photoAspectRatio = saved.ratio
        setZoomFactor(saved.zoom)
    }
    @Published var finderQuality: FinderQuality = .balanced {
        didSet { updatePreview { $0.quality = finderQuality } }
    }
    let styles = StyleSession()
    private(set) var styleAdjustment: PhotoStyleAdjustment {
        get { styles.value }
        set {
            guard newValue != styles.value else { return }
            if tests.adjusted(newValue).isNeutral != tests.adjusted(styles.value).isNeutral { objectWillChange.send() }
            styles.value = newValue
            updatePreview {
                $0.style = newValue
                $0.styleRevision &+= 1
            }
            if captureMode == .portrait && tests.allows(.redraw) && tests.allows(.stylePreview) { refreshPortraitStyle() }
        }
    }
    private(set) var selectedPhotoStyle: PhotoStylePreset? {
        get { styles.preset }
        set { if styles.preset != newValue { styles.preset = newValue } }
    }
    @Published private(set) var cinematicLensEffect: CinematicLensEffect = .off {
        didSet { updatePreview { $0.lens = cinematicLensEffect } }
    }
    @Published var includeApplePhotoMetadata = true
    @Published var includeSemanticMattes = true
    @Published var includeDepthData = true
    @Published var includePortraitMatte = true

    @Published private(set) var autoPortrait = false
    private var autoPortraitInput = false
    @Published private(set) var livePhotosEnabled = false {
        didSet { updatePreview { $0.live = livePhotosEnabled } }
    }
    @Published private(set) var configuring = false {
        didSet { updatePreview { $0.switching = configuring } }
    }
    @Published var preferQuality = false
    @Published var lowLight = true
    private var shotLowLight = true
    private var shotISO: Float = 0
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
        let previousZoom = photoLens == .wide ? zoomFactor : 1
        configuring = true
        sessionQueue.async {
            let previous = (self.autoPortraitInput, self.liveRequested, self.lensRecipe)
            self.autoPortraitInput = auto
            self.liveRequested = live
            self.lensRecipe = effect
            do {
                try self.replaceCameraInput(for: .photo, lens: .wide)
                let available = self.photoOutput.isLivePhotoCaptureEnabled
                let zoom: CGFloat = live && available ? 1 : previousZoom
                self.softwareZoomFactor = zoom
                self.liveRequested = live && available
                DispatchQueue.main.async {
                    self.photoLens = .wide
                    self.zoomFactor = zoom
                    self.autoPortrait = auto
                    self.livePhotosEnabled = live && available
                    self.cinematicLensEffect = effect
                    if live && available {
                        self.beforeLive = (self.styleAdjustment, self.selectedPhotoStyle, self.photoAspectRatio, previousZoom)
                        self.photoAspectRatio = .fourThree
                        self.styles.cancelGeneration()
                        self.styleAdjustment = .neutral
                        self.selectedPhotoStyle = nil
                    } else { self.resumeStillLook() }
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
    private var bulkySavePending = false
    @Published private(set) var saveQueueFull = false
    private var liveMovie: URL?
    var liveFramingAvailable: Bool {
        liveSupported && captureMode == .photo && zoomFactor <= 1.01 && photoAspectRatio == .fourThree
            && styleAdjustment.isNeutral && cinematicLensEffect == .off
    }
    @Published var eyeFocusEnabled = true {
        didSet { updatePreview { $0.eyes = eyeFocusEnabled } }
    }
    @Published var portraitWarningsEnabled = true {
        didSet { updatePreview { $0.warnings = portraitWarningsEnabled } }
    }
    @Published private(set) var portraitHint: String?
    let effectDisplay = EffectDisplay()
    @Published var comparing = false {
        didSet { updatePreview { $0.comparing = comparing } }
    }
    @Published var economical = false {
        didSet { updatePreview { $0.economy = economical } }
    }
    var settingsVisible = false
    var movieVisible = false
    @Published var lensStrength = 0.75 {
        didSet { updatePreview { $0.lensStrength = lensStrength } }
    }
    @Published var flareMode: FlareMode = .auto {
        didSet { updatePreview { $0.flareMode = flareMode } }
    }
    @Published var flarePoint = CGPoint(x: 0.5, y: 0.5) {
        didSet { updatePreview { $0.flarePoint = flarePoint } }
    }
    private var shotFlareMode: FlareMode = .auto
    private var shotFlarePoint = CGPoint.zero
    private var shotTests = CameraTests()
    private var shotStrength = 0.75
    private var shotVertical = false
    private let visionQueue = DispatchQueue(label: "camera.faces", qos: .utility)
    private let analysisSlot = DispatchSemaphore(value: 1)
    @Published var hideGrade = false {
        didSet { updatePreview { $0.hidden = hideGrade } }
    }
    @Published var peaking = false {
        didSet { updatePreview { $0.peaking = peaking } }
    }
    @Published var meter = false {
        didSet { updatePreview { $0.meter = meter } }
    }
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
        previewLock.withLock { previewState.effects }
    }
    private let guideOutput = AVCaptureVideoDataOutput()
    private let guideQueue = DispatchQueue(label: "camera.portrait-guides", qos: .userInitiated)
    // Accessed only on guideQueue. Retain at most one camera buffer while the
    // Portrait editor is open, so a drag need not wait for the next exposure.
    private var editingFrame: CVPixelBuffer?
    private var refreshPending = false
    private var lastDraw = -Double.infinity
    private var renderedStyle: UInt64?
    private var lastAnalysis = -Double.infinity
    private var lastPreview = -Double.infinity
    private var lastEye: CGPoint?
    private var touchFocusUntil: TimeInterval = 0
    private var focusGeneration = 0
    private var held = false
    @Published private(set) var exposureHeld = false
    @Published private(set) var focusHeld = false

    let sessionQueue = DispatchQueue(label: "com.privateportrait.camera.session", qos: .userInitiated)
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
    private var activeBlur: PortraitBlur = .auto
    private var shotDepthEnabled = true
    private var activeCaptureStyle = PhotoStyleAdjustment()
    private var activeCinematicLensEffect: CinematicLensEffect = .off
    private var guideOrientation: AVCaptureVideoOrientation = .portrait
    private var activeVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var activeCameraPosition: AVCaptureDevice.Position = .back
    private(set) var mirrorFrontCamera = true
    private var orientationObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    override init() {
        super.init()
        syncTests()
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
                    guard let self, self.wantsCamera, !self.settingsVisible, !self.movieVisible else { return }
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
        guard !settingsVisible, !movieVisible else { return }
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
            self.releaseHold()
            guard self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func canSavePhotos() -> Bool {
        let permission = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            if permission == .notDetermined {
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] result in
                    DispatchQueue.main.async {
                        self?.statusMessage = result == .authorized || result == .limited
                            ? "Ready. Tap the shutter again." : "Allow Photos access in Settings to save."
                    }
                }
            } else {
                statusMessage = "Allow Photos access in Settings to save."
            }
            return false
        }
        return true
    }

    func capturePhoto() {
        guard isConfigured, isRunning, !isCapturing, !configuring, !saveQueueFull else { return }
        guard canSavePhotos() else { return }
        let options = tests
        isCapturing = true
        statusMessage = nil
        let requestedMode = captureMode
        let requestedAspectRatio = photoAspectRatio
        let requestedFlashMode = photoFlashMode
        let wantsDepth = includeDepthData
        let requestedBlur = portraitBlur
        let light = requestedMode == .portrait && wantsDepth ? portraitLight : .natural
        let keep = keepOriginal
        let requestedStyle = options.adjusted(styleAdjustment)
        let reduceNoise = lowLight && options.allows(.denoise)
        let strength = lensStrength
        let wantsRaw = rawEnabled
        let requestedCinematicEffect: CinematicLensEffect = options.allows(.lens) ? cinematicLensEffect : .off
        let flare = (options.allows(.streaks) ? flareMode : FlareMode.off, flarePoint)
        let styleMotion = styleLiveMotion && options.allows(.editable)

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
            self.pendingOriginal = nil
            self.shotKeepOriginal = keep && !self.liveRequested && !wantsRaw
            self.activeLight = light
            self.shotHasFocusSelection = self.held || CACurrentMediaTime() < self.touchFocusUntil
            if let device = self.videoInput?.device, device.isFocusPointOfInterestSupported {
                self.shotFocus = device.focusPointOfInterest
            } else { self.shotFocus = CGPoint(x: 0.5, y: 0.5) }
            self.pendingRaw = nil
            self.requestedRaw = wantsRaw && requestedMode == .photo && !self.liveRequested
                && !self.autoPortraitInput && self.lensRecipe == .off && self.activeCameraPosition == .back
            self.captureWarning = nil
            self.shotTests = options
            self.styleThisMovie = styleMotion
            self.applyVideoOrientation()
            self.activeCaptureZoomFactor = self.softwareZoomFactor
            self.activeCaptureMode = requestedMode
            self.activeCaptureAspectRatio = requestedAspectRatio
            self.activeCaptureFlashMode = requestedFlashMode
            self.activeBlur = wantsDepth ? requestedBlur : .off
            self.shotDepthEnabled = wantsDepth
            self.shotLowLight = reduceNoise
            self.shotISO = self.videoInput?.device.iso ?? 0
            self.activeCaptureStyle = requestedStyle
            self.activeCinematicLensEffect = requestedCinematicEffect
            self.shotStrength = strength
            (self.shotFlareMode, self.shotFlarePoint) = flare
            self.shotVertical = self.activeVideoOrientation == .portrait || self.activeVideoOrientation == .portraitUpsideDown

            self.captureSinglePhoto(
                includePortraitData: requestedMode == .portrait
                    || (self.autoPortraitInput && !self.liveRequested)
                    || requestedCinematicEffect != .off,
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
            let dimScene = shotLowLight && shotISO >= 400 && flashMode != .on
            settings.photoQualityPrioritization = (preferQuality || dimScene) && !liveRequested ? .quality : .balanced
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
            && shotDepthEnabled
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
                    self.softwareZoomFactor = min(
                        self.softwareZoomFactor,
                        self.maximumSoftwareZoomFactor(for: mode)
                    )
                }

                DispatchQueue.main.async {
                    self.captureMode = mode
                    self.zoomFactor = self.softwareZoomFactor
                    if mode == .portrait {
                        self.livePhotosEnabled = false
                        self.resumeStillLook()
                    }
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
        guard !livePhotosEnabled, !configuring, !isCapturing else { return }
        photoAspectRatio = ratio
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
            self.releaseHold()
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
            self.releaseHold()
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
        if captureMode == .portrait || (cinematicLensEffect != .off && effect != .off) {
            // Portrait already has the depth input. Keep zoom and avoid a session restart.
            if effect != .off {
                photoLens = .wide
                autoPortrait = false
            }
            cinematicLensEffect = effect
            sessionQueue.async {
                self.lensRecipe = effect
                if effect != .off { self.autoPortraitInput = false }
            }
        } else {
            selectPhotoPipeline(auto: false, live: false, effect: effect)
        }
    }

    func previewGrade(_ grade: Grade) {
        styles.generation?.cancel()
        if !styles.generating { styles.generating = true }
        styles.generation = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
            let cube = await Task.detached(priority: .userInitiated) { grade.cube() }.value
            guard !Task.isCancelled, let self else { return }
            self.setCube(cube)
        }
    }

    func setCube(_ cube: ColorCube?) {
        styles.cancelGeneration()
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
            self?.styles.cancelGeneration()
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
            adjusted.print = self.styleAdjustment.print
            adjusted.density = self.styleAdjustment.density
            adjusted.cube = self.styleAdjustment.cube
            adjusted.mix = self.styleAdjustment.mix
            adjusted.look = self.styleAdjustment.look
            adjusted.intensity = self.styleAdjustment.intensity
            adjusted.grain = self.styleAdjustment.grain
            adjusted.highlights = self.styleAdjustment.highlights
            adjusted.vibrance = self.styleAdjustment.vibrance
            self.styleAdjustment = adjusted
            self.selectedPhotoStyle = preset
        }
    }


    func setZoomFactor(_ requestedFactor: CGFloat) {
        guard !livePhotosEnabled else { return }
        let maximum = maximumSoftwareZoomFactor(for: captureMode)
        let desired = min(max(requestedFactor, 1.0), maximum)

        // Keep the crop software-based so the preview and saved image stay aligned.
        sessionQueue.async { [weak self] in
            guard let self, !self.liveRequested else { return }
            guard abs(self.softwareZoomFactor - desired) > 0.0001 else { return }
            self.softwareZoomFactor = desired
            DispatchQueue.main.async {
                self.zoomFactor = desired
            }
        }
    }

    // Hardware locks and delayed focus callbacks are serialized with camera changes.
    private func releaseHold() {
        focusGeneration += 1
        guard held else { return }
        if let d = videoInput?.device, (try? d.lockForConfiguration()) != nil {
            if d.focusMode == .locked && d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.exposureMode == .locked && d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.unlockForConfiguration()
        }
        held = false
        lastEye = nil
        DispatchQueue.main.async { self.exposureHeld = false; self.focusHeld = false }
    }

    func unlockMetering() { sessionQueue.async { self.releaseHold() } }

    private func settleFocus(_ device: AVCaptureDevice, ticket: Int, tries: Int) {
        sessionQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, ticket == self.focusGeneration, self.session.isRunning,
                  self.videoInput?.device === device, !self.captureInFlight else { return }
            if tries > 0 && (device.isAdjustingFocus || device.isAdjustingExposure) {
                self.settleFocus(device, ticket: ticket, tries: tries - 1)
                return
            }
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let focus = device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.locked)
                && device.isFocusModeSupported(.continuousAutoFocus)
            let exposure = device.exposureMode != .custom && device.isExposureModeSupported(.locked)
                && device.isExposureModeSupported(.continuousAutoExposure)
            if focus { device.focusMode = .locked }
            if exposure { device.exposureMode = .locked }
            self.held = exposure || focus
            DispatchQueue.main.async {
                self.exposureHeld = exposure
                self.focusHeld = focus
                if !exposure && !focus { self.statusMessage = "Lock unavailable on this lens" }
            }
        }
    }

    func focus(at devicePoint: CGPoint, hold: Bool = false) {
        if manualControlsEnabled { return }
        let point = CGPoint(
            x: min(max(devicePoint.x, 0), 1),
            y: min(max(devicePoint.y, 0), 1)
        )

        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning, !self.movieVisible,
                  let device = self.videoInput?.device else { return }
            self.releaseHold()
            self.lastEye = nil
            do {
                try device.lockForConfiguration()
                self.touchFocusUntil = CACurrentMediaTime() + 4
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = point
                    device.focusMode = .continuousAutoFocus
                }
                if device.exposureMode != .custom && device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
                if hold { self.settleFocus(device, ticket: self.focusGeneration, tries: 6) }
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

    func orientPreview(_ orientation: AVCaptureVideoOrientation) {
        sessionQueue.async {
            self.guideQueue.async { [weak self] in self?.editingFrame = nil }
            self.guideOrientation = orientation
            self.lastEye = nil
            if let connection = self.guideOutput.connection(with: .video), connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
        }
    }

    private func applyPhotoOutputMirroring() {
        updatePreview { $0.mirrored = activeCameraPosition == .front && mirrorFrontCamera }
        if let connection = guideOutput.connection(with: .video) {
            if connection.isVideoOrientationSupported { connection.videoOrientation = guideOrientation }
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
            guideOutput.automaticallyConfiguresOutputBufferDimensions = false
            guideOutput.deliversPreviewSizedOutputBuffers = true
            guideOutput.alwaysDiscardsLateVideoFrames = true
            guideOutput.setSampleBufferDelegate(self, queue: guideQueue)
        }
        if wantsLive && !photoOutput.isLivePhotoCaptureSupported {
            liveRequested = false
            DispatchQueue.main.async {
                self.livePhotosEnabled = false
                self.resumeStillLook()
            }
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
           (mode == .portrait || autoPortraitInput || lensRecipe != .off),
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
        releaseHold()
        let camera = try makeCamera(for: mode, lens: lens)
        if videoInput?.device.uniqueID == camera.uniqueID {
            if mode == .portrait {
                liveRequested = false
            }
            configurePhotoOutput(for: mode)
            return
        }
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
        videoInput = newInput
        if mode == .portrait {
            liveRequested = false
        }
        configurePhotoOutput(for: mode, withinExistingSessionConfiguration: true)
        session.commitConfiguration()
        if let old = oldInput?.device, old.exposureMode == .custom,
           old.isExposureModeSupported(.continuousAutoExposure), (try? old.lockForConfiguration()) != nil {
            old.exposureMode = .continuousAutoExposure
            old.unlockForConfiguration()
        }
        lastEye = nil
        DispatchQueue.main.async {
            self.manualControlsEnabled = false
            self.customExposure = false
            self.exposureBias = camera.exposureTargetBias
        }
    }

    private func saveToPhotos(data original: Data, safety: Data? = nil, motion: Data? = nil, liveFallback: Bool = false, queuedStill: Bool = false, warning: String? = nil, raw: Data? = nil) {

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
            // Preserve a native motion companion if adding the still style map fails.
            data = original
            styleWarning = "Photo saved. Editable Styles unavailable."
        }
        writeAsset(data, video: motion, styleWarning: warning ?? styleWarning, queuedStill: queuedStill, raw: raw, safety: safety)
    }

    private func writeAsset(_ data: Data, video: Data?, styleWarning: String?, queuedStill: Bool = false, raw: Data? = nil, safety: Data? = nil) {
        let latestThumbnail = makeLatestThumbnail(from: data)
        let complete: (String?, String?) -> Void = { identifier, message in
            self.sessionQueue.async {
                if queuedStill {
                    self.savesInProgress = max(0, self.savesInProgress - 1)
                    if self.savesInProgress == 0 { self.bulkySavePending = false }
                } else { self.captureInFlight = false }
                let blocked = self.bulkySavePending || self.savesInProgress >= 2
                DispatchQueue.main.async {
                    if queuedStill { self.saveQueueFull = blocked }
                    else { self.isCapturing = false }
                    if let identifier {
                        ShotIndex.add(identifier)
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
            var safetyID: String?
            PHPhotoLibrary.shared().performChanges({
                if let safety {
                    let backup = PHAssetCreationRequest.forAsset()
                    safetyID = backup.placeholderForCreatedAsset?.localIdentifier
                    backup.addResource(with: .photo, data: safety, options: nil)
                }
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
                if success, let safetyID { ShotIndex.add(safetyID) }
                if !success && safety != nil {
                    self.writeAsset(data, video: nil, styleWarning: "Saved edit only. Original could not be saved.", queuedStill: queuedStill)
                } else if !success, let raw {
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
            kCGImageSourceThumbnailMaxPixelSize: 768,
            kCGImageSourceShouldCacheImmediately: true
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

    // Keep the depth composite, lens, denoise and style in one lazy graph.
    // Only the final result needs a full-resolution CGImage.
    private func finishPhoto(_ image: CGImage, photo: AVCapturePhoto, crop: CGRect,
                             amount: CGFloat, denoise: Double) -> CGImage {
        let effect = activeCinematicLensEffect
        let raw = CIImage(cgImage: image)
        var source = raw
        if amount > 0 || activeLight != .natural {
            let radius: CGFloat
            if effect == .off {
                let side = min(raw.extent.width, raw.extent.height)
                radius = side * min(0.029, max(0.014, activeCaptureZoomFactor * 0.008)) * amount
            } else {
                let scale = min(1.5, max(raw.extent.width, raw.extent.height) / 2400)
                radius = CGFloat(effect.depthBlurRadius) * CGFloat(shotStrength) * scale * amount
            }
            if let separated = separatedBackground(raw, photo: photo, radius: radius, crop: crop) {
                source = separated
            } else {
                captureWarning = "No usable depth. Saved without portrait effects."
            }
        }
        if denoise > 0 {
            let clean = source.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.012 + 0.038 * denoise, "inputSharpness": 0.30
            ]).cropped(to: raw.extent)
            // Give shadows more noise reduction and protect well-lit detail.
            let luma = CIVector(x: -0.34, y: -1.14, z: -0.12, w: 0)
            let shadows = source.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": luma, "inputGVector": luma, "inputBVector": luma,
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)
            ]).applyingFilter("CIColorClamp")
            source = clean.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputMaskImageKey: shadows, kCIInputBackgroundImageKey: source
            ]).cropped(to: raw.extent)
        }
        let orientation = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? (shotVertical ? 6 : 1)
        let lights = effect == .anamorphic ? captureLights(raw, orientation: orientation) : []
        let result = gradedImage(source, lens: effect, strength: shotStrength, style: activeCaptureStyle,
                                 lights: lights, orientation: orientation)
        guard let rendered = ciContext.createCGImage(result, from: raw.extent) else {
            captureWarning = "Effects unavailable. Saved the original crop."
            return image
        }
        return rendered
    }

    func gradedImage(_ source: CIImage, lens: CinematicLensEffect, strength: Double,
                             style: PhotoStyleAdjustment, lights: [SIMD4<Float>], orientation: Int32) -> CIImage {
        var image = lensLook(source, effect: lens, strength: strength)
        if lens == .anamorphic && !lights.isEmpty {
            image = addStreaks(to: image, lights: lights, orientation: orientation, intensity: strength)
        }
        return styleImage(style, source: image)
    }

    private func captureLights(_ raw: CIImage, orientation: Int32) -> [SIMD4<Float>] {
        guard shotFlareMode != .off else { return [] }
        let upright = raw.oriented(forExifOrientation: orientation)
        let extent = upright.extent
        let lights: [SIMD4<Float>]
        if shotFlareMode == .tap {
            lights = [SIMD4(Float(shotFlarePoint.x), Float(1 - shotFlarePoint.y), 1, 0)]
        } else {
            let scale = 320 / max(extent.width, extent.height)
            let width = Int((extent.width * scale).rounded()), height = Int((extent.height * scale).rounded())
            var pixels = [UInt8](repeating: 0, count: width * height)
            let source = upright.clampedToExtent().applyingFilter("CILanczosScaleTransform",
                parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
            pixels.withUnsafeMutableBytes { data in
                ciContext.render(source, toBitmap: data.baseAddress!, rowBytes: width,
                                 bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                 format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
            }
            lights = PointLights.find(width: width, height: height) { x, y in pixels[y * width + x] }
        }
        return lights
    }

    private func addStreaks(to input: CIImage, lights: [SIMD4<Float>], orientation: Int32,
                            intensity: Double) -> CIImage {
        let extent = input.oriented(forExifOrientation: orientation).extent
        let toSensor = input.orientationTransform(forExifOrientation: orientation).inverted()
        var image = input
        for light in lights {
            let strength = CGFloat(light.z) * CGFloat(intensity)
            // A narrow blue core inside a much fainter, shorter halo.
            for (length, thickness, gain) in [(0.36, 0.0019, 0.78), (0.21, 0.008, 0.16)] {
                let power = strength * gain
                let params: [String: Any] = [
                    "inputCenter": CIVector(x: 0, y: 0), "inputRadius0": 0, "inputRadius1": 1000,
                    "inputColor0": CIColor(red: 0.035 * power, green: 0.25 * power, blue: 0.92 * power, alpha: 1),
                    "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
                ]
                guard let glow = CIFilter(name: "CIRadialGradient", parameters: params)?.outputImage else { continue }
                let placement = CGAffineTransform(a: extent.width * length / 1000, b: 0, c: 0,
                    d: max(1.0, extent.width * thickness) / 1000,
                    tx: CGFloat(light.x) * extent.width, ty: CGFloat(light.y) * extent.height)
                let streak = glow.transformed(by: placement.concatenating(toSensor)).cropped(to: input.extent)
                image = streak.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: image])
            }
        }
        return image.cropped(to: input.extent)
    }

    // Shared optical treatment. Full resolution capture also composites the depth mask.
    private func lensLook(_ input: CIImage, effect: CinematicLensEffect, strength: Double) -> CIImage {
        let bounds = input.extent
        let size = min(bounds.width, bounds.height)
        guard strength > 0 else { return input }
        let result: CIImage
        switch effect {
        case .off: return input
        case .prime:
            result = input.clampedToExtent()
                .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: max(0.7, size / 1050), kCIInputIntensityKey: 0.39])
                .cropped(to: bounds)
                .applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.72, kCIInputRadiusKey: 1.4])
        case .swirl:
            result = input.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.45, kCIInputRadiusKey: 1.25])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.89])
        case .mist:
            let scale = min(1, 400 / max(bounds.width, bounds.height))
            let down = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let glow = down.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0, kCIInputContrastKey: 2.6, kCIInputBrightnessKey: -0.5
            ]).applyingFilter("CIColorClamp").clampedToExtent().applyingGaussianBlur(sigma: 7)
                .cropped(to: down.extent)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.31, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.19, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.12, w: 0)
                ]).transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            result = glow.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: input])
        case .classic:
            result = input.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.065, kCIInputSaturationKey: 0.87
            ]).applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.5, kCIInputRadiusKey: 1.5])
        case .portrait:
            result = input.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 5820, y: 2)
            ]).applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.8, kCIInputRadiusKey: 1.3])
        case .dream:
            // Diffuse only highlights and leave texture in the midtones intact.
            let scale = min(1, 512 / max(bounds.width, bounds.height))
            let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let bloom = small.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 2.0, kCIInputBrightnessKey: -0.34,
                kCIInputSaturationKey: 0.72
            ]).applyingFilter("CIColorClamp").clampedToExtent()
                .applyingGaussianBlur(sigma: max(1, size * scale / 34))
                .cropped(to: small.extent)
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -1.88])
                .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            result = bloom.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: input])
        case .anamorphic:
            // Cool toe, neutral whites and a soft edge roll-off remain even in diffuse light.
            result = input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.86])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1.02, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.99, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.96, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0.004, z: 0.012, w: 0)
                ]).applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.87, kCIInputRadiusKey: 1.3])
        }
        if strength >= 1 { return result.cropped(to: bounds) }
        return input.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: result.cropped(to: bounds), kCIInputTimeKey: strength
        ]).cropped(to: bounds)
    }

    // An empty matte must not turn the entire photograph into a blur. Check
    // coverage in the saved crop, then fall back to measured depth if needed.
    private func validMatte(_ buffer: CVPixelBuffer, crop: CGRect) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8 else { return true }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0 else { return false }
        // Respect an explicit focus choice on a pet or object. An unrelated
        // person's matte should not keep the wrong part of the photo sharp.
        if shotHasFocusSelection, crop.contains(shotFocus) {
            let cx = min(width - 1, max(0, Int(shotFocus.x * CGFloat(width))))
            let cy = min(height - 1, max(0, Int(shotFocus.y * CGFloat(height))))
            let radius = max(2, min(width, height) / 60)
            var occupied = false
            for y in stride(from: max(0, cy - radius), through: min(height - 1, cy + radius), by: 2) {
                for x in stride(from: max(0, cx - radius), through: min(width - 1, cx + radius), by: 2) {
                    if base[y * row + x] > 90 { occupied = true; break }
                }
                if occupied { break }
            }
            if !occupied { return false }
        }
        var hits = 0
        for j in 0..<48 {
            let y = min(height-1, Int((crop.minY + crop.height * (CGFloat(j) + 0.5) / 48) * CGFloat(height)))
            for i in 0..<48 {
                let x = min(width-1, Int((crop.minX + crop.width * (CGFloat(i) + 0.5) / 48) * CGFloat(width)))
                if base[y*row+x] > 160 {
                    hits += 1
                    if hits >= 12 { return true }
                }
            }
        }
        return false
    }

    private func separatedBackground(_ input: CIImage, photo: AVCapturePhoto, radius: CGFloat, crop: CGRect) -> CIImage? {
        let mask: CIImage
        if let matte = photo.portraitEffectsMatte, validMatte(matte.mattingImage, crop: crop) {
            mask = depthImage(matching: input, from: matte.mattingImage, crop: crop)
        } else if let depth = photo.depthData {
            let map = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
            var samples: [Float] = []
            let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
            if let base = CVPixelBufferGetBaseAddress(map) {
                let point = crop.contains(shotFocus) ? shotFocus : CGPoint(x: 0.5, y: 0.5)
                let window: CGFloat = shotHasFocusSelection ? 32 : 12
                let dx = max(2, Int(CGFloat(width) * crop.width / window))
                let dy = max(2, Int(CGFloat(height) * crop.height / window))
                let cx = Int(CGFloat(width) * point.x), cy = Int(CGFloat(height) * point.y)
                for y in stride(from: max(0, cy - dy), to: min(height, cy + dy), by: 2) {
                    let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to: Float.self)
                    for x in stride(from: max(0, cx - dx), to: min(width, cx + dx), by: 2) where row[x].isFinite && row[x] > 0.0001 {
                        samples.append(row[x])
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(map, .readOnly)
            guard samples.count >= 4 else { return nil }
            samples.sort()
            let index = shotHasFocusSelection ? samples.count / 2 : samples.count * 2 / 3
            let gain = 6 / CGFloat(samples[index])
            let channel = CIVector(x: gain, y: 0, z: 0, w: 0)
            mask = depthImage(matching: input, from: map, crop: crop).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": channel, "inputGVector": channel, "inputBVector": channel,
                "inputBiasVector": CIVector(x: -5, y: -5, z: -5, w: 0)
            ]).applyingFilter("CIColorClamp").clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: input.extent)
        } else { return nil }
        // Grow foreground protection slightly before feathering the silhouette.
        let feather = max(0.65, min(2.2, radius * 0.075))
        let edge = mask.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: feather])
            .applyingGaussianBlur(sigma: feather).cropped(to: input.extent)
        let subject = activeLight.subject(input)
        if radius < 0.1 {
            return subject.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputMaskImageKey: edge, kCIInputBackgroundImageKey: activeLight.background(input)
            ]).cropped(to: input.extent)
        }
        let oval = activeCinematicLensEffect == .anamorphic
        let upright = shotVertical && input.extent.width > input.extent.height
        let squeeze = CGAffineTransform(scaleX: oval && upright ? 0.52 : 1, y: oval && !upright ? 0.52 : 1)
        let cinema = activeCinematicLensEffect != .off
        let limit: CGFloat = cinema ? 1280 : 960
        let scale = min(1, limit / max(input.extent.width, input.extent.height))
        let transform = squeeze.scaledBy(x: scale, y: scale)
        let reduced = input.transformed(by: transform)
        // Blur only the visible background. Normalizing premultiplied colour
        // prevents a bright shirt or skin tone bleeding out into dark scenery.
        let smallEdge = edge.transformed(by: transform)
        let outside = CIImage(color: .clear).cropped(to: reduced.extent)
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: reduced, kCIInputMaskImageKey: smallEdge])
        let weighted = outside.clampedToExtent().applyingFilter("CIDiscBlur", parameters: [
            kCIInputRadiusKey: max(0.5, radius * scale * (cinema ? 1.26 : 1))
        ]).cropped(to: reduced.extent)
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 8)
        let confidence = weighted.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": alpha, "inputGVector": alpha, "inputBVector": alpha,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ]).applyingFilter("CIColorClamp")
        // CIColorMatrix operates on straight colour. Replacing alpha here
        // preserves the hue and luminance of partially covered pixels.
        let normalized = weighted.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
        var defocus = normalized.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: reduced, kCIInputMaskImageKey: confidence
        ]).cropped(to: reduced.extent)
        if activeCinematicLensEffect == .swirl {
            let bounds = reduced.extent
            defocus = defocus.clampedToExtent().applyingFilter("CITwirlDistortion", parameters: [
                kCIInputCenterKey: CIVector(x: bounds.midX, y: bounds.midY),
                kCIInputRadiusKey: max(bounds.width, bounds.height) * 0.65,
                kCIInputAngleKey: 0.09 * shotStrength
            ]).cropped(to: bounds)
        }
        let background = defocus.transformed(by: transform.inverted())
        let result = subject.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputMaskImageKey: edge, kCIInputBackgroundImageKey: activeLight.background(background)
        ])
        return result.cropped(to: input.extent)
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

        if adjustment.highlights > 0 {
            let amount = adjustment.highlights
            output = output.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0.25, y: 0.25),
                "inputPoint2": CIVector(x: 0.5, y: 0.5 - 0.025 * amount),
                "inputPoint3": CIVector(x: 0.75, y: 0.75 - 0.09 * amount),
                "inputPoint4": CIVector(x: 1, y: 1 - 0.18 * amount)
            ])
        }
        if adjustment.vibrance != 0 && adjustment.palette != 0 {
            output = output.applyingFilter("CIVibrance", parameters: ["inputAmount": adjustment.vibrance])
        }
        if let cube = adjustment.cube { output = cube.apply(to: output, amount: adjustment.mix) }
        let bounds = output.extent
        let strength = adjustment.intensity
        switch adjustment.look {
        case .standard: break
        case .soft:
            output = output.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": strength * 0.09, "inputSharpness": 0.15
            ])
        case .glow:
            output = output.clampedToExtent().applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: max(bounds.width, bounds.height) / 90, kCIInputIntensityKey: strength]).cropped(to: bounds)
        case .film:
            output = output.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + strength * 0.22, kCIInputSaturationKey: 1 - strength * 0.28])
        }
        output = adjustment.print.render(output, amount: adjustment.density)
        if adjustment.grain > 0, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let amount = CGFloat(adjustment.grain * 0.18)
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

    private func processedStill(_ photo: AVCapturePhoto) -> Data? {
        let factor = activeCaptureZoomFactor
        let portrait = activeCaptureMode == .portrait
        let aspectRatio = activeCaptureAspectRatio
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? Double(shotISO)
        let denoise = shotLowLight && activeCaptureStyle.look != .soft ? min(1, max(0, (iso - 500) / 1500)) : 0
        let cinema = activeCinematicLensEffect != .off
        let blur = portrait ? activeBlur.amount(zoom: factor, cinema: cinema) : (cinema && shotDepthEnabled ? CGFloat(1) : 0)
        let amount: CGFloat = shotTests.allows(.depthBlur) ? blur : 0
        guard amount > 0 || activeLight != .natural || denoise > 0 || factor > 1.01 || aspectRatio != .fourThree || !activeCaptureStyle.isNeutral || activeCinematicLensEffect != .off else {
            return photo.fileDataRepresentation()
        }
        guard let primaryImage = photo.cgImageRepresentation() else {
            captureWarning = "Saved original without effects"
            return photo.fileDataRepresentation()
        }

        let sourceAspectRatio = CGFloat(primaryImage.width) / CGFloat(primaryImage.height)
        let targetAspectRatio = sourceAspectRatio >= 1 ? aspectRatio.value : 1 / aspectRatio.value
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

        guard let croppedImage = primaryImage.cropping(to: cropRect) else {
            captureWarning = "Saved original without crop"
            return photo.fileDataRepresentation()
        }
        let styledImage: CGImage
        if amount == 0 && activeLight == .natural && !cinema && activeCaptureStyle.isNeutral && denoise == 0 {
            styledImage = croppedImage
        } else {
            styledImage = finishPhoto(croppedImage, photo: photo, crop: normalizedCrop, amount: amount, denoise: denoise)
        }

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
            captureWarning = "Saved original without crop or effects"
            return photo.fileDataRepresentation()
        }
        if shotKeepOriginal {
            pendingOriginal = photo.fileDataRepresentation()
            if pendingOriginal == nil { captureWarning = "Saved edit only. Original unavailable." }
        }
        return croppedData
    }

    private func depthImage(matching image: CIImage, from pixelBuffer: CVPixelBuffer, crop: CGRect) -> CIImage {
        let source = CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: NSNull()])
        guard source.extent.width > 0, source.extent.height > 0 else { return source }
        let width = image.extent.width / crop.width
        let height = image.extent.height / crop.height
        return source
            .transformed(by: CGAffineTransform(scaleX: width / source.extent.width, y: height / source.extent.height))
            .transformed(by: CGAffineTransform(translationX: -crop.minX * width, y: -crop.minY * height))
            .cropped(to: image.extent)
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
        guard let data = autoreleasepool(invoking: { processedStill(photo) }) else {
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
                        if styleThisMovie {
                            saveToPhotos(data: still, liveFallback: true)
                        } else {
                            writeAsset(still, video: nil, styleWarning: "Motion unavailable. Still saved.")
                        }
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
        let safety = pendingOriginal
        pendingOriginal = nil
        let addStyles = shotTests.allows(.editable)
        let warning = requestedRaw && raw == nil ? "DNG unavailable. Saved processed photo." : captureWarning
        sessionQueue.async {
            self.savesInProgress += 1
            self.captureInFlight = false
            self.bulkySavePending = self.bulkySavePending || raw != nil || safety != nil
            let full = self.bulkySavePending || self.savesInProgress >= 2
            DispatchQueue.main.async {
                self.saveQueueFull = full
                self.isCapturing = false
            }
            self.saveQueue.async {
                autoreleasepool {
                    if addStyles {
                        self.saveToPhotos(data: original, safety: safety, queuedStill: true, warning: warning, raw: raw)
                    } else {
                        self.writeAsset(original, video: nil, styleWarning: warning, queuedStill: true, raw: raw, safety: safety)
                    }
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
        let state = previewLock.withLock { previewState }
        guard state.visible, !state.switching, !state.live else { return }
        let eyes = state.eyes && !state.manual
        let warnings = state.warnings
        guard state.effects || state.meter || warnings || eyes || state.cachesPortraitFrame else { return }
        let now = CACurrentMediaTime()
        let thermal = ProcessInfo.processInfo.thermalState
        let hot = thermal == .serious || thermal == .critical
        let constrained = state.economy || hot || ProcessInfo.processInfo.isLowPowerModeEnabled
        if state.cachesPortraitFrame && !constrained { editingFrame = buffer }
        else if editingFrame != nil { editingFrame = nil }
        let interval = hot ? 1.0 / 10 : (constrained || state.busy || !state.nativeFPS ? 1.0 / 15 : 1.0 / 30)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let tick = timestamp.isFinite ? timestamp : now
        if state.meter && !state.busy && !hot && !state.editing && now - lastMeter > (constrained ? 0.6 : 0.2) {
            lastMeter = now
            measure(buffer)
        }
        // Do not discard a second Portrait frame when the depth camera cadence
        // fluctuates around 30 Hz. The renderer already bounds work in flight.
        let nativeCadence = state.nativeFPS && state.portrait && !constrained && !state.busy && state.quality != .detail
        if state.effects && (nativeCadence || tick < lastPreview || tick - lastPreview >= interval - 0.002) {
            if drawEffects(buffer, state: state) { lastPreview = tick }
        }
        guard !state.busy, !state.editing, !hot, eyes || warnings,
              now - lastAnalysis >= (constrained || (state.portrait && state.effects) ? 1.5 : (state.effects ? 0.9 : 0.5)),
              analysisSlot.wait(timeout: .now()) == .success else { return }
        lastAnalysis = now
        visionQueue.async { [self] in
            defer { analysisSlot.signal() }
            autoreleasepool {
                analyze(buffer, output: output, eyes: eyes, warnings: warnings, portrait: state.portrait,
                        downsample: state.portrait && state.effects)
            }
        }
    }

    private func refreshPortraitStyle() {
        guideQueue.async { [weak self] in
            guard let self, self.editingFrame != nil, !self.refreshPending else { return }
            let current = self.previewLock.withLock { self.previewState }
            guard current.cachesPortraitFrame, current.styleRevision != self.renderedStyle else { return }
            self.refreshPending = true
            let quality = current.quality
            let fps: Double = quality == .smooth ? 60 : (quality == .detail ? 30 : 45)
            let delay = max(0, 1 / fps - (CACurrentMediaTime() - self.lastDraw))
            self.guideQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.refreshPending = false
                let state = self.previewLock.withLock { self.previewState }
                // The next camera frame may have already rendered this change.
                guard state.cachesPortraitFrame, state.effects, state.styleRevision != self.renderedStyle,
                      let frame = self.editingFrame, CACurrentMediaTime() - self.lastDraw >= 0.014,
                      !ProcessInfo.processInfo.isLowPowerModeEnabled,
                      ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
                self.drawEffects(frame, state: state)
            }
        }
    }

    @discardableResult private func drawEffects(_ buffer: CVPixelBuffer, state: PreviewState) -> Bool {
        let accepted = effectDisplay.draw(buffer: buffer, state: state) { [self] small, points in
            // The guide buffer is already oriented. Its luma rows start at the top,
            // while Core Image places the origin at the lower left.
            let lights = points.map { SIMD4<Float>($0.x, 1 - $0.y, $0.z, 0) }
            var result = state.hidden ? small : gradedImage(small, lens: state.lens, strength: state.lensStrength,
                                                           style: state.style, lights: lights, orientation: 1)
            if state.peaking {
                let edges = small.applyingFilter("CIEdges", parameters: ["inputIntensity": 3.0])
                    .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputContrast": 4])
                result = edges.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: result]).cropped(to: small.extent)
            }
            return result
        }
        if accepted {
            lastDraw = CACurrentMediaTime()
            renderedStyle = state.styleRevision
        }
        return accepted
    }

    private func analyze(_ buffer: CVPixelBuffer, output: AVCaptureOutput, eyes: Bool, warnings: Bool, portrait: Bool, downsample: Bool) {
        let request: VNImageBasedRequest = eyes ? VNDetectFaceLandmarksRequest() : VNDetectFaceRectanglesRequest()
        let handler: VNImageRequestHandler
        if downsample {
            let source = CIImage(cvPixelBuffer: buffer)
            let scale = min(1, 480 / max(source.extent.width, source.extent.height))
            let reduced = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            handler = VNImageRequestHandler(ciImage: reduced, orientation: .up, options: [:])
        } else {
            handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
        }
        try? handler.perform([request])
        let face = (request.results as? [VNFaceObservation])?.max { $0.boundingBox.width < $1.boundingBox.width }
        var hint: String?
        if let face {
            let box = face.boundingBox
            let topDown = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            if warnings && clippedFace(in: buffer, region: topDown) {
                hint = "Face highlights clipping"
            } else if warnings && portrait && box.width > 0.64 {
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
                    guard self.session.isRunning, !self.movieVisible, !self.settingsVisible,
                          self.previewLock.withLock({ self.previewState.eyes }), self.eyeFocusEnabled, !self.manualControlsEnabled, !self.captureInFlight,
                          !self.held, CACurrentMediaTime() > self.touchFocusUntil,
                          let device = self.videoInput?.device,
                          !device.isAdjustingFocus, device.isFocusPointOfInterestSupported,
                          device.isFocusModeSupported(.continuousAutoFocus),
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
            if self.tests.allows(.analysis), self.portraitHint != message { self.portraitHint = message }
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
