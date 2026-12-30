import CoreMotion
import Combine
import AVFoundation
import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var settings: CamProSettings

    @AppStorage("dualCropGuides") private var dualCropGuides = false
    @State private var focusPoint: CGPoint?
    @State private var focusAnimationID = UUID()
    @State private var showSettings = false
    @State private var galleryOpen = false
    @State private var film: MovieCamera?
    private var showMovie: Bool { film != nil }
    @State private var isMenuOpen = false
    @State private var activeMenuItem: CameraMenuItem?
    @State private var showCaptureFeedback = false
    @AppStorage("cameraMinimal") private var minimal = true
    @Environment(\.verticalSizeClass) private var heightClass
    private var landscape: Bool { heightClass == .compact }
    private var insetControls: Bool { wide && !landscape }
    private var panelOpen: Bool { isMenuOpen || activeMenuItem != nil }
    private var displayOrientation: AVCaptureVideoOrientation {
        guard landscape else { return .portrait }
        return camera.videoOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
    }
    private var wide: Bool { camera.photoAspectRatio != .fourThree && !editing }
    private var previewLimit: CGFloat {
        if thermal == .serious || thermal == .critical { return 352 }
        if economical || systemLimited { return 448 }
        return quality.pixels(portrait: camera.captureMode == .portrait)
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var accent: Color { .white }
    private var editing: Bool { activeMenuItem == .style }

    @AppStorage("horizonGuide") private var horizon = false
    @AppStorage("primeBar") private var primes = true
    @State private var loupe = false
    @State private var interval = 0
    @State private var sequenceCount = 5
    @State private var seriesLeft = 0
    @State private var timerSeconds = 0
    @State private var remaining = 0
    @State private var countdown: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("finderQuality") private var quality: FinderQuality = .balanced
    @State private var systemLimited = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @AppStorage("economicalPreview") private var economical = false
    @State private var displayedCaptureMode: CaptureMode = .portrait
    @Namespace private var modeSelectionNamespace

    private var zoomPresets: [CGFloat] {
        if camera.isUsingFrontCamera {
            return camera.captureMode == .photo ? [1.0, 2.0] : [1.0, 1.5]
        }
        return camera.captureMode == .photo ? [1.0, 2.0, 3.0, 4.0, 5.0] : [1, 50.0/26, 70.0/26, 85.0/26, 105.0/26]
    }

    private func formattedZoom(_ rawFactor: CGFloat) -> String {
        let displayedZoom = (!camera.isUsingFrontCamera && camera.captureMode == .photo && camera.photoLens == .ultraWide)
            ? rawFactor * 0.5
            : rawFactor
        let isWholeNumber = abs(displayedZoom.rounded() - displayedZoom) < 0.01
        return isWholeNumber
            ? String(format: "%.0f×", displayedZoom)
            : String(format: "%.1f×", displayedZoom)
    }

    private var zoomTitle: String {
        if camera.captureMode == .portrait && !camera.isUsingFrontCamera {
            return "\(Int((camera.zoomFactor * 26).rounded()))mm"
        }
        return formattedZoom(camera.zoomFactor)
    }

    private func ratioTitle(_ ratio: PhotoAspectRatio) -> String {
        landscape && ratio == .sixteenNine ? "16:9" : ratio.title
    }

    private var previewLayoutKey: String {
        "\(camera.captureMode.rawValue)-\(camera.photoAspectRatio.rawValue)"
    }

    private var visibleMenuItems: [CameraMenuItem] {
        if camera.livePhotosEnabled { return [.flash, .settings] }
        if camera.captureMode == .portrait {
            return [.zoom, .aspectRatio, .flash, .exposure, .style, .cinematic, .settings]
        }
        if camera.isUsingFrontCamera {
            return camera.customExposure ? [.aspectRatio, .exposure, .style, .cinematic, .settings]
                : [.aspectRatio, .flash, .exposure, .style, .cinematic, .settings]
        }
        var items: [CameraMenuItem] = []
        if isFocusSupported {
            items.append(.focus)
        }
        // Cinematic Lens is intentionally its own item, alongside rather than
        // inside the Photographic Styles control.
        items += [.lens, .aspectRatio, .flash, .exposure, .style, .cinematic, .settings]
        if camera.customExposure { items.removeAll { $0 == .flash } }
        if camera.autoPortrait || camera.cinematicLensEffect != .off { items.removeAll { $0 == .lens } }
        return items
    }

    private var isFocusSupported: Bool {
        !camera.isUsingFrontCamera && camera.captureMode == .photo && camera.photoLens == .wide
            && camera.manualFocusAvailable
    }

    private var topControls: some View {
        CameraGlassGroup { toolbar }
            .frame(height: 48)
            .padding(.horizontal, 10)
            .disabled(!camera.isRunning || camera.configuring || camera.isCapturing || remaining > 0)
    }

    private var cameraLayout: AnyLayout {
        landscape ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 8))
    }

    private var stillCamera: some View {
        cameraLayout {
            if !wide && !landscape { topControls }
            previewSurface
                .overlay {
                    if remaining > 0 {
                        Text(interval > 0 ? "\(remaining)s · \(seriesLeft) left" : "\(remaining)").font(.system(size: interval > 0 ? 22 : 66, weight: .medium, design: .rounded))
                            .monospacedDigit().contentTransition(.numericText(countsDown: true))
                            .shadow(radius: 8).allowsHitTesting(false)
                    }
                }
                .overlay {
                    if isMenuOpen || (!editing && activeMenuItem != nil) {
                        Color.black.opacity(0.08).contentShape(Rectangle()).onTapGesture { dismissMenu() }
                    }
                }
                .overlay(alignment: landscape ? .trailing : .bottom) {
                    if isMenuOpen {
                        controlMenu.padding(.bottom, insetControls ? 96 : 0).transition(.scale(scale: 0.94, anchor: .bottom))
                    } else if activeMenuItem != nil && !editing {
                        activeControlDetail
                            .padding(.bottom, insetControls ? 96 : 0)
                            .padding(.trailing, landscape ? 8 : 0)
                            .transition(.move(edge: landscape ? .trailing : .bottom).combined(with: .opacity))
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .spring(duration: 0.25, bounce: 0.08), value: activeMenuItem)
                .animation(reduceMotion ? nil : .spring(duration: 0.25, bounce: 0.08), value: isMenuOpen)
                .overlay(alignment: .top) {
                    if (wide && !landscape) || (landscape && !panelOpen) {
                        topControls.padding(.top, 6)
                    }
                }
                .overlay(alignment: .bottom) {
                    if insetControls {
                        captureRow
                    } else if landscape && !panelOpen {
                        modePicker.padding(.bottom, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 12)
                            .disabled(camera.configuring || camera.isCapturing || remaining > 0)
                    }
                }
            bottomControlSystem
                .zIndex(2)
                .fixedSize(horizontal: landscape, vertical: !landscape)
                .disabled(!camera.isRunning || camera.configuring || camera.isCapturing)
        }
        .padding(.vertical, 4)
    }

    var body: some View {
        ZStack {
            if let film {
                MovieView(camera: camera, movie: film, picker: modePicker)
            } else {
                stillCamera
            }
        }
        .onChange(of: displayOrientation, initial: true) { _, orientation in
            focusPoint = nil
            camera.orientPreview(orientation)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(accent)
        .transaction { if reduceMotion || !camera.tests.allows(.motion) { $0.animation = nil; $0.disablesAnimations = true } }
        .overlay {
            if camera.permissionDenied {
                permissionCard
            } else if (camera.isConfigured || camera.statusMessage == "Camera setup failed") && !camera.isRunning && !showSettings && !galleryOpen && !showMovie && scenePhase == .active {
                Button { camera.start() } label: {
                    Label("Resume camera", systemImage: "arrow.clockwise").padding()
                }.camProGlass(Capsule())
            }
        }
        .overlay { captureFeedbackOverlay }
        .cameraTick(camera.cinematicLensEffect)
        .cameraTick(camera.photoFlashMode)
        .cameraTick(camera.portraitLight)
        .cameraTick(camera.portraitBlur)
        .cameraTick(camera.isUsingFrontCamera)
        .cameraTick(camera.livePhotosEnabled)
        .cameraTick(camera.rawEnabled)
        .cameraTick(isMenuOpen)
        .cameraTick(activeMenuItem)
        .cameraTick(galleryOpen)
        .cameraTick(showMovie)
        .cameraTick(focusAnimationID)
        .cameraTick(camera.photoAspectRatio)
        .onChange(of: camera.isRunning) { _, running in if !running { cancelTimer() } }
        .overlay(alignment: .top) {
            if let message = camera.statusMessage, !camera.permissionDenied, !showMovie {
                Button { camera.statusMessage = nil } label: {
                    Text(message).font(.caption.weight(.medium)).padding(12).camProGlass(Capsule())
                }.padding(.top, 58)
            }
        }
         .onChange(of: camera.isCapturing) { _, active in
            if active && camera.tests.allows(.shutterHaptic) && !camera.livePhotosEnabled { CamTouch.play(.tap) }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: editing)
        .onChange(of: quality, initial: true) { _, value in camera.finderQuality = value }
        .onChange(of: previewLayoutKey) { _, _ in focusPoint = nil }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            systemLimited = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onChange(of: economical, initial: true) { _, value in camera.economical = value }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                cancelTimer()
                camera.comparing = false
                loupe = false
                focusPoint = nil
            } else if !showSettings && !galleryOpen && !showMovie && !camera.isRunning {
                camera.start()
            }
        }
        .onChange(of: showSettings) { _, shown in
            camera.settingsVisible = shown
            if shown { cancelTimer(); camera.stop() } else if scenePhase == .active { camera.start() }
        }
        .task {
            camera.includeApplePhotoMetadata = settings.includeApplePhotoMetadata
            camera.includeDepthData = settings.includeDepthData
            camera.includePortraitMatte = settings.includePortraitMatte
            camera.includeSemanticMattes = settings.includeSemanticMattes
            camera.setFrontCameraMirroring(settings.mirrorFrontCamera)
            camera.start()
        }
        .onChange(of: settings.mirrorFrontCamera) { enabled in
            camera.setFrontCameraMirroring(enabled)
        }
        .onChange(of: camera.isUsingFrontCamera) { _, _ in focusPoint = nil }
        .onChange(of: camera.captureMode) { mode in
            dismissMenu()
            withAnimation(.snappy(duration: 0.28, extraBounce: 0)) {
                displayedCaptureMode = mode
            }
        }
        .onChange(of: camera.isCapturing) { active in
            guard active, camera.tests.allows(.shutterFlash) else { return }
            withAnimation(.easeOut(duration: 0.12)) { showCaptureFeedback = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.easeIn(duration: 0.2)) { showCaptureFeedback = false }
            }
        }
        .onAppear {
            displayedCaptureMode = camera.captureMode
            UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
        }
        .onChange(of: settings.keepScreenAwake) { enabled in
            UIApplication.shared.isIdleTimerDisabled = enabled
        }
        .onDisappear {
            cancelTimer()
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
        }
        .sheet(isPresented: $galleryOpen, onDismiss: {
            camera.settingsVisible = showSettings
            if scenePhase == .active && !showSettings && !showMovie { camera.start() }
        }) {
            CamProGallery()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera, settings: settings)
        }
    }

    private var previewSurface: some View {
        GeometryReader { proxy in
            let availableHeight = max(1, proxy.size.height)
            let framing = FinderFrame(size: proxy.size, landscape: landscape, ratio: camera.photoAspectRatio)
            let canvas = framing.canvas
            let crop = framing.crop

            ZStack(alignment: .top) {
                Color.black

                CameraPreview(
                    session: camera.session,
                    zoomFactor: camera.zoomFactor,
                    deviceZoomFactor: camera.deviceZoomFactor,
                    videoOrientation: displayOrientation,
                    isMirrored: camera.isUsingFrontCamera && settings.mirrorFrontCamera,
                    onTap: { viewPoint, devicePoint in
                        guard crop.contains(viewPoint) else { return }
                        if camera.focusHeld || camera.exposureHeld { camera.unlockMetering() }
                        if camera.cinematicLensEffect == .anamorphic, camera.flareMode == .tap,
                           camera.tests.allows(.lens), camera.tests.allows(.streaks) {
                            camera.flarePoint = CGPoint(x: (viewPoint.x - crop.minX) / crop.width,
                                                        y: (viewPoint.y - crop.minY) / crop.height)
                            return
                        }
                        guard camera.tests.allows(.tapFocus), !camera.manualControlsEnabled else { return }
                        camera.focus(at: devicePoint)
                        focusPoint = viewPoint
                        focusAnimationID = UUID()
                    },
                    onHold: { viewPoint, devicePoint in
                        guard crop.contains(viewPoint), !editing, !panelOpen, !camera.isCapturing,
                              camera.tests.allows(.tapFocus), !camera.manualControlsEnabled, !camera.customExposure else { return }
                        camera.focus(at: devicePoint, hold: true)
                        focusPoint = viewPoint
                        focusAnimationID = UUID()
                    },
                    onZoomChanged: camera.livePhotosEnabled || !camera.tests.allows(.pinch) ? nil : { factor in
                        camera.setZoomFactor(factor)
                    },
                )
                .frame(width: canvas.width, height: canvas.height)
                .overlay {
                    if camera.showsEffects {
                        EffectSurface(display: camera.effectDisplay, limit: previewLimit)
                            .scaleEffect(x: camera.isUsingFrontCamera && settings.mirrorFrontCamera ? -1 : 1, y: 1)
                            .frame(width: crop.width, height: crop.height)
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(loupe && activeMenuItem == .focus ? 3 : 1)
                .overlay {
                    ZStack {
                        if camera.photoAspectRatio == .scope {
                            ScopeMask(crop: crop)
                        }
                        ZStack {
                            if !editing && horizon && scenePhase == .active && !showSettings { HorizonGuide() }
                            if dualCropGuides { CropGuides() }
                            if settings.showGrid { GridOverlay() }
                        }
                        .frame(width: crop.width, height: crop.height).clipped()
                        if let focusPoint, !camera.manualControlsEnabled && settings.showFocusReticle {
                            FocusReticle().id(focusAnimationID).position(focusPoint)
                        }
                    }
                    .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.white.opacity(0.13), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottom) {
                    VStack {
                        if camera.configuring {
                            ProgressView().padding(10).camProGlass(Circle())
                        } else if !editing && !testBadge.isEmpty {
                            Text(testBadge).font(.caption2.bold()).foregroundStyle(accent)
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .padding(10).camProGlass(Capsule())
                        }
                        if !editing && camera.tests.allows(.analysis) && camera.portraitWarningsEnabled, let hint = camera.portraitHint {
                            Text(hint).font(.caption.weight(.semibold))
                                .padding(.horizontal, 12).frame(minHeight: 36)
                                .camProGlass(Capsule())
                        }
                    }
                    .padding(12)
                    .padding(.bottom, insetControls ? 86 : (landscape ? 54 : 0))
                    .opacity(panelOpen ? 0 : 1).allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    if camera.tests.allows(.histogram) && camera.meter && !camera.livePhotosEnabled && !editing {
                        ExposureGraph(camera: camera).padding(.leading, 12).padding(.top, wide || landscape ? 62 : 12)
                            .allowsHitTesting(false)
                    }
                }
                .frame(
                    width: proxy.size.width,
                    height: availableHeight,
                    alignment: .center
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .animation(.easeInOut(duration: 0.25), value: previewLayoutKey)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if editing {
                Button { closeActiveControl() } label: {
                    ActionGlyph(symbol: "checkmark", selected: true)
                }.accessibilityLabel("Done")
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Image(systemName: "rectangle.on.rectangle")
                        .frame(width: 44, height: 44).contentShape(Circle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { _ in if !camera.comparing { camera.comparing = true } }
                            .onEnded { _ in camera.comparing = false })
                        .accessibilityLabel("Compare with original")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { camera.comparing.toggle() }
                    Button { camera.resetStyleAdjustment() } label: {
                        ActionGlyph(symbol: "arrow.counterclockwise")
                    }.accessibilityLabel("Reset styles")
                }.camProGlass(Capsule())
            } else {
                HStack(spacing: 0) {
                    if !camera.customExposure {
                        Button { performMenuAction(.flash) } label: {
                            ActionGlyph(symbol: flashSymbol, selected: camera.photoFlashMode == .on)
                        }.accessibilityLabel("Flash " + camera.photoFlashMode.title)
                    }
                    if !camera.livePhotosEnabled {
                        Menu {
                            ForEach(PhotoAspectRatio.allCases) { ratio in
                                Button {
                                    camera.setPhotoAspectRatio(ratio)
                                } label: {
                                    if ratio == camera.photoAspectRatio {
                                        Label(ratioTitle(ratio), systemImage: "checkmark")
                                    } else { Text(ratioTitle(ratio)) }
                                }
                            }
                        } label: {
                            Text(ratioTitle(camera.photoAspectRatio))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .frame(minWidth: 54, minHeight: 44)
                        }.accessibilityLabel("Aspect ratio").accessibilityValue(ratioTitle(camera.photoAspectRatio))
                    }
                    if camera.captureMode == .portrait { portraitTools }
                    if camera.rawAvailable && !minimal && !camera.livePhotosEnabled {
                        Button { camera.rawEnabled.toggle() } label: {
                            Text("RAW").font(.caption.bold())
                                .foregroundStyle(camera.rawEnabled ? Color.black : Color.white)
                                .frame(width: 44, height: 34)
                                .background(camera.rawEnabled ? Color.white : .clear, in: Capsule())
                                .frame(height: 44).contentShape(Rectangle())
                        }.accessibilityValue(camera.rawEnabled ? "On" : "Off")
                    }
                    if camera.captureMode == .photo && (!minimal || camera.livePhotosEnabled) {
                        Button { camera.setLive(!camera.livePhotosEnabled) } label: {
                            ActionGlyph(symbol: camera.livePhotosEnabled ? "livephoto" : "livephoto.slash",
                                        selected: camera.livePhotosEnabled)
                        }.accessibilityLabel("Live Photo").accessibilityValue(camera.livePhotosEnabled ? "On" : "Off")
                    }
                }.camProGlass(Capsule())
                Spacer(minLength: 0)
                if interval > 0 || timerSeconds > 0 {
                    Image(systemName: "timer").font(.caption.bold()).frame(width: 14)
                        .accessibilityLabel(interval > 0 ? "Interval shooting" : "Timer on")
                }
                if !camera.livePhotosEnabled {
                    HStack(spacing: 0) {
                        shortcut(.style, active: !camera.styleAdjustment.isNeutral)
                        shortcut(.cinematic, active: camera.cinematicLensEffect != .off)
                    }.camProGlass(Capsule())
                }
                guideMenu
            }
        }
        .overlay {
            if editing {
                Text(camera.comparing ? "Original" : "Styles").font(.headline)
                    .contentTransition(.interpolate).shadow(radius: 4)
                    .allowsHitTesting(false)
            }
        }
        .font(.system(size: 18, weight: .medium))
        .buttonStyle(CameraPressStyle())
    }

    private func shortcut(_ item: CameraMenuItem, active: Bool) -> some View {
        Button {
            if activeMenuItem == item { closeActiveControl() } else { performMenuAction(item) }
        } label: {
            ActionGlyph(symbol: item.systemImage, selected: active || activeMenuItem == item)
        }
        .accessibilityLabel(item.title)
        .accessibilityValue(menuValueText(item) ?? "")
    }

    private var flashSymbol: String {
        switch camera.photoFlashMode {
        case .off: return "bolt.slash"
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.automatic"
        }
    }

    private var portraitTools: some View {
        let enabled = camera.includeDepthData && camera.depthCaptureAvailable
        return Menu {
            if enabled {
                Section("Lighting on capture") {
                    Picker("Light", selection: $camera.portraitLight) {
                        ForEach(PortraitLight.allCases, id: \.self) { light in
                            Text(light.rawValue).tag(light)
                        }
                    }.pickerStyle(.inline)
                }
                Section("Background on capture") {
                    Picker("Blur", selection: $camera.portraitBlur) {
                        ForEach(PortraitBlur.allCases) { blur in
                            Text(blur.rawValue).tag(blur)
                        }
                    }.pickerStyle(.inline).disabled(!camera.tests.allows(.depthBlur))
                }
            } else {
                Text(camera.includeDepthData ? "Depth unavailable on this camera" : "Enable depth data in Settings")
                Button("Settings") { showSettings = true }
            }
        } label: {
            ActionGlyph(symbol: enabled ? "camera.aperture" : "exclamationmark.circle",
                        selected: enabled && (camera.portraitLight != .natural || camera.portraitBlur != .auto))
        }
        .accessibilityLabel("Portrait lighting and background blur")
        .accessibilityValue(camera.portraitLight.rawValue + ", " + camera.portraitBlur.rawValue)
    }

    private var testBadge: String {
        let test = camera.tests.active ? "TEST · \(camera.tests.disabled.count) OFF" : nil
        let lock = camera.exposureHeld || camera.focusHeld
            ? (camera.exposureHeld && camera.focusHeld ? "AE/AF LOCK" : (camera.focusHeld ? "AF LOCK" : "AE LOCK")) : nil
        let light = camera.captureMode == .portrait && camera.portraitLight != .natural
            && camera.includeDepthData && camera.depthCaptureAvailable ? camera.portraitLight.rawValue.uppercased() : nil
        return [test, lock, light, pipelineBadge].compactMap { $0 }.joined(separator: "  ·  ")
    }

    private var pipelineBadge: String? {
        if camera.captureMode == .portrait && (camera.cinematicLensEffect == .off || !camera.tests.allows(.lens)) {
            if !camera.includeDepthData || !camera.depthCaptureAvailable { return "DEPTH OFF" }
            if !camera.tests.allows(.depthBlur) { return "DEPTH ONLY" }
            if camera.portraitBlur != .auto { return camera.portraitBlur == .off ? "DEPTH ONLY" : camera.portraitBlur.rawValue.uppercased() + " BLUR" }
        }
        if camera.cinematicLensEffect != .off && camera.tests.allows(.lens) {
            let suffix = camera.hideGrade || !camera.tests.allows(.lensPreview) ? " · ON SAVE" : (camera.depthCaptureAvailable && camera.includeDepthData && camera.tests.allows(.depthBlur) ? "" : " · LOOK ONLY")
            return camera.cinematicLensEffect.rawValue.uppercased() + suffix
        }
        guard camera.captureMode == .photo else { return nil }
        if camera.customExposure {
            return "ISO \(Int(camera.isoValue))  ·  1/\(Int(camera.shutterRate.rounded())) s"
        }
        if camera.rawEnabled && camera.rawAvailable { return "RAW + PHOTO" }
        if camera.livePhotosEnabled { return camera.liveFramingAvailable ? "LIVE" : "LIVE UNAVAILABLE" }
        if camera.autoPortrait { return camera.depthCaptureAvailable && camera.includeDepthData ? "AUTO DEPTH" : "DEPTH UNAVAILABLE" }
        return nil
    }

    private var guideMenu: some View {
        Menu {
            if camera.captureMode == .photo {
                Toggle("RAW + Photo (DNG)", isOn: $camera.rawEnabled).disabled(!camera.rawAvailable)
                Toggle("Automatic portraits", isOn: Binding(get: { camera.autoPortrait }, set: camera.setAutoPortrait))
                Toggle("Live Photo", isOn: Binding(get: { camera.livePhotosEnabled }, set: camera.setLive))
            }
            if camera.focusHeld || camera.exposureHeld {
                Button("Unlock focus and exposure", systemImage: "lock.open") { camera.unlockMetering() }
            }
            Menu("Timer & interval", systemImage: "timer") {
                Picker("Self-timer", selection: $timerSeconds) {
                    Text("Off").tag(0)
                    Text("3 seconds").tag(3)
                    Text("10 seconds").tag(10)
                }
                Menu("Interval shooting") {
                    Picker("Delay between frames", selection: $interval) {
                        Text("Off").tag(0)
                        ForEach([3, 5, 10, 30], id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                    Picker("Frames", selection: $sequenceCount) {
                        ForEach([3, 5, 10, 20], id: \.self) { Text("\($0) frames").tag($0) }
                    }
                }
            }
            Menu("Framing", systemImage: "viewfinder") {
                Toggle("Grid", isOn: $settings.showGrid)
                Toggle("Level", isOn: $horizon)
                Toggle("Prime crops", isOn: $primes)
                Toggle("Dual crop guides", isOn: $dualCropGuides)
            }
            Menu("Focus & exposure aids", systemImage: "scope") {
                Toggle("Eye autofocus", isOn: $camera.eyeFocusEnabled)
                Toggle("Portrait warnings", isOn: $camera.portraitWarningsEnabled)
                Toggle("Focus peaking", isOn: $camera.peaking)
                Toggle("Histogram & highlights", isOn: $camera.meter)
            }.disabled(camera.livePhotosEnabled)
            Menu("Preview", systemImage: "eye") {
                Toggle("Minimal controls", isOn: $minimal)
                Toggle("Hide looks until capture", isOn: $camera.hideGrade)
                Picker("Quality", selection: $quality) {
                    ForEach(FinderQuality.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Low power preview", isOn: $economical)
            }
            Toggle("Keep unedited original", isOn: $camera.keepOriginal)
                .disabled(camera.livePhotosEnabled || camera.rawEnabled)
            Button("Settings") { showSettings = true }
        } label: {
            ActionGlyph(symbol: "ellipsis")
        }.camProGlass(Circle()).accessibilityLabel("Capture options")
    }

    private var captureFeedbackOverlay: some View {
        Color.black.opacity(showCaptureFeedback ? 0.32 : 0).ignoresSafeArea().allowsHitTesting(false)
    }

    // This row sits inside the frame at 9:16 and below it at narrower ratios.
    private var captureRow: some View {
        ZStack {
            HStack(spacing: 0) {
                if !camera.livePhotosEnabled {
                    zoomButton
                }
                Spacer(minLength: 0)
                menuButton
            }.padding(.horizontal, 20).disabled(remaining > 0)
            shutterButton
        }
        .frame(height: 84)
        .background {
            if insetControls {
                LinearGradient(colors: [.clear, .black.opacity(0.44)], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            }
        }
        .disabled(!camera.isRunning || camera.configuring || camera.isCapturing)
    }

    @ViewBuilder
    private var bottomControlSystem: some View {
        if editing {
            VStack(spacing: 6) {
                if landscape { topControls }
                StyleEditor(camera: camera, styles: camera.styles)
            }
            .frame(width: landscape ? 354 : nil)
            .transition(.move(edge: landscape ? .trailing : .bottom).combined(with: .opacity))
        } else if landscape {
            VStack(spacing: 8) {
                latestPhotoButton.disabled(remaining > 0)
                zoomButton.disabled(remaining > 0 || camera.livePhotosEnabled)
                shutterButton
                menuButton.disabled(remaining > 0)
                rotateCameraButton.disabled(remaining > 0)
            }
            .frame(width: 88)
            .padding(.vertical, 12)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 38, style: .continuous))
        } else {
            VStack(spacing: 8) {
                if !insetControls { captureRow }
                HStack {
                    latestPhotoButton
                    Spacer(minLength: 4)
                    modePicker
                    Spacer(minLength: 4)
                    rotateCameraButton
                }
                .padding(.horizontal, 20).frame(height: 54).disabled(remaining > 0)
            }
        }
    }

    private var latestPhotoButton: some View {
        Button {
            cancelTimer()
            dismissMenu()
            camera.settingsVisible = true
            camera.stop()
            galleryOpen = true
        } label: {
            Group {
                if let image = camera.latestPhotoImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .id(camera.successfulCaptureID).transition(.opacity)
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.82))
                }
            }
            .frame(width: 46, height: 46)
            .background(Color.white.opacity(0.08), in: Circle())
            .clipShape(Circle())
            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
        }
        .buttonStyle(CameraPressStyle())
        .disabled(camera.isCapturing || camera.configuring)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: camera.successfulCaptureID)
        .accessibilityLabel("Gallery and editor")
        .accessibilityHint("Touch and hold for Photos or a quick preview.")
        .contextMenu {
            Button(action: camera.openLatestPhotoInPhotos) {
                Label("Open Photos", systemImage: "photo.on.rectangle")
            }
        } preview: {
            if let image = camera.latestPhotoImage {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: landscape ? 520 : 340, maxHeight: landscape ? 244 : 560)
                    .background(.black)
            }
        }
    }

    private var zoomButton: some View {
        Button(action: openZoomControl) {
            Text(zoomTitle)
                .lineLimit(1).minimumScaleFactor(0.68)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.white)
                .frame(width: 60, height: 46)
                .contentTransition(.numericText())
                .camProGlass(Capsule())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityLabel("Change zoom").accessibilityValue(zoomTitle)
    }

    private func cancelTimer() {
        countdown?.cancel()
        countdown = nil
        seriesLeft = 0
        remaining = 0
    }

    private func shoot() {
        if countdown != nil { cancelTimer(); return }
        dismissMenu()
        guard camera.canSavePhotos() else { return }
        guard timerSeconds > 0 || interval > 0 else { camera.capturePhoto(); return }
        seriesLeft = interval > 0 ? sequenceCount : 1
        remaining = timerSeconds
        countdown = Task { @MainActor in
            defer {
                if !Task.isCancelled { countdown = nil; remaining = 0; seriesLeft = 0 }
            }
            while seriesLeft > 0 {
                while remaining > 0 {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard !Task.isCancelled else { return }
                    remaining -= 1
                }
                guard !Task.isCancelled, scenePhase == .active, camera.isRunning else { return }
                guard !camera.saveQueueFull, !camera.isCapturing, !camera.configuring,
                      ProcessInfo.processInfo.thermalState != .critical else {
                    camera.statusMessage = "Timer stopped · camera busy"
                    return
                }
                camera.capturePhoto()
                seriesLeft -= 1
                remaining = seriesLeft > 0 ? interval : 0
            }
        }
    }

    private var shutterButton: some View {
        Button(action: shoot) {
            ZStack {
                Circle()
                    .fill(.black.opacity(0.36))
                    .overlay { Circle().strokeBorder(.white, lineWidth: 2.5) }
                    .frame(width: 76, height: 76)
                Circle()
                    .fill(camera.isCapturing ? Color.white.opacity(0.35) : .white)
                    .frame(width: 63, height: 63)
                    .overlay { Circle().stroke(Color.black.opacity(0.18), lineWidth: 1) }
            }
        }
        .buttonStyle(CameraPressStyle())
        .disabled(camera.saveQueueFull || camera.isCapturing || !camera.isConfigured || !camera.isRunning)
        .opacity(camera.isCapturing || !camera.isConfigured || !camera.isRunning ? 0.58 : 1)
        .overlay { if camera.isCapturing || camera.saveQueueFull { ProgressView().tint(.black) } }
        .scaleEffect(camera.isCapturing ? 0.92 : 1)
        .animation(.snappy(duration: 0.18), value: camera.isCapturing)
        .overlay { if remaining > 0 { Image(systemName: "xmark").foregroundStyle(.black).allowsHitTesting(false) } }
        .accessibilityLabel(remaining > 0 ? "Cancel timer" : "Shutter")
    }

    private var menuButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                if isMenuOpen {
                    activeMenuItem = nil
                    isMenuOpen = false
                } else {
                    activeMenuItem = nil
                    isMenuOpen = true
                }
            }
        } label: {
            Image(systemName: isMenuOpen ? "xmark" : "circle.grid.3x3.fill")
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .camProGlass(Circle())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityLabel(isMenuOpen ? "Close camera menu" : "Open camera menu")
    }

    private var controlMenu: some View {
        let compact = settings.menuDisplayStyle == .iconsOnly
        let columns = min(visibleMenuItems.count, compact ? 4 : (visibleMenuItems.count == 5 || visibleMenuItems.count == 6 ? 3 : 4))
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
            ForEach(visibleMenuItems) { item in
                Button { performMenuAction(item) } label: {
                    CameraMenuRow(item: item, valueText: menuValueText(item), displayStyle: settings.menuDisplayStyle)
                }
                .buttonStyle(CameraPressStyle())
                .accessibilityLabel(item.accessibilityLabel)
                .accessibilityValue(menuValueText(item) ?? "")
            }
        }
        .padding(12)
        .frame(maxWidth: min(360, CGFloat(columns) * (compact ? 64 : 84) + 24))
        .cameraPanel()
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Camera controls")
    }

    @ViewBuilder
    private var activeControlDetail: some View {
        if let item = activeMenuItem {
            switch item {
            case .focus:
                focusControlDetail
            case .zoom:
                zoomControlDetail
            case .lens:
                lensControlDetail
            case .aspectRatio:
                aspectControlDetail
            case .flash:
                flashControlDetail
            case .exposure:
                exposureControlDetail
            case .style:
                EmptyView()
            case .cinematic:
                cinematicControlDetail
            case .settings:
                EmptyView()
            }
        }
    }

    private var focusControlDetail: some View {
        CameraControlDetail(title: "Focus", onClose: closeActiveControl) {
            HStack {
                Toggle("Manual focus", isOn: Binding(get: { camera.manualControlsEnabled },
                    set: camera.setManualControlsEnabled)).font(.subheadline)
                Text(camera.manualControlsEnabled ? "\(Int(camera.manualFocusPosition * 100))%" : "Auto")
                    .monospacedDigit().foregroundStyle(accent)
            }
            HStack {
                Toggle("Peaking", isOn: $camera.peaking)
                Spacer()
                Text("Hold 3×").frame(width: 82, height: 44).background(.white.opacity(0.1), in: Capsule())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in loupe = true }
                        .onEnded { _ in loupe = false })
                    .onDisappear { loupe = false }
            }.font(.subheadline)
            CameraDial(value: Binding(get: { Double(camera.manualFocusPosition) },
                                      set: { camera.setManualFocusPosition(Float($0)) }),
                       limits: 0...1, label: "Focus", start: "flower", end: "mountain.2")
                .disabled(!camera.manualControlsEnabled)
                .opacity(camera.manualControlsEnabled ? 1 : 0.4)
        }
    }

    private var zoomControlDetail: some View {
        let bounds = zoomPresets
        let minZoom = bounds.min() ?? 1.0
        let maxZoom = bounds.max() ?? 1.0
        let isUltraWide = !camera.isUsingFrontCamera && camera.captureMode == .photo && camera.photoLens == .ultraWide

        let tele = camera.captureMode == .portrait && !camera.isUsingFrontCamera
        return CameraControlDetail(title: (tele ? "Portrait  " : "Zoom  ") + zoomTitle, onClose: closeActiveControl) {
            HStack(spacing: 6) {
                if tele || (primes && !isUltraWide && !camera.isUsingFrontCamera) {
                    ForEach(tele ? [26, 50, 70, 85, 105] : [26, 28, 35, 50, 85], id: \.self) { mm in
                        choiceButton(String(mm), isSelected: abs(camera.zoomFactor * 26 - CGFloat(mm)) < 0.5) {
                            camera.setZoomFactor(CGFloat(mm) / 26)
                        }.accessibilityLabel("\(mm) millimeters equivalent")
                    }
                    Text("mm").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(bounds, id: \.self) { preset in
                        choiceButton(formattedZoom(preset), isSelected: abs(camera.zoomFactor - preset) < 0.05) {
                            camera.setZoomFactor(preset)
                        }
                    }
                }
            }
            if !camera.isUsingFrontCamera && camera.captureMode == .photo && !camera.autoPortrait && camera.cinematicLensEffect == .off {
                Picker("Rear lens", selection: Binding(get: { camera.photoLens }, set: camera.setPhotoLens)) {
                    Text("0.5× Ultra Wide").tag(PhotoLens.ultraWide)
                    Text("1× Wide").tag(PhotoLens.wide)
                }.pickerStyle(.segmented)
            }
            CameraDial(value: Binding(get: { Double(camera.zoomFactor) },
                                      set: { camera.setZoomFactor(CGFloat($0)) }),
                       limits: Double(minZoom)...Double(maxZoom), label: "Zoom", start: "minus", end: "plus")
            if isUltraWide {
                Text("Manual crop for the rear Ultra Wide lens")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.62))
            }
        }
    }

    private var lensControlDetail: some View {
        CameraControlDetail(title: "Lens", onClose: { closeActiveControl() }) {
            HStack(spacing: 7) {
                ForEach(PhotoLens.allCases) { lens in
                    choiceButton(lens.title, isSelected: camera.photoLens == lens) {
                        camera.setPhotoLens(lens)
                        activeMenuItem = nil
                    }
                }
            }
        }
    }

    private var aspectControlDetail: some View {
        CameraControlDetail(title: "Aspect Ratio", onClose: { closeActiveControl() }) {
            HStack(spacing: 7) {
                ForEach(PhotoAspectRatio.allCases) { ratio in
                    choiceButton(ratioTitle(ratio), isSelected: camera.photoAspectRatio == ratio) {
                        withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                            camera.setPhotoAspectRatio(ratio)
                        }
                    }
                }
            }
        }
    }

    private var flashControlDetail: some View {
        CameraControlDetail(title: "Flash", onClose: { closeActiveControl() }) {
            HStack(spacing: 7) {
                ForEach(PhotoFlashMode.allCases) { flashMode in
                    choiceButton(flashMode.title, isSelected: camera.photoFlashMode == flashMode) {
                        camera.setPhotoFlashMode(flashMode)
                        activeMenuItem = nil
                    }
                }
            }
        }
    }

    private var exposureControlDetail: some View {
        CameraControlDetail(title: "Exposure", onClose: closeActiveControl) {
            if camera.exposureSupported {
                Toggle("Manual · flash off", isOn: Binding(get: { camera.customExposure },
                    set: { camera.adjustExposure($0, initialize: true) })).font(.subheadline)
            }
            if camera.customExposure {
                ExposureWheels(camera: camera)
            } else {
            HStack {
                Text(String(format: "%+.1f EV", camera.exposureBias)).monospacedDigit()
                Spacer()
                Button("Reset") { camera.setExposureBias(0) }.frame(minHeight: 44)
            }
            CameraDial(value: Binding(get: { Double(camera.exposureBias) },
                                      set: { camera.setExposureBias(Float($0)) }),
                       limits: -2...2, label: "Exposure", start: "sun.min", end: "sun.max")
            }
        }
    }

    private var cinematicControlDetail: some View {
        let lens = camera.cinematicLensEffect
        let percent = Int((camera.lensStrength * 100).rounded())
        return CameraControlDetail(title: lens == .off ? "Cinema lenses" : "\(lens.rawValue)  \(percent)%", onClose: closeActiveControl) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(CinematicLensEffect.allCases) { effect in
                            CinematicLensPresetButton(effect: effect, isSelected: lens == effect) {
                                camera.setCinematicLensEffect(effect)
                            }.id(effect)
                        }
                    }
                }
                .frame(height: 72)
                .onChange(of: lens, initial: true) { old, new in
                    withAnimation(reduceMotion || old == new ? nil : .snappy(duration: 0.24)) {
                        reader.scrollTo(new, anchor: .center)
                    }
                }
            }

            if camera.cinematicLensEffect != .off {
                CameraDial(value: $camera.lensStrength, limits: 0.1...1, label: "Lens strength",
                           start: "circle", end: "circle.fill")
            }
            if camera.cinematicLensEffect == .anamorphic {
                Picker("Blue flare", selection: $camera.flareMode) {
                    Text("Auto").tag(FlareMode.auto)
                    Text("Tap to place").tag(FlareMode.tap)
                    Text("No flare").tag(FlareMode.off)
                }.pickerStyle(.segmented)
                Text(camera.flareMode == .tap ? "Close this panel and tap inside the crop." : "Blue flares follow bright points. Oval blur needs depth.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(camera.cinematicLensEffect.detail)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func choiceButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(isSelected ? Color.black : .white)
                .background(isSelected ? Color.white : .white.opacity(0.09), in: Capsule())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func menuValueText(_ item: CameraMenuItem) -> String? {
        switch item {
        case .focus:
            return isFocusSupported ? (camera.manualControlsEnabled ? "LOCK" : "AUTO") : "1× only"
        case .zoom:
            return zoomTitle
        case .lens:
            return camera.photoLens.title
        case .aspectRatio:
            return ratioTitle(camera.photoAspectRatio)
        case .flash:
            return camera.customExposure ? "Off" : camera.photoFlashMode.title
        case .exposure:
            return camera.customExposure ? "ISO \(Int(camera.isoValue))" : String(format: "%+.1f EV", camera.exposureBias)
        case .style:
            return camera.styleAdjustment.isNeutral ? "OFF" : "ON"
        case .cinematic:
            return camera.cinematicLensEffect.rawValue
        case .settings:
            return nil
        }
    }

    private func performMenuAction(_ item: CameraMenuItem) {
        switch item {
        case .settings:
            dismissMenu()
            showSettings = true
        case .zoom:
            openZoomControl()
        default:
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.26)) {
                isMenuOpen = false
                activeMenuItem = item
            }
        }
    }

    private func closeActiveControl() {
        withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
            activeMenuItem = nil
            camera.comparing = false
        }
    }

    private func dismissMenu() {
        withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
            activeMenuItem = nil
            isMenuOpen = false
        }
    }

    private func openZoomControl() {
        withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
            isMenuOpen = false
            activeMenuItem = .zoom
        }
    }


    private var modePicker: some View {
        HStack(spacing: 0) {
            stripButton("Video", selected: showMovie) {
                guard !showMovie, camera.isRunning, !camera.isCapturing, !camera.configuring, !camera.saveQueueFull else { return }
                cancelTimer()
                dismissMenu()
                camera.movieVisible = true
                camera.stop()
                film = MovieCamera(camera: camera)
            }
            .disabled(!showMovie && (camera.saveQueueFull || !camera.isRunning))
            modeButton(.photo)
            modeButton(.portrait)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: 236, minHeight: 46, maxHeight: 46)
        .camProGlass(Capsule())
        .cameraTick(displayedCaptureMode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture mode")
        .lineLimit(1).minimumScaleFactor(0.75)
    }

    private func modeButton(_ mode: CaptureMode) -> some View {
        stripButton(mode.title.capitalized, selected: !showMovie && displayedCaptureMode == mode) {
            if let current = film {
                // Both sessions use the same queue. Release movie hardware before
                // the still camera can reclaim it, even during a startup retry.
                current.stop()
                film = nil
                camera.movieVisible = false
                UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
                let sameLens = mode == camera.captureMode
                if !sameLens { camera.setCaptureMode(mode) }
                if scenePhase == .active {
                    camera.start()
                    // The movie session releases lens/exposure locks. Restore
                    // the actual still hardware before showing manual values.
                    if sameLens && mode == .photo {
                        if camera.manualControlsEnabled { camera.setManualControlsEnabled(true) }
                        if camera.customExposure { camera.adjustExposure(true) }
                    }
                }
            } else if mode != camera.captureMode {
                camera.setCaptureMode(mode)
            }
            focusPoint = nil
            dismissMenu()
        }
    }

    private func stripButton(_ title: String, selected isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if isSelected {
                    Capsule()
                        .fill(Color.white)
                        .frame(height: 38)
                        .matchedGeometryEffect(id: "selectedCaptureMode", in: modeSelectionNamespace)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                    .contentTransition(.interpolate)
            }
            .frame(maxWidth: .infinity).frame(height: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var rotateCameraButton: some View {
        Button {
            camera.toggleCamera()
            focusPoint = nil
            dismissMenu()
        } label: {
            Image(systemName: "camera.rotate")
                .font(.system(size: 21, weight: .regular))
                .foregroundStyle(Color.white)
                .frame(width: 46, height: 46)
                .camProGlass(Circle())
        }
        .buttonStyle(CameraPressStyle())
        .disabled(camera.saveQueueFull || camera.isCapturing || !camera.isConfigured || !camera.isRunning)
        .opacity(camera.isCapturing || !camera.isConfigured || !camera.isRunning ? 0.58 : 1)
        .accessibilityLabel(camera.isUsingFrontCamera ? "Switch to rear camera" : "Switch to selfie camera")
    }

    private var permissionCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 28))
            Text("Camera access is required")
                .font(.system(size: 19, weight: .bold, design: .rounded))
            Text("Enable camera access in Settings to capture photos.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.primary)
        .padding(28)
        .camProGlass(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(28)
    }
}

// The outer framing area stays at least as large as 16:9 for Scope.
// The inner rectangle is the exact center crop used for effects, guides and taps.
private struct FinderFrame {
    let canvas: CGSize
    let crop: CGRect

    init(size: CGSize, landscape: Bool, ratio: PhotoAspectRatio) {
        let w = max(1, size.width), h = max(1, size.height)
        let saved = landscape ? ratio.value : 1 / ratio.value
        let aspect: CGFloat
        if ratio == .scope {
            aspect = landscape ? min(saved, max(16.0 / 9, w / h)) : 9.0 / 16
        } else {
            aspect = saved
        }
        let height = min(h, w / aspect)
        let width = min(w, height * aspect)
        canvas = CGSize(width: width, height: height)
        let cw = min(width, height * saved), ch = min(height, width / saved)
        crop = CGRect(x: (width - cw) / 2, y: (height - ch) / 2, width: cw, height: ch)
    }
}

private struct ScopeMask: View {
    let crop: CGRect
    var body: some View {
        Canvas { context, size in
            var mask = Path(CGRect(origin: .zero, size: size))
            mask.addRect(crop)
            context.fill(mask, with: .color(.black.opacity(0.54)), style: FillStyle(eoFill: true))
            context.stroke(Path(crop), with: .color(.white.opacity(0.5)), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

private struct GridOverlay: View {
    var body: some View {
        GeometryReader { proxy in
            Path { path in
                let column = proxy.size.width / 3
                let row = proxy.size.height / 3
                for index in 1...2 {
                    path.move(to: CGPoint(x: column * CGFloat(index), y: 0))
                    path.addLine(to: CGPoint(x: column * CGFloat(index), y: proxy.size.height))
                    path.move(to: CGPoint(x: 0, y: row * CGFloat(index)))
                    path.addLine(to: CGPoint(x: proxy.size.width, y: row * CGFloat(index)))
                }
            }
            .stroke(Color.white.opacity(0.3), lineWidth: 0.7)
        }
    }
}

private enum CameraMenuItem: String, CaseIterable, Identifiable, Hashable {
    case focus
    case zoom
    case lens
    case aspectRatio
    case flash
    case exposure
    case style
    case cinematic
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .focus: return "Focus"
        case .zoom: return "Zoom"
        case .lens: return "Lens"
        case .aspectRatio: return "Aspect Ratio"
        case .flash: return "Flash"
        case .exposure: return "Exposure"
        case .style: return "Photographic Styles"
        case .cinematic: return "Cinematic Lens"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .focus: return "scope"
        case .zoom: return "plus.magnifyingglass"
        case .lens: return "camera.filters"
        case .aspectRatio: return "viewfinder"
        case .flash: return "bolt.fill"
        case .exposure: return "sun.max"
        case .style: return "swatchpalette"
        case .cinematic: return "camera.aperture"
        case .settings: return "gearshape"
        }
    }

    var accessibilityLabel: String { title }
}

private struct CameraMenuRow: View {
    let item: CameraMenuItem
    let valueText: String?
    let displayStyle: MenuDisplayStyle

    private var title: String {
        switch item {
        case .style: return "Styles"
        case .cinematic: return "Cinema"
        case .aspectRatio: return "Ratio"
        default: return item.title
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: item.systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 42, height: 42)
                .background(.white.opacity(0.105), in: Circle())
            if displayStyle == .iconsAndText {
                Text(title).font(.caption.weight(.medium))
                Text(valueText ?? " ").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, minHeight: displayStyle == .iconsOnly ? 48 : 84)
        .contentShape(Rectangle())
    }
}

private struct StyleEditor: View {
    let camera: CameraModel
    @ObservedObject var styles: StyleSession
    @State private var stylePage = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var filmControls: some View {
        VStack(spacing: 12) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(FilmPrint.allCases, id: \.self) { stock in
                            let selected = styles.value.print == stock
                            Button {
                                camera.updateTexture { $0.print = stock }
                            } label: {
                                Text(stock.rawValue).font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 14).frame(minHeight: 44)
                                    .foregroundStyle(selected ? Color.black : .white)
                                    .background(selected ? Color.white : .clear, in: Capsule())
                            }.id(stock).accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }.onChange(of: styles.value.print, initial: true) { _, stock in
                    reader.scrollTo(stock, anchor: .center)
                }
            }
            Text(camera.tests.allows(.texture) ? styles.value.print.description : "Enable Texture in Advanced to use film.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            StyleDial(title: "Film strength", value: adjustment(\.density), symbol: "film")
                .disabled(styles.value.print == .clean).opacity(styles.value.print == .clean ? 0.45 : 1)
        }
        .disabled(!camera.tests.allows(.texture))
    }

    private func adjustment(_ path: WritableKeyPath<PhotoStyleAdjustment, Double>) -> Binding<Double> {
        Binding(get: { styles.value[keyPath: path] }, set: { value in
            camera.updateTexture { $0[keyPath: path] = value }
        })
    }

    var body: some View {
        VStack(spacing: 9) {
            Picker("Styles", selection: $stylePage) {
                Text("Palette").tag(0)
                Text("Light").tag(3)
                Text("Film").tag(4)
                Text("Texture").tag(1)
                Text("LUTs").tag(2)
            }.pickerStyle(.segmented).frame(maxWidth: .infinity)
            if stylePage == 2 {
                LUTStudio(camera: camera, styles: styles)
            } else if stylePage == 4 {
                filmControls
            } else if stylePage == 3 {
                VStack(spacing: 6) {
                    StyleDial(title: "Highlights", value: adjustment(\.highlights), symbol: "sun.max")
                    StyleDial(title: "Vibrance", value: adjustment(\.vibrance), symbol: "circle.lefthalf.filled", limits: -1...1)
                    Button("Reset light") { camera.updateTexture { $0.highlights = 0; $0.vibrance = 0 } }
                        .frame(minHeight: 44)
                }
            } else if stylePage == 1 {
                HStack(spacing: 6) {
                    ForEach(SurfaceLook.allCases, id: \.self) { look in
                        let active = styles.value.look == look
                        Button { camera.updateTexture { $0.look = look } } label: {
                            LookSymbol(title: look.rawValue, symbol: look.symbol, active: active)
                        }
                        .buttonStyle(CameraPressStyle())
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                StyleDial(title: "Strength", value: adjustment(\.intensity), symbol: "circle.fill")
                    .disabled(styles.value.look == .standard)
                    .opacity(styles.value.look == .standard ? 0.45 : 1)
                StyleDial(title: "Grain", value: adjustment(\.grain), symbol: "circle.grid.3x3.fill")
            } else {
                PhotoStylePresetPicker(selectedStyle: camera.selectedPhotoStyle, select: camera.applyStylePreset)
                    .frame(height: 70)
                HStack(spacing: 20) {
                    StyleGridPad(tone: styles.value.tone, color: styles.value.color) { tone, color in
                        camera.setStyleAdjustment(tone: tone, color: color)
                    }
                        .frame(width: 126, height: 126)
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Tone", value: String(Int(styles.value.tone)))
                        LabeledContent("Warmth", value: String(Int(styles.value.color)))
                        LabeledContent("Palette", value: String(Int(styles.value.palette)))
                        CameraDial(value: Binding(get: { styles.value.palette }, set: { camera.setStyleAdjustment(palette: $0) }),
                                   limits: 0...100, label: "Palette", start: "minus", end: "plus")
                    }.monospacedDigit().frame(maxWidth: 160)
                }
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity).frame(height: 286)
        .background(Color(white: 0.065), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(.white.opacity(0.105)).allowsHitTesting(false) }
        .padding(.horizontal, 8)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: stylePage)
        .cameraTick(stylePage)
        .cameraTick(styles.value.look)
        .cameraTick(styles.value.print)
        .cameraTick(styles.preset)
        .onAppear { camera.editingStyles(true) }
        .onDisappear { camera.editingStyles(false) }
    }

}

private struct StyleDial: View {
    let title: String
    @Binding var value: Double
    let symbol: String
    var limits: ClosedRange<Double> = 0...1

    var body: some View {
        VStack(spacing: 1) {
            LabeledContent(title, value: value.formatted(.percent.precision(.fractionLength(0))))
                .font(.footnote.weight(.medium).monospacedDigit())
                .padding(.horizontal, 8)
            CameraDial(value: $value, limits: limits, label: title, start: "minus", end: symbol)
        }
    }
}

private struct LookSymbol: View {
    let title: String
    let symbol: String
    let active: Bool

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(active ? Color.black : .white)
                .frame(width: 44, height: 44)
                .background(active ? Color.white : .white.opacity(0.1), in: Circle())
            Text(title).font(.caption.weight(active ? .semibold : .regular))
                .foregroundStyle(.white.opacity(active ? 1 : 0.72))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(width: 64, height: 66)
        .contentShape(Rectangle())
    }
}

private struct StyleGridPad: View {
    let tone: Double
    let color: Double
    let change: (Double, Double) -> Void

    var body: some View {
        Canvas { context, size in
            let dx = (size.width - 24) / 10
            let dy = (size.height - 24) / 10
            let x = 12 + dx * CGFloat((color + 100) / 20)
            let y = 12 + dy * CGFloat((100 - tone) / 20)
            for row in 0...10 {
                for column in 0...10 {
                    let point = CGPoint(x: 12 + CGFloat(column) * dx, y: 12 + CGFloat(row) * dy)
                    let active = abs(point.x - x) < dx / 2 || abs(point.y - y) < dy / 2
                    let r: CGFloat = active ? 1.6 : 1.1
                    let dot = CGRect(x: point.x - r, y: point.y - r, width: 2*r, height: 2*r)
                    context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(active ? 0.85 : 0.3)))
                }
            }
            context.fill(Path(ellipseIn: CGRect(x: x - 7, y: y - 7, width: 14, height: 14)), with: .color(.white))
        }
        .background(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay {
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let x = (drag.location.x - 12) / max(1, proxy.size.width - 24)
                        let y = (drag.location.y - 12) / max(1, proxy.size.height - 24)
                        change((100 - 200 * Double(y)).rounded(), (200 * Double(x) - 100).rounded())
                    })
                    .simultaneousGesture(TapGesture(count: 2).onEnded { change(0, 0) })
            }
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { tone }, set: { change($0, color) }), in: -100...100) { Text("Tone") }
            Slider(value: Binding(get: { color }, set: { change(tone, $0) }), in: -100...100) { Text("Warmth") }
        }
    }
}

