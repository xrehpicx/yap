import AVFoundation
import Combine
import CoreText
import RealityKit
import SwiftUI
#if canImport(YapSpaces)
import YapCore
import YapSpaces
#endif

// How a Space is drawn, on the iPhone and on the Mac. This file exists twice and is the same byte for byte; a test
// on the Mac compares them. It is in the app and in no package, so that nothing an extension links knows RealityKit.

#if os(macOS)
typealias YapSpaceColor = NSColor
typealias YapSpaceNativeView = NSView
#else
typealias YapSpaceColor = UIColor
typealias YapSpaceNativeView = UIView
#endif

extension YapSpaceColor {
    convenience init(rgb: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }
}

/// The pins of a Dimension in three dimensions.
@MainActor
final class YapSpaceScene {
    let root = Entity()
    /// Everything that is there but the pins: the walls of a room without a camera, or its splat.
    private let room = Entity()
    /// The file, or nil while it is on its way.
    var data: (YapSpaceAsset) -> Data? = { _ in nil }
    /// Whoever shows the scene makes the players, and knows what else is being heard.
    var makePlayer: (URL, _ loops: Bool) -> AVPlayer? = { _, _ in nil }
    /// Asked right before somebody starts a video. False when it may not be heard, or not yet: whoever says so starts
    /// it then.
    var willPlay: (AVPlayer) -> Bool = { _ in false }

    private struct Shown {
        var pin: YapSpacePin
        let entity: Entity
        var isWhole: Bool
        var player: AVPlayer?
    }

    private var shown: [UUID: Shown] = [:]
    private var loads: [UUID: AnyCancellable] = [:]
    private(set) var selected: UUID?
    private var ring: Entity?

    init() {
        root.addChild(room)
    }

    func stop() {
        shown.values.forEach { $0.player?.pause() }
        shown = [:]
        loads = [:]
        ring = nil
        selected = nil
        root.children.filter { $0 !== room }.forEach { $0.removeFromParent() }
        room.children.forEach { $0.removeFromParent() }
    }

    // MARK: The room

