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
    @State private var isMenuOpen = false
    @State private var activeMenuItem: CameraMenuItem?
    @State private var showCaptureFeedback = false
    @State private var stylePage = 0
    @AppStorage("cameraMinimal") private var minimal = false
    private var wide: Bool { camera.captureMode == .photo && camera.photoAspectRatio == .sixteenNine && !editing }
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

    private var previewAspectRatio: CGFloat {
        guard camera.captureMode == .photo else { return 3.0 / 4.0 }
        return 1 / camera.photoAspectRatio.value
    }

    private var previewLayoutKey: String {
        "\(camera.captureMode.rawValue)-\(camera.photoAspectRatio.rawValue)"
    }

    private var visibleMenuItems: [CameraMenuItem] {
        if camera.livePhotosEnabled { return [.flash, .settings] }
        if camera.isUsingFrontCamera {
            return camera.captureMode == .photo
                ? [.aspectRatio, .flash, .exposure, .style, .settings]
                : [.flash, .exposure, .style, .settings]
        }
        guard camera.captureMode == .photo else {
            return [.zoom, .flash, .exposure, .style, .settings]
        }
        var items: [CameraMenuItem] = []
        if isFocusSupported {
            items.append(.focus)
        }
        // Cinematic Lens is intentionally its own item, alongside rather than
        // inside the Photographic Styles control.
        items += [.lens, .aspectRatio, .flash, .exposure, .style, .cinematic, .settings]
        if camera.autoPortrait || camera.cinematicLensEffect != .off { items.removeAll { $0 == .lens } }
        return items
    }

    private var isFocusSupported: Bool {
        !camera.isUsingFrontCamera && camera.captureMode == .photo && camera.photoLens == .wide
            && camera.manualFocusAvailable
    }

    var body: some View {
        VStack(spacing: 8) {
            toolbar
                .zIndex(2)
                .frame(height: 48)
                .padding(.horizontal, 12)
                .disabled(camera.configuring || camera.isCapturing || remaining > 0)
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
                .overlay(alignment: .bottom) {
                    if isMenuOpen {
                        controlMenu.padding(.bottom, wide ? 112 : 0).transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    } else if activeMenuItem != nil && !editing {
                        activeControlDetail.padding(.bottom, wide ? 112 : 0).transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .spring(duration: 0.25, bounce: 0.08), value: activeMenuItem)
                .animation(reduceMotion ? nil : .spring(duration: 0.25, bounce: 0.08), value: isMenuOpen)
                .padding(.top, wide ? -56 : 0)
                .padding(.bottom, wide ? -106 : 0)
            bottomControlSystem
                .zIndex(2)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(camera.configuring || camera.isCapturing)
        }
        .padding(.vertical, 4)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(accent)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .overlay {
            if camera.permissionDenied {
                permissionCard
            }
        }
        .overlay { captureFeedbackOverlay }
        .overlay(alignment: .top) {
            if let message = camera.statusMessage, !camera.permissionDenied {
                Button { camera.statusMessage = nil } label: {
                    Text(message).font(.caption.weight(.medium)).padding(12).camProGlass(Capsule())
                }.padding(.top, 58)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: camera.isCapturing) { _, active in active }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: editing)
        .onChange(of: economical, initial: true) { _, value in camera.economical = value }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cancelTimer(); camera.comparing = false }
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
        .onChange(of: camera.captureMode) { mode in
            dismissMenu()
            withAnimation(.snappy(duration: 0.28, extraBounce: 0)) {
                displayedCaptureMode = mode
            }
        }
        .onChange(of: camera.isCapturing) { active in
            guard active else { return }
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
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera, settings: settings)
        }
    }

    private var previewSurface: some View {
        GeometryReader { proxy in
            let availableHeight = max(1, proxy.size.height)
            let previewHeight = min(availableHeight, proxy.size.width / previewAspectRatio)
            let previewWidth = min(proxy.size.width, previewHeight * previewAspectRatio)

            ZStack(alignment: .top) {
                Color.black

                CameraPreview(
                    session: camera.session,
                    zoomFactor: camera.zoomFactor,
                    deviceZoomFactor: camera.deviceZoomFactor,
                    videoOrientation: .portrait,
                    isMirrored: camera.isUsingFrontCamera && settings.mirrorFrontCamera,
                    onTap: { viewPoint, devicePoint in
                        guard !camera.manualControlsEnabled else { return }
                        camera.focus(at: devicePoint)
                        focusPoint = viewPoint
                        focusAnimationID = UUID()
                    },
                    onZoomChanged: camera.livePhotosEnabled ? nil : { factor in
                        camera.setZoomFactor(factor)
                    },
                )
                .frame(width: previewWidth, height: previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay {
                    if camera.showsEffects {
                        EffectSurface(display: camera.effectDisplay)
                            .scaleEffect(x: camera.isUsingFrontCamera && settings.mirrorFrontCamera ? -1 : 1, y: 1)
                            .scaleEffect(max(1, camera.zoomFactor / max(1, camera.deviceZoomFactor)))
                            .frame(width: previewWidth, height: previewHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(loupe && activeMenuItem == .focus ? 3 : 1)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay {
                    if horizon && scenePhase == .active && !showSettings && !editing {
                        HorizonGuide().allowsHitTesting(false)
                    }
                    if dualCropGuides {
                        CropGuides().allowsHitTesting(false)
                    }
                    if settings.showGrid {
                        GridOverlay().allowsHitTesting(false)
                    }
                    if let focusPoint, !camera.manualControlsEnabled && settings.showFocusReticle {
                        FocusReticle()
                            .id(focusAnimationID)
                            .position(focusPoint)
                    }
                        }
                .overlay(alignment: .bottom) {
                    VStack {
                        if camera.configuring {
                            ProgressView().padding(10).camProGlass(Circle())
                        } else if let badge = pipelineBadge {
                            Text(badge).font(.caption2.bold()).foregroundStyle(accent)
                                .padding(10).camProGlass(Capsule())
                        }
                        if camera.portraitWarningsEnabled, let hint = camera.portraitHint {
                            Text(hint).font(.caption.weight(.semibold))
                                .padding(.horizontal, 12).frame(minHeight: 36)
                                .camProGlass(Capsule())
                        }
                    }
                    .padding(12)
                    .padding(.bottom, wide ? 110 : 0)
                }
                .overlay(alignment: .topLeading) {
                    if camera.meter && !camera.livePhotosEnabled && !editing {
                        ExposureGraph(camera: camera).padding(.leading, 12).padding(.top, wide ? 62 : 12)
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
                    Image(systemName: "checkmark").frame(width: 44, height: 44)
                }.camProGlass(Circle()).accessibilityLabel("Done")
                Spacer()
                Text("Styles").font(.headline)
                Spacer()
                Image(systemName: "rectangle.on.rectangle").frame(width: 44, height: 44)
                    .camProGlass(Circle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in camera.comparing = true }
                        .onEnded { _ in camera.comparing = false })
                    .accessibilityLabel("Hold for original")
                Button { camera.resetStyleAdjustment() } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }.camProGlass(Circle()).accessibilityLabel("Reset styles")
            } else {
                guideMenu
                if camera.captureMode == .photo && !camera.livePhotosEnabled {
                    Menu {
                        ForEach(PhotoAspectRatio.allCases) { ratio in
                            Button(ratio.title) { camera.setPhotoAspectRatio(ratio) }
                        }
                    } label: {
                        Text(camera.photoAspectRatio.title).font(.subheadline.weight(.semibold))
                            .frame(minWidth: 48, minHeight: 44)
                    }.accessibilityLabel("Aspect ratio")
                }
                if interval > 0 { Image(systemName: "timer").accessibilityLabel("Interval shooting") } else if timerSeconds > 0 { Text("\(timerSeconds)s").font(.caption.bold()).foregroundStyle(accent) }
                if camera.rawAvailable && !minimal {
                    Button { camera.rawEnabled.toggle() } label: {
                        Text("RAW").font(.caption.bold()).foregroundStyle(camera.rawEnabled ? Color.black : .white)
                            .padding(.horizontal, 12).frame(height: 44)
                    }.background(camera.rawEnabled ? Color.white : .clear, in: Capsule()).camProGlass(Capsule()).accessibilityValue(camera.rawEnabled ? "On" : "Off")
                }
                Spacer()
                if !minimal && camera.captureMode == .photo {
                    Button { camera.setLive(!camera.livePhotosEnabled) } label: {
                        Image(systemName: camera.livePhotosEnabled ? "livephoto" : "livephoto.slash")
                            .foregroundStyle(camera.livePhotosEnabled ? accent : .white)
                            .frame(width: 44, height: 44)
                    }.camProGlass(Circle()).accessibilityLabel("Live Photo")
                }
                if !camera.livePhotosEnabled {
                    Button { performMenuAction(.style) } label: {
                        Image(systemName: "swatchpalette").frame(width: 44, height: 44)
                    }.camProGlass(Circle()).accessibilityLabel("Styles")
                }
            }
        }
    }

    private var pipelineBadge: String? {
        guard camera.captureMode == .photo else { return nil }
        if camera.rawEnabled && camera.rawAvailable { return "RAW + PHOTO" }
        if camera.livePhotosEnabled { return camera.liveFramingAvailable ? "LIVE" : "LIVE UNAVAILABLE" }
        if camera.autoPortrait { return camera.depthCaptureAvailable && camera.includeDepthData ? "AUTO DEPTH" : "DEPTH UNAVAILABLE" }
        if camera.cinematicLensEffect != .off {
            return camera.cinematicLensEffect.rawValue.uppercased() + (camera.depthCaptureAvailable && camera.includeDepthData ? "" : " · LOOK ONLY")
        }
        return nil
    }

    private var guideMenu: some View {
        Menu {
            if camera.captureMode == .photo {
                Toggle("RAW + Photo (DNG)", isOn: $camera.rawEnabled).disabled(!camera.rawAvailable)
                Toggle("Automatic portraits", isOn: Binding(get: { camera.autoPortrait }, set: camera.setAutoPortrait))
                Toggle("Live Photo", isOn: Binding(get: { camera.livePhotosEnabled }, set: camera.setLive))
            }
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
            Toggle("Level", isOn: $horizon)
            Toggle("Prime crops", isOn: $primes)
            Toggle("Hide looks until capture", isOn: $camera.hideGrade)
            Toggle("Histogram & highlights", isOn: $camera.meter).disabled(camera.livePhotosEnabled)
            Toggle("Focus peaking", isOn: $camera.peaking).disabled(camera.livePhotosEnabled)
            Toggle("Low power preview", isOn: $economical)
            Toggle("Eye autofocus", isOn: $camera.eyeFocusEnabled)
            Toggle("Portrait warnings", isOn: $camera.portraitWarningsEnabled)
            Toggle("Dual crop guides", isOn: $dualCropGuides)
            Toggle("Minimal controls", isOn: $minimal)
            Button("Settings") { showSettings = true }
        } label: {
            Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
        }.camProGlass(Circle()).accessibilityLabel("Camera controls")
    }

    private var captureFeedbackOverlay: some View {
        Color.black.opacity(showCaptureFeedback ? 0.32 : 0).ignoresSafeArea().allowsHitTesting(false)
    }

    @ViewBuilder
    private var bottomControlSystem: some View {
        if editing {
            styleControlDetail.transition(.move(edge: .bottom).combined(with: .opacity))
        } else {
            VStack(spacing: 4) {
                modePicker.disabled(remaining > 0)
                HStack(spacing: 0) {
                    latestPhotoButton.disabled(remaining > 0)
                    Spacer()
                    zoomButton.disabled(camera.livePhotosEnabled || remaining > 0)
                    Spacer()
                    shutterButton
                    Spacer()
                    menuButton.disabled(remaining > 0)
                    Spacer()
                    rotateCameraButton.disabled(remaining > 0)
                }
                .padding(.horizontal, 16)
                .frame(height: 92)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 34))
                .padding(.horizontal, 8)
            }
            .padding(.bottom, 6)
        }
    }

    private var latestPhotoButton: some View {
        Button(action: camera.openLatestPhotoInPhotos) {
            Group {
                if let image = camera.latestPhotoImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.82))
                }
            }
            .frame(width: 46, height: 46)
            .background(Color.white.opacity(0.08), in: Circle())
            .camProGlass(Circle())
            .clipShape(Circle())
            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
        }
        .buttonStyle(CameraPressStyle())
        .disabled(camera.latestPhotoAssetIdentifier == nil)
        .opacity(camera.latestPhotoAssetIdentifier == nil ? 0.55 : 1)
        .accessibilityLabel("Open latest photo in Photos")
    }

    private var zoomButton: some View {
        Button(action: openZoomControl) {
            Text(zoomTitle)
                .lineLimit(1).minimumScaleFactor(0.68)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.white)
                .frame(width: 48, height: 48)
                .camProGlass(Circle())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityLabel("Zoom \(zoomTitle); tap to change")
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
                    .fill(.clear)
                    .frame(width: 72, height: 72)
                    .camProGlass(Circle())
                Circle()
                    .fill(camera.isCapturing ? Color.white.opacity(0.35) : .white)
                    .frame(width: 56, height: 56)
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
            Image(systemName: isMenuOpen ? "xmark" : "line.3.horizontal")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .camProGlass(Circle())
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityLabel(isMenuOpen ? "Close camera menu" : "Open camera menu")
    }

    private var controlMenu: some View {
        VStack(spacing: 5) {
            if settings.menuDisplayStyle == .iconsAndText {
                HStack(spacing: 8) {
                    Image(systemName: camera.captureMode == .photo ? "camera" : "camera.aperture")
                        .font(.system(size: 13, weight: .semibold))
                    Text(camera.captureMode == .photo ? "PHOTO" : "PORTRAIT")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(1.2)
                    Spacer(minLength: 0)
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
            }

            ForEach(visibleMenuItems) { item in
                Button { performMenuAction(item) } label: {
                    CameraMenuRow(
                        item: item,
                        valueText: menuValueText(item),
                        isSelected: activeMenuItem == item,
                        displayStyle: settings.menuDisplayStyle
                    )
                }
                .buttonStyle(CameraPressStyle())
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityLabel(item.accessibilityLabel)
            }
        }
        .padding(settings.menuDisplayStyle == .iconsOnly ? 6 : 7)
        .frame(width: settings.menuDisplayStyle == .iconsOnly ? 60 : 212)
        .background(Color.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .camProGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.30), radius: 16, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Camera menu")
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
                styleControlDetail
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
                Text("Hold 3×").padding(12).camProGlass(Capsule())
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
        return CameraControlDetail(title: tele ? "Portrait · digital crop" : (isUltraWide ? "Ultra Wide Zoom" : "Zoom"), onClose: { closeActiveControl() }) {
            if tele || (primes && !isUltraWide && !camera.isUsingFrontCamera && camera.captureMode == .photo) {
                HStack {
                    ForEach(tele ? [26, 50, 70, 85, 105] : [26, 28, 35, 50, 85], id: \.self) { mm in
                        Button("\(mm)") { camera.setZoomFactor(CGFloat(mm) / 26) }
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(abs(camera.zoomFactor * 26 - CGFloat(mm)) < 0.5 ? 0.3 : 0.06), in: Circle())
                    }
                    Text("mm").font(.caption)
                }.font(.subheadline.monospacedDigit()).accessibilityLabel("Equivalent digital crops")
            } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(bounds, id: \.self) { preset in
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                camera.setZoomFactor(preset)
                            }
                        } label: {
                            Text(formattedZoom(preset))
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .frame(minWidth: 42, minHeight: 30)
                                .foregroundStyle(abs(camera.zoomFactor - preset) < 0.05 ? Color.black : Color.primary)
                                .background(
                                    abs(camera.zoomFactor - preset) < 0.05
                                        ? CamProTheme.accent.opacity(0.85)
                                        : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(CameraPressStyle())
                    }
                }
            }

            }
            CameraDial(value: Binding(get: { Double(camera.zoomFactor) },
                                      set: { camera.setZoomFactor(CGFloat($0)) }),
                       limits: Double(minZoom)...Double(maxZoom), label: "Zoom", start: "minus", end: "plus")
            if tele {
                if camera.zoomFactor >= 1.8 {
                    Picker("Saved background blur", selection: Binding(get: { camera.portraitAperture },
                            set: camera.setPortraitAperture)) {
                        Text("Off").tag(CGFloat(16))
                        Text("Soft").tag(CGFloat(10))
                        Text("Strong").tag(CGFloat(2.8))
                    }.pickerStyle(.segmented)
                    Text("Blur is baked into the photo when depth is available. Choose Off to edit in Photos.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Choose 50–105 mm and step back to frame your subject.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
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
                    choiceButton(ratio.title, isSelected: camera.photoAspectRatio == ratio) {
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

    private var styleControlDetail: some View {
        VStack(spacing: 12) {
            Picker("Styles", selection: $stylePage) {
                Text("Palette").tag(0)
                Text("Texture").tag(1)
                Text("LUTs").tag(2)
            }.pickerStyle(.segmented).frame(maxWidth: 320)
            if stylePage == 2 {
                LUTStudio(camera: camera)
            } else if stylePage == 1 {
                HStack(spacing: 12) {
                    ForEach(SurfaceLook.allCases, id: \.self) { look in
                        Button { camera.updateTexture { $0.look = look } } label: {
                            VStack {
                                Image(systemName: look.symbol)
                                    .frame(width: 46, height: 46)
                                    .foregroundStyle(camera.styleAdjustment.look == look ? Color.black : .white)
                                    .background(camera.styleAdjustment.look == look ? Color.white : .white.opacity(0.12), in: Circle())
                                Text(look.rawValue).font(.caption).foregroundStyle(.white)
                            }
                        }
                    }
                }
                LabeledContent("Strength") {
                    Slider(value: Binding(get: { camera.styleAdjustment.intensity },
                                          set: { value in camera.updateTexture { $0.intensity = value } }))
                        .disabled(camera.styleAdjustment.look == .standard)
                }
                LabeledContent("Grain") {
                    Slider(value: Binding(get: { camera.styleAdjustment.grain },
                                          set: { value in camera.updateTexture { $0.grain = value } }))
                }
            } else {
                PhotoStylePresetPicker(selectedStyle: camera.selectedPhotoStyle, select: camera.applyStylePreset)
                    .frame(height: 58)
                HStack(spacing: 20) {
                    StyleGridPad(tone: Binding(get: { camera.styleAdjustment.tone }, set: { camera.setStyleAdjustment(tone: $0) }),
                                 color: Binding(get: { camera.styleAdjustment.color }, set: { camera.setStyleAdjustment(color: $0) }))
                        .frame(width: 126, height: 126)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Tone  \(Int(camera.styleAdjustment.tone))")
                        Text("Colour  \(Int(camera.styleAdjustment.color))")
                        Text("Palette  \(Int(camera.styleAdjustment.palette))")
                        PaletteSlider(value: Binding(get: { camera.styleAdjustment.palette }, set: { camera.setStyleAdjustment(palette: $0) }))
                            .frame(height: 28)
                    }.monospacedDigit().frame(maxWidth: 160)
                }
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity).frame(height: 260)
        .background(.black)
        .animation(reduceMotion ? nil : .snappy, value: stylePage)
    }

    private var cinematicControlDetail: some View {
        CameraControlDetail(title: "Cinematic Lens", width: 332, onClose: { closeActiveControl() }) {


            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                ForEach(CinematicLensEffect.allCases) { effect in
                        CinematicLensPresetButton(
                            effect: effect,
                            isSelected: camera.cinematicLensEffect == effect
                        ) {
                        camera.setCinematicLensEffect(effect)
                    }
                }
                }
            }

            if camera.cinematicLensEffect != .off {
                CameraDial(value: $camera.lensStrength, limits: 0.1...1, label: "Lens strength",
                           start: "circle", end: "circle.fill")
            }
            Text(camera.cinematicLensEffect.detail)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.62))
        }
    }

    private func stateButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .tracking(0.7)
                .frame(minWidth: 58, minHeight: 30)
                .camProGlass(Capsule())
        }
        .buttonStyle(CameraPressStyle())
    }

    private func choiceButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
            }
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .frame(maxWidth: .infinity, minHeight: 39)
            .foregroundStyle(Color.primary)
            .background {
                if isSelected {
                    CamProTheme.accent.opacity(0.28)
                } else {
                    Color.clear
                }
            }
            .camProGlass(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(CameraPressStyle())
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
            return camera.photoAspectRatio.title
        case .flash:
            return camera.photoFlashMode.title
        case .exposure:
            return String(format: "%+.1f EV", camera.exposureBias)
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
        case .focus:
            if isFocusSupported && !camera.manualControlsEnabled { camera.setManualControlsEnabled(true) }
            withAnimation(.easeOut(duration: 0.18)) {
                isMenuOpen = false
                activeMenuItem = item
            }
        case .exposure:
            withAnimation(.easeOut(duration: 0.18)) {
                isMenuOpen = false
                activeMenuItem = item
            }
        case .flash:
            let modes = PhotoFlashMode.allCases
            if let index = modes.firstIndex(of: camera.photoFlashMode) {
                camera.setPhotoFlashMode(modes[(index + 1) % modes.count])
            }
            dismissMenu()
        case .aspectRatio:
            let ratios = PhotoAspectRatio.allCases
            if let index = ratios.firstIndex(of: camera.photoAspectRatio) {
                withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                    camera.setPhotoAspectRatio(ratios[(index + 1) % ratios.count])
                }
            }
        case .lens:
            let lenses = PhotoLens.allCases
            if let index = lenses.firstIndex(of: camera.photoLens) {
                camera.setPhotoLens(lenses[(index + 1) % lenses.count])
            }
            dismissMenu()
        case .style:
            withAnimation(.easeOut(duration: 0.18)) {
                isMenuOpen = false
                activeMenuItem = .style
            }
        case .cinematic:
            withAnimation(.easeOut(duration: 0.18)) {
                isMenuOpen = false
                activeMenuItem = .cinematic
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
            modeButton(.photo)
            modeButton(.portrait)
        }
        .padding(3)
        .frame(width: 176, height: 42)
        .background(Color.black.opacity(0.14), in: Capsule())
        .camProGlass(Capsule())
        .overlay {
            Capsule()
                .stroke(Color.white.opacity(0.18), lineWidth: 0.7)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture mode")
    }

    private func modeButton(_ mode: CaptureMode) -> some View {
        let isSelected = displayedCaptureMode == mode
        return Button {
            withAnimation(.easeInOut(duration: 0.32)) {
                displayedCaptureMode = mode
            }
            camera.setCaptureMode(mode)
            focusPoint = nil
            dismissMenu()
        } label: {
            ZStack {
                if isSelected {
                    Capsule()
                        .fill(Color.white)
                        .overlay {
                            Capsule()
                                .stroke(Color.white.opacity(0.46), lineWidth: 0.8)
                        }
                        .camProGlass(Capsule())
                        .shadow(color: .black.opacity(0.34), radius: 8, y: 3)
                        .matchedGeometryEffect(id: "selectedCaptureMode", in: modeSelectionNamespace)
                }
                Text(mode.title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .tracking(0.75)
                    .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                    .contentTransition(.interpolate)
            }
            .frame(maxWidth: .infinity, minHeight: 34)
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
        case .lens: return "circle.circle"
        case .aspectRatio: return "viewfinder"
        case .flash: return "bolt.fill"
        case .exposure: return "sun.max"
        case .style: return "paintpalette"
        case .cinematic: return "camera.filters"
        case .settings: return "gearshape"
        }
    }

    var accessibilityLabel: String { title }
}