private struct PhotoStylePresetPicker: View {
    let selectedStyle: CameraModel.PhotoStylePreset?
    let select: (CameraModel.PhotoStylePreset) -> Void

    private var presets: [CameraModel.PhotoStylePreset] {
        CameraModel.PhotoStylePreset.allCases
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(presets) { preset in
                        let isSelected = selectedStyle == preset
                        Button {
                            // A direct tap always chooses this exact style.
                            select(preset)
                        } label: {
                            LookSymbol(title: preset.compactTitle, symbol: preset.compactSymbol, active: isSelected)
                        }
                        .buttonStyle(CameraPressStyle())
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityLabel(preset.rawValue)
                        .id(preset)
                    }
                }
                .padding(.vertical, 2)
            }
            .onChange(of: selectedStyle, initial: true) { previous, current in
                guard let current else { return }
                withAnimation(previous == nil ? nil : .snappy(duration: 0.22)) {
                    reader.scrollTo(current, anchor: .center)
                }
            }
        }
        // Keep horizontal scrolling for the row, while an intentional vertical
        // swipe cycles presets. The simultaneous gesture leaves button taps
        // intact.
        .simultaneousGesture(
            DragGesture(minimumDistance: 18)
                .onEnded { value in
                    guard abs(value.translation.height) > abs(value.translation.width),
                          abs(value.translation.height) > 18
                    else { return }
                    moveSelection(for: value.translation.height < 0 ? 1 : -1)
                }
        )
        .accessibilityHint("Tap a style to select it, or swipe up and down to browse.")
    }

    private func moveSelection(for offset: Int) {
        let currentIndex = selectedStyle.flatMap { presets.firstIndex(of: $0) } ?? 0
        let nextIndex = (currentIndex + offset + presets.count) % presets.count
        select(presets[nextIndex])
    }
}

