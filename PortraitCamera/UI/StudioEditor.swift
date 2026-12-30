import SwiftUI
import AVKit
import Photos
import CoreTransferable
import UniformTypeIdentifiers

private struct OriginalStill: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .image) { item in item.data }
    }
}

private struct EditSnapshot: Equatable {
    let grade: EditGrade
    let start, end: Double
    let silent: Bool
}

@MainActor
private final class EditSession: ObservableObject {
    @Published var image: UIImage?
    @Published var player: AVPlayer?
    @Published var loadError: String?
    @Published var problem: String?
    @Published var editing = false
    @Published var saving = false
    @Published var committing = false
    @Published var frameSaved = false
    @Published var exportingFrame = false
    @Published var progress: Float = 0
    @Published var share: URL?
    @Published var saved = false
    @Published var grade = EditGrade()
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var silent = false
    private(set) var duration = 0.0
    private(set) var audio = false
    private(set) var original: UIImage?
    private(set) var sourceData: Data?
    private var frameTime = CMTime.invalid
    private var mix: AVAudioMix?
    private var request: PHImageRequestID?
    private var work: Task<Void, Never>?
    private var grading: Task<Void, Never>?
    private var export: Task<Void, Never>?
    private var generation = 0
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Edit-" + UUID().uuidString, isDirectory: true)
    var ready: Bool { image != nil || player != nil }
    var changed: Bool {
        grade.needsColour || grade.transforms || silent || start > 0 || end < duration
    }

    var step: Double { frameTime.isNumeric ? frameTime.seconds : 1.0 / 30 }
    var snapshot: EditSnapshot { EditSnapshot(grade: grade, start: start, end: end, silent: silent) }
    func restore(_ state: EditSnapshot) {
        let jump = start != state.start || end != state.end
        grade = state.grade
        start = state.start
        end = state.end
        silent = state.silent
        if jump { seek(start) }
    }

    func open(_ item: GalleryItem) {
        guard !ready else { return }
        generation += 1
        let token = generation
        loadError = nil
        if let url = item.local {
            loadVideo(AVURLAsset(url: url), mix: nil)
            return
        }
        guard let media = item.asset else { loadError = EditError.load.localizedDescription; return }
        if item.movie {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .current
            request = PHImageManager.default().requestAVAsset(forVideo: media, options: options) { [weak self] asset, mix, _ in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.request = nil
                    guard let asset else { self.loadError = EditError.load.localizedDescription; return }
                    self.loadVideo(asset, mix: mix)
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.version = .current
            request = PHImageManager.default().requestImageDataAndOrientation(for: media, options: options) { [weak self] data, _, _, _ in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.request = nil
                    guard let data else { self.loadError = EditError.load.localizedDescription; return }
                    self.work = Task { [weak self] in
                        let bitmap = await Task.detached(priority: .userInitiated) { EditRender.thumbnail(data) }.value
                        guard let self, !Task.isCancelled else { return }
                        guard let bitmap else { self.loadError = EditError.photo.localizedDescription; return }
                        self.sourceData = data
                        let ui = UIImage(cgImage: bitmap)
                        self.original = ui
                        self.image = ui
                    }
                }
            }
        }
    }

