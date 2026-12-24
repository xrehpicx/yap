import AVFoundation
import CoreImage
import Metal
import QuartzCore
import SwiftUI
import UIKit
import YapCore
import YapVision

// The viewfinder's picture is the system's, and no table can be put on it. While something has to be
// (`YapViewfinderStage`), the same frames are drawn once more over it. There is nothing of this at any
// other time: no view, no listener, and nothing that Metal keeps.

/// Something that is drawn into the viewfinder's picture.
protocol YapViewfinderStage: Sendable {
    /// On the renderer's queue. The frame is as the sensor lies, and not upright.
    func draw(_ frame: CIImage) -> CIImage
    /// How long to wait between two frames. 0 is as they come.
    var interval: TimeInterval { get }
}

extension YapViewfinderStage {
    var interval: TimeInterval { 0 }
}

/// Draws one frame at a time into a layer. What comes meanwhile is left out.
///
/// The saved Privacy Lock is read before each of them, whichever process turned it on and whether or not the
/// view has heard. While it is on, or cannot be read, nothing is drawn, and what was there is wiped.
final class YapViewfinderRenderer: @unchecked Sendable {
    /// How the system's own picture lies.
    struct Placement: Equatable {
        /// Clockwise, in degrees.
        var angle: CGFloat
        var isMirrored: Bool
    }

    private let layer: CAMetalLayer
    private let device: MTLDevice
    /// What draws the frames. Made with the first of them and on `queue`, where it is used: it takes
    /// longer than a frame is shown, and the main thread has the viewfinder's controls to move.
    private lazy var tools: (commands: MTLCommandQueue, context: CIContext)? = {
        guard let commands = device.makeCommandQueue() else { return nil }
        return (commands, CIContext(mtlCommandQueue: commands, options: [.workingColorSpace: space, .cacheIntermediates: false]))
    }()
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue = DispatchQueue(label: "com.yap-dictate.ios.camera.viewfinder", qos: .userInteractive)

    private let lock = NSLock()
    private var stage: YapViewfinderStage
    private var placement: Placement?
    private var isDrawing = false
    private var isOver = false
    private var lastDrawn: TimeInterval = 0
    /// Nothing is in the layer since the lock came on. Only touched on `queue`.
    private var isWiped = false

    init?(layer: CAMetalLayer, stage: YapViewfinderStage) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.layer = layer
        self.stage = stage
        self.device = device
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = space
        layer.framebufferOnly = false
        layer.isOpaque = false
    }

    func show(_ stage: YapViewfinderStage) {
        lock.withLock { self.stage = stage }
    }

    /// `nil` while there is no room for a picture. How large it is, the layer says.
    func place(_ placement: Placement?) {
        lock.withLock { self.placement = placement }
    }

    /// Nothing is drawn after this but the frame that is being drawn.
    func end() {
        lock.withLock { isOver = true }
    }

    /// On the camera's queue, which does not wait for this. The one frame is let go of once it is drawn.
    func see(_ sample: CMSampleBuffer) {
        guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
        let job = lock.withLock { () -> (YapViewfinderStage, Placement)? in
            let now = ProcessInfo.processInfo.systemUptime
            // Frames do not come evenly: one that is nearly due is due.
            guard !isOver, !isDrawing, let placement, now - lastDrawn >= stage.interval * 0.9 else { return nil }
            lastDrawn = now
            isDrawing = true
            return (stage, placement)
        }
        guard let (stage, placement) = job else { return }
        queue.async { [self] in
            autoreleasepool { show(CIImage(cvPixelBuffer: frame), stage, placement) }
            lock.withLock { isDrawing = false }
        }
    }

    private func show(_ frame: CIImage, _ stage: YapViewfinderStage, _ placement: Placement) {
        guard YapSharedStore.shared.isPrivacyLockConfirmedOff() else {
            if !isWiped { isWiped = draw(CIImage(color: .clear).cropped(to: frame.extent), placement) }
            return
        }
        isWiped = false
        _ = draw(stage.draw(frame), placement)
    }

    /// - Returns: whether it is on its way to the screen.
    private func draw(_ picture: CIImage, _ placement: Placement) -> Bool {
        guard let (commands, context) = tools, let drawable = layer.nextDrawable(), let buffer = commands.makeCommandBuffer() else { return false }
        // As large as this one is: the layer can have been given another size since.
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let destination = CIRenderDestination(mtlTexture: drawable.texture, commandBuffer: buffer)
        // Core Image counts from the bottom, and the layer shows a texture's first row at the top.
        destination.isFlipped = true
        destination.colorSpace = space
        guard (try? context.startTask(
            toRender: placed(picture, placement, in: size), from: CGRect(origin: .zero, size: size), to: destination, at: .zero
        )) != nil else { return false }
        buffer.present(drawable)
        buffer.commit()
        return true
    }

    /// Upright, and as large as it takes to fill the layer, with the middle in the middle.
    private func placed(_ picture: CIImage, _ placement: Placement, in size: CGSize) -> CIImage {
        var image = picture.yapTurned(clockwise: placement.angle)
        if placement.isMirrored { image = image.oriented(.upMirrored) }
        let from = image.extent
        guard from.width > 0, from.height > 0 else { return image }
        let scale = max(size.width / from.width, size.height / from.height)
        return image
            .transformed(by: CGAffineTransform(translationX: -from.midX, y: -from.midY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: size.width / 2, y: size.height / 2))
    }
}