private extension CameraModel.PhotoStylePreset {
    var compactTitle: String {
        switch self {
        case .naturalBright: return "Natural"
        case .warmSkin: return "Warm"
        case .richColor: return "Rich"
        case .golden: return "Golden"
        case .dramatic: return "Drama"
        case .coolContrast: return "Cool"
        case .monochrome: return "Mono"
        case .cinematic: return "Cinema"
        case .vivid: return "Vivid"
        case .soft: return "Soft"
        case .noir: return "Noir"
        }
    }

    var compactSymbol: String {
        switch self {
        case .naturalBright: return "sun.max"
        case .warmSkin: return "sun.haze"
        case .richColor: return "paintpalette"
        case .golden: return "sparkles"
        case .dramatic: return "circle.lefthalf.filled"
        case .coolContrast: return "snowflake"
        case .monochrome: return "circle.lefthalf.filled.inverse"
        case .cinematic: return "film"
        case .vivid: return "wand.and.stars"
        case .soft: return "cloud"
        case .noir: return "moon.stars"
        }
    }
}

private struct CinematicLensPresetButton: View {
    let effect: CinematicLensEffect
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                LensGlass(effect: effect).frame(width: 42, height: 42)
                    .padding(3)
                    .overlay(Circle().strokeBorder(.white.opacity(isSelected ? 1 : 0.18), lineWidth: isSelected ? 2 : 1))
                Text(effect.rawValue)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.white.opacity(isSelected ? 1 : 0.74))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: effect == .anamorphic ? 86 : 62, height: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(effect.detail)
    }
}