    private func loadVideo(_ asset: AVAsset, mix: AVAudioMix?) {
        work = Task { [weak self] in
            do {
                let duration = try await asset.load(.duration).seconds
                guard duration.isFinite, duration > 0,
                      let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditError.load }
                let interval = try await track.load(.minFrameDuration)
                let rate = try await track.load(.nominalFrameRate)
                let sound = try await asset.loadTracks(withMediaType: .audio)
                guard let self, !Task.isCancelled else { return }
                self.duration = duration
                self.end = duration
                self.audio = !sound.isEmpty
                self.mix = mix
                if interval.isNumeric, interval.seconds >= 1.0/240, interval.seconds <= 1 {
                    self.frameTime = interval
                } else if rate.isFinite && rate >= 1 && rate <= 240 {
                    self.frameTime = CMTime(seconds: 1 / Double(rate), preferredTimescale: 60000)
                }
                let current = AVPlayerItem(asset: asset)
                current.audioMix = mix
                self.player = AVPlayer(playerItem: current)
            } catch {
                if !Task.isCancelled { self?.loadError = EditError.load.localizedDescription }
            }
        }
    }

    func updateGrade() {
        grading?.cancel()
        let current = grade
        let bitmap = original?.cgImage
        let asset = player?.currentItem?.asset
        let interval = frameTime
        grading = Task { [weak self] in
            try? await Task.sleep(nanoseconds: asset == nil ? 42_000_000 : 130_000_000)
            guard !Task.isCancelled else { return }
            if let bitmap {
                let result = await Task.detached(priority: .userInitiated) {
                    EditRender.preview(bitmap, grade: current)
                }.value
                if !Task.isCancelled, let result { self?.image = UIImage(cgImage: result) }
            } else if let asset {
                let result = await EditRender.previewComposition(asset, grade: current, frameTime: interval)
                if !Task.isCancelled { self?.player?.currentItem?.videoComposition = result }
            }
        }
    }

    func seek(_ seconds: Double) {
        player?.pause()
        player?.currentItem?.cancelPendingSeeks()
        player?.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 60000)
        player?.currentItem?.reversePlaybackEndTime = CMTime(seconds: start, preferredTimescale: 60000)
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 60000),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func reset() {
        grade = EditGrade()
        start = 0
        end = duration
        silent = false
        player?.isMuted = false
        seek(0)
    }

    func save(frameOnly: Bool = false) {
        guard ready, !saving, frameOnly ? player != nil : changed else { return }
        let time = player?.currentTime().seconds ?? start
        let position = min(max(start, end - step), max(start, time.isFinite ? time : start))
        exportingFrame = frameOnly
        CamTouch.play(.tap)
        player?.pause()
        saving = true
        saved = false
        progress = 0
        let dir = directory
        let data = sourceData, asset = player?.currentItem?.asset
        let recipe = grade, interval = frameTime, currentMix = mix
        let cut = VideoCut(start: start, end: end, silent: silent)
        let output = dir.appendingPathComponent("CamPro-" + UUID().uuidString)
            .appendingPathExtension(asset == nil || frameOnly ? "jpg" : "mov")
        export = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let asset, frameOnly {
                    try await EditRender.frame(asset, at: position, grade: recipe, output: output)
                } else if let data {
                    try await Task.detached(priority: .userInitiated) {
                        try autoreleasepool { try EditRender.photo(data, grade: recipe, output: output) }
                    }.value
                } else if let asset {
                    try await EditRender.video(asset: asset, mix: currentMix, grade: recipe,
                        cut: cut, frameTime: interval, output: output) { [weak self] amount in
                            Task { @MainActor in self?.progress = amount }
                        }
                } else { throw EditError.load }
                try Task.checkCancellation()
                self?.committing = true
                try await EditRender.save(output, video: asset != nil && !frameOnly)
                CamTouch.play(.confirm)
                if frameOnly {
                    self?.frameSaved = true
                    try? FileManager.default.removeItem(at: output)
                } else {
                    if let previous = self?.share { try? FileManager.default.removeItem(at: previous) }
                    self?.share = output
                    self?.saved = true
                    self?.editing = false
                }
            } catch {
                try? FileManager.default.removeItem(at: output)
                if !Task.isCancelled { self?.problem = error.localizedDescription }
            }
            self?.committing = false
            self?.saving = false
            if self == nil { try? FileManager.default.removeItem(at: dir) }
        }
    }

    func cancel() { if !committing { export?.cancel() } }

    func close() {
        generation += 1
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        work?.cancel()
        grading?.cancel()
        player?.pause()
        if !saving { try? FileManager.default.removeItem(at: directory) }
    }
}

private enum EditPanel: String, CaseIterable {
    case trim = "Trim", film = "Film", lut = "LUT", adjust = "Adjust", crop = "Crop"
}
private enum Adjustment: String, CaseIterable {
    case light = "Exposure", contrast = "Contrast", highlights = "Highlights", warmth = "Warmth", colour = "Colour"
    case shadows = "Shadows", vibrance = "Vibrance", vignette = "Vignette"
    var key: WritableKeyPath<EditGrade, Double> {
        switch self {
        case .shadows: return \.shadows
        case .vibrance: return \.vibrance
        case .vignette: return \.vignette
        case .light: return \.light
        case .contrast: return \.contrast
        case .highlights: return \.highlights
        case .warmth: return \.warmth
        case .colour: return \.colour
        }
    }
    var limits: ClosedRange<Double> {
        switch self {
        case .light: return -2...2
        case .highlights, .vignette: return 0...1
        default: return -1...1
        }
    }
}

