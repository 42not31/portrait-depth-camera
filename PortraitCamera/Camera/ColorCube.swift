import CoreImage
import SwiftUI
import UniformTypeIdentifiers

struct ColorCube: Equatable {
    let name: String
    let size: Int
    let data: Data
    var recipe: Grade? = nil

    func apply(to image: CIImage, amount: Double) -> CIImage {
        guard amount > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        let result = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": size, "inputCubeData": data, "inputColorSpace": space
        ])
        if amount == 1 { return result }
        return image.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: result, kCIInputTimeKey: amount
        ])
    }

    enum CubeError: LocalizedError {
        case format, name
        var errorDescription: String? {
            switch self {
            case .format: return "Choose a 3D .cube file with a 2–65 point grid, standard 0–1 domain and size under 20 MB."
            case .name: return "Use a different preset name with letters, numbers, spaces or dashes."
            }
        }
    }

    static func read(_ url: URL) throws -> ColorCube {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "cube",
              let length = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              length < 20_000_000 else { throw CubeError.format }
        let text = try String(contentsOf: url, encoding: .utf8)
        var recipe: Grade?
        var n = 0
        var values = [Float]()
        for line in text.split(whereSeparator: { $0.isNewline }) {
            if line.hasPrefix("# CamPro2 "), line.count < 1024,
               let bytes = Data(base64Encoded: String(line.dropFirst(10))),
               let value = try? JSONDecoder().decode(Grade.self, from: bytes), value.valid {
                recipe = value
            }
            let fields = line.prefix(while: { $0 != "#" }).split(whereSeparator: { $0.isWhitespace })
            guard let key = fields.first else { continue }
            switch key {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard n == 0, fields.count == 2, let size = Int(fields[1]), (2...65).contains(size)
                else { throw CubeError.format }
                n = size
                values.reserveCapacity(n*n*n*4)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let expected: Float = key == "DOMAIN_MIN" ? 0 : 1
                guard fields.count == 4, fields.dropFirst().allSatisfy({ Float($0) == expected })
                else { throw CubeError.format }
            default:
                guard fields.count == 3, values.count < n*n*n*4 else { throw CubeError.format }
                for field in fields {
                    guard let value = Float(field), value.isFinite, abs(value) <= 64 else { throw CubeError.format }
                    values.append(value)
                }
                values.append(1)
            }
        }
        guard n > 0, values.count == n*n*n*4 else { throw CubeError.format }
        return ColorCube(name: url.deletingPathExtension().lastPathComponent, size: n,
                         data: values.withUnsafeBytes { Data($0) }, recipe: recipe)
    }

    static var folder: URL { URL.documentsDirectory.appending(path: "Looks", directoryHint: .isDirectory) }

    func save(as title: String) throws -> URL {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...48).contains(trimmed.count),
              trimmed.allSatisfy({ $0.isLetter || $0.isNumber || " -_".contains($0) }) else { throw CubeError.name }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let url = Self.folder.appendingPathComponent(trimmed).appendingPathExtension("cube")
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CubeError.name }
        var text = "LUT_3D_SIZE \(size)\n"
        if let recipe {
            let encoded = try JSONEncoder().encode(recipe).base64EncodedString()
            text += "# CamPro2 \(encoded)\n"
        }
        data.withUnsafeBytes { bytes in
            let floats = bytes.bindMemory(to: Float.self)
            for i in stride(from: 0, to: floats.count, by: 4) {
                text += "\(floats[i]) \(floats[i+1]) \(floats[i+2])\n"
            }
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }
}

struct Grade: Equatable, Codable {
    var contrast = 1.0
    var saturation = 1.0
    var warmth = 0.0
    var lift = 0.0

    var tint = 0.0
    var shadows = 0.0
    var highlights = 0.0

    var valid: Bool {
        GradeControl.allCases.allSatisfy { $0.range.contains(self[keyPath: $0.path]) }
    }

    func cube() -> ColorCube {
        var values = [Float]()
        values.reserveCapacity(17*17*17*4)
        for b in 0...16 {
            for g in 0...16 {
                for r in 0...16 {
                    let rgb = SIMD3<Double>(Double(r), Double(g), Double(b)) / 16
                    let luma = rgb.x * 0.2126 + rgb.y * 0.7152 + rgb.z * 0.0722
                    let chroma = (rgb - luma) * saturation + luma
                    let adjusted = (chroma - 0.5) * contrast + 0.5 + lift * (1 - luma)
                    let shadowWeight = (1 - luma) * (1 - luma)
                    let temperature = warmth + shadows * shadowWeight + highlights * luma * luma
                    let color = adjusted + SIMD3<Double>(temperature, -tint, -temperature)
                    for i in 0..<3 { values.append(Float(min(1, max(0, color[i])))) }
                    values.append(1)
                }
            }
        }
        return ColorCube(name: "Custom", size: 17, data: values.withUnsafeBytes { Data($0) }, recipe: self)
    }
}

private enum GradeControl: String, CaseIterable {
    case contrast = "Contrast", saturation = "Saturation", warmth = "Warmth", tint = "Tint"
    case lift = "Fade", shadows = "Shadow warmth", highlights = "Highlight warmth"

    var path: WritableKeyPath<Grade, Double> {
        switch self {
        case .contrast: return \.contrast
        case .saturation: return \.saturation
        case .warmth: return \.warmth
        case .tint: return \.tint
        case .lift: return \.lift
        case .shadows: return \.shadows
        case .highlights: return \.highlights
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .contrast: return 0.5...1.6
        case .saturation: return 0...2
        case .lift: return -0.15...0.3
        default: return -0.2...0.2
        }
    }
}