// Small optical diagrams drawn at control size. No camera-frame snapshots or extra filter passes.
private struct LensGlass: View {
    let effect: CinematicLensEffect

    var body: some View {
        ZStack {
            Circle().fill(Color(white: 0.08))
            if effect == .off {
                Image(systemName: "circle.slash").font(.title3)
            } else {
                Circle().fill(RadialGradient(colors: [.black, Color(white: 0.32), .black],
                                             center: .center, startRadius: 6, endRadius: 21))
                blades
                Ellipse().fill(.black)
                    .frame(width: effect == .anamorphic ? 11 : pupil, height: pupil)
                Circle().trim(from: 0.55, to: 0.75).stroke(.white.opacity(0.64), lineWidth: 1.5)
                    .padding(4)
                if effect == .anamorphic {
                    Capsule().fill(LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing))
                        .frame(height: 1.5)
                } else if effect == .dream || effect == .mist {
                    Circle().fill(RadialGradient(colors: [.white.opacity(effect == .dream ? 0.8 : 0.52), .clear],
                                                 center: .topLeading, startRadius: 1, endRadius: 40))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var pupil: CGFloat {
        switch effect {
        case .portrait, .dream, .anamorphic: return 25
        case .prime: return 10
        default: return 17
        }
    }

    private var blades: some View {
        Canvas { context, size in
            let count = effect == .swirl ? 13 : (effect == .classic ? 6 : 9)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            for _ in 0..<count {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: -pupil / 2))
                path.addQuadCurve(to: CGPoint(x: 15, y: -9),
                                  control: CGPoint(x: effect == .swirl ? 19 : 8, y: -16))
                context.stroke(path, with: .color(.white.opacity(0.36)), lineWidth: 0.75)
                context.rotate(by: .degrees(360 / Double(count)))
            }
        }
    }
}

private struct CameraControlDetail<Content: View>: View {
    let title: String
    var width: CGFloat = 354
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "checkmark").font(.subheadline.bold())
                        .foregroundStyle(.black).frame(width: 32, height: 32)
                        .background(.white, in: Circle())
                        .frame(width: 44, height: 44).contentShape(Circle())
                }
                .buttonStyle(CameraPressStyle())
                .accessibilityLabel("Done")
            }
            content()
        }
        .padding(.horizontal, 16)
        .padding(.top, 6).padding(.bottom, 16)
        .frame(maxWidth: width)
        .cameraPanel()
        .padding(.bottom, 8)
    }
}

