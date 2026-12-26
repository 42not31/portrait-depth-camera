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

struct MovieView<PickerBar: View, Gallery: View>: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var movie: MovieCamera
    let picker: PickerBar
    let gallery: Gallery
    @AppStorage("videoNativeDepth") private var useNative = true
    @State private var silentAlert = false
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

    init(camera: CameraModel, movie: MovieCamera, picker: PickerBar, gallery: Gallery) {
        self.camera = camera
        self.movie = movie
        self.picker = picker
        self.gallery = gallery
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
    private var canLeave: Bool {
        !authorizing && !recording && movie.phase != .saving && movie.phase != .starting
    }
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
        movie.start(front: front, depth: depth, audio: audio, native: useNative, look: look, orientation: orientation)
    }

    var body: some View {
        GeometryReader { geo in
            let side: CGFloat = landscape ? 92 : 0
            let usable = max(1, geo.size.width - side)
            let available = max(1, geo.size.height - (landscape ? 0 : 62))
            let width = min(usable, available * movie.aspect)
            let height = width / movie.aspect
            ZStack(alignment: .topLeading) {
                finder.frame(width: width, height: height)
                    .position(x: usable / 2, y: available / 2)
                VStack(spacing: 6) {
                    CameraGlassGroup { topBar }
                    if !panel { status }
                    Spacer(minLength: 0)
                    if panel && ready {
                        tools.transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    if landscape {
                        if !panel {
                            picker.disabled(!canLeave).opacity(canLeave ? 1 : 0)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else { controls }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(width: usable, height: available)
                if landscape {
                    VStack(spacing: 8) {
                        gallery.disabled(!canLeave).opacity(canLeave ? 1 : 0)
                        controls
                        flip
                    }
                    .frame(width: 88).padding(.vertical, 12)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 38, style: .continuous))
                    .position(x: geo.size.width - side / 2, y: geo.size.height / 2)
                } else {
                    HStack {
                        gallery.disabled(!canLeave)
                        Spacer(minLength: 4)
                        picker.disabled(!canLeave)
                        Spacer(minLength: 4)
                        flip
                    }
                    .padding(.horizontal, 20).frame(width: usable, height: 54)
                    .opacity(canLeave ? 1 : 0)
                    .offset(y: available + 8)
                }
            }
            .animation(animation, value: panel)
        }
        .padding(.vertical, 4)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; open() }
        .onDisappear {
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

    private var flip: some View {
        Button {
            front.toggle()
            open()
        } label: {
            Image(systemName: "camera.rotate").font(.system(size: 21))
                .frame(width: 46, height: 46).camProGlass(Circle())
        }
        .disabled(!ready && movie.phase != .unavailable)
        .opacity(canLeave ? 1 : 0)
        .accessibilityLabel("Switch camera")
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if canLeave {
                Button {
                    audio.toggle()
                    open()
                } label: {
                    Image(systemName: movie.sound ? "mic.fill" : "mic.slash.fill")
                        .frame(width: 44, height: 44).camProGlass(Circle())
                }
                .disabled(!ready && movie.phase != .unavailable)
                .accessibilityLabel(audio ? "Mute microphone" : "Enable microphone")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if recording {
                    Circle().frame(width: 8, height: 8)
                    Text(String(format: "%02d:%02d", movie.seconds / 60, movie.seconds % 60))
                        .monospacedDigit()
                }
                Text(movie.quality)
                if movie.aperture > 0 { Text(String(format: "ƒ %.1f", movie.aperture)) }
                else if movie.portraitEffect { Label("People", systemImage: "person.fill") }
                if !canLeave && !movie.sound { Image(systemName: "mic.slash.fill") }
            }.font(.caption.bold()).padding(.horizontal, 14).frame(height: 38).camProGlass(Capsule())
            Spacer(minLength: 0)
            if canLeave {
                Button { look.scope.toggle() } label: {
                    Text(look.scope ? "2.39" : (landscape ? "16:9" : "9:16"))
                        .font(.caption.bold()).frame(width: 54, height: 44).camProGlass(Capsule())
                }.disabled(!ready).accessibilityLabel("Change video aspect ratio")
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
        if movie.phase == .opening { return movie.preparing }
        if movie.phase == .starting { return "Starting recording…" }
        if let message = movie.message, message != "Saved to Photos" { return message }
        if movie.dim { return "More light needed for depth" }
        if movie.silentFallback { return "Microphone unavailable · Silent video" }
        if !recording && camera.tests.active { return "Advanced overrides active" }
        return movie.message
    }

    private var controls: some View {
        let layout = landscape ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            Button { panel.toggle() } label: {
                VStack(spacing: 3) {
                    Image(systemName: panel ? "chevron.down" : "camera.filters")
                    Text(look.lens == .off ? "Lens" : look.lens.rawValue)
                        .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                }.frame(width: 74, height: 46).camProGlass(Capsule())
            }.disabled(!ready).opacity(recording ? 0 : 1)
            if !landscape { Spacer(minLength: 0) }
            Button {
                panel = false
                if movie.phase == .unavailable { open() }
                else if recording { movie.endTake() }
                else if movie.silentFallback { silentAlert = true }
                else { requestRecording() }
            } label: {
                ZStack {
                    Circle().fill(.black.opacity(0.34))
                    Circle().strokeBorder(.white, lineWidth: 3)
                    if ready || recording {
                        RoundedRectangle(cornerRadius: recording ? 7 : 32, style: .continuous)
                            .fill(.white).frame(width: recording ? 29 : 62, height: recording ? 29 : 62)
                    } else if movie.phase == .unavailable {
                        Image(systemName: "arrow.clockwise").font(.title2)
                    } else { ProgressView().tint(.white) }
                }
                .frame(width: 76, height: 76).animation(animation, value: recording)
            }
            .disabled((!ready && !recording && movie.phase != .unavailable) || authorizing)
            .alert("Record without sound?", isPresented: $silentAlert) {
                Button("Record silently") { requestRecording() }
                Button("Cancel", role: .cancel) {}
            }
            .accessibilityLabel(movie.phase == .unavailable ? "Retry video" : (recording ? "Stop recording" : "Record video"))
            if !landscape { Spacer(minLength: 0) }
            Menu {
                Button {
                    useNative.toggle()
                    open()
                } label: {
                    Label("Prefer Apple Cinematic", systemImage: useNative ? "checkmark.circle.fill" : "circle")
                }
                Divider()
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
                    Text(movie.aperture > 0 || movie.portraitEffect ? depth.rawValue : "Depth off").font(.caption2.bold())
                }.frame(width: 74, height: 46).camProGlass(Capsule())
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
                if movie.hasStyle || look.lens == .anamorphic { Text("Movie look").foregroundStyle(.secondary) }
                Spacer()
                if look.lens == .anamorphic && movie.allowsFlares {
                    Toggle("Flare", isOn: $look.flares)
                }
                if movie.hasStyle { Toggle("Style", isOn: $look.style) }
                Spacer()
            }
            .toggleStyle(.button).font(.caption.bold())
            if audio && !movie.sound {
                Text("Microphone unavailable. Check access or switch off audio.").font(.caption)
            } else if movie.portraitEffect {
                Text("People only · Background blur follows visible people.").font(.caption).foregroundStyle(.secondary)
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