struct LUTStudio: View {
    let camera: CameraModel
    @ObservedObject var styles: StyleSession
    @State private var importing = false
    @State private var naming = false
    @State private var name = ""
    @State private var files: [URL] = []
    @State private var busy = false
    @State private var problem: String?
    @State private var grade = Grade()
    @State private var maker = false
    @State private var channel = GradeControl.contrast

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    grade = styles.value.cube?.recipe ?? Grade()
                    maker.toggle()
                } label: {
                    Label(maker ? "Library" : "Create", systemImage: maker ? "square.stack" : "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16).frame(height: 40)
                        .background(.white, in: Capsule()).frame(height: 44)
                }
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Button { importing = true } label: {
                        Image(systemName: "square.and.arrow.down").frame(width: 44, height: 44)
                    }.accessibilityLabel("Import LUT")
                    Button { name = ""; naming = true } label: {
                        Image(systemName: "bookmark").frame(width: 44, height: 44)
                    }
                    .disabled(styles.value.cube == nil || styles.generating)
                    .accessibilityLabel("Save LUT")
                    Button { grade = Grade(); camera.setCube(nil) } label: {
                        Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                    }.accessibilityLabel("Clear LUT")
                }.background(.white.opacity(0.09), in: Capsule())
            }
            if busy { ProgressView() }
            else if maker {
                gradeControls
            } else {
                library
            }
        }
        .font(.subheadline.weight(.medium))
        .disabled(busy)
        .cameraTick(maker)
        .cameraTick(styles.value.cube?.name)
        .onAppear { refresh() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do { read(try result.get()) } catch { problem = error.localizedDescription }
        }
        .alert("Save LUT", isPresented: $naming) {
            TextField("Preset name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") { save() }
        }
        .alert("LUT Studio", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private var library: some View {
        VStack(spacing: 10) {
            if files.isEmpty {
                Text("Create a look or import a .cube file.").foregroundStyle(.secondary)
                    .frame(minHeight: 48)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(files, id: \.self) { url in
                            let title = url.deletingPathExtension().lastPathComponent
                            HStack(spacing: 0) {
                                Button(title) { read(url) }.padding(.leading, 14).frame(minHeight: 44)
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                                }.accessibilityLabel("Share " + title)
                            }.background(.white.opacity(0.1), in: Capsule())
                        }
                    }
                }
            }
            LabeledContent(styles.value.cube?.name ?? "Original",
                           value: styles.value.mix.formatted(.percent.precision(.fractionLength(0))))
                .lineLimit(1)
            CameraDial(value: Binding(get: { styles.value.mix }, set: { amount in
                camera.updateTexture { $0.mix = amount }
            }), limits: 0...1, label: "LUT intensity", start: "minus", end: "plus")
                .disabled(styles.value.cube == nil)
                .opacity(styles.value.cube == nil ? 0.42 : 1)
        }
    }

    private var gradeControls: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(GradeControl.allCases, id: \.self) { item in
                        Button(item.rawValue) { channel = item }
                            .padding(.horizontal, 14).frame(height: 44)
                            .foregroundStyle(channel == item ? Color.black : .white)
                            .background(channel == item ? Color.white : .white.opacity(0.1), in: Capsule())
                    }
                }
            }
            HStack {
                Text(grade[keyPath: channel.path], format: .number.precision(.fractionLength(2)))
                    .monospacedDigit().frame(width: 56)
                CameraDial(value: Binding(get: { grade[keyPath: channel.path] }, set: { amount in
                    grade[keyPath: channel.path] = amount
                    camera.previewGrade(grade)
                }), limits: channel.range, label: channel.rawValue, start: "minus", end: "plus")
                Button { grade[keyPath: channel.path] = Grade()[keyPath: channel.path]; camera.previewGrade(grade) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Reset " + channel.rawValue)
            }
            Menu("Starting look", systemImage: "wand.and.stars") {
                Button("Daylight") { start(Grade(contrast: 1.06, saturation: 1.08, warmth: 0.015)) }
                Button("Dusk") { start(Grade(contrast: 1.08, saturation: 0.87, lift: 0.04, shadows: -0.08, highlights: 0.1)) }
                Button("Silver") { start(Grade(contrast: 1.18, saturation: 0, lift: 0.045)) }
                Button("Neutral") { start(Grade()) }
            }.frame(minHeight: 44)
        }
        .cameraTick(channel)
    }

    private func start(_ value: Grade) {
        grade = value
        camera.previewGrade(value)
    }

    private func refresh() {
        files = ((try? FileManager.default.contentsOfDirectory(at: ColorCube.folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "cube" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func read(_ url: URL) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let cube = try await Task.detached { try ColorCube.read(url) }.value
                camera.setCube(cube)
                maker = false
            } catch { problem = error.localizedDescription }
        }
    }

    private func save() {
        guard let cube = camera.styleAdjustment.cube else { return }
        let title = name
        busy = true
        Task {
            defer { busy = false }
            do {
                let url = try await Task.detached { try cube.save(as: title) }.value
                refresh()
                maker = false
                camera.setCube(ColorCube(name: url.deletingPathExtension().lastPathComponent, size: cube.size, data: cube.data, recipe: cube.recipe))
            } catch { problem = error.localizedDescription }
        }
    }
}