private struct ActionGlyph: View {
    let symbol: String
    var selected = false
    var body: some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(selected ? Color.black : Color.white)
            .frame(width: 36, height: 36)
            .background(selected ? Color.white : .clear, in: Circle())
            .frame(width: 44, height: 44).contentShape(Circle())
            .animation(.snappy(duration: 0.2), value: selected)
    }
}

struct CameraGlassGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 6) { content() }
        } else {
            content()
        }
    }
}

extension View {
    func cameraPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        return self.background(.black.opacity(0.62), in: shape)
            .camProGlass(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.75).allowsHitTesting(false) }
    }

    @ViewBuilder
    func camProGlass<S: Shape>(_ shape: S) -> some View {
        if UIAccessibility.isReduceTransparencyEnabled {
            self.background(Color(white: 0.13), in: shape)
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay {
                    shape.stroke(Color.white.opacity(0.24), lineWidth: 0.7)
                }
        }
    }
}

struct CameraPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduced ? nil : .snappy(duration: 0.18), value: configuration.isPressed)
    }
}

private struct FocusReticle: View {
    @State private var visible = false

    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(Color.white, lineWidth: 1.5)
            .shadow(color: .black.opacity(0.55), radius: 2)
            .frame(width: 64, height: 64)
            .scaleEffect(visible ? 1 : 1.14)
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.14)) { visible = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    withAnimation(.easeOut(duration: 0.2)) { visible = false }
                }
            }
    }
}