    /// Paper walls, for a room that is looked at from somewhere else.
    func show(planes: [YapSpacePlane], isDark: Bool) {
        room.children.forEach { $0.removeFromParent() }
        for plane in planes {
            let (rgb, thickness): (UInt32, Float) = switch plane.kind {
            case .floor: (isDark ? 0x232326 : 0xE4DCCB, 0.02)
            case .wall: (isDark ? 0x2C2C30 : 0xF4EEE1, 0.02)
            case .table: (isDark ? 0x4A3F33 : 0xB99B73, 0.035)
            }
            let entity = ModelEntity(
                mesh: .generateBox(size: [plane.width, plane.height, thickness], cornerRadius: 0.005),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: rgb), roughness: 0.95, isMetallic: false)])
            entity.transform.matrix = plane.place.matrix
            entity.position -= plane.place.rotation.act([0, 0, thickness / 2])
            room.addChild(entity)
        }
    }

    // MARK: Pins

    func show(_ pins: [YapSpacePin]) {
        let wanted = Dictionary(pins.map { ($0.id, $0) }) { a, _ in a }
        for (id, one) in shown where wanted[id].map({ $0.content != one.pin.content || !one.isWhole }) ?? true { remove(id) }
        for pin in pins {
            if let one = shown[pin.id] {
                shown[pin.id]?.pin = pin
                one.entity.transform.matrix = pin.place.matrix
            } else { add(pin) }
        }
        select(selected.flatMap { shown[$0] == nil ? nil : $0 })
    }

    private func remove(_ id: UUID) {
        loads[id] = nil
        shown[id]?.player?.pause()
        shown[id]?.entity.removeFromParent()
        shown[id] = nil
    }

    private func add(_ pin: YapSpacePin) {
        let holder = Entity()
        holder.name = pin.id.uuidString
        holder.transform.matrix = pin.place.matrix
        root.addChild(holder)
        var one = Shown(pin: pin, entity: holder, isWhole: true)
        let size = pin.content.size
        switch pin.content {
        case .note(let text): one.isWhole = put(YapSpacePaper.note(text, title: pin.title), size, in: holder)
        case .image(let asset): one.isWhole = picture(asset, 1_600).map { put($0, fit($0, size.x), in: holder) } ?? false
        case .sticker(let asset): one.isWhole = picture(asset, 768).map { put($0, fit($0, size.x), in: holder, isCutOut: true) } ?? false
        case .preset(let preset): holder.addChild(YapSpacePresets.entity(preset))
        case .video(let asset, let loops):
            guard let url = file(asset), let player = makePlayer(url, loops) else {
                one.isWhole = false
                break
            }
            let screen = ModelEntity(
                mesh: .generatePlane(width: size.x, height: size.y, cornerRadius: 0.02), materials: [VideoMaterial(avPlayer: player)])
            holder.addChild(screen)
            player.isMuted = loops
            if loops, willPlay(player) { player.play() }
            one.player = player
        case .model(let asset):
            guard let url = file(asset) else {
                one.isWhole = false
                break
            }
            loads[pin.id] = Entity.loadAsync(contentsOf: url).sink(receiveCompletion: { _ in }, receiveValue: { [weak self, weak holder] model in
                guard let self, let holder else { return }
                // Whatever it was made at, it comes in the size of the other pins.
                let bounds = model.visualBounds(relativeTo: nil), largest = max(bounds.extents.x, bounds.extents.y, bounds.extents.z)
                if largest.isFinite, largest > 0 {
                    let factor = size.x / largest
                    model.scale *= factor
                    model.position = -bounds.center * factor
                }
                holder.children.first { $0.name == "waiting" }?.removeFromParent()
                holder.addChild(model)
                model.availableAnimations.first.map { _ = model.playAnimation($0.repeat()) }
                self.loads[pin.id] = nil
            })
        }
        if !one.isWhole || loads[pin.id] != nil {
            let waiting = Self.outline(size)
            waiting.name = "waiting"
            holder.addChild(waiting)
        }
        // For a finger, also where the picture is see-through.
        let touch = ShapeResource.generateBox(size: [max(size.x, 0.15), max(size.y, 0.15), 0.08])
        holder.components.set(CollisionComponent(shapes: [touch]))
        shown[pin.id] = one
    }

    private func file(_ asset: YapSpaceAsset) -> URL? { data(asset).flatMap { try? YapSpaceTemporary.url(asset, $0) } }
    private func picture(_ asset: YapSpaceAsset, _ side: Int) -> CGImage? { data(asset).flatMap { YapSpacePicture.decode($0, side: side) } }

    private func fit(_ image: CGImage, _ width: Float) -> SIMD2<Float> {
        let ratio = Float(image.height) / Float(max(1, image.width))
        return ratio > 1 ? [width / ratio, width] : [width, width * ratio]
    }

    private func put(_ image: CGImage?, _ size: SIMD2<Float>, in holder: Entity, isCutOut: Bool = false) -> Bool {
        guard let image, let texture = try? TextureResource.generate(from: image, options: .init(semantic: .color)) else { return false }
        // As it is, and not as a camera would see it: paper stays white.
        var material: UnlitMaterial
        if #available(iOS 18.0, macOS 15.0, *) { material = UnlitMaterial(applyPostProcessToneMap: false) } else { material = UnlitMaterial() }
        material.color = .init(tint: .white, texture: .init(texture))
        if isCutOut { material.blending = .transparent(opacity: .init(floatLiteral: 1)) }
        holder.addChild(ModelEntity(mesh: .generatePlane(width: size.x, height: size.y, cornerRadius: isCutOut ? 0 : 0.012), materials: [material]))
        if !isCutOut {
            let back = ModelEntity(
                mesh: .generateBox(size: [size.x, size.y, 0.008], cornerRadius: 0.004),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: 0xFEFEFE), roughness: 1, isMetallic: false)])
            back.position.z = -0.006
            holder.addChild(back)
        }
        return true
    }

    /// Four edges and nothing between them.
    static func outline(_ size: SIMD2<Float>, rgb: UInt32 = 0xFF5A1F, width: Float = 0.006) -> Entity {
        let frame = Entity(), material = UnlitMaterial(color: YapSpaceColor(rgb: rgb))
        for side: Float in [-1, 1] {
            let across = ModelEntity(mesh: .generateBox(size: [size.x + width, width, width]), materials: [material])
            across.position.y = side * size.y / 2
            let up = ModelEntity(mesh: .generateBox(size: [width, size.y, width]), materials: [material])
            up.position.x = side * size.x / 2
            frame.addChild(across)
            frame.addChild(up)
        }
        return frame
    }

    // MARK: Touching

    func pin(of entity: Entity?) -> UUID? {
        var next = entity
        while let one = next {
            if let id = UUID(uuidString: one.name), shown[id] != nil { return id }
            next = one.parent
        }
        return nil
    }

    func select(_ id: UUID?) {
        ring?.removeFromParent()
        ring = nil
        selected = id
        guard let id, let one = shown[id] else { return }
        let ring = Self.outline(one.pin.content.size + 0.05, width: 0.008)
        one.entity.addChild(ring)
        self.ring = ring
    }

    func toggleVideo(_ id: UUID) {
        guard let player = shown[id]?.player else { return }
        guard player.timeControlStatus == .paused else { return player.pause() }
        // One voice in the room at a time. The silent loops go on.
        if !player.isMuted { for other in shown.values where other.player !== player && other.player?.isMuted == false { other.player?.pause() } }
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration { player.seek(to: .zero) }
        if willPlay(player) { player.play() }
    }

    func entity(_ id: UUID) -> Entity? { shown[id]?.entity }

    // MARK: Snapshots

    /// Leaves only what a snapshot may show. What is not to be in it is gone from the scene before anything is
    /// drawn, and not painted over afterwards. Gives back what puts it right again.
    func hideForSnapshot() -> () -> Void {
        let wasSelected = selected
        select(nil)
        var changed: [(Entity, Entity?)] = []
        for one in shown.values {
            switch YapSpaceSnapshot.treatment(of: one.pin) {
            case .picture: continue
            case .outline:
                one.entity.children.forEach { $0.isEnabled = false }
                let outline = Self.outline(one.pin.content.size, rgb: 0x8A857B)
                one.entity.addChild(outline)
                changed.append((one.entity, outline))
            case .nothing:
                one.entity.isEnabled = false
                changed.append((one.entity, nil))
            }
        }
        return { [weak self] in
            for (entity, outline) in changed {
                outline?.removeFromParent()
                entity.isEnabled = true
                entity.children.forEach { $0.isEnabled = true }
            }
            self?.select(wasSelected)
        }
    }

    // MARK: Splats

    /// Built with an SDK that has them, and on a system that does. There are none on the Simulator.
    static var supportsSplats: Bool {
        #if compiler(>=6.3) && !targetEnvironment(simulator)
        if #available(iOS 27.0, macOS 27.0, *) { return true }
        #endif
        return false
    }

    /// The room as it was scanned, in the place of its paper walls. False where that cannot be drawn: then there
    /// are the photos.
    func show(splat cloud: YapSplatCloud) -> Bool {
        #if compiler(>=6.3) && !targetEnvironment(simulator)
        guard #available(iOS 27.0, macOS 27.0, *), let resource = try? Self.resource(cloud) else { return false }
        room.children.forEach { $0.removeFromParent() }
        let entity = Entity()
        entity.components.set(GaussianSplatComponent(resource))
        // Trainers have y pointing down.
        entity.orientation = simd_quatf(angle: .pi, axis: [1, 0, 0])
        room.addChild(entity)
        return true
        #else
        return false
        #endif
    }

    #if compiler(>=6.3) && !targetEnvironment(simulator)
    @available(iOS 27.0, macOS 27.0, *)
    static func resource(_ cloud: YapSplatCloud) throws -> GaussianSplatResource {
        typealias Descriptor = GaussianSplatResource.BufferDescriptor
        func buffer(_ values: [Float], _ format: MTLAttributeFormat, _ width: Int) throws -> Descriptor {
            // RealityKit refuses one that is not a multiple of 16.
            let capacity = (values.count * MemoryLayout<Float>.stride + 15) / 16 * 16
            let buffer = try LowLevelBuffer(descriptor: .init(capacity: capacity))
            buffer.replaceUnsafeMutableBytes { target in values.withUnsafeBytes { target.copyMemory(from: $0) } }
            return Descriptor(buffer: buffer, format: format, stride: width * MemoryLayout<Float>.stride, offset: 0)
        }
        func three(_ values: [SIMD3<Float>]) throws -> Descriptor { try buffer(values.flatMap { [$0.x, $0.y, $0.z] }, .float3, 3) }
        let resource = GaussianSplatResource(try .init(
            count: cloud.count, position: three(cloud.positions), scale: three(cloud.scales),
            rotation: buffer(cloud.rotations.flatMap { [$0.x, $0.y, $0.z, $0.w] }, .float4, 4), opacity: buffer(cloud.opacities, .float, 1),
            sphericalHarmonics: (three(cloud.colors), .zero)))
        resource.scaleActivation = .exponential
        resource.opacityActivation = .sigmoid
        return resource
    }
    #endif
}

