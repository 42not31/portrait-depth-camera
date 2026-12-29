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

@MainActor
private final class EditSession: ObservableObject {
    @Published var image: UIImage?
    @Published var player: AVPlayer?
    @Published var loadError: String?
    @Published var problem: String?
    @Published var editing = false
    @Published var saving = false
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
        grade.needsColour || grade.crop != .original || grade.turns != 0 || silent || start > 0 || end < duration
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
                     toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 60))
    }

    func reset() {
        grade = EditGrade()
        start = 0
        end = duration
        silent = false
        player?.isMuted = false
        seek(0)
    }

    func save() {
        guard ready, !saving, changed else { return }
        player?.pause()
        saving = true
        saved = false
        progress = 0
        let dir = directory
        let data = sourceData, asset = player?.currentItem?.asset
        let recipe = grade, interval = frameTime, currentMix = mix
        let cut = VideoCut(start: start, end: end, silent: silent)
        let output = dir.appendingPathComponent("CamPro-" + UUID().uuidString)
            .appendingPathExtension(asset == nil ? "jpg" : "mov")
        export = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let data {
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
                try await EditRender.save(output, video: asset != nil)
                if let previous = self?.share { try? FileManager.default.removeItem(at: previous) }
                self?.share = output
                self?.saved = true
                self?.editing = false
            } catch {
                try? FileManager.default.removeItem(at: output)
                if !Task.isCancelled { self?.problem = error.localizedDescription }
            }
            self?.saving = false
            if Task.isCancelled { try? FileManager.default.removeItem(at: dir) }
        }
    }

    func cancel() { export?.cancel() }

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
    case film = "Film", adjust = "Adjust", crop = "Crop", trim = "Trim"
}
private enum Adjustment: String, CaseIterable {
    case light = "Exposure", contrast = "Contrast", highlights = "Highlights", warmth = "Warmth", colour = "Colour"
    var key: WritableKeyPath<EditGrade, Double> {
        switch self {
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
        case .highlights: return 0...1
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
        .navigationTitle(model.saved ? "Copy saved" : item.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.saving || model.editing)
        .interactiveDismissDisabled(model.editing || model.saving)
        .toolbar { controls }
        .onAppear { model.open(item) }
        .onDisappear { model.close() }
        .onChange(of: model.grade) { _, _ in model.updateGrade() }
        .onChange(of: model.silent) { _, value in model.player?.isMuted = value }
        .alert("Couldn’t save", isPresented: Binding(get: { model.problem != nil }, set: { _ in model.problem = nil })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.problem ?? "") }
        .confirmationDialog("Discard unsaved edits?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Discard edits", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        if model.editing && !model.saving {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if model.changed { confirm = true } else { model.editing = false }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save copy") { model.save() }.disabled(!model.changed).bold()
            }
        } else if model.ready && !model.saving {
            ToolbarItemGroup(placement: .primaryAction) {
                if let url = model.share ?? item.local ?? (model.player?.currentItem?.asset as? AVURLAsset)?.url {
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share")
                } else if let photo = model.original, let data = model.sourceData {
                    ShareLink(item: OriginalStill(data: data), preview: SharePreview("Photo", image: Image(uiImage: photo))) {
                        Image(systemName: "square.and.arrow.up")
                    }.accessibilityLabel("Share photo")
                }
                Button("Edit") {
                    model.saved = false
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
                        if item.movie { ProgressView(value: model.progress) } else { ProgressView() }
                        Text("Saving a copy…")
                        Button("Cancel") { model.cancel() }.frame(minHeight: 44)
                    }.frame(maxWidth: 320).padding()
                } else {
                    deck.frame(maxWidth: height == .compact ? 315 : 560)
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
            HStack(spacing: 8) {
                Picker("Edit", selection: $panel) {
                    ForEach(EditPanel.allCases.filter { item.movie ? $0 != .crop : $0 != .trim }, id: \.self) {
                        Text($0.rawValue).tag($0)
                    }
                }.pickerStyle(.segmented)
                Button { model.reset() } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Reset edits")
            }
            switch panel {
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
        }.padding(.horizontal, 14).padding(.bottom, 12)
    }

    private func pill(_ text: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 13).frame(minHeight: 44)
                .foregroundStyle(active ? Color.black : .white)
                .background(active ? Color.white : Color.white.opacity(0.1), in: Capsule())
        }.accessibilityAddTraits(active ? .isSelected : [])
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
        HStack {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(StillCrop.allCases, id: \.self) { value in
                        pill(value.rawValue, active: model.grade.crop == value) { model.grade.crop = value }
                    }
                }
            }
            Button { model.grade.turns = (model.grade.turns + 1) % 4 } label: {
                Image(systemName: "rotate.right").frame(width: 44, height: 44)
            }.accessibilityLabel("Rotate clockwise")
        }.frame(height: 96)
    }

    private var trim: some View {
        let gap = min(model.duration, 0.20)
        let control = Binding<Double>(get: { endHandle ? model.end : model.start }, set: { value in
            if endHandle {
                model.end = min(model.duration, max(value, model.start + gap))
                model.seek(max(model.start, model.end - 1.0/30))
            } else {
                model.start = max(0, min(value, model.end - gap))
                model.seek(model.start)
            }
        })
        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                pill(String(format: "In %.1fs", model.start), active: !endHandle) { endHandle = false; model.seek(model.start) }
                pill(String(format: "Out %.1fs", model.end), active: endHandle) { endHandle = true; model.seek(max(model.start, model.end - 1.0/30)) }
                Spacer(minLength: 0)
                if model.audio {
                    Button { model.silent.toggle() } label: {
                        Image(systemName: model.silent ? "speaker.slash" : "speaker.wave.2").frame(width: 44, height: 44)
                    }.accessibilityLabel(model.silent ? "Include audio" : "Remove audio")
                }
            }
            HStack {
                Slider(value: control, in: 0...max(0.01, model.duration)).accessibilityLabel(endHandle ? "Out point" : "In point")
                Button { model.seek(model.start); model.player?.play() } label: {
                    Image(systemName: "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("Play selection")
            }
        }
    }
}

