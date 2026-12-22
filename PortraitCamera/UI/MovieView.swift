import SwiftUI
import AVFoundation
import Photos

private struct MovieSurface: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer
    final class Surface: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.first?.frame = bounds
            CATransaction.commit()
        }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.layer.addSublayer(display)
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {}
}

struct MovieView: View {
    @ObservedObject var camera: CameraModel
    @StateObject private var movie: MovieCamera
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var look: FilmLook
    @State private var front: Bool
    @State private var depth = FilmDepth.natural
    @State private var audio = true
    @State private var panel = false
    @State private var target: CGPoint?
    @State private var trackRequested = false
    @State private var focusID = UUID()
    @State private var suspended = false
    @State private var permissionAlert = false
    @State private var authorizing = false
    @State private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    init(camera: CameraModel) {
        self.camera = camera
        _movie = StateObject(wrappedValue: MovieCamera(camera: camera))
        _front = State(initialValue: camera.isUsingFrontCamera)
        var selected = FilmLook()
        if camera.cinematicLensEffect != .off && camera.cinematicLensEffect != .swirl {
            selected.lens = camera.cinematicLensEffect
            selected.strength = camera.lensStrength
        }
        if !camera.tests.allows(.lens) { selected.lens = .off }
        selected.flares = camera.tests.allows(.streaks)
        _look = State(initialValue: selected)
    }

    private var recording: Bool { movie.phase == .recording }
    private var ready: Bool { movie.phase == .ready }
    private var landscape: Bool { heightClass == .compact }
    private var orientation: AVCaptureVideoOrientation {
        guard landscape else { return .portrait }
        return camera.videoOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
    }
    private var animation: Animation? {
        reduceMotion || !camera.tests.allows(.motion) ? nil : .snappy(duration: 0.22)
    }
    private func open() {
        target = nil
        panel = false
        movie.start(front: front, depth: depth, audio: audio, look: look, orientation: orientation)
    }