struct StudioEditor: View {
    let item: GalleryItem
    @StateObject private var model = EditSession()
    @State private var panel = EditPanel.film
    @State private var adjustment = Adjustment.light
    @State private var endHandle = false
    @State private var compare = false
    @ObservedObject private var picks = GalleryPicks.shared
    @State private var past: [EditSnapshot] = []
    @State private var future: [EditSnapshot] = []
    @State private var baseline: EditSnapshot?
    @State private var replay: EditSnapshot?
    @State private var lastEdit = -Double.infinity
    @State private var importing = false
    @State private var loadingLUT = false
    @State private var files: [URL] = []
    @State private var confirm = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let error = model.loadError {
                ContentUnavailableView {
                    Label("Unavailable", systemImage: "exclamationmark.icloud")
                } description: { Text(error) } actions: {
                    Button("Retry") { model.open(item) }
                }
            } else if !model.ready {
                ProgressView("Loading original…")
            } else {
                workspace
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .navigationTitle(model.saved && !model.editing ? "Copy saved" : item.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.saving || model.editing)
        .interactiveDismissDisabled(model.editing || model.saving)
        .toolbar { controls }
        .onAppear { model.open(item) }
        .onDisappear { model.close() }
        .onChange(of: model.grade) { _, _ in model.updateGrade() }
        .onChange(of: model.silent) { _, value in model.player?.isMuted = value }
        .onChange(of: model.snapshot) { old, new in record(old, new) }
        .cameraTick(model.silent)
        .cameraTick(compare)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            if let url = try? result.get() { loadCube(url) }
        }
        .alert("Frame saved to Photos", isPresented: $model.frameSaved) { Button("OK") {} }
        .alert("CamPro", isPresented: Binding(get: { model.problem != nil }, set: { _ in model.problem = nil })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.problem ?? "") }
        .confirmationDialog("Discard unsaved edits?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Discard edits", role: .destructive) {
                if let baseline { model.restore(baseline) }
                model.editing = false
                CamTouch.play(.warning)
            }
            Button("Keep editing", role: .cancel) {}
        }
    }

    private func record(_ old: EditSnapshot, _ new: EditSnapshot) {
        guard model.editing else { return }
        if replay == new { replay = nil; return }
        let now = CACurrentMediaTime()
        if now - lastEdit > 0.32 || past.isEmpty {
            past.append(old)
            if past.count > 24 { past.removeFirst() }
        }
        lastEdit = now
        future.removeAll()
    }

    private func restore(_ state: EditSnapshot) {
        replay = state
        lastEdit = -.infinity
        model.restore(state)
        CamTouch.play(.tap)
    }

    private func loadCube(_ url: URL) {
        guard !loadingLUT else { return }
        loadingLUT = true
        Task {
            defer { loadingLUT = false }
            do {
                let cube = try await Task.detached(priority: .userInitiated) { try ColorCube.read(url) }.value
                guard model.editing && !model.saving else { return }
                model.grade.cube = cube
                model.grade.mix = 1
                CamTouch.play(.confirm)
            } catch { model.problem = error.localizedDescription }
        }
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        if model.editing && !model.saving {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    CamTouch.play()
                    if model.snapshot != baseline { confirm = true } else { model.editing = false }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save copy") { model.save() }.disabled(!model.changed || loadingLUT).bold()
            }
        } else if model.ready && !model.saving {
            ToolbarItemGroup(placement: .primaryAction) {
                if let id = item.asset?.localIdentifier, !model.saved {
                    Button { picks.toggle(id) } label: {
                        Image(systemName: picks.ids.contains(id) ? "heart.fill" : "heart")
                    }.accessibilityLabel(picks.ids.contains(id) ? "Remove from Picks" : "Add to Picks")
                }
                if let url = model.share ?? item.local ?? (model.player?.currentItem?.asset as? AVURLAsset)?.url {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share")
                } else if let photo = model.original, let data = model.sourceData {
                    ShareLink(item: OriginalStill(data: data), preview: SharePreview("Photo", image: Image(uiImage: photo))) {
                        Image(systemName: "square.and.arrow.up")
                    }.accessibilityLabel("Share photo")
                }
                Button("Edit") {
                    CamTouch.play(.tap)
                    model.player?.pause()
                    baseline = model.snapshot
                    past.removeAll()
                    future.removeAll()
                    replay = nil
                    panel = item.movie ? .trim : .film
                    model.editing = true
                }
            }
        }
    }


    private var workspace: some View {
        let layout = height == .compact && model.editing ?
            AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 10))
        return layout {
            canvas
            if model.editing {
                if model.saving {
                    VStack(spacing: 12) {
                        if item.movie && !model.exportingFrame { ProgressView(value: model.progress) } else { ProgressView() }
                        Text("Saving a copy…")
                        if !model.committing { Button("Cancel") { model.cancel() }.frame(minHeight: 44) }
                    }.frame(maxWidth: 320).padding()
                } else {
                    deck.frame(maxWidth: height == .compact ? 342 : 560)
                        .transition(.opacity)
                }
            }
        }.animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.editing)
    }

    @ViewBuilder private var canvas: some View {
        if let player = model.player {
            VideoPlayer(player: player).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let image = model.image {
            Image(uiImage: (compare ? model.original : nil) ?? image)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.2, pressing: { compare = $0 }, perform: {})
                .accessibilityLabel("Photo. Hold to compare with the original.")
        }
    }

    private var deck: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                CameraRail(options: EditPanel.allCases.filter { item.movie || $0 != .trim }, selected: $panel)
                Menu {
                    Button("Undo", systemImage: "arrow.uturn.backward") {
                        if let state = past.popLast() { future.append(model.snapshot); restore(state) }
                    }.disabled(past.isEmpty)
                    Button("Redo", systemImage: "arrow.uturn.forward") {
                        if let state = future.popLast() { past.append(model.snapshot); restore(state) }
                    }.disabled(future.isEmpty)
                    Button("Reset edits", systemImage: "arrow.counterclockwise") {
                        lastEdit = -.infinity
                        model.reset()
                        CamTouch.play(.tap)
                    }.disabled(!model.changed)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("Edit history and reset")
            }
            switch panel {
            case .lut: lut
            case .film: film
            case .adjust: corrections
            case .crop: crop
            case .trim: trim
            }
            if !item.movie {
                Text(item.live ? "Saves a still copy. Live motion stays in the original." :
                        "Saves a JPEG copy. Hold the photo to compare.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(10).cameraPanel().padding(.horizontal, 8).padding(.bottom, 4)
    }

    private func pill(_ text: String, active: Bool, action: @escaping () -> Void) -> some View {
        CamChoice(title: text, selected: active) {
            lastEdit = -.infinity
            action()
            CamTouch.play()
        }
    }

    private var lut: some View {
        VStack(spacing: 8) {
            HStack {
                Menu {
                    Button("Import .cube", systemImage: "folder") { importing = true }
                    ForEach(files, id: \.self) { url in
                        Button(url.deletingPathExtension().lastPathComponent) { loadCube(url) }
                    }
                } label: {
                    Label(model.grade.cube?.name ?? "Choose LUT", systemImage: "square.stack.3d.up")
                        .lineLimit(1).frame(minHeight: 44)
                }.disabled(loadingLUT)
                Spacer()
                if loadingLUT { ProgressView() }
                else if model.grade.cube != nil {
                    Button { model.grade.cube = nil; CamTouch.play() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("Remove LUT")
                }
            }.padding(.horizontal, 10)
            CameraDial(value: $model.grade.mix, limits: 0...1, label: "LUT intensity", start: "minus", end: "plus")
                .disabled(model.grade.cube == nil).opacity(model.grade.cube == nil ? 0.3 : 1)
        }.task {
            files = await Task.detached {
                ((try? FileManager.default.contentsOfDirectory(at: ColorCube.folder, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension.lowercased() == "cube" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }.value
        }
    }

    private var film: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(FilmPrint.allCases, id: \.self) { value in
                        pill(value.rawValue, active: value == model.grade.film) { model.grade.film = value }
                    }
                }
            }
            CameraDial(value: $model.grade.intensity, limits: 0...1, label: "Film intensity",
                       start: "minus", end: "plus")
                .disabled(model.grade.film == .clean).opacity(model.grade.film == .clean ? 0.3 : 1)
        }
    }

    private var corrections: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Adjustment.allCases, id: \.self) { value in
                        pill(value.rawValue, active: value == adjustment) { adjustment = value }
                    }
                }
            }
            HStack {
                CameraDial(value: Binding(get: { model.grade[keyPath: adjustment.key] },
                    set: { model.grade[keyPath: adjustment.key] = $0 }),
                    limits: adjustment.limits, label: adjustment.rawValue, start: "minus", end: "plus")
                Button(String(format: "%+.2f", model.grade[keyPath: adjustment.key])) {
                    model.grade[keyPath: adjustment.key] = 0
                }.font(.caption.monospacedDigit()).frame(minWidth: 44, minHeight: 44).accessibilityHint("Reset adjustment")
            }
        }
    }

    private var crop: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(StillCrop.allCases, id: \.self) { value in
                        pill(value.rawValue, active: model.grade.crop == value) { model.grade.crop = value; model.grade.offset = 0 }
                    }
                }
            }
            HStack {
                Button { model.grade.mirror.toggle(); CamTouch.play() } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Mirror horizontally")
                CameraDial(value: $model.grade.offset, limits: -1...1, label: "Crop position", start: "minus", end: "plus")
                    .disabled(model.grade.crop == .original).opacity(model.grade.crop == .original ? 0.3 : 1)
                Button { model.grade.turns = (model.grade.turns + 1) % 4; CamTouch.play() } label: {
                    Image(systemName: "rotate.right").frame(width: 44, height: 44)
                }.accessibilityLabel("Rotate clockwise")
            }
        }
    }

    private var trim: some View {
        let gap = min(model.duration, max(0.20, model.step))
        let control = Binding<Double>(get: { endHandle ? model.end : model.start }, set: { value in
            if endHandle {
                model.end = min(model.duration, max(value, model.start + gap))
                model.seek(max(model.start, model.end - model.step))
            } else {
                model.start = max(0, min(value, model.end - gap))
                model.seek(model.start)
            }
        })
        return VStack(spacing: 6) {
            if let asset = model.player?.currentItem?.asset {
                ClipStrip(asset: asset, duration: model.duration, start: model.start, end: model.end,
                          editingEnd: endHandle, position: control)
            }
            HStack(spacing: 1) {
                pill(String(format: "In %.3fs", model.start), active: !endHandle) { endHandle = false; model.seek(model.start) }
                pill(String(format: "Out %.3fs", model.end), active: endHandle) { endHandle = true; model.seek(max(model.start, model.end - model.step)) }
                Spacer(minLength: 0)
                if model.audio {
                    Button { model.silent.toggle() } label: {
                        Image(systemName: model.silent ? "speaker.slash" : "speaker.wave.2").frame(width: 44, height: 44)
                    }.accessibilityLabel(model.silent ? "Include audio" : "Remove audio")
                }
            }
            HStack(spacing: 4) {
                Button { control.wrappedValue -= model.step; CamTouch.play() } label: {
                    Image(systemName: "backward.frame.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("Move boundary one frame earlier")
                Button { model.seek(model.start); model.player?.play(); CamTouch.play(.tap) } label: {
                    Image(systemName: "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("Play selection")
                Button { control.wrappedValue += model.step; CamTouch.play() } label: {
                    Image(systemName: "forward.frame.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("Move boundary one frame later")
                Spacer(minLength: 0)
                Button { model.save(frameOnly: true) } label: {
                    Label("Save frame", systemImage: "photo").font(.subheadline.weight(.medium))
                        .lineLimit(1).minimumScaleFactor(0.8).frame(minHeight: 44)
                }.disabled(loadingLUT)
            }
        }
    }
}

// Keep the thumbnails independent of the grade and the drag position.
private struct ClipStrip: View {
    let asset: AVAsset
    let duration, start, end: Double
    let editingEnd: Bool
    @Binding var position: Double
    @State private var frames: [Int: UIImage] = [:]

    var body: some View {
        GeometryReader { box in
            let width = max(1, box.size.width)
            let left = width * CGFloat(start / duration)
            let right = width * CGFloat(end / duration)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { i in
                        Color.white.opacity(0.12).overlay {
                            if let frame = frames[i] { Image(uiImage: frame).resizable().scaledToFill() }
                        }.clipped()
                    }
                }
                Color.black.opacity(0.64).frame(width: left)
                Color.black.opacity(0.64).frame(width: max(0, width - right)).offset(x: right)
                Rectangle().strokeBorder(.white, lineWidth: 1.5)
                    .frame(width: max(1, right - left)).offset(x: left)
                Capsule().fill(.white).frame(width: 6).offset(x: max(0, min(width - 6, (editingEnd ? right : left) - 3)))
            }.clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    position = duration * Double(min(1, max(0, drag.location.x / width)))
                }.onEnded { _ in CamTouch.play() })
        }
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(editingEnd ? "Out point" : "In point")
        .accessibilityValue(String(format: "%.3f seconds", position))
        .accessibilityAdjustableAction { direction in
            position += direction == .increment ? 0.1 : -0.1
        }
        .task {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 160, height: 160)
            for i in 0..<8 {
                let time = CMTime(seconds: (Double(i) + 0.5) * duration / 8, preferredTimescale: 60000)
                let result = try? await generator.image(at: time)
                guard !Task.isCancelled else { return }
                if let result { frames[i] = UIImage(cgImage: result.image) }
            }
        }
    }
}