private struct CropGuides: View {
    var body: some View {
        Canvas { context, size in
            for (ratio, label) in [(CGFloat(9.0/16.0), "9:16"), (CGFloat(16.0/9.0), "16:9")] {
                let w = min(size.width, size.height * ratio)
                let h = w / ratio
                let rect = CGRect(x: (size.width-w)/2, y: (size.height-h)/2, width: w, height: h)
                let path = Path(rect.insetBy(dx: 1, dy: 1))
                context.stroke(path, with: .color(.black.opacity(0.55)), lineWidth: 3)
                context.stroke(path, with: .color(.white.opacity(0.9)), lineWidth: 1)
                context.draw(Text(label).font(.caption2.bold()).foregroundColor(.white),
                             at: CGPoint(x: rect.maxX-6, y: rect.minY+6), anchor: .topTrailing)
            }
        }
        .accessibilityHidden(true)
    }
}

/// An absolute scale with the same touch area and adjustment steps for every camera control.
struct CameraDial: View {
    @Binding var value: Double
    let limits: ClosedRange<Double>
    let label: String
    let start: String
    let end: String
    var haptics = true

    private var span: Double { max(0.000001, limits.upperBound - limits.lowerBound) }
    private var fraction: Double { min(1, max(0, (value - limits.lowerBound) / span)) }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: start).frame(width: 20)
            GeometryReader { proxy in
                let travel = max(1, proxy.size.width - 12)
                Canvas { context, size in
                    for index in 0...40 {
                        let height: CGFloat = index.isMultiple(of: 5) ? 19 : 9
                        let x = 6 + travel * CGFloat(index) / 40
                        let rect = CGRect(x: x - 0.75, y: (size.height-height)/2, width: 1.5, height: height)
                        context.fill(Path(roundedRect: rect, cornerRadius: 0.75),
                                     with: .color(.white.opacity(Double(index) / 40 <= fraction ? 0.78 : (index.isMultiple(of: 5) ? 0.42 : 0.19))))
                    }
                    let indicator = CGRect(x: 4 + travel * fraction, y: 8, width: 4, height: size.height-16)
                    context.fill(Path(roundedRect: indicator, cornerRadius: 2), with: .color(CamProTheme.accent))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let ratio = min(1, max(0, (drag.location.x - 6) / travel))
                    let next = limits.lowerBound + span * Double(ratio)
                    if abs(next - value) > span / 500 || ratio == 0 || ratio == 1 {
                        if haptics && Int(fraction * 12) != Int(ratio * 12) { CamTouch.play() }
                        value = next
                    }
                })
            }
            Image(systemName: end).frame(width: 20)
        }
        .font(.system(size: 14, weight: .medium))
        .frame(height: 44)
        .padding(.horizontal, 12)
        .background(.white.opacity(0.075), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(String(format: "%.2f", value))
        .accessibilityAdjustableAction { direction in
            if haptics { CamTouch.play() }
            let step = direction == .increment ? span / 40 : -span / 40
            value = min(limits.upperBound, max(limits.lowerBound, value + step))
        }
    }
}

