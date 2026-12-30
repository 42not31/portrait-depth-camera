import AVFoundation
import SwiftUI
import Vision

// Only the reticle and the focus rail observe these updates. Do not invalidate
// the whole camera view while the operator is pulling focus.
final class FocusReadout: ObservableObject {
    @Published var lens: Float?
    @Published var target: CGRect?
    @Published var first: Float?
    @Published var second: Float?
    @Published var pulling = false

    func reset() {
        lens = nil
        target = nil
        first = nil
        second = nil
        pulling = false
    }
}

struct SubjectReticle: View {
    @ObservedObject var readout: FocusReadout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { geo in
            if let box = readout.target {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(.white, lineWidth: 1.4)
                    .shadow(color: .black.opacity(0.85), radius: 2)
                    .frame(width: box.width * geo.size.width, height: box.height * geo.size.height)
                    .position(x: box.midX * geo.size.width, y: box.midY * geo.size.height)
                    .animation(reduceMotion ? nil : .linear(duration: 0.08), value: box)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// Vision owns the request and sequence on a single worker. All other state belongs
// to the capture queue. A dropped frame never accumulates work or camera buffers.
final class SubjectFollower {
    private let worker = DispatchQueue(label: "campro.tracking", qos: .userInitiated)
    private let owner: DispatchQueue
    private var sequence = VNSequenceRequestHandler()
    private var request: VNTrackObjectRequest?
    private var generation = 0
    private var pending = false
    private var lastFrame = -Double.infinity
    private var lastSeen = -Double.infinity
    private var seed: CGPoint?
    private(set) var active = false

    init(owner: DispatchQueue) { self.owner = owner }

    func stop() {
        guard active else { return }
        active = false
        generation &+= 1
        seed = nil
        worker.async { [self] in
            request = nil
            sequence = VNSequenceRequestHandler()
        }
    }

    func begin(_ point: CGPoint) {
        stop()
        active = true
        seed = point
        lastFrame = -.infinity
        lastSeen = CACurrentMediaTime()
    }

    func update(_ buffer: CVPixelBuffer, crop: CGRect, result: @escaping (CGRect?) -> Void) {
        let now = CACurrentMediaTime()
        guard active else { return }
        let heat = ProcessInfo.processInfo.thermalState
        if heat == .critical || now - lastSeen > 0.85 {
            stop()
            result(nil)
            return
        }
        let economy = heat == .serious || ProcessInfo.processInfo.isLowPowerModeEnabled
        guard !pending, now - lastFrame > (economy ? 0.20 : 0.09) else { return }
        lastFrame = now
        pending = true
        let point = seed
        seed = nil
        let ticket = generation
        let scale = min(1, 512 / max(crop.width, crop.height))
        let image = CIImage(cvPixelBuffer: buffer).cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        worker.async { [self] in
            let box = autoreleasepool { locate(image, seed: point) }
            owner.async { [self] in
                pending = false
                guard active, ticket == generation, CACurrentMediaTime() - now < 0.35,
                      let box else { return }
                lastSeen = now
                result(box)
            }
        }
    }

    private func locate(_ image: CIImage, seed: CGPoint?) -> CGRect? {
        if let seed {
            let size = min(image.extent.width, image.extent.height) * 0.21
            let w = size / image.extent.width, h = size / image.extent.height
            let box = CGRect(x: min(1-w, max(0, seed.x-w/2)),
                             y: min(1-h, max(0, 1-seed.y-h/2)), width: w, height: h)
            let next = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
            next.trackingLevel = .fast
            request = next
        }
        guard let request else { return nil }
        do { try sequence.perform([request], on: image, orientation: .up) } catch { return nil }
        guard let observation = request.results?.first as? VNDetectedObjectObservation,
              observation.confidence >= 0.55 else { return nil }
        let b = observation.boundingBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !b.isNull, b.width > 0.035, b.height > 0.035 else { return nil }
        request.inputObservation = observation
        return CGRect(x: b.minX, y: 1-b.maxY, width: b.width, height: b.height)
    }
}

struct PullControls: View {
    let camera: MovieCamera
    @ObservedObject var readout: FocusReadout
    @Binding var magnify: Bool
    let allowLoupe: Bool
    @AppStorage("focusPullSeconds") private var duration = 1.5

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                mark("A", value: $readout.first)
                mark("B", value: $readout.second)
                Spacer(minLength: 0)
                if allowLoupe {
                    Button { magnify.toggle() } label: {
                        Image(systemName: magnify ? "minus.magnifyingglass" : "plus.magnifyingglass")
                            .frame(width: 44, height: 44)
                    }.accessibilityLabel(magnify ? "Full preview" : "Magnify preview two times")
                }
                Menu {
                    ForEach([0.6, 1.5, 3.0, 5.0], id: \.self) { value in
                        Button { duration = value } label: {
                            if value == duration { Label(String(format: "%.1f s", value), systemImage: "checkmark") }
                            else { Text(String(format: "%.1f s", value)) }
                        }
                    }
                    Divider()
                    Button("Clear both marks") { readout.first = nil; readout.second = nil }
                } label: {
                    Text(String(format: "%.1f s", duration)).monospacedDigit().frame(minWidth: 54, minHeight: 44)
                }.accessibilityLabel("Focus pull duration").accessibilityValue("\(duration) seconds")
                Button("Auto") { camera.resumeFocus() }.frame(minWidth: 48, minHeight: 44)
            }.font(.subheadline.weight(.semibold))
            if let position = readout.lens {
                HStack {
                    CameraDial(value: Binding(get: { Double(readout.lens ?? position) }, set: {
                        readout.lens = Float($0)
                        camera.pull(to: Float($0), seconds: 0)
                    }), limits: 0...1, label: "Lens position, near to far", start: "flower", end: "mountain.2", haptics: allowLoupe)
                    Text(String(format: "%02d", Int((position * 100).rounded())))
                        .font(.footnote.monospacedDigit()).frame(width: 28)
                }
            } else {
                Button("Hold current distance") { camera.holdDistance() }
                    .frame(maxWidth: .infinity, minHeight: 44).background(.white.opacity(0.1), in: Capsule())
            }
        }
    }

    private func mark(_ title: String, value: Binding<Float?>) -> some View {
        Button {
            CamTouch.play()
            if let target = value.wrappedValue { camera.pull(to: target, seconds: duration) }
            else { value.wrappedValue = readout.lens }
        } label: {
            Text(value.wrappedValue == nil ? "Set \(title)" : title)
                .frame(width: 56, height: 44)
                .foregroundStyle(value.wrappedValue == nil ? Color.white : .black)
                .background(value.wrappedValue == nil ? Color.white.opacity(0.1) : .white, in: Capsule())
        }.disabled(value.wrappedValue == nil && (readout.lens == nil || readout.pulling))
            .accessibilityLabel(value.wrappedValue == nil ? "Store distance \(title)" : "Pull focus to \(title)")
            .contextMenu {
                Button("Replace with current distance") { value.wrappedValue = readout.lens }
                    .disabled(readout.lens == nil || readout.pulling)
                Button("Clear mark") { value.wrappedValue = nil }
            }
    }
}