private struct CameraMenuRow: View {
    let item: CameraMenuItem
    let valueText: String?
    let isSelected: Bool
    let displayStyle: MenuDisplayStyle

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.systemImage)
                .font(.system(size: 14, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .frame(width: 24, height: 24)
                .foregroundStyle(.primary)

            if displayStyle == .iconsAndText {
                Text(item.title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                Spacer(minLength: 0)
            }

            if displayStyle == .iconsAndText, let valueText {
                Text(valueText)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
                .frame(width: displayStyle == .iconsOnly ? 44 : 192, height: 44)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isSelected ? CamProTheme.accent.opacity(0.22) : Color.white.opacity(0.07))
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(CamProTheme.accent.opacity(0.44), lineWidth: 0.8)
            }
        }
        .camProGlass(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct StyleGridPad: View {
    @Binding var tone: Double     // -100...100, vertical axis (up = brighter)
    @Binding var color: Double    // -100...100, horizontal axis (right = warmer)

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let dotSpacing: CGFloat = 11
            let columns = max(Int(size.width / dotSpacing), 1)
            let rows = max(Int(size.height / dotSpacing), 1)
            let handleInset: CGFloat = 14
            let handleX = handleInset + (size.width - (handleInset * 2)) * CGFloat((color + 100) / 200)
            let handleY = handleInset + (size.height - (handleInset * 2)) * CGFloat(1 - (tone + 100) / 200)

            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(0.08), .white.opacity(0.21)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .overlay {
                        RadialGradient(
                            colors: [Color.white.opacity(0.26), .clear],
                            center: .top,
                            startRadius: 0,
                            endRadius: size.width * 0.72
                        )
                        .blendMode(.screen)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.26), lineWidth: 0.8)
                    }

                ForEach(0..<rows, id: \.self) { row in
                    ForEach(0..<columns, id: \.self) { col in
                        Circle()
                            .fill(Color.white.opacity(0.38))
                            .frame(width: 2, height: 2)
                            .shadow(color: Color.white.opacity(0.58), radius: 3)
                            .position(
                                x: CGFloat(col) * dotSpacing + dotSpacing / 2,
                                y: CGFloat(row) * dotSpacing + dotSpacing / 2
                            )
                    }
                }

                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                    Circle()
                        .stroke(
                            AngularGradient(
                                colors: [.white, .gray, .white],
                                center: .center
                            ),
                            lineWidth: 3
                        )
                    Circle()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 8, height: 8)
                }
                .frame(width: 27, height: 27)
                .shadow(color: Color.black.opacity(0.30), radius: 5, y: 2)
                .shadow(color: .white.opacity(0.42), radius: 6)
                    .position(
                        x: handleX,
                        y: handleY
                    )
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let clampedX = min(max(value.location.x, 0), size.width)
                        let clampedY = min(max(value.location.y, 0), size.height)
                        color = Double((clampedX / size.width) * 200 - 100)
                        tone = Double((1 - clampedY / size.height) * 200 - 100)
                    }
            )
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
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(presets) { preset in
                    let isSelected = selectedStyle == preset
                    Button {
                        // A direct tap always chooses this exact style.
                        select(preset)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: preset.compactSymbol)
                                .font(.system(size: 15, weight: .medium))
                            Text(preset.compactTitle)
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .lineLimit(1)
                        }
                        .frame(width: 54, height: 54)
                        .foregroundStyle(isSelected ? Color.black : Color.primary)
                        .background(
                            isSelected ? CamProTheme.accent.opacity(0.78) : Color.white.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .stroke(Color.white.opacity(isSelected ? 0.42 : 0.18), lineWidth: 0.7)
                        }
                        .overlay(alignment: .topTrailing) {
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(5)
                            }
                        }
                    }
                    .buttonStyle(CameraPressStyle())
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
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

    var symbol: String {
        switch effect {
        case .off: return "circle.slash"
        case .classic: return "camera.aperture"
        case .portrait: return "person.crop.circle"
        case .anamorphic: return "rectangle.ratio.16.to.9"
        case .dream: return "sparkles"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                Text(effect.rawValue)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? Color.black : Color.primary)
            .frame(width: effect == .anamorphic ? 88 : 62, height: 58)
            .background(
                isSelected ? CamProTheme.accent.opacity(0.74) : Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(isSelected ? 0.44 : 0.16), lineWidth: 0.7)
            }
        }
        .buttonStyle(CameraPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PaletteSlider: View {
    @Binding var value: Double

    var body: some View {
        GeometryReader { proxy in
            let handleSize: CGFloat = 18
            let travel = max(proxy.size.width - handleSize, 1)
            let x = handleSize / 2 + travel * CGFloat(value / 100)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.black, .gray, .white],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: 8)
                    .overlay(Capsule().stroke(Color.white.opacity(0.34), lineWidth: 0.7))
                    .shadow(color: .white.opacity(0.34), radius: 4)

                Circle()
                    .fill(.white)
                    .frame(width: handleSize, height: handleSize)
                    .overlay(Circle().stroke(Color.black.opacity(0.16), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
                    .offset(x: x - handleSize / 2)
            }
            .frame(height: proxy.size.height)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        value = min(max(Double((gesture.location.x - handleSize / 2) / travel) * 100, 0), 100)
                    }
            )
        }
        .frame(height: 26)
        .accessibilityLabel("Palette intensity")
        .accessibilityValue("\(Int(value)) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + 5, 100)
            case .decrement: value = max(value - 5, 0)
            @unknown default: break
            }
        }
    }
}