// MARK: - Things

/// Built from simple shapes, so there is no file to send or to load.
@MainActor
enum YapSpacePresets {
    static func entity(_ preset: YapSpacePreset) -> Entity {
        let whole = Entity(), color = YapSpaceColor(rgb: preset.rgb)
        let paint = SimpleMaterial(color: color, roughness: 0.35, isMetallic: false)
        let light = SimpleMaterial(color: YapSpaceColor(rgb: 0xF7F3EA), roughness: 0.6, isMetallic: false)
        func add(_ mesh: MeshResource, _ material: SimpleMaterial, _ place: SIMD3<Float> = .zero, _ turn: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1)) {
            let part = ModelEntity(mesh: mesh, materials: [material])
            part.position = place
            part.orientation = turn
            whole.addChild(part)
        }
        func box(_ x: Float, _ y: Float, _ z: Float, _ corner: Float = 0.01) -> MeshResource { .generateBox(size: [x, y, z], cornerRadius: corner) }
        func turn(_ degrees: Float, _ axis: SIMD3<Float> = [0, 0, 1]) -> simd_quatf { simd_quatf(angle: degrees * .pi / 180, axis: axis) }
        switch preset {
        case .caret: add(box(0.055, 0.28, 0.055, 0.026), paint)
        case .star: if let star = star() { add(star, paint) }
        case .heart:
            add(.generateSphere(radius: 0.062), paint, [-0.045, 0.045, 0])
            add(.generateSphere(radius: 0.062), paint, [0.045, 0.045, 0])
            add(box(0.125, 0.125, 0.09, 0.03), paint, [0, -0.012, 0], turn(45))
        case .flag:
            add(box(0.012, 0.3, 0.012, 0.005), light, [-0.09, 0, 0])
            add(box(0.18, 0.11, 0.01, 0.004), paint, [0.006, 0.09, 0])
        case .bulb:
            add(.generateSphere(radius: 0.085), paint, [0, 0.05, 0])
            add(box(0.07, 0.07, 0.07, 0.015), light, [0, -0.055, 0])
        case .arrow:
            add(box(0.06, 0.17, 0.06, 0.012), paint, [0, 0.06, 0])
            add(box(0.12, 0.12, 0.058, 0.012), paint, [0, -0.045, 0], turn(45))
        case .bell:
            add(.generateSphere(radius: 0.075), paint, [0, 0.04, 0])
            add(box(0.17, 0.09, 0.15, 0.04), paint, [0, -0.01, 0])
            add(.generateSphere(radius: 0.022), light, [0, -0.065, 0])
        case .gift:
            add(box(0.17, 0.13, 0.17, 0.012), paint, [0, -0.03, 0])
            add(box(0.19, 0.045, 0.19, 0.012), paint, [0, 0.055, 0])
            add(box(0.03, 0.2, 0.195, 0.004), light, [0, -0.005, 0])
            add(box(0.195, 0.2, 0.03, 0.004), light, [0, -0.005, 0])
        }
        return whole
    }

    /// Five points, thicker in the middle. Each side is flat, so that light catches its edges.
    private static func star() -> MeshResource? {
        let rim = (0..<10).map { index -> SIMD3<Float> in
            let angle = Float.pi / 2 + Float(index) * .pi / 5, radius: Float = index % 2 == 0 ? 0.15 : 0.062
            return [cos(angle) * radius, sin(angle) * radius, 0]
        }
        var points: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        for (index, a) in rim.enumerated() {
            let b = rim[(index + 1) % rim.count]
            for (first, second, tip) in [(a, b, SIMD3<Float>(0, 0, 0.05)), (b, a, SIMD3<Float>(0, 0, -0.05))] {
                points += [first, second, tip]
                normals += Array(repeating: simd_normalize(simd_cross(second - first, tip - first)), count: 3)
            }
        }
        var mesh = MeshDescriptor(name: "star")
        mesh.positions = MeshBuffers.Positions(points)
        mesh.normals = MeshBuffers.Normals(normals)
        mesh.primitives = .triangles((0..<UInt32(points.count)).map { $0 })
        return try? MeshResource.generate(from: [mesh])
    }
}

