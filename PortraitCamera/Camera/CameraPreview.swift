import AVFoundation
import SwiftUI
import UIKit

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let zoomFactor: CGFloat
    let deviceZoomFactor: CGFloat
    let videoOrientation: AVCaptureVideoOrientation
    let isMirrored: Bool
    let onTap: (CGPoint, CGPoint) -> Void
    let onHold: (CGPoint, CGPoint) -> Void
    var onZoomChanged: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.apply(
            session: session,
            onTap: onTap,
            onHold: onHold,
            orientation: videoOrientation,
            isMirrored: isMirrored,
            digitalZoom: max(1.0, zoomFactor / max(deviceZoomFactor, 1.0)),
            onZoomChanged: onZoomChanged
        )
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        // Keep the live layer stable. Reassigning the session and transform on
        // every SwiftUI state update can interrupt preview rendering while a
        // menu, mode, or aspect-ratio control is being used.
        view.apply(
            session: session,
            onTap: onTap,
            onHold: onHold,
            orientation: videoOrientation,
            isMirrored: isMirrored,
            digitalZoom: max(1.0, zoomFactor / max(deviceZoomFactor, 1.0)),
            onZoomChanged: onZoomChanged
        )
    }
}

final class PreviewView: UIView {
    private let previewLayer = AVCaptureVideoPreviewLayer()
    private var lastDigitalZoom: CGFloat = 1.0
    private weak var configuredConnection: AVCaptureConnection?
    private var lastOrientation: AVCaptureVideoOrientation?
    private var lastMirroring: Bool?
    private var pinchStartZoom: CGFloat = 1.0

    var onTap: ((CGPoint, CGPoint) -> Void)?
    var onHold: ((CGPoint, CGPoint) -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    private func configureView() {
        backgroundColor = .black
        clipsToBounds = true
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.45
        addGestureRecognizer(hold)
        tap.require(toFail: hold)
        addGestureRecognizer(tap)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
    }

    func apply(
        session: AVCaptureSession,
        onTap: @escaping (CGPoint, CGPoint) -> Void,
        onHold: @escaping (CGPoint, CGPoint) -> Void,
        orientation: AVCaptureVideoOrientation,
        isMirrored: Bool,
        digitalZoom: CGFloat,
        onZoomChanged: ((CGFloat) -> Void)? = nil
    ) {
        if previewLayer.session !== session {
            previewLayer.session = session
        }
        self.onTap = onTap
        self.onHold = onHold
        self.onZoomChanged = onZoomChanged
        // Replacing a camera input can replace its connection without changing
        // the device orientation or the user's mirroring preference.
        if configuredConnection !== previewLayer.connection {
            configuredConnection = previewLayer.connection
            lastOrientation = nil
            lastMirroring = nil
        }
        setVideoOrientation(orientation)
        setVideoMirroring(isMirrored)
        setDigitalZoom(digitalZoom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.bounds = bounds
        previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func setVideoOrientation(_ orientation: AVCaptureVideoOrientation) {
        guard lastOrientation != orientation,
              let connection = previewLayer.connection,
              connection.isVideoOrientationSupported else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        connection.videoOrientation = orientation
        CATransaction.commit()
        lastOrientation = orientation
    }

    func setVideoMirroring(_ isMirrored: Bool) {
        guard lastMirroring != isMirrored,
              let connection = previewLayer.connection,
              connection.isVideoMirroringSupported else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = isMirrored
        CATransaction.commit()
        lastMirroring = isMirrored
    }

    func setDigitalZoom(_ factor: CGFloat) {
        let clamped = min(max(factor, 1.0), 5.0)
        guard abs(lastDigitalZoom - clamped) > 0.001 else { return }
        lastDigitalZoom = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.setAffineTransform(CGAffineTransform(scaleX: clamped, y: clamped))
        previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard onZoomChanged != nil else { return }
        if gesture.state == .began {
            pinchStartZoom = lastDigitalZoom
        }
        guard gesture.state == .began || gesture.state == .changed else { return }
        let desired = min(max(pinchStartZoom * gesture.scale, 1.0), 5.0)
        onZoomChanged?(desired)
    }

    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        let converted = previewLayer.convert(point, from: layer)
        onHold?(point, previewLayer.captureDevicePointConverted(fromLayerPoint: converted))
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let viewPoint = gesture.location(in: self)
        let layerPoint = previewLayer.convert(viewPoint, from: layer)
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        onTap?(viewPoint, devicePoint)
    }

}

import Metal
import CoreImage

// The capture queue owns rendering. Only geometry changes cross the SwiftUI boundary.
final class EffectDisplay {
    let layer = CAMetalLayer()
    private let queue: MTLCommandQueue?
    private let context: CIContext?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let slot = DispatchSemaphore(value: 2)
    private var cache: CVMetalTextureCache?
    private var pipeline: MTLComputePipelineState?
    private let renderQueue = DispatchQueue(label: "camera.preview.render", qos: .userInitiated)

    init() {
        let device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        context = queue.map { CIContext(mtlCommandQueue: $0, options: [.cacheIntermediates: false]) }
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.isOpaque = false
        layer.colorspace = colorSpace
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        guard let device else { return }
        renderQueue.async { [self] in
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            guard let kernel = device.makeDefaultLibrary()?.makeFunction(name: "cameraPreview") else { return }
            pipeline = try? device.makeComputePipelineState(function: kernel)
        }
    }

    func draw(buffer: CVPixelBuffer, state: PreviewState,
              filters: @escaping (CIImage, [SIMD4<Float>]) -> CIImage) -> Bool {
        guard let context, let queue, slot.wait(timeout: .now()) == .success else { return false }
        let submitted = CACurrentMediaTime()
        renderQueue.async { [self] in
            autoreleasepool {
                // Don't replay stale viewfinder work after a layer resize or GPU stall.
                guard CACurrentMediaTime() - submitted < 0.15,
                      let command = queue.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
                    slot.signal()
                    return
                }
                let lights = lightPositions(buffer, state: state, target: drawable.texture)
                // Only Smooth opts into the cheaper single-pass approximation.
                if !state.fastShader || state.quality != .smooth || !encode(buffer, state: state, lights: lights,
                                                        target: drawable.texture, command: command) {
                    let target = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
                    let source = CIImage(cvPixelBuffer: buffer)
                    let scale = max(target.width / source.extent.width, target.height / source.extent.height) * state.zoom
                    let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                        tx: target.midX - source.extent.midX * scale, ty: target.midY - source.extent.midY * scale)
                    let framed = source.transformed(by: transform).cropped(to: target)
                    let result = filters(framed, lights)
                    let destination = CIRenderDestination(mtlTexture: drawable.texture, commandBuffer: command)
                    destination.colorSpace = colorSpace
                    do {
                        _ = try context.startTask(toRender: result, from: target, to: destination, at: .zero)
                    } catch {
                        context.render(result, to: drawable.texture, commandBuffer: command, bounds: target, colorSpace: colorSpace)
                    }
                }
                command.present(drawable)
                command.addCompletedHandler { [slot, buffer] _ in
                    withExtendedLifetime(buffer) {}
                    slot.signal()
                }
                command.commit()
            }
        }
        return true
    }

