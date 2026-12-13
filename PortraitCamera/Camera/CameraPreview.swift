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
    private let slot = DispatchSemaphore(value: 1)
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
        layer.maximumDrawableCount = 2
        layer.allowsNextDrawableTimeout = true
        layer.presentsWithTransaction = false
    }

    func draw(_ makeImage: @escaping () -> CIImage) {
        guard let context, let queue, slot.wait(timeout: .now()) == .success else { return }
        renderQueue.async { [self] in
            autoreleasepool { render(makeImage, context: context, queue: queue) }
        }
    }

    private func render(_ makeImage: () -> CIImage, context: CIContext, queue: MTLCommandQueue) {
        guard let command = queue.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
            slot.signal()
            return
        }
        let input = makeImage()
        let target = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
        let scale = max(target.width / input.extent.width, target.height / input.extent.height)
        let resized = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = resized.transformed(by: CGAffineTransform(
            translationX: target.midX - resized.extent.midX, y: target.midY - resized.extent.midY))
        let frame = centered.cropped(to: target)
        context.render(frame, to: drawable.texture, commandBuffer: command, bounds: target, colorSpace: colorSpace)
        command.present(drawable)
        command.addCompletedHandler { [slot] _ in slot.signal() }
        command.commit()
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