/// The rendered picture, over the system's. It lets every touch through.
struct YapRenderedViewfinder: UIViewRepresentable {
    let frames: YapCameraFrameTap
    let stage: YapViewfinderStage
    /// Another camera lies another way.
    let position: AVCaptureDevice.Position
    /// How the system's picture lies. Asked on the main thread, once that has settled.
    let orientation: () -> (angle: CGFloat, isMirrored: Bool)

    func makeUIView(context: Context) -> YapRenderedViewfinderUIView {
        let view = YapRenderedViewfinderUIView(stage: stage)
        view.orientation = orientation
        return view
    }

    func updateUIView(_ view: YapRenderedViewfinderUIView, context: Context) {
        view.orientation = orientation
        if let renderer = view.renderer {
            renderer.show(stage)
            // Each time: a camera that was stopped and started has let go of everybody.
            frames.listen(view.key) { [weak renderer] in renderer?.see($0) }
            view.onEnd = { [frames, key = view.key] in frames.listen(key, nil) }
        }
        view.settle()
    }

    static func dismantleUIView(_ view: YapRenderedViewfinderUIView, coordinator: ()) {
        view.tearDown()
    }
}

final class YapRenderedViewfinderUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    /// Its own, so that a view that goes does not silence the one that took its place.
    let key = "viewfinder.\(UUID().uuidString)"
    private(set) var renderer: YapViewfinderRenderer?
    var orientation: () -> (angle: CGFloat, isMirrored: Bool) = { (0, false) }
    var onEnd: (() -> Void)?

    init(stage: YapViewfinderStage) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        renderer = (layer as? CAMetalLayer).flatMap { YapViewfinderRenderer(layer: $0, stage: stage) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        settle()
    }

    /// The system's picture is turned in the same pass, before this or after it.
    func settle() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = layer as? CAMetalLayer else { return }
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
            guard size.width >= 1, size.height >= 1 else {
                renderer?.place(nil)
                return
            }
            // Here and not as a frame is drawn: a layer is changed on the main thread.
            if layer.drawableSize != size { layer.drawableSize = size }
            let (angle, isMirrored) = orientation()
            renderer?.place(.init(angle: angle, isMirrored: isMirrored))
        }
    }

    func tearDown() {
        renderer?.end()
        onEnd?()
        onEnd = nil
        renderer = nil
    }
}