    // These textures are owned by renderQueue. Upload once per selected cube.
    private var loadedCube: ColorCube?
    private var cubeTexture: MTLTexture?
    private func lookup(_ cube: ColorCube?, device: MTLDevice) -> MTLTexture? {
        if cube == loadedCube, let cubeTexture { return cubeTexture }
        let n = cube?.size ?? 1
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = n
        descriptor.height = n
        descriptor.depth = n
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let table = device.makeTexture(descriptor: descriptor) else { return nil }
        if let cube {
            guard cube.data.count == n * n * n * 16 else { return nil }
            let halves = cube.data.withUnsafeBytes { raw in raw.bindMemory(to: Float.self).map { Float16($0) } }
            halves.withUnsafeBytes { data in
                table.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                              withBytes: data.baseAddress!, bytesPerRow: n * 8, bytesPerImage: n * n * 8)
            }
        }
        loadedCube = cube
        cubeTexture = table
        return table
    }

    // Refresh only the light positions at 10 Hz. Color and flare strength still
    // follow every frame. Measure the visible crop so off-screen lights stay out.
    private var lastScan = -Double.infinity
    private var scanRect = CGRect.zero
    private var detected = [SIMD4<Float>]()

    private func previewLights(_ buffer: CVPixelBuffer, target: MTLTexture, zoom: CGFloat) -> [SIMD4<Float>] {
        let width = CGFloat(CVPixelBufferGetWidthOfPlane(buffer, 0))
        let height = CGFloat(CVPixelBufferGetHeightOfPlane(buffer, 0))
        let scale = max(CGFloat(target.width) / width, CGFloat(target.height) / height) * zoom
        let w = CGFloat(target.width) / scale, h = CGFloat(target.height) / scale
        let rect = CGRect(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h)
        let now = CACurrentMediaTime()
        if rect == scanRect && now - lastScan < 0.095 { return detected }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let step = max(1, max(w, h) / 320)
        let cols = Int(w / step), rows = Int(h / step)
        let dx = w / CGFloat(max(1, cols)), dy = h / CGFloat(max(1, rows))
        detected = PointLights.find(width: cols, height: rows) { x, y in
            let i = Int(rect.minX + (CGFloat(x) + 0.5) * dx)
            let j = Int(rect.minY + (CGFloat(y) + 0.5) * dy)
            return pixels[j * stride + i]
        }
        scanRect = rect
        lastScan = now
        return detected
    }

    private func lightPositions(_ buffer: CVPixelBuffer, state: PreviewState, target: MTLTexture) -> [SIMD4<Float>] {
        guard !state.hidden, state.lens == .anamorphic, state.lensStrength > 0 else { return [] }
        switch state.flareMode {
        case .off: return []
        case .auto:
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                  CVPixelBufferGetPlaneCount(buffer) >= 2 else { return [] }
            return previewLights(buffer, target: target, zoom: state.zoom)
        case .tap:
            let x = state.mirrored ? 1 - state.flarePoint.x : state.flarePoint.x
            return [SIMD4(Float(x), Float(state.flarePoint.y), 1, 0)]
        }
    }

    private func encode(_ buffer: CVPixelBuffer, state: PreviewState, lights: [SIMD4<Float>], target: MTLTexture,
                        command: MTLCommandBuffer) -> Bool {
        guard let pipeline, let cache, !state.hidden,
              let table = lookup(state.style.cube, device: target.device),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            return false
        }
        func plane(_ index: Int, format: MTLPixelFormat) -> CVMetalTexture? {
            var ref: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format,
                CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index), index, &ref)
            return status == kCVReturnSuccess ? ref : nil
        }
        guard let yRef = plane(0, format: .r8Unorm), let uvRef = plane(1, format: .rg8Unorm),
              let y = CVMetalTextureGetTexture(yRef), let uv = CVMetalTextureGetTexture(uvRef),
              let encoder = command.makeComputeCommandEncoder() else { return false }
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let hd = matrix != (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let style = state.style
        let lens = CinematicLensEffect.allCases.firstIndex(of: state.lens) ?? 0
        let texture = SurfaceLook.allCases.firstIndex(of: style.look) ?? 0
        var params = [
            SIMD4<Float>(Float(state.zoom), Float(lens), Float(state.lensStrength), hd ? 1 : 0),
            SIMD4<Float>(Float(style.tone / 100), Float(style.color / 100), Float(style.palette), Float(style.highlights)),
            SIMD4<Float>(Float(texture), Float(style.intensity), Float(style.grain), Float(style.vibrance)),
            SIMD4<Float>(Float(style.mix), state.peaking ? 1 : 0, 0, 0),
            .zero, .zero, .zero, .zero, .zero
        ]
        for (i, point) in lights.prefix(2).enumerated() { params[4 + i] = point }
        if let film = style.print.parameters(amount: style.density) {
            let p = film.points, g = film.gain, o = film.offset
            params[3].z = 1
            params[6] = SIMD4<Float>(Float(p[0]), Float(p[1]), Float(p[2]), Float(p[3]))
            params[7] = SIMD4<Float>(Float(g.x), Float(g.y), Float(g.z), Float(p[4]))
            params[8] = SIMD4<Float>(Float(o.x), Float(o.y), Float(o.z), Float(film.saturation))
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(y, index: 0)
        encoder.setTexture(uv, index: 1)
        encoder.setTexture(target, index: 2)
        encoder.setTexture(table, index: 3)
        params.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { _ in
            withExtendedLifetime((buffer, yRef, uvRef)) {}
        }
        return true
    }

}