    var body: some View {
        GeometryReader { geo in
            let side: CGFloat = landscape ? 94 : 0
            let usable = max(1, geo.size.width - side)
            let width = min(usable, geo.size.height * movie.aspect)
            let height = width / movie.aspect
            ZStack {
                finder.frame(width: width, height: height)
                    .position(x: usable / 2, y: geo.size.height / 2)
                VStack(spacing: 8) {
                    topBar
                    status
                    Spacer(minLength: 0)
                    if panel && ready {
                        tools.transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    if !landscape { controls }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(width: usable)
                .position(x: usable / 2, y: geo.size.height / 2)
                if landscape {
                    controls.frame(width: side)
                        .position(x: geo.size.width - side / 2, y: geo.size.height / 2)
                }
            }
            .animation(animation, value: panel)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .foregroundStyle(.white)
        .tint(.white)
        .interactiveDismissDisabled()
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; open() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            movie.stop()
            releaseBackgroundTime()
        }
        .onChange(of: orientation) { _, value in movie.rotate(value); target = nil }
        .onChange(of: look) { _, value in movie.setLook(value) }
        .onChange(of: movie.phase) { _, phase in
            if phase == .ready || phase == .unavailable { releaseBackgroundTime() }
        }
        .onChange(of: scene) { _, value in
            if value == .background {
                suspended = true
                if backgroundTask == .invalid {
                    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish movie") {
                        releaseBackgroundTime()
                    }
                }
                movie.stop()
                if ready || movie.phase == .unavailable { releaseBackgroundTime() }
            } else if value == .active && suspended {
                suspended = false
                releaseBackgroundTime()
                open()
            }
        }
        .alert("Allow Photos access", isPresented: $permissionAlert) {
            Button("Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("CamPro needs permission to add your movies to Photos.") }
    }

    private func releaseBackgroundTime() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private var finder: some View {
        GeometryReader { proxy in
            MovieSurface(display: movie.display)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2).onEnded { focus($0.location, in: proxy.size, track: true) }
                        .exclusively(before: SpatialTapGesture().onEnded { focus($0.location, in: proxy.size, track: false) })
                )
                .overlay {
                    if let target {
                        Image(systemName: trackRequested ? "scope" : "viewfinder").font(.system(size: 50, weight: .light))
                            .shadow(radius: 4).position(target).allowsHitTesting(false)
                    }
                }
        }
    }

    private func focus(_ point: CGPoint, in size: CGSize, track: Bool) {
        if panel { panel = false; return }
        guard ready || recording, camera.tests.allows(.tapFocus), size.width > 0, size.height > 0 else { return }
        trackRequested = track && movie.aperture > 0
        movie.focus(CGPoint(x: point.x / size.width, y: point.y / size.height), track: trackRequested)
        let id = UUID()
        focusID = id
        withAnimation(animation) { target = point }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if focusID == id { withAnimation(animation) { target = nil } }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if !recording {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44).camProGlass(Circle())
                }.disabled(movie.phase == .saving || authorizing).accessibilityLabel("Back to still camera")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if recording {
                    Circle().frame(width: 8, height: 8)
                    Text(String(format: "%02d:%02d", movie.seconds / 60, movie.seconds % 60))
                        .monospacedDigit()
                } else {
                    Text("VIDEO").tracking(1.2)
                }
                Text("HD  30").foregroundStyle(.secondary)
                if movie.aperture > 0 { Text(String(format: "ƒ %.1f", movie.aperture)) }
                if !movie.sound { Image(systemName: "mic.slash.fill").accessibilityLabel("Silent") }
            }.font(.caption.bold()).padding(.horizontal, 14).frame(height: 38).camProGlass(Capsule())
            Spacer(minLength: 0)
            if !recording {
                Button {
                    front.toggle()
                    open()
                } label: {
                    Image(systemName: "camera.rotate").frame(width: 44, height: 44).camProGlass(Circle())
                }.disabled(!ready && movie.phase != .unavailable).accessibilityLabel("Switch camera")
            }
        }
    }

    @ViewBuilder private var status: some View {
        if movie.phase == .unavailable {
            Button("Resume video") { open() }.buttonStyle(.bordered)
        }
        if ready && movie.retryAvailable {
            Button("Retry saving clip") { movie.retry() }.buttonStyle(.bordered)
        }
        if let text = statusText {
            Text(text).font(.caption.weight(.semibold)).multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.68), in: Capsule()).allowsHitTesting(false)
        }
    }

    private var statusText: String? {
        if movie.phase == .saving { return "Saving movie…" }
        if movie.phase == .opening { return "Preparing video…" }
        if let message = movie.message, message != "Saved to Photos" { return message }
        if movie.dim { return "More light needed for depth" }
        if movie.aperture == 0 && depth != .off { return "Depth unavailable · Lens look only" }
        if !recording && camera.tests.active { return "Advanced overrides active" }
        return movie.message
    }

    private var controls: some View {
        let layout = landscape ? AnyLayout(VStackLayout(spacing: 20)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button { panel.toggle() } label: {
                VStack(spacing: 3) {
                    Image(systemName: panel ? "chevron.down" : "camera.filters")
                    Text(look.lens == .off ? "Lens" : look.lens.rawValue)
                        .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                }.frame(width: 80, height: 56).camProGlass(Capsule())
            }.disabled(!ready).opacity(recording ? 0 : 1)
            Button {
                panel = false
                if recording { movie.endTake() } else { requestRecording() }
            } label: {
                ZStack {
                    Circle().fill(.black.opacity(0.34))
                    Circle().strokeBorder(.white, lineWidth: 3)
                    if ready || recording {
                        RoundedRectangle(cornerRadius: recording ? 7 : 32, style: .continuous)
                            .fill(.white).frame(width: recording ? 29 : 62, height: recording ? 29 : 62)
                    } else { ProgressView().tint(.white) }
                }
                .frame(width: 76, height: 76).animation(animation, value: recording)
            }
            .disabled((!ready && !recording) || authorizing)
            .accessibilityLabel(recording ? "Stop recording" : "Record video")
            Menu {
                ForEach(FilmDepth.allCases, id: \.self) { choice in
                    Button {
                        depth = choice
                        open()
                    } label: {
                        if choice == depth { Label(choice.rawValue, systemImage: "checkmark") }
                        else { Text(choice.rawValue) }
                    }
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "circle.dashed.inset.filled")
                    Text(movie.aperture > 0 ? depth.rawValue : "Depth off").font(.caption2.bold())
                }.frame(width: 80, height: 56).camProGlass(Capsule())
            }.disabled(!movie.allowsDepth || (!ready && movie.phase != .unavailable)).opacity(recording ? 0 : 1)
        }
    }

    private var tools: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(CinematicLensEffect.allCases.filter { $0 != .swirl }) { lens in
                        Button {
                            look.lens = lens
                        } label: {
                            Text(lens == .off ? "Clean" : lens.rawValue)
                                .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(height: 44)
                                .foregroundStyle(look.lens == lens ? .black : .white)
                                .background(look.lens == lens ? Color.white : Color.clear, in: Capsule())
                        }.disabled(!movie.allowsLens)
                    }
                }
            }
            if look.lens != .off {
                HStack {
                    Text("Strength").font(.caption)
                    Slider(value: $look.strength, in: 0...1).accessibilityLabel("Lens strength")
                    Text(look.strength, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                }
            }
            HStack {
                Button(look.scope ? "2.39:1" : (landscape ? "16:9" : "9:16")) { look.scope.toggle() }
                    .frame(minWidth: 56, minHeight: 44)
                Spacer()
                if look.lens == .anamorphic && movie.allowsFlares {
                    Toggle("Flare", isOn: $look.flares)
                }
                if movie.hasStyle { Toggle("Style", isOn: $look.style) }
                Spacer()
                Button {
                    audio.toggle()
                    open()
                } label: {
                    Image(systemName: movie.sound ? "mic.fill" : "mic.slash.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(audio ? "Mute microphone" : "Enable microphone")
            }
            .toggleStyle(.button).font(.caption.bold())
            if audio && !movie.sound {
                Text("Silent recording. Allow microphone access in Settings.").font(.caption)
            } else if movie.aperture > 0 && camera.tests.allows(.tapFocus) {
                Text("Tap to shift focus. Double-tap to track a subject.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12).frame(maxWidth: 500)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .camProGlass(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func requestRecording() {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: movie.record()
        case .notDetermined:
            authorizing = true
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                DispatchQueue.main.async {
                    authorizing = false
                    if status == .authorized || status == .limited {
                        if !suspended && scene == .active { movie.record() }
                    } else { permissionAlert = true }
                }
            }
        default: permissionAlert = true
        }
    }
}