private struct ExposureGraph: View {
    let camera: CameraModel
    @State private var bins: [Int] = []
    var body: some View {
        VStack(spacing: 4) {
            Canvas { context, size in
                let peak = CGFloat(max(1, bins.max() ?? 0))
                for (index, count) in bins.enumerated() {
                    let h = size.height * sqrt(CGFloat(count) / peak)
                    let rect = CGRect(x: CGFloat(index) * 1.5, y: size.height - h, width: 1.5, height: h)
                    context.fill(Path(rect), with: .color(.white))
                }
            }.frame(width: 96, height: 36)
            if (bins.last ?? 0) * 100 > bins.reduce(0, +) {
                Label("Highlights", systemImage: "exclamationmark.triangle").font(.caption2.bold())
            }
        }
        .padding(8).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
        .onReceive(camera.readings.receive(on: DispatchQueue.main)) { bins = $0 }
        .accessibilityLabel("Live sensor brightness histogram")
    }
}

private struct ExposureWheels: View {
    @ObservedObject var camera: CameraModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ISO \(Int(camera.isoValue.rounded()))")
            CameraDial(value: Binding(get: { log2(camera.isoValue) }, set: {
                camera.isoValue = exp2($0)
                camera.adjustExposure(true)
            }), limits: log2(camera.sensitivity.lowerBound)...log2(camera.sensitivity.upperBound),
            label: "ISO in stops", start: "minus", end: "plus")
            Text("1/\(Int(camera.shutterRate.rounded())) s")
            CameraDial(value: Binding(get: { log2(camera.shutterRate) }, set: {
                camera.shutterRate = exp2($0)
                camera.adjustExposure(true)
            }), limits: log2(camera.rates.lowerBound)...log2(camera.rates.upperBound),
            label: "Shutter speed in stops", start: "tortoise", end: "hare")
        }.font(.caption.monospacedDigit())
    }
}

