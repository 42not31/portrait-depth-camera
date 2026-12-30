import SwiftUI
import UIKit
import AVFoundation
import Photos
import AVKit

private enum MovieTool: String, CaseIterable {
    case lens = "Lens", print = "Film", focus = "Focus", light = "Light"
}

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

private struct MicrophoneLevel: View {
    @ObservedObject var meter: RecordingLevel

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                let height = max(3, 17 * CGFloat(meter.value) * (i == 2 ? 1.3 : (i.isMultiple(of: 2) ? 0.58 : 0.95)))
                Capsule().fill(.white).frame(width: 2, height: height)
            }
        }
        .frame(width: 20, height: 24)
        .accessibilityLabel("Input level")
        .accessibilityValue(Text(meter.value.formatted(.percent)))
    }
}

struct MovieView<PickerBar: View>: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var movie: MovieCamera
    let picker: PickerBar
    @AppStorage("videoNativeDepth") private var useNative = true
    @AppStorage("videoFrame") private var frame: FilmFrame = .full
    @AppStorage("videoRate") private var rate = 60
    @State private var slow = false
    @State private var clean4K = false
    @State private var magnify = false
    @State private var slowRate = 60
    @AppStorage("videoGrid") private var grid = false
    @State private var tool: MovieTool = .lens
    @State private var bias = 0.0
    @State private var reviewing = false
    @State private var marksOn = false
    @State private var marks: [CGPoint] = []
    @State private var currentMark: Int?
    @State private var microphoneAlert = false
    @State private var diagnosticsVisible = false
    @State private var report = ""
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

    init(camera: CameraModel, movie: MovieCamera, picker: PickerBar) {
        self.camera = camera
        self.movie = movie
        self.picker = picker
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
    private func resetPoints() {
        target = nil
        marks.removeAll()
        currentMark = nil
    }

    private func open(speed: Int? = nil, slowMotion: Bool? = nil, uhd: Bool? = nil) {
        resetPoints()
        panel = false
        bias = 0
        look.frame = frame
        let wantsSlow = slowMotion ?? slow
        let requested = speed ?? (wantsSlow ? slowRate : rate)
        movie.start(front: front, depth: depth, audio: audio, native: useNative, look: look,
                    fps: requested, slow: wantsSlow, uhd: uhd ?? clean4K, orientation: orientation)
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
                    if panel && (ready || recording) {
                        tools.transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else if marksOn && movie.canSetFocus && (ready || recording) {
                        markStrip
                    }
                    if landscape {
                        if !panel && canLeave {
                            picker.disabled(!canLeave).opacity(canLeave ? 1 : 0)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else { controls }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(width: usable, height: available)
                if landscape {
                    VStack(spacing: 8) {
                        recent.disabled(!canLeave).opacity(canLeave ? 1 : 0)
                        controls
                        flip
                    }
                    .frame(width: 88).padding(.vertical, 12)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 38, style: .continuous))
                    .position(x: geo.size.width - side / 2, y: geo.size.height / 2)
                } else {
                    HStack {
                        recent.disabled(!canLeave)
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
            CamTouch.recording = false
            movie.stop()
            releaseBackgroundTime()
        }
        .onChange(of: panel) { _, visible in if !visible { magnify = false } }
        .onChange(of: tool) { _, new in if new != .focus { magnify = false } }
        .onChange(of: orientation) { _, value in movie.rotate(value); resetPoints() }
        .onChange(of: frame) { _, value in resetPoints(); look.frame = value }
        .onChange(of: movie.canSetFocus) { _, available in if !available { marksOn = false; resetPoints() } }
        .sheet(isPresented: $reviewing, onDismiss: {
            if scene == .active { open() } else { suspended = true }
        }) {
            CamProGallery(lastClip: movie.lastClip)
        }
        .onChange(of: look) { _, value in movie.setLook(value) }
        .cameraTick(front)
        .cameraTick(panel)
        .cameraTick(frame)
        .cameraTick(depth)
        .cameraTick(look.lens)
        .cameraTick(look.print)
        .cameraTick(focusID)
        .cameraTick(reviewing)
        .cameraTick(audio)
        .cameraTick(grid)
        .onChange(of: movie.phase) { old, phase in
            CamTouch.recording = phase == .starting || phase == .recording || phase == .saving
            if phase == .ready && old == .saving {
                CamTouch.play(movie.message == "Saved to Photos" ? .confirm : .tap)
            } else if phase == .unavailable { CamTouch.play(.warning) }
            if phase == .ready || phase == .unavailable { releaseBackgroundTime() }
            if phase == .ready {
                slow = movie.slowFactor > 1
                clean4K = movie.isUHD
                if !availableTools.contains(tool) { tool = .light }
            }
            if phase == .saving || phase == .opening { panel = false }
            if phase == .opening { bias = 0; resetPoints(); marksOn = false; tool = .lens }
        }
        .onChange(of: scene) { _, value in
            guard !reviewing else { return }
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
        .alert("Video diagnostics", isPresented: $diagnosticsVisible) {
            Button("Copy details") { UIPasteboard.general.string = report }
            Button("Done", role: .cancel) {}
        } message: { Text(report) }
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
            let loupe = magnify && ready && panel && tool == .focus && movie.canPull && !movie.tracking
            MovieSurface(display: movie.display)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(loupe ? 2 : 1)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2).onEnded { focus($0.location, in: proxy.size, track: true) }
                        .exclusively(before: SpatialTapGesture().onEnded { focus($0.location, in: proxy.size, track: false) })
                )
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.4, maximumDistance: 14)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .onEnded { value in
                            if case .second(true, let drag?) = value {
                                focus(drag.location, in: proxy.size, track: false, hold: true)
                            }
                        }
                )
                .overlay {
                    if grid {
                        Path { path in
                            for index in 1...2 {
                                let x = proxy.size.width * CGFloat(index) / 3
                                let y = proxy.size.height * CGFloat(index) / 3
                                path.move(to: CGPoint(x: x, y: 0))
                                path.addLine(to: CGPoint(x: x, y: proxy.size.height))
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                            }
                        }.stroke(.white.opacity(0.42), lineWidth: 0.65).allowsHitTesting(false)
                    }
                    SubjectReticle(readout: movie.readout)
                    if loupe {
                        VStack {
                            Text("2× preview").font(.caption.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.black.opacity(0.7), in: Capsule())
                                .padding(.top, 68)
                            Spacer()
                        }.allowsHitTesting(false)
                    }
                    if let target {
                        Image(systemName: trackRequested ? "scope" : "viewfinder").font(.system(size: 50, weight: .light))
                            .shadow(radius: 4)
                            .position(x: target.x * proxy.size.width, y: target.y * proxy.size.height)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private func focus(_ point: CGPoint, in size: CGSize, track: Bool, hold: Bool = false) {
        if panel { panel = false; return }
        guard ready || recording, camera.tests.allows(.tapFocus), size.width > 0, size.height > 0 else { return }
        guard movie.canSetFocus || movie.portraitEffect else { return }
        let normalized = CGPoint(x: min(1, max(0, point.x / size.width)), y: min(1, max(0, point.y / size.height)))
        if marksOn && movie.canSetFocus && marks.count < 2 {
            currentMark = marks.count
            marks.append(normalized)
        } else { currentMark = nil }
        aim(normalized, track: track, fixed: hold || currentMark != nil)
    }

    private func aim(_ point: CGPoint, track: Bool, fixed: Bool = false) {
        trackRequested = track && movie.fps <= 60 && !fixed
        movie.focus(point, track: track, fixed: fixed)
        let id = UUID()
        focusID = id
        withAnimation(animation) { target = point }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if focusID == id { withAnimation(animation) { target = nil } }
        }
    }

    private var markStrip: some View {
        HStack(spacing: 4) {
            if marks.count < 2 {
                Text(marks.isEmpty ? "Tap the frame to set A" : "Tap the frame to set B")
                    .font(.caption.weight(.medium)).padding(.leading, 12)
            }
            ForEach(marks.indices, id: \.self) { index in
                Button {
                    guard marks.indices.contains(index) else { return }
                    currentMark = index
                    aim(marks[index], track: false, fixed: true)
                } label: {
                    Text(index == 0 ? "A" : "B").bold().frame(width: 52, height: 44)
                        .foregroundStyle(currentMark == index ? Color.black : .white)
                        .background(currentMark == index ? Color.white : .clear, in: Capsule())
                }.accessibilityLabel(index == 0 ? "Focus on A" : "Focus on B")
            }
            Button { resetPoints(); movie.resumeFocus() } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
            }.accessibilityLabel("Set new focus points").disabled(marks.isEmpty)
            Button { marksOn = false; resetPoints(); movie.resumeFocus() } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44)
            }.accessibilityLabel("Close focus marks")
        }
        .padding(3).camProGlass(Capsule())
        .cameraTick(currentMark)
    }

    private var recent: some View {
        Button {
            panel = false
            movie.prepareReview()
            reviewing = true
        } label: {
            Image(systemName: movie.lastClip == nil ? "photo.on.rectangle" : "play.rectangle")
                .font(.title3).frame(width: 46, height: 46).camProGlass(Circle())
        }.disabled(!ready && movie.phase != .unavailable)
            .accessibilityLabel("Gallery and editor")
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

    private func changeSpeed(_ value: Int, slowed: Bool, uhd: Bool = false) {
        guard movie.phase == .unavailable ||
            (ready && (value != movie.fps || slowed != (movie.slowFactor > 1) || uhd != movie.isUHD)) else { return }
        CamTouch.play()
        if slowed { slowRate = value } else { rate = value }
        slow = slowed
        clean4K = uhd
        open(speed: value, slowMotion: slowed, uhd: uhd)
    }

    private func microphoneSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private func setAudio(_ enabled: Bool, phone: Bool = false) {
        audio = enabled
        movie.setMicrophone(enabled, preferPhone: phone)
    }

    private var diagnosticButton: some View {
        Button("Video diagnostics", systemImage: "waveform.path.ecg") {
            movie.diagnostics { text in
                report = text
                diagnosticsVisible = true
            }
        }
    }

    private var microphoneControl: some View {
        Menu {
            Text(movie.microphone.explanation)
            if audio && !movie.microphoneDetail.isEmpty { Text(movie.microphoneDetail) }
            if audio {
                if movie.microphone == .permission {
                    Button("Open Settings", systemImage: "gearshape") { microphoneSettings() }
                }
                Button("Reconnect microphone", systemImage: "arrow.clockwise") { setAudio(true) }
                if movie.microphone != .permission {
                    Button("Try iPhone microphone", systemImage: "iphone") { setAudio(true, phone: true) }
                }
                Button("Mute microphone", systemImage: "mic.slash") { setAudio(false) }
            } else {
                Button("Enable microphone", systemImage: "mic") { setAudio(true) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: movie.sound ? "mic.fill" : "mic.slash.fill")
                if movie.sound { MicrophoneLevel(meter: movie.meter) }
            }.frame(width: movie.sound ? 62 : 44, height: 44).camProGlass(Capsule())
        }
        .disabled(!ready)
        .accessibilityLabel("Microphone").accessibilityValue(movie.microphone.explanation)
    }

    @ViewBuilder private var speedChoices: some View {
        if ready && movie.slowFactor == 1 && !movie.isUHD {
            Section(movie.quality + " pixels") {
                Picker("Framing", selection: $frame) {
                    ForEach(FilmFrame.allCases, id: \.self) { choice in
                        Text(choice.title + " · " + frameTitle(choice)).tag(choice)
                    }
                }.pickerStyle(.inline)
            }
        }
        if !movie.ultraRates.isEmpty {
            Menu {
                Text("Full frame. Apply film and colour in the editor.")
                ForEach(movie.ultraRates, id: \.self) { value in
                    Button { changeSpeed(value, slowed: false, uhd: true) } label: {
                        if ready && movie.isUHD && value == movie.fps { Label("\(value) fps", systemImage: "checkmark") }
                        else { Text("\(value) fps") }
                    }
                }
            } label: {
                Label("4K · Clean", systemImage: "4k.tv")
            }
        }
        Section("HD · Video") {
            ForEach(movie.rates.filter { $0 <= 60 }, id: \.self) { value in
                Button { changeSpeed(value, slowed: false) } label: {
                    if ready && !movie.isUHD && movie.slowFactor == 1 && value == movie.fps { Label("\(value) fps", systemImage: "checkmark") }
                    else { Text("\(value) fps") }
                }
            }
        }
        if movie.rates.contains(60) || movie.rates.contains(120) || movie.rates.contains(240) {
            Section("Slow motion · 30 fps playback") {
                ForEach(movie.rates.filter { $0 >= 60 }, id: \.self) { value in
                    Button { changeSpeed(value, slowed: true) } label: {
                        let title = "\(value / 30)× slower · \(value) fps"
                        if ready && value == movie.fps && movie.slowFactor > 1 { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                }
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            if canLeave { microphoneControl }
            Spacer(minLength: 0)
            if canLeave {
                Menu {
                    speedChoices
                } label: {
                    HStack(spacing: 8) {
                        if movie.phase == .unavailable { Text("Format") }
                        else {
                            Text(movie.isUHD ? "4K" : (movie.slowFactor > 1 ? "\(movie.slowFactor)× slow" : frameTitle(frame)))
                            Text("\(movie.fps) fps")
                        }
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(minHeight: 44).padding(.horizontal, 14).camProGlass(Capsule())
                }.disabled(!ready && (movie.phase != .unavailable || (movie.rates.isEmpty && movie.ultraRates.isEmpty)))
                    .accessibilityLabel("Video frame and speed")
                    .accessibilityValue(movie.phase == .unavailable ? "Choose a format" : "\(movie.quality), \(movie.fps) frames per second")
            } else {
                HStack(spacing: 8) {
                    if recording {
                        Circle().frame(width: 8, height: 8)
                        Text(String(format: "%02d:%02d", movie.seconds / 60, movie.seconds % 60))
                            .monospacedDigit().contentTransition(.numericText())
                    } else { ProgressView().controlSize(.small) }
                    if movie.balanceLocked { Text("WB").font(.caption.bold()) }
                    if movie.sound { MicrophoneLevel(meter: movie.meter) }
                    else { Image(systemName: "mic.slash.fill") }
                }.font(.headline).padding(.horizontal, 16).frame(height: 42).camProGlass(Capsule())
            }
            Spacer(minLength: 0)
            if canLeave {
                Menu {
                    if ready {
                        if movie.canSetFocus || (movie.portraitEffect && camera.tests.allows(.tapFocus)) {
                            Button(movie.canSetFocus ? "Resume autofocus" : "Reset depth selection", systemImage: "viewfinder") {
                                currentMark = nil
                                movie.resumeFocus()
                            }
                        }
                        if movie.canPull {
                            Button("Pull focus", systemImage: "camera.macro") {
                                tool = .focus
                                panel = true
                                marksOn = false
                                resetPoints()
                            }
                        }
                        Toggle("Tap marks A and B", isOn: Binding(get: { marksOn }, set: {
                            marksOn = $0
                            if !$0 { movie.resumeFocus() }
                            panel = false
                            resetPoints()
                        })).disabled(!movie.canSetFocus)
                        if movie.canLockExposure && movie.shutter == .auto {
                            Toggle("Lock exposure", isOn: Binding(get: { movie.exposureLocked }, set: movie.lockExposure))
                        }
                        Toggle("Lock white balance", isOn: Binding(get: { movie.balanceLocked }, set: movie.lockBalance))
                            .disabled(!movie.canLockBalance)
                        Toggle("Grid", isOn: $grid)
                        Button("Exposure") { tool = .light; panel = true }
                        Divider()
                        Button("Reset video look") {
                            look = FilmLook(lens: .off, frame: frame, flares: movie.allowsFlares)
                            if movie.shutter != .auto { movie.setShutter(.auto) }
                            bias = 0
                            movie.expose(0)
                            if movie.balanceLocked { movie.lockBalance(false) }
                            if movie.exposureLocked { movie.lockExposure(false) }
                        }
                        Divider()
                    }
                    diagnosticButton
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).camProGlass(Circle())
                }.disabled(!ready && movie.phase != .unavailable).accessibilityLabel("Video controls")
            }
        }
    }

    private func frameTitle(_ choice: FilmFrame) -> String {
        choice == .full && !landscape ? "9:16" : choice.rawValue
    }

    @ViewBuilder private var status: some View {
        if movie.phase == .unavailable {
            HStack {
                Button("Retry") { open() }
                if movie.rates.contains(30) && (clean4K || slow || rate != 30) {
                    Button("Use HD 30") { changeSpeed(30, slowed: false) }
                }
            }.buttonStyle(.bordered)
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
        if movie.phase == .saving { return movie.makingSlowMotion ? "Preparing slow motion…" : "Saving movie…" }
        if movie.phase == .opening { return movie.preparing }
        if movie.phase == .starting { return "Starting recording…" }
        if let message = movie.message, message != "Saved to Photos" { return message }
        if movie.microphone == .permission { return "Microphone permission needed · Tap mic" }
        if movie.microphone == .checking { return "Checking microphone…" }
        if movie.microphone == .unavailable || movie.microphone == .noSignal {
            return recording ? "No microphone signal" : "No audio input · Tap mic to retry"
        }
        if movie.tracking { return "Tracking · Tap to stop" }
        if movie.trackLost { return "Tracking lost · Double-tap to follow again" }
        if movie.focusFixed { return "Focus held · Tap to release" }
        if movie.exposureLocked { return "Exposure locked" }
        if movie.shutter != .auto {
            return "1/\(movie.shutter.denominator(fps: movie.fps)) s  ·  ISO \(Int(movie.sensitivity.rounded()))"
        }
        if movie.isUHD && !recording { return "4K clean · Grade in Gallery" }
        if movie.slowFactor > 1 && !recording { return "Slow motion · Full frame, no effects" }
        if movie.dim { return "More light needed for depth" }
        if !audio && !recording { return "Microphone off" }
        if !recording && camera.tests.active { return "Advanced overrides active" }
        return movie.message
    }

    private var lightOnly: Bool { recording || movie.slowFactor > 1 || movie.isUHD }
    private var lightTitle: String {
        if movie.shutter != .auto { return movie.shutter.rawValue }
        return String(format: "%+.1f EV", bias)
    }

    private var controls: some View {
        let layout = landscape ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            Button {
                if !panel && lightOnly { tool = .light }
                panel.toggle()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: panel ? "chevron.down" : (lightOnly ? "plusminus" : "camera.filters"))
                    Text(lightOnly ? lightTitle : (look.print == .clean ? (look.lens == .off ? "Looks" : look.lens.rawValue) : look.print.rawValue))
                        .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                }.frame(width: 74, height: 46).camProGlass(Capsule())
            }.disabled(!ready && !recording)
                .accessibilityLabel(panel ? "Close controls" : (lightOnly ? "Adjust exposure and focus" : "Lens, film, focus and light"))
            if !landscape { Spacer(minLength: 0) }
            Button {
                panel = false
                if movie.phase == .unavailable { open() }
                else if recording { movie.endTake() }
                else if audio && !movie.sound { microphoneAlert = true }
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
            .alert("Check microphone", isPresented: $microphoneAlert) {
                if movie.microphone == .permission { Button("Settings") { microphoneSettings() } }
                Button("Retry") { setAudio(true) }
                if movie.microphone != .permission {
                    Button("Try iPhone microphone") { setAudio(true, phone: true) }
                }
                Button("Mute microphone") { setAudio(false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(movie.microphone.explanation + (movie.microphoneDetail.isEmpty ? "" : "\n" + movie.microphoneDetail))
            }
            .accessibilityLabel(movie.phase == .unavailable ? "Retry video" : (recording ? "Stop recording" : "Record video"))
            if !landscape { Spacer(minLength: 0) }
            if recording && movie.canPull {
                Button {
                    let hide = panel && tool == .focus
                    tool = .focus
                    panel = !hide
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "viewfinder")
                        Text("Focus").font(.caption2.bold())
                    }.frame(width: 74, height: 46).camProGlass(Capsule())
                }.accessibilityLabel("Focus controls")
            } else {
            Menu {
                if movie.fps > 30 || movie.isUHD {
                    Text("Depth is available in HD at 30 fps or below.")
                    Button("Use depth at 30 fps") {
                        if depth == .off { depth = .natural }
                        changeSpeed(30, slowed: false)
                    }
                } else {
                    Button {
                        useNative.toggle()
                        open()
                    } label: {
                        Label("Prefer Apple Cinematic", systemImage: useNative ? "checkmark.circle.fill" : "circle")
                    }
                    Divider()
                    ForEach(FilmDepth.allCases, id: \.self) { choice in
                        Button {
                            guard choice != depth else { return }
                            let changeCamera = depth == .off || choice == .off
                            depth = choice
                            if changeCamera { open() } else { movie.adjustDepth(choice) }
                        } label: {
                            if choice == depth { Label(choice.rawValue, systemImage: "checkmark") }
                            else { Text(choice.rawValue) }
                        }
                    }
                }
            } label: {
                VStack(spacing: 3) {
                    if movie.aperture > 0 {
                        Text(String(format: "ƒ %.1f", movie.aperture)).monospacedDigit().font(.subheadline.bold())
                    } else { Image(systemName: movie.portraitEffect ? "person.fill" : "circle.dashed") }
                    Text(movie.aperture > 0 ? "Cinematic" : (movie.portraitEffect ? "People" : "Depth off"))
                        .font(.caption2.bold())
                }.frame(width: 74, height: 46).camProGlass(Capsule())
            }.disabled(!movie.allowsDepth || (!ready && movie.phase != .unavailable)).opacity(recording ? 0 : 1)
            }
        }
    }

    private var availableTools: [MovieTool] {
        MovieTool.allCases.filter { tool in
            switch tool {
            case .lens, .print: return movie.slowFactor == 1 && !movie.isUHD
            case .light: return true
            case .focus: return movie.canPull
            }
        }
    }

    private var tools: some View {
        VStack(spacing: 6) {
            if !recording && availableTools.count > 1 {
                CameraRail(options: availableTools, selected: $tool)
            }
            if tool == .focus && movie.canPull {
                PullControls(camera: movie, readout: movie.readout, magnify: $magnify, allowLoupe: ready && !movie.tracking)
            } else if tool == .light || lightOnly {
                MovieLightControls(movie: movie, bias: $bias, recording: recording)
            } else if tool == .lens {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(CinematicLensEffect.allCases.filter { $0 != .swirl }) { lens in
                                chip(lens == .off ? "Clean" : lens.rawValue, selected: look.lens == lens) {
                                    look.lens = lens
                                }.id(lens).disabled(!movie.allowsLens)
                            }
                        }
                    }.onChange(of: look.lens, initial: true) { _, lens in
                        reader.scrollTo(lens, anchor: .center)
                    }
                }
                if look.lens != .off && movie.allowsLens {
                    HStack {
                        CameraDial(value: $look.strength, limits: 0...1, label: "Lens strength", start: "minus", end: "plus")
                        Text(look.strength, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                            .frame(minWidth: 38)
                        if look.lens == .anamorphic && movie.allowsFlares {
                            Button { look.flares.toggle() } label: {
                                Image(systemName: look.flares ? "sparkles" : "sparkle")
                                    .frame(width: 44, height: 44)
                            }.accessibilityLabel("Highlight flares").accessibilityValue(look.flares ? "On" : "Off")
                        }
                    }
                }
                if !landscape && camera.tests.allows(.tapFocus) && (movie.portraitEffect || movie.canSetFocus) {
                    Text(movie.portraitEffect ? "Tap a person for background blur. Tap elsewhere to keep detail." :
                        (movie.fps <= 60 ? "Tap to focus. Hold to lock. Double-tap to track." : "Tap to focus. Hold to keep the distance."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(FilmPrint.allCases, id: \.self) { print in
                            chip(print.rawValue, selected: look.print == print) { look.print = print }
                                .disabled(!movie.allowsFilm)
                        }
                    }
                }
                if look.print != .clean && movie.allowsFilm {
                    CameraDial(value: $look.density, limits: 0...1, label: "Film strength", start: "minus", end: "plus")
                }
                if movie.hasStyle {
                    Toggle("Include current Photo style", isOn: $look.style)
                        .font(.subheadline).frame(minHeight: 44).tint(Color(white: 0.5))
                } else {
                    Text("Set a style or LUT in Photo to use it here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12).frame(maxWidth: 500)
        .cameraPanel()
    }

    private func chip(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        CamChoice(title: text, selected: selected, action: action)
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

private struct MovieLightControls: View {
    @ObservedObject var movie: MovieCamera
    @Binding var bias: Double
    let recording: Bool
    private var automatic: Bool { movie.shutter == .auto }

    private var shutter: some View {
        Menu {
            Text("Choose a shutter, then set ISO with the dial.")
            ForEach(movie.exposureChoices, id: \.self) { angle in
                Button { movie.setShutter(angle) } label: {
                    let name = title(angle)
                    if movie.shutter == angle { Label(name, systemImage: "checkmark") }
                    else { Text(name) }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(automatic ? "Shutter" : movie.shutter.rawValue)
                Image(systemName: "chevron.down").font(.caption2)
            }.frame(minWidth: 55, minHeight: 44)
        }.accessibilityLabel("Shutter angle or speed").accessibilityValue(title(movie.shutter))
    }

    private func title(_ setting: MotionShutter) -> String {
        switch setting {
        case .half, .quarter:
            return "\(setting.rawValue) · 1/\(setting.denominator(fps: movie.fps)) s"
        default: return setting.rawValue
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                if movie.exposureChoices.count > 1 { shutter }
                Spacer(minLength: 2)
                if movie.canLockExposure && automatic {
                    Button { movie.lockExposure(!movie.exposureLocked) } label: {
                        Label("AE", systemImage: movie.exposureLocked ? "lock.fill" : "lock.open")
                            .frame(minWidth: 48, minHeight: 44)
                    }.accessibilityLabel(movie.exposureLocked ? "Unlock exposure" : "Lock exposure")
                }
                if movie.canLockBalance {
                    Button { movie.lockBalance(!movie.balanceLocked) } label: {
                        Label("WB", systemImage: movie.balanceLocked ? "lock.fill" : "lock.open")
                            .frame(minWidth: 48, minHeight: 44)
                    }.accessibilityLabel(movie.balanceLocked ? "Unlock white balance" : "Lock white balance")
                }
                Button("Reset") {
                    if !automatic { movie.setShutter(.auto) }
                    if movie.exposureLocked { movie.lockExposure(false) }
                    if movie.balanceLocked { movie.lockBalance(false) }
                    bias = 0
                    movie.expose(0)
                }.frame(minWidth: 48, minHeight: 44)
            }.font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            HStack(spacing: 8) {
                if !automatic {
                    CameraDial(value: Binding(get: { log2(movie.sensitivity) }, set: {
                        movie.setShutter(movie.shutter, iso: exp2($0))
                    }), limits: log2(movie.isoBounds.lowerBound)...log2(movie.isoBounds.upperBound),
                    label: "ISO", start: "sun.min", end: "sun.max", haptics: !recording)
                    Text("ISO \(Int(movie.sensitivity.rounded()))")
                } else if movie.biasRange.lowerBound < movie.biasRange.upperBound {
                    CameraDial(value: Binding(get: { bias }, set: {
                        let next = ($0 * 10).rounded() / 10
                        if bias != next { bias = next; movie.expose(next) }
                    }), limits: movie.biasRange, label: "Exposure", start: "sun.min", end: "sun.max", haptics: !recording)
                        .disabled(movie.exposureLocked).opacity(movie.exposureLocked ? 0.5 : 1)
                    Text(String(format: "%+.1f EV", bias))
                }
            }.font(.caption.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
        }
    }
}