struct EffectSurface: UIViewRepresentable {
    let display: EffectDisplay
    let limit: CGFloat

    final class Surface: UIView {
        var output: CAMetalLayer?
        var limit: CGFloat = 704
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let output, bounds.width > 0, bounds.height > 0 else { return }
            let scale = min(traitCollection.displayScale, limit / max(bounds.width, bounds.height))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            output.frame = bounds
            let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
            if output.drawableSize != size { output.drawableSize = size }
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isOpaque = false
        view.limit = limit
        view.output = display.layer
        view.layer.addSublayer(display.layer)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        guard view.limit != limit else { return }
        view.limit = limit
        view.setNeedsLayout()
    }
}

// Compare the peak with a ring, allowing reflected highlights without
// mistaking an entire bright wall or shirt for a light source.
enum PointLights {
    static func find(width: Int, height: Int, sample: (Int, Int) -> UInt8) -> [SIMD4<Float>] {
        guard min(width, height) > 12 else { return [] }
        var lights: [SIMD4<Float>] = []
        for y in 5..<(height - 5) {
            for x in 5..<(width - 5) {
                let peak = Int(sample(x, y))
                guard peak >= 218 else { continue }
                let ceiling = peak - 24
                let a = Int(sample(x - 5, y)), b = Int(sample(x + 5, y))
                guard a < ceiling, b < ceiling else { continue }
                let c = Int(sample(x, y - 5)), d = Int(sample(x, y + 5))
                guard c < ceiling, d < ceiling else { continue }
                let e = Int(sample(x - 4, y - 4)), f = Int(sample(x + 4, y - 4))
                let g = Int(sample(x - 4, y + 4)), h = Int(sample(x + 4, y + 4))
                guard max(e, f, g, h) < ceiling else { continue }
                let contrast = peak - (a + b + c + d + e + f + g + h) / 8
                guard contrast >= 135 else { continue }
                let strength = min(1, Float(contrast - 90) / 120)
                let point = SIMD4<Float>((Float(x) + 0.5) / Float(width), (Float(y) + 0.5) / Float(height), strength, 0)
                if let index = lights.firstIndex(where: { abs($0.y - point.y) * Float(height) < 10 }) {
                    if lights[index].z < strength { lights[index] = point }
                } else if lights.count < 2 {
                    lights.append(point)
                } else {
                    let weaker = lights[0].z < lights[1].z ? 0 : 1
                    if strength > lights[weaker].z { lights[weaker] = point }
                }
            }
        }
        return lights
    }
}