private struct CameraControlDetail<Content: View>: View {
    let title: String
    var width: CGFloat = 332
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 44, height: 44)
                        .camProGlass(Circle())
                }
                .buttonStyle(CameraPressStyle())
                .accessibilityLabel("Close controls")
            }
            content()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 4)
        .frame(maxWidth: width)
        .background(Color.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .camProGlass(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.24), radius: 18, y: 8)
    }
}

private extension View {
    @ViewBuilder
    func camProGlass<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay {
                    shape.stroke(Color.white.opacity(0.24), lineWidth: 0.7)
                }
        }
    }
}

private struct CameraPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct FocusReticle: View {
    @State private var visible = false

    var body: some View {
        Rectangle()
            .stroke(Color.white, lineWidth: 1.5)
            .frame(width: 64, height: 64)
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
private struct CameraDial: View {
    @Binding var value: Double
    let limits: ClosedRange<Double>
    let label: String
    let start: String
    let end: String

    private var span: Double { limits.upperBound - limits.lowerBound }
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
                                     with: .color(.white.opacity(index.isMultiple(of: 5) ? 0.7 : 0.32)))
                    }
                    let indicator = CGRect(x: 4 + travel * fraction, y: 6, width: 4, height: size.height-12)
                    context.fill(Path(roundedRect: indicator, cornerRadius: 2), with: .color(CamProTheme.accent))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let ratio = min(1, max(0, (drag.location.x - 6) / travel))
                    let next = limits.lowerBound + span * Double(ratio)
                    if abs(next - value) > span / 500 || ratio == 0 || ratio == 1 { value = next }
                })
            }
            Image(systemName: end).frame(width: 20)
        }
        .font(.system(size: 14, weight: .medium))
        .frame(height: 48)
        .padding(.horizontal, 12)
        .background(.black.opacity(0.24), in: Capsule())
        .accessibilityElement(children: .ignore)
        .sensoryFeedback(.selection, trigger: Int(fraction * 10))
        .accessibilityLabel(label)
        .accessibilityValue(String(format: "%.2f", value))
        .accessibilityAdjustableAction { direction in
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
