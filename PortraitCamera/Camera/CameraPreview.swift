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
    var onZoomChanged: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.apply(
            session: session,
            onTap: onTap,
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
    private var lastOrientation: AVCaptureVideoOrientation?
    private var lastMirroring: Bool?
    private var pinchStartZoom: CGFloat = 1.0

    var onTap: ((CGPoint, CGPoint) -> Void)?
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
        addGestureRecognizer(tap)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
    }

    func apply(
        session: AVCaptureSession,
        onTap: @escaping (CGPoint, CGPoint) -> Void,
        orientation: AVCaptureVideoOrientation,
        isMirrored: Bool,
        digitalZoom: CGFloat,
        onZoomChanged: ((CGFloat) -> Void)? = nil
    ) {
        if previewLayer.session !== session {
            previewLayer.session = session
        }
        self.onTap = onTap
        self.onZoomChanged = onZoomChanged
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

    func draw(buffer: CVPixelBuffer, state: PreviewState, fallback: @escaping () -> CIImage) {
        guard let context, let queue, slot.wait(timeout: .now()) == .success else { return }
        renderQueue.async { [self] in
            autoreleasepool {
                guard let command = queue.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
                    slot.signal()
                    return
                }
                if !encode(buffer, state: state, target: drawable.texture, command: command) {
                    render(fallback, context: context, drawable: drawable, command: command)
                }
                command.present(drawable)
                command.addCompletedHandler { [slot] _ in slot.signal() }
                command.commit()
            }
        }
    }

    private func encode(_ buffer: CVPixelBuffer, state: PreviewState, target: MTLTexture,
                        command: MTLCommandBuffer) -> Bool {
        guard let pipeline, let cache, !state.peaking, state.style.cube == nil,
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
        let params = [
            SIMD4<Float>(Float(state.zoom), Float(lens), Float(state.lensStrength), hd ? 1 : 0),
            SIMD4<Float>(Float(style.tone / 100), Float(style.color / 100), Float(style.palette), Float(style.highlights)),
            SIMD4<Float>(Float(texture), Float(style.intensity), Float(style.grain), Float(style.vibrance))
        ]
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(y, index: 0)
        encoder.setTexture(uv, index: 1)
        encoder.setTexture(target, index: 2)
        params.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { _ in
            withExtendedLifetime((buffer, yRef, uvRef)) {}
        }
        return true
    }

    private func render(_ makeImage: () -> CIImage, context: CIContext,
                        drawable: CAMetalDrawable, command: MTLCommandBuffer) {
        let input = makeImage()
        let target = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
        let scale = max(target.width / input.extent.width, target.height / input.extent.height)
        let resized = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = resized.transformed(by: CGAffineTransform(
            translationX: target.midX - resized.extent.midX, y: target.midY - resized.extent.midY))
        let frame = centered.cropped(to: target)
        context.render(frame, to: drawable.texture, commandBuffer: command, bounds: target, colorSpace: colorSpace)
    }
}

struct EffectSurface: UIViewRepresentable {
    let display: EffectDisplay

    final class Surface: UIView {
        var output: CAMetalLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let output, bounds.width > 0, bounds.height > 0 else { return }
            let scale = min(2, 704 / max(bounds.width, bounds.height))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            output.frame = bounds
            let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
            if output.drawableSize != size { output.drawableSize = size }
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isOpaque = false
        view.output = display.layer
        view.layer.addSublayer(display.layer)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {}
}