private struct HorizonGuide: View {
    @State private var motion = CMMotionManager()
    @State private var tilt: Double?
    var body: some View {
        ZStack {
            if let tilt {
                Capsule().fill(.white.opacity(0.55)).frame(width: 132, height: 1)
                Capsule().fill(.white).frame(width: 84, height: abs(tilt) < 0.018 ? 4 : 2)
                    .rotationEffect(.radians(tilt))
            }
        }
        .frame(width: 140, height: 80)
        .shadow(radius: 2)
        .onAppear {
            guard motion.isDeviceMotionAvailable else { return }
            motion.deviceMotionUpdateInterval = 0.1
            motion.startDeviceMotionUpdates(to: .main) { sample, _ in
                guard let g = sample?.gravity, abs(g.z) < 0.95 else { tilt = nil; return }
                tilt = atan2(g.x, -g.y).remainder(dividingBy: .pi / 2)
            }
        }
        .onDisappear { motion.stopDeviceMotionUpdates() }
    }
}

// Keep feedback tied to discrete actions. Coalesce ticks from simultaneous UI
// updates, e.g. changing a lens also resets the zoom. Never vibrate into a take.
@MainActor
enum CamTouch {
    enum Event { case tick, tap, confirm, warning }
    static var recording = false
    private static var last = -Double.infinity
    private static let selector = UISelectionFeedbackGenerator()
    private static let impact = UIImpactFeedbackGenerator(style: .light)
    private static let alert = UINotificationFeedbackGenerator()

    static func play(_ event: Event = .tick) {
        guard !recording, UserDefaults.standard.object(forKey: "camproHaptics") as? Bool != false else { return }
        let now = CACurrentMediaTime()
        if event == .tick && now - last < 0.065 { return }
        last = now
        switch event {
        case .tick: selector.selectionChanged()
        case .tap: impact.impactOccurred(intensity: 0.75)
        case .confirm: alert.notificationOccurred(.success)
        case .warning: alert.notificationOccurred(.warning)
        }
    }
}

extension View {
    func cameraTick<T: Equatable>(_ value: T) -> some View {
        onChange(of: value) { _, _ in CamTouch.play() }
    }
}

struct CamChoice: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 13).frame(minHeight: 36)
                .foregroundStyle(selected ? Color.black : .white.opacity(0.85))
                .background(selected ? Color.white : .clear, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// Same moving white selection as the camera mode switcher.
struct CameraRail<Option: Hashable & RawRepresentable>: View where Option.RawValue == String {
    let options: [Option]
    @Binding var selected: Option
    @Namespace private var track
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                Button {
                    guard option != selected else { return }
                    CamTouch.play()
                    withAnimation(reduced ? nil : .snappy(duration: 0.23)) { selected = option }
                } label: {
                    Text(option.rawValue).font(.subheadline.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.72)
                        .foregroundStyle(option == selected ? Color.black : .white.opacity(0.85))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            if option == selected {
                                Capsule().fill(.white).padding(.vertical, 3)
                                    .matchedGeometryEffect(id: "selection", in: track)
                            }
                        }.contentShape(Rectangle())
                }
                .buttonStyle(CameraPressStyle())
                .accessibilityAddTraits(option == selected ? .isSelected : [])
            }
        }.padding(.horizontal, 4).camProGlass(Capsule())
    }
}