/// A note as a piece of paper, drawn with the text on it.
enum YapSpacePaper {
    static func note(_ text: String, title: String) -> CGImage? {
        let width = 1_000, height = 640, margin: CGFloat = 72
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        func color(_ rgb: UInt32) -> CGColor { YapSpaceColor(rgb: rgb).cgColor }
        context.setFillColor(color(0xFBF7EE))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(color(0xFF5A1F))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: height))
        func draw(_ text: String, _ size: CGFloat, isBold: Bool, _ rgb: UInt32, in rect: CGRect) {
            let font = CTFontCreateUIFontForLanguage(isBold ? .emphasizedSystem : .system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let words = NSAttributedString(string: text, attributes: [
                .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color(rgb)
            ])
            let setter = CTFramesetterCreateWithAttributedString(words)
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil), context)
        }
        let full = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: margin, dy: margin)
        let head: CGFloat = title.isEmpty ? 0 : 84
        if head > 0 { draw(title, 46, isBold: true, 0x7F5A1F, in: CGRect(x: full.minX, y: full.maxY - head, width: full.width, height: head)) }
        // Smaller, the more there is to say.
        let size: CGFloat = text.count < 40 ? 84 : text.count < 120 ? 58 : text.count < 260 ? 42 : 32
        draw(text, size, isBold: text.count < 40, 0x121212, in: CGRect(x: full.minX, y: full.minY, width: full.width, height: full.height - head))
        return context.makeImage()
    }
}

