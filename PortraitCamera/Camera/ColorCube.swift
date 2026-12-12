import CoreImage
import SwiftUI
import UniformTypeIdentifiers

struct ColorCube: Equatable {
    let name: String
    let size: Int
    let data: Data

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
        var n = 0
        var values = [Float]()
        for line in text.split(whereSeparator: { $0.isNewline }) {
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
                         data: values.withUnsafeBytes { Data($0) })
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

struct Grade: Equatable {
    var contrast = 1.0
    var saturation = 1.0
    var warmth = 0.0
    var lift = 0.0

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
                    let color = adjusted + SIMD3<Double>(warmth, 0, -warmth)
                    for i in 0..<3 { values.append(Float(min(1, max(0, color[i])))) }
                    values.append(1)
                }
            }
        }
        return ColorCube(name: "Custom", size: 17, data: values.withUnsafeBytes { Data($0) })
    }
}

struct LUTStudio: View {
    @ObservedObject var camera: CameraModel
    @State private var importing = false
    @State private var naming = false
    @State private var name = ""
    @State private var files: [URL] = []
    @State private var busy = false
    @State private var problem: String?
    @State private var grade = Grade()
    @State private var maker = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { maker.toggle() } label: {
                    Label(maker ? "Library" : "Make", systemImage: maker ? "books.vertical" : "slider.horizontal.3")
                }
                Spacer()
                Button("Import") { importing = true }
                Spacer()
                Button("Save") { name = ""; naming = true }.disabled(camera.styleAdjustment.cube == nil)
                Spacer()
                Button("Clear") { grade = Grade(); camera.setCube(nil) }
            }
            if busy { ProgressView() }
            else if maker {
                control("Contrast", $grade.contrast, 0.5...1.6)
                control("Saturation", $grade.saturation, 0...2)
                control("Warmth", $grade.warmth, -0.2...0.2)
                control("Fade", $grade.lift, -0.15...0.3)
            } else {
                if files.isEmpty {
                    Text("Import a 3D .cube or tap Make to create a look.").foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(files, id: \.self) { url in
                                let title = url.deletingPathExtension().lastPathComponent
                                HStack {
                                    Button(title) { read(url) }
                                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                }.padding(12).background(.thinMaterial, in: Capsule())
                            }
                        }
                    }
                }
                Text(camera.styleAdjustment.cube?.name ?? "Original").lineLimit(1)
                control("Mix", Binding(get: { camera.styleAdjustment.mix },
                    set: { value in camera.updateTexture { $0.mix = value } }), 0...1)
            }
        }
        .font(.footnote.weight(.medium))
        .disabled(busy)
        .onAppear { refresh() }
        .onChange(of: grade) { _, updated in
            if updated != Grade() { camera.setCube(updated.cube()) }
            else { camera.setCube(nil) }
        }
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

    private func control(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(label)
            Text(value.wrappedValue, format: .number.precision(.fractionLength(2))).monospacedDigit().frame(width: 45)
        }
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
                camera.setCube(ColorCube(name: url.deletingPathExtension().lastPathComponent, size: cube.size, data: cube.data))
            } catch { problem = error.localizedDescription }
        }
    }
}