// MARK: - Looking at it

/// A Space seen from outside: turned with a finger or a mouse. No camera is on for it.
@MainActor
final class YapSpaceStage: ObservableObject {
    let scene = YapSpaceScene()
    let view: ARView
    var onTap: (UUID?) -> Void = { _ in }
    private let camera = PerspectiveCamera()
    private var yaw: Float = 0.32
    private var pitch: Float = 0.2
    private var distance: Float = 2.9
    private let middle: SIMD3<Float> = [0, 1.2, -1.1]

    init() {
        #if os(macOS)
        view = ARView(frame: .zero)
        #else
        view = ARView(frame: .zero, cameraMode: .nonAR, automaticallyConfigureSession: false)
        #endif
        let anchor = AnchorEntity(world: .zero)
        anchor.addChild(scene.root)
        anchor.addChild(camera)
        let sun = DirectionalLight()
        sun.light.intensity = 2_400
        sun.look(at: .zero, from: [1.5, 3, 2.5], relativeTo: nil)
        anchor.addChild(sun)
        view.scene.addAnchor(anchor)
        camera.camera.fieldOfViewInDegrees = 48
        aim()
        #if os(macOS)
        view.addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(turn(_:))))
        view.addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(come(_:))))
        view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tap(_:))))
        #else
        view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(turn(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(come(_:))))
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
        #endif
    }

    func setDark(_ isDark: Bool) { view.environment.background = .color(YapSpaceColor(rgb: isDark ? 0x131315 : 0xF7F3EA)) }

    private func aim() {
        let from = middle + SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) * distance
        camera.look(at: middle, from: from, relativeTo: nil)
    }

    func turn(by x: Float, _ y: Float) {
        // Not round to where the walls are in the way.
        yaw = min(max(yaw + x, -1.2), 1.2)
        pitch = min(max(pitch + y, -0.05), 1.2)
        aim()
    }

    #if os(macOS)
    @objc private func turn(_ gesture: NSPanGestureRecognizer) {
        let move = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        turn(by: Float(-move.x) * 0.006, Float(-move.y) * 0.006)
    }

    @objc private func come(_ gesture: NSMagnificationGestureRecognizer) {
        distance = min(max(distance / Float(1 + gesture.magnification), 1.2), 7)
        gesture.magnification = 0
        aim()
    }

    @objc private func tap(_ gesture: NSClickGestureRecognizer) { onTap(scene.pin(of: view.entity(at: gesture.location(in: view)))) }
    #else
    @objc private func turn(_ gesture: UIPanGestureRecognizer) {
        let move = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        turn(by: Float(-move.x) * 0.006, Float(move.y) * 0.006)
    }

    @objc private func come(_ gesture: UIPinchGestureRecognizer) {
        distance = min(max(distance / Float(gesture.scale), 1.2), 7)
        gesture.scale = 1
        aim()
    }

    @objc private func tap(_ gesture: UITapGestureRecognizer) { onTap(scene.pin(of: view.entity(at: gesture.location(in: view)))) }
    #endif
}

#if os(macOS)
struct YapSpaceStageView: NSViewRepresentable {
    let stage: YapSpaceStage
    func makeNSView(context: Context) -> ARView { stage.view }
    func updateNSView(_ view: ARView, context: Context) {}
}
#else
struct YapSpaceStageView: UIViewRepresentable {
    let stage: YapSpaceStage
    func makeUIView(context: Context) -> ARView { stage.view }
    func updateUIView(_ view: ARView, context: Context) {}
}
#endif

extension ARView {
    /// What is on the screen, with every pin as a snapshot may show it. Nil when nothing could be drawn.
    func yapSnapshot(of scene: YapSpaceScene, _ done: @escaping (YapSpaceImage?) -> Void) {
        let restore = scene.hideForSnapshot()
        // The change has to be drawn first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else {
                restore()
                return done(nil)
            }
            self.snapshot(saveToHDR: false) { image in
                DispatchQueue.main.async {
                    restore()
                    done(image)
                }
            }
        }
    }
}

#if os(macOS)
typealias YapSpaceImage = NSImage
#else
typealias YapSpaceImage = UIImage
#endif
