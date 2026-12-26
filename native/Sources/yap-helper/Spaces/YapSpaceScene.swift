import AVFoundation
import Combine
import CoreText
import Metal
import MetalKit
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
    /// The walls with what is in them. One that has its back to whoever looks is not drawn.
    private var walls: [(entity: Entity, plane: YapSpacePlane)] = []
    /// What a finger can find in the room, by the name of its entity.
    private var touchable: [String: YapSpacePlane] = [:]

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
        clearRoom()
    }

    // MARK: The room

    private func clearRoom() {
        // Not one after the other: the list gets shorter under whoever walks along it, and every second one would stay.
        room.children.removeAll()
        walls = []
        touchable = [:]
    }

    /// Paper walls and plain furniture, for a room that is looked at from somewhere else.
    func show(planes: [YapSpacePlane], objects: [YapSpaceObject] = [], isDark: Bool) {
        clearRoom()
        let ground = planes.first { $0.kind == .floor }?.place.position.y
        for (index, plane) in planes.enumerated() {
            let name = "plane \(index)"
            // A table that was only seen from above still stands on something.
            if plane.kind == .table, let ground, plane.place.position.y - ground > 0.2 {
                let height = plane.place.position.y - ground
                let table = YapSpaceObject(
                    .table, .init(
                        position: plane.place.position - [0, height / 2, 0], rotation: plane.place.rotation * simd_quatf(angle: .pi / 2, axis: [1, 0, 0])),
                    width: plane.width, height: height, depth: plane.height)
                put(table, name, isDark: isDark)
                continue
            }
            let (rgb, thickness, front): (UInt32, Float, Float) = switch (plane.kind, plane.part) {
            case (.floor, _): (isDark ? 0x2A2826 : 0xDDD2BD, 0.04, 0)
            case (.table, _): (isDark ? 0x6B563F : 0xB99B73, 0.035, 0)
            case (.wall, .door): (isDark ? 0x5E4D3B : 0xC4A77F, 0.03, 0.012)
            case (.wall, .window): (isDark ? 0x5B7180 : 0xBCD0D8, 0.03, 0.008)
            case (.wall, nil): (isDark ? 0x3A3A3F : 0xF4EEE1, 0.05, 0)
            }
            let entity = ModelEntity(
                mesh: YapSpaceFurniture.mesh([plane.width, plane.height, thickness], 0.005),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: rgb), roughness: 0.95, isMetallic: false)])
            entity.transform.matrix = plane.place.matrix
            entity.position += plane.normal * (front - thickness / 2)
            room.addChild(entity)
            if plane.kind == .wall { walls.append((entity, plane)) }
            // A pin on the floor would be walked on, and one on a door goes with it.
            if plane.kind != .floor, plane.part == nil { touch(entity, [plane.width, plane.height, thickness], plane, name) }
        }
        for (index, object) in objects.enumerated() { put(object, "object \(index)", isDark: isDark) }
    }

    private func put(_ object: YapSpaceObject, _ name: String, isDark: Bool) {
        let entity = YapSpaceFurniture.entity(object, isDark: isDark)
        entity.transform.matrix = object.place.matrix
        room.addChild(entity)
        touch(entity, object.size, object.top, name)
    }

    private func touch(_ entity: Entity, _ size: SIMD3<Float>, _ plane: YapSpacePlane, _ name: String) {
        entity.name = name
        entity.components.set(CollisionComponent(shapes: [.generateBox(size: size)]))
        touchable[name] = plane
    }

    /// As in a doll's house: the walls between the eye and the room are away.
    func look(from eye: SIMD3<Float>) {
        for (entity, plane) in walls {
            let isShown = simd_dot(plane.normal, eye - plane.place.position) > 0
            if entity.isEnabled != isShown { entity.isEnabled = isShown }
        }
    }

    /// Where in the room that is, if a pin could be put there.
    func spot(of entity: Entity?, at point: SIMD3<Float>, seenFrom eye: SIMD3<Float>) -> YapSpaceSpot? {
        var next = entity
        while let one = next {
            if let plane = touchable[one.name] { return plane.kind == .wall ? .init(on: plane, at: point) : .init(on: plane, seenFrom: eye) }
            next = one.parent
        }
        return nil
    }

    // MARK: Pins

    func show(_ pins: [YapSpacePin]) {
        let wanted = Dictionary(pins.map { ($0.id, $0) }) { a, _ in a }
        for (id, one) in shown where wanted[id].map({
            $0.content != one.pin.content || $0.title != one.pin.title || $0.style != one.pin.style || !one.isWhole
        }) ?? true { remove(id) }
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
        let style = pin.style
        let size = pin.displaySize
        switch pin.content {
        case .note(let text):
            let isGlass = style?.paper.isTranslucent == true
            one.isWhole = put(
                YapSpacePaper.note(text, title: pin.title, style: style), size, in: holder,
                isCutOut: isGlass, backRGB: style?.paper.isDark == true ? 0x24252A : 0xFEFEFE)
        case .image(let asset):
            one.isWhole = picture(asset, 1_600).map { image in
                let fitted = fit(image, pin.content.size.x)
                return putFramedMedia(image, fitted, style: style, caption: pin.title, in: holder)
            } ?? false
        case .sticker(let asset):
            one.isWhole = picture(asset, 768).map { image in
                let rendered = style?.stickerBorder == true ? (YapSpacePaper.outlinedSticker(image) ?? image) : image
                return put(rendered, fit(rendered, pin.content.size.x), in: holder, isCutOut: true)
            } ?? false
        case .preset(let preset):
            holder.addChild(YapSpacePresets.entity(preset, style: style))
        case .video(let asset, let loops):
            guard let url = file(asset), let player = makePlayer(url, loops) else {
                one.isWhole = false
                break
            }
            let mediaSize = pin.content.size
            let frame = style?.frame ?? .none
            addMediaFrame(frame, around: mediaSize, accent: style?.accent, caption: pin.title, in: holder)
            let screen = ModelEntity(
                mesh: .generatePlane(width: mediaSize.x, height: mediaSize.y, cornerRadius: frame == .none ? 0.02 : 0.008),
                materials: [VideoMaterial(avPlayer: player)])
            if frame == .polaroid { screen.position.y = 0.03 }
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

    private func putFramedMedia(
        _ image: CGImage, _ mediaSize: SIMD2<Float>, style: YapSpacePinStyle?, caption: String, in holder: Entity
    ) -> Bool {
        let frame = style?.frame ?? .none
        if frame == .none {
            return put(image, mediaSize, in: holder)
        }
        addMediaFrame(frame, around: mediaSize, accent: style?.accent, caption: caption, in: holder)
        guard let texture = try? TextureResource.generate(from: image, options: .init(semantic: .color)) else { return false }
        var material: UnlitMaterial
        if #available(iOS 18.0, macOS 15.0, *) { material = UnlitMaterial(applyPostProcessToneMap: false) } else { material = UnlitMaterial() }
        material.color = .init(tint: .white, texture: .init(texture))
        let photo = ModelEntity(
            mesh: .generatePlane(width: mediaSize.x, height: mediaSize.y, cornerRadius: frame == .glass ? 0.016 : 0.004),
            materials: [material])
        photo.position.z = 0.002
        if frame == .polaroid { photo.position.y = 0.03 }
        holder.addChild(photo)
        return true
    }

    private func addMediaFrame(
        _ frame: YapSpacePinStyle.MediaFrame, around mediaSize: SIMD2<Float>, accent: UInt32?, caption: String, in holder: Entity
    ) {
        guard frame != .none else { return }
        switch frame {
        case .none:
            break
        case .polaroid:
            let w = mediaSize.x + 0.05
            let h = mediaSize.y + 0.11
            let card = ModelEntity(
                mesh: .generateBox(size: [w, h, 0.010], cornerRadius: 0.006),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: 0xFAF8F3), roughness: 0.92, isMetallic: false)])
            card.position.z = -0.005
            holder.addChild(card)
            if !caption.isEmpty, let strip = YapSpacePaper.polaroidCaption(caption, accent: accent),
               let tex = try? TextureResource.generate(from: strip, options: .init(semantic: .color)) {
                var mat: UnlitMaterial
                if #available(iOS 18.0, macOS 15.0, *) { mat = UnlitMaterial(applyPostProcessToneMap: false) } else { mat = UnlitMaterial() }
                mat.color = .init(tint: .white, texture: .init(tex))
                mat.blending = .transparent(opacity: .init(floatLiteral: 1))
                let label = ModelEntity(mesh: .generatePlane(width: mediaSize.x, height: 0.052), materials: [mat])
                label.position = [0, -h / 2 + 0.034, 0.002]
                holder.addChild(label)
            }
        case .gallery:
            let w = mediaSize.x + 0.045
            let h = mediaSize.y + 0.045
            let matBoard = ModelEntity(
                mesh: .generateBox(size: [w, h, 0.012], cornerRadius: 0.005),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: 0xF5F2EB), roughness: 0.95, isMetallic: false)])
            matBoard.position.z = -0.006
            holder.addChild(matBoard)
            let rim = Self.outline([w + 0.008, h + 0.008], rgb: accent ?? 0x262629, width: 0.010)
            rim.position.z = -0.002
            holder.addChild(rim)
        case .darkFrame:
            let w = mediaSize.x + 0.044
            let h = mediaSize.y + 0.044
            let board = ModelEntity(
                mesh: .generateBox(size: [w, h, 0.014], cornerRadius: 0.007),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: 0x16171A), roughness: 0.65, isMetallic: false)])
            board.position.z = -0.007
            holder.addChild(board)
            if let accent {
                let rim = Self.outline([w + 0.004, h + 0.004], rgb: accent, width: 0.005)
                rim.position.z = -0.001
                holder.addChild(rim)
            }
        case .glass:
            let w = mediaSize.x + 0.036
            let h = mediaSize.y + 0.036
            var glassMat = UnlitMaterial(color: YapSpaceColor(rgb: accent ?? 0xDCE6F2, alpha: 0.28))
            glassMat.blending = .transparent(opacity: .init(floatLiteral: 0.34))
            let plate = ModelEntity(mesh: .generateBox(size: [w, h, 0.008], cornerRadius: 0.018), materials: [glassMat])
            plate.position.z = -0.005
            holder.addChild(plate)
        }
    }

    private func put(_ image: CGImage?, _ size: SIMD2<Float>, in holder: Entity, isCutOut: Bool = false, backRGB: UInt32 = 0xFEFEFE) -> Bool {
        guard let image, let texture = try? TextureResource.generate(from: image, options: .init(semantic: .color)) else { return false }
        // As it is, and not as a camera would see it: paper stays white.
        var material: UnlitMaterial
        if #available(iOS 18.0, macOS 15.0, *) { material = UnlitMaterial(applyPostProcessToneMap: false) } else { material = UnlitMaterial() }
        material.color = .init(tint: .white, texture: .init(texture))
        if isCutOut { material.blending = .transparent(opacity: .init(floatLiteral: 1)) }
        holder.addChild(ModelEntity(mesh: .generatePlane(width: size.x, height: size.y, cornerRadius: isCutOut ? 0.018 : 0.012), materials: [material]))
        if !isCutOut {
            let back = ModelEntity(
                mesh: .generateBox(size: [size.x, size.y, 0.008], cornerRadius: 0.004),
                materials: [SimpleMaterial(color: YapSpaceColor(rgb: backRGB), roughness: 1, isMetallic: false)])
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
        let ring = Self.outline(one.pin.displaySize + 0.05, width: 0.008)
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
                let outline = Self.outline(one.pin.displaySize, rgb: 0x8A857B)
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

    /// True whenever a Metal GPU is available: our pure Metal 3DGS renderer supports SH0–SH3 on every iPhone and Mac.
    static var supportsSplats: Bool { MTLCreateSystemDefaultDevice() != nil }

    /// The room as it was scanned, in the place of its paper walls. Rendered via our pure Metal 3DGS stage (`YapSpaceStage`).
    func show(splat cloud: YapSplatCloud) -> Bool {
        guard Self.supportsSplats, cloud.count > 0 else { return false }
        clearRoom()
        return true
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

// MARK: - Furniture

/// Furniture as an architect puts it into a model: what it is can be seen, and whose it is cannot. Each piece fills
/// the box that was measured, with y up and its front towards z.
@MainActor
enum YapSpaceFurniture {
    private enum Stuff {
        case wood, matte, fabric, linen, slate, enamel, screen, glow

        func rgb(_ isDark: Bool) -> UInt32 {
            switch self {
            case .wood: return isDark ? 0x7A6146 : 0xB08D62
            case .matte: return isDark ? 0x5C4D3D : 0xCDB796
            case .fabric: return isDark ? 0x55625C : 0x9AA79D
            case .linen: return isDark ? 0x8A857B : 0xEDE5D6
            case .slate: return isDark ? 0x474F5A : 0x6A727D
            case .enamel: return isDark ? 0x75777B : 0xE9E7E1
            case .screen: return isDark ? 0x0D0E10 : 0x1B1C1F
            case .glow: return isDark ? 0x8A5A3A : 0xC98A5C
            }
        }

        var roughness: Float { self == .screen ? 0.25 : self == .enamel ? 0.5 : 0.92 }
    }

    private static var meshes: [SIMD4<Float>: MeshResource] = [:]

    /// A new shape is seconds on its way to the screen when a device is busy. One that was there before is not: a room
    /// that is drawn again, in the dark or with one more chair, has its shapes already.
    static func mesh(_ size: SIMD3<Float>, _ corner: Float) -> MeshResource {
        let key = SIMD4(size, corner)
        if let made = meshes[key] { return made }
        if meshes.count > 1_500 { meshes = [:] }
        let made = MeshResource.generateBox(size: size, cornerRadius: corner)
        meshes[key] = made
        return made
    }

    /// How large things are in somebody's room is theirs too: not under a lock, and not once the room is left.
    static func forget() { meshes = [:] }

    static func entity(_ object: YapSpaceObject, isDark: Bool) -> Entity {
        let whole = Entity(), w = object.width, h = object.height, d = object.depth
        var materials: [Stuff: SimpleMaterial] = [:]
        func material(_ stuff: Stuff) -> SimpleMaterial {
            if let made = materials[stuff] { return made }
            let made = SimpleMaterial(color: YapSpaceColor(rgb: stuff.rgb(isDark)), roughness: .float(stuff.roughness), isMetallic: false)
            materials[stuff] = made
            return made
        }
        /// From the ground up: `y` is where its lower side is, and x and z are of its middle.
        func box(_ stuff: Stuff, _ x: Float, _ y: Float, _ z: Float, _ width: Float, _ height: Float, _ depth: Float, _ corner: Float = 0.012) {
            let size = simd_max(SIMD3(width, height, depth), SIMD3(repeating: 0.004))
            let part = ModelEntity(mesh: mesh(size, min(corner, size.min() / 2.1)), materials: [material(stuff)])
            part.position = [x, y - h / 2 + size.y / 2, z]
            whole.addChild(part)
        }
        func legs(_ stuff: Stuff, _ height: Float, _ thick: Float, _ inset: Float) {
            for x: Float in [-1, 1] { for z: Float in [-1, 1] {
                box(stuff, x * (w / 2 - inset - thick / 2), 0, z * (d / 2 - inset - thick / 2), thick, height, thick, 0.006)
            } }
        }
        /// A flat piece on the front.
        func front(_ stuff: Stuff, _ x: Float, _ y: Float, _ width: Float, _ height: Float, _ out: Float = 0.012) {
            box(stuff, x, y, d / 2 - 0.004 + out / 2, width, height, out, 0.005)
        }
        switch object.kind {
        case .table:
            let top = min(0.045, h * 0.3)
            box(.wood, 0, h - top, 0, w, top, d)
            legs(.wood, h - top, min(0.055, w * 0.12, d * 0.12), min(0.04, w * 0.05))
        case .chair:
            let seat = h > 0.62 ? min(0.47, h * 0.52) : h, thick = min(0.05, seat * 0.3)
            box(.fabric, 0, seat - thick, 0, w, thick, d, 0.02)
            legs(.wood, seat - thick, min(0.035, w * 0.1), 0.015)
            if h > seat { box(.fabric, 0, seat, -d / 2 + 0.025, w * 0.94, h - seat, 0.05, 0.02) }
        case .sofa:
            let arm = min(0.18, w * 0.12), back = min(0.24, d * 0.3), seat = h * 0.5, foot = min(0.06, h * 0.1), inner = w - 2 * arm
            box(.fabric, 0, foot, 0, w, seat - foot - 0.1, d, 0.03)
            box(.fabric, 0, seat - 0.12, -d / 2 + back / 2, w, h - seat + 0.12, back, 0.05)
            for x: Float in [-1, 1] { box(.fabric, x * (w / 2 - arm / 2), foot, 0, arm, h * 0.68 - foot, d, 0.04) }
            let count = max(1, Int((inner / 0.75).rounded())), each = inner / Float(count)
            for index in 0..<count {
                let x = -inner / 2 + each * (Float(index) + 0.5)
                box(.linen, x, seat - 0.11, back / 2, each - 0.015, 0.14, d - back - 0.02, 0.04)
                box(.linen, x, seat + 0.03, -d / 2 + back + 0.05, each - 0.03, max(0.08, h - seat - 0.08), 0.12, 0.05)
            }
        case .bed:
            let frame = min(0.24, h * 0.45), mattress = min(0.22, max(0.08, h * 0.4)), board: Float = 0.06
            box(.wood, 0, 0, 0, w, frame, d, 0.02)
            box(.linen, 0, frame, board / 2, w - 0.05, mattress, d - board - 0.03, 0.05)
            box(.wood, 0, 0, -d / 2 + board / 2, w, max(h, frame + mattress), board, 0.02)
            box(.fabric, 0, frame + 0.02, d * 0.16, w - 0.02, mattress, d * 0.62, 0.05)
            let count = w > 1.15 ? 2 : 1, each = (w - 0.12) / Float(count), pillow = min(0.36, d * 0.3)
            for index in 0..<count {
                box(.enamel, (Float(index) - Float(count - 1) / 2) * each, frame + mattress - 0.02, -d / 2 + board + pillow * 0.66, each - 0.08, 0.11, pillow, 0.05)
            }
        case .storage:
            let foot = min(0.06, h * 0.08)
            box(.wood, 0, 0, -0.01, w * 0.94, foot, d * 0.88)
            box(.matte, 0, foot, 0, w, h - foot, d)
            let columns = max(1, min(6, Int((w / 0.55).rounded()))), rows = max(1, min(5, Int((h / 0.75).rounded())))
            let across = w / Float(columns), up = (h - foot) / Float(rows)
            for column in 0..<columns { for row in 0..<rows {
                let x = -w / 2 + across * (Float(column) + 0.5), y = foot + up * Float(row)
                front(.matte, x, y + 0.012, across - 0.024, up - 0.024, 0.018)
                box(.wood, x + (column % 2 == 0 ? 1 : -1) * across * 0.36, y + up * 0.5 - 0.05, d / 2 + 0.018, 0.014, 0.1, 0.014, 0.005)
            } }
        case .television:
            let thin = min(d, 0.05), z = -d / 2 + thin / 2
            box(.slate, 0, 0, z, w, h, thin, 0.01)
            box(.screen, 0, 0.018, z + thin / 2, w - 0.036, h - 0.036, 0.006, 0.004)
        case .fireplace:
            box(.enamel, 0, 0, 0, w, h - 0.06, d)
            box(.wood, 0, h - 0.06, 0.015, w + 0.04, 0.06, d + 0.03)
            front(.screen, 0, 0.04, w * 0.56, h * 0.58)
            front(.glow, 0, 0.06, w * 0.3, h * 0.14, 0.02)
        case .bathtub:
            box(.enamel, 0, 0, 0, w, h - 0.03, d, 0.08)
            box(.enamel, 0, h - 0.05, 0, w, 0.04, d, 0.02)
            box(.slate, 0, h - 0.012, 0, w - 0.16, 0.012, d - 0.16, 0.006)
        case .toilet:
            let seat = min(0.42, h * 0.6), tank = min(0.2, d * 0.32)
            box(.enamel, 0, 0, tank / 2, w * 0.7, seat - 0.03, d - tank, 0.08)
            box(.linen, 0, seat - 0.03, tank / 2, w * 0.86, 0.03, d - tank, 0.014)
            box(.enamel, 0, seat * 0.4, -d / 2 + tank / 2, w, h - seat * 0.4, tank, 0.03)
        case .sink:
            let rim = min(0.12, h * 0.4)
            if h > 0.4 { box(.matte, 0, 0, 0, w * 0.96, h - rim, d * 0.94) }
            box(.enamel, 0, h - rim, 0, w, rim, d, 0.03)
            box(.slate, 0, h - 0.008, 0.02, w * 0.72, 0.012, d * 0.6, 0.006)
        case .refrigerator:
            box(.enamel, 0, 0, 0, w, h, d, 0.02)
            for (y, height) in [(Float(0.03), h * 0.36), (h * 0.36 + 0.045, h * 0.64 - 0.06)] {
                front(.enamel, 0, y, w - 0.03, height, 0.022)
                box(.slate, w * 0.36, y + height * 0.3, d / 2 + 0.028, 0.02, height * 0.4, 0.02, 0.008)
            }
        case .stove, .oven, .dishwasher, .washerDryer:
            box(.enamel, 0, 0, 0, w, h, d, 0.015)
            if object.kind == .washerDryer {
                let side = min(w, h) * 0.56
                front(.slate, 0, h * 0.45 - side / 2, side, side, 0.02)
                front(.screen, 0, h * 0.45 - side * 0.38, side * 0.76, side * 0.76, 0.03)
            } else {
                front(object.kind == .dishwasher ? .linen : .screen, 0, h * 0.14, w * 0.82, h * 0.54)
                box(.slate, 0, h * 0.73, d / 2 + 0.02, w * 0.7, 0.02, 0.02, 0.008)
            }
            front(.slate, 0, h * 0.86, w * 0.9, h * 0.08, 0.008)
            guard object.kind == .stove else { break }
            box(.screen, 0, h - 0.006, 0, w * 0.94, 0.01, d * 0.9, 0.004)
            for x: Float in [-1, 1] { for z: Float in [-1, 1] { box(.slate, x * w * 0.22, h, z * d * 0.2, w * 0.24, 0.008, w * 0.24, 0.004) } }
        case .stairs:
            let count = max(2, min(20, Int((h / 0.18).rounded()))), rise = h / Float(count), run = d / Float(count)
            for step in 0..<count {
                let length = d - run * Float(step)
                box(step % 2 == 0 ? .wood : .matte, 0, rise * Float(step), -d / 2 + length / 2, w, rise, length, 0.004)
            }
        case .other: box(.slate, 0, 0, 0, w, h, d, 0.03)
        }
        return whole
    }
}

// MARK: - Things

/// Built from simple shapes, so there is no file to send or to load.
@MainActor
enum YapSpacePresets {
    static func entity(_ preset: YapSpacePreset, style: YapSpacePinStyle? = nil) -> Entity {
        let whole = Entity()
        let rgb = style?.accent ?? preset.rgb
        let color = YapSpaceColor(rgb: rgb)
        let finish = style?.finish ?? .matte
        let paint: any RealityKit.Material = switch finish {
        case .matte: SimpleMaterial(color: color, roughness: 0.72, isMetallic: false)
        case .glossy: SimpleMaterial(color: color, roughness: 0.14, isMetallic: false)
        case .metallic: SimpleMaterial(color: color, roughness: 0.24, isMetallic: true)
        case .glow: UnlitMaterial(color: color)
        }
        let light: any RealityKit.Material = finish == .glow
            ? UnlitMaterial(color: YapSpaceColor(rgb: 0xFFFDF8))
            : SimpleMaterial(color: YapSpaceColor(rgb: 0xF7F3EA), roughness: finish == .metallic ? 0.3 : 0.6, isMetallic: finish == .metallic)
        func add(_ mesh: MeshResource, _ material: any RealityKit.Material, _ place: SIMD3<Float> = .zero, _ turn: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1)) {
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

/// A note as a piece of paper, drawn with the text and chosen style on it.
enum YapSpacePaper {
    static func note(_ text: String, title: String, style: YapSpacePinStyle? = nil) -> CGImage? {
        let resolved = style ?? YapSpacePinStyle()
        let pixels = resolved.aspect.pixelSize
        let width = pixels.width, height = pixels.height
        let margin: CGFloat = resolved.aspect == .banner ? 54 : 72
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }

        func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor { YapSpaceColor(rgb: rgb, alpha: alpha).cgColor }

        let paper = resolved.paper
        let accent = resolved.resolvedAccent
        let fullBounds = CGRect(x: 0, y: 0, width: width, height: height)

        // Background fill (translucent frosted glass vs solid paper).
        if paper.isTranslucent {
            context.setFillColor(color(paper.backgroundRGB, alpha: 0.78))
            let rounded = CGPath(roundedRect: fullBounds.insetBy(dx: 4, dy: 4), cornerWidth: 36, cornerHeight: 36, transform: nil)
            context.addPath(rounded)
            context.fillPath()
            context.setStrokeColor(color(0xFFFFFF, alpha: 0.36))
            context.setLineWidth(6)
            context.addPath(rounded)
            context.strokePath()
        } else {
            context.setFillColor(color(paper.backgroundRGB))
            context.fill(fullBounds)
        }

        // Paper decorations: stripe, ruled lines, blueprint/dot grid, colored header band, or clean border.
        let headerBandHeight: CGFloat = resolved.decoration == .header ? (resolved.aspect == .banner ? 96 : 122) : 0
        switch resolved.decoration {
        case .stripe:
            context.setFillColor(color(accent))
            context.fill(CGRect(x: 0, y: 0, width: 18, height: height))
        case .ruled:
            context.setFillColor(color(accent, alpha: 0.85))
            context.fill(CGRect(x: 0, y: 0, width: 10, height: height))
            context.setStrokeColor(color(paper.lineRGB, alpha: paper.isTranslucent ? 0.24 : 0.85))
            context.setLineWidth(2)
            let spacing: CGFloat = 68
            var y = margin + 12
            while y < CGFloat(height) - margin {
                context.move(to: CGPoint(x: margin * 0.7, y: y))
                context.addLine(to: CGPoint(x: CGFloat(width) - margin * 0.7, y: y))
                y += spacing
            }
            context.strokePath()
        case .grid:
            context.setStrokeColor(color(paper.lineRGB, alpha: paper.isTranslucent ? 0.20 : 0.65))
            context.setLineWidth(1.5)
            let step: CGFloat = 44
            var gx: CGFloat = step
            while gx < CGFloat(width) {
                context.move(to: CGPoint(x: gx, y: 0))
                context.addLine(to: CGPoint(x: gx, y: CGFloat(height)))
                gx += step
            }
            var gy: CGFloat = step
            while gy < CGFloat(height) {
                context.move(to: CGPoint(x: 0, y: gy))
                context.addLine(to: CGPoint(x: CGFloat(width), y: gy))
                gy += step
            }
            context.strokePath()
            context.setStrokeColor(color(accent, alpha: 0.75))
            context.setLineWidth(6)
            context.stroke(fullBounds.insetBy(dx: 16, dy: 16))
        case .header:
            context.setFillColor(color(accent))
            context.fill(CGRect(x: 0, y: CGFloat(height) - headerBandHeight, width: CGFloat(width), height: headerBandHeight))
        case .clean:
            context.setStrokeColor(color(paper.lineRGB, alpha: paper.isTranslucent ? 0.30 : 0.75))
            context.setLineWidth(4)
            context.stroke(fullBounds.insetBy(dx: 18, dy: 18))
        }

        func makeFont(_ size: CGFloat, isBold: Bool) -> CTFont {
            switch resolved.font {
            case .sans:
                return CTFontCreateUIFontForLanguage(isBold ? .emphasizedSystem : .system, size, nil)
                    ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            case .serif:
                return CTFontCreateWithName((isBold ? "Georgia-Bold" : "Georgia") as CFString, size, nil)
            case .mono:
                return CTFontCreateWithName((isBold ? "Menlo-Bold" : "Menlo-Regular") as CFString, size * 0.90, nil)
            case .handwritten:
                return CTFontCreateWithName((isBold ? "MarkerFelt-Wide" : "MarkerFelt-Thin") as CFString, size * 1.04, nil)
            case .rounded:
                return CTFontCreateWithName((isBold ? "AvenirNext-Bold" : "AvenirNext-DemiBold") as CFString, size * 0.96, nil)
            }
        }

        func paragraphStyle() -> CTParagraphStyle {
            var align: CTTextAlignment = switch resolved.alignment {
            case .leading: .left
            case .center: .center
            case .trailing: .right
            }
            var lineSpacing: CGFloat = 8
            return withUnsafeBytes(of: &align) { alignPtr in
                withUnsafeBytes(of: &lineSpacing) { spacePtr in
                    let settings = [
                        CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr.baseAddress!),
                        CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: spacePtr.baseAddress!)
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }

        func draw(_ string: String, _ size: CGFloat, isBold: Bool, _ rgb: UInt32, in rect: CGRect) {
            let font = makeFont(size, isBold: isBold)
            let words = NSAttributedString(string: string, attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): color(rgb),
                .init(kCTParagraphStyleAttributeName as String): paragraphStyle()
            ])
            let setter = CTFramesetterCreateWithAttributedString(words)
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil), context)
        }

        let accentR = Double((accent >> 16) & 0xFF)
        let accentG = Double((accent >> 8) & 0xFF)
        let accentB = Double(accent & 0xFF)
        let accentLuma: Double = 0.299 * accentR + 0.587 * accentG + 0.114 * accentB
        let headerInk: UInt32 = accentLuma > 165.0 ? 0x141414 : 0xFAF8F3

        let full = fullBounds.insetBy(dx: margin, dy: margin)
        var bodyRect = full

        if resolved.decoration == .header {
            let headerTitle = title.isEmpty ? "NOTE" : title
            let headerRect = CGRect(
                x: margin,
                y: CGFloat(height) - headerBandHeight + 16,
                width: CGFloat(width) - margin * 2,
                height: headerBandHeight - 36)
            draw(headerTitle, 44, isBold: true, headerInk, in: headerRect)
            bodyRect = CGRect(
                x: full.minX,
                y: full.minY,
                width: full.width,
                height: max(80, CGFloat(height) - headerBandHeight - margin * 1.35))
        } else if !title.isEmpty {
            let head: CGFloat = 82
            let titleRGB = resolved.accent ?? paper.secondaryInkRGB
            draw(title, 44, isBold: true, titleRGB, in: CGRect(x: full.minX, y: full.maxY - head, width: full.width, height: head))
            bodyRect = CGRect(x: full.minX, y: full.minY, width: full.width, height: max(80, full.height - head))
        }

        // Adaptive base size scaled by the user's textScale customization.
        let baseSize: CGFloat
        if text.count < 36 { baseSize = 84 }
        else if text.count < 110 { baseSize = 58 }
        else if text.count < 240 { baseSize = 42 }
        else { baseSize = 32 }
        let rawScaled: CGFloat = baseSize * CGFloat(resolved.textScale)
        let scaled: CGFloat = min(max(rawScaled, 24), 124)
        draw(text, scaled, isBold: text.count < 36 && resolved.font != .handwritten, paper.inkRGB, in: bodyRect)
        return context.makeImage()
    }

    /// Renders a crisp caption strip for the white chin of a Polaroid-framed photo or video.
    static func polaroidCaption(_ caption: String, accent: UInt32?) -> CGImage? {
        let width = 960, height = 110
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let font = CTFontCreateWithName("MarkerFelt-Thin" as CFString, 52, nil)
        var align: CTTextAlignment = .center
        let para = withUnsafeBytes(of: &align) { ptr in
            let setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: ptr.baseAddress!)
            return CTParagraphStyleCreate([setting], 1)
        }
        let ink = YapSpaceColor(rgb: accent ?? 0x262629).cgColor
        let words = NSAttributedString(string: caption, attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): ink,
            .init(kCTParagraphStyleAttributeName as String): para
        ])
        let setter = CTFramesetterCreateWithAttributedString(words)
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(x: 24, y: 12, width: width - 48, height: height - 24), transform: nil), nil), context)
        return context.makeImage()
    }

    /// Adds a clean die-cut white vinyl outline around a transparent cut-out sticker.
    static func outlinedSticker(_ image: CGImage) -> CGImage? {
        let pad = max(12, min(image.width, image.height) / 28)
        let width = image.width + pad * 2, height = image.height + pad * 2
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let drawRect = CGRect(x: pad, y: pad, width: image.width, height: image.height)
        // Stamp silhouette in 12 radial directions in pure white, then composite original on top.
        context.saveGState()
        for step in 0..<12 {
            let angle = CGFloat(step) * .pi / 6
            let dx = cos(angle) * CGFloat(pad) * 0.72
            let dy = sin(angle) * CGFloat(pad) * 0.72
            let shifted = drawRect.offsetBy(dx: dx, dy: dy)
            context.saveGState()
            context.clip(to: shifted, mask: image)
            context.setFillColor(YapSpaceColor(rgb: 0xFAF8F3).cgColor)
            context.fill(shifted)
            context.restoreGState()
        }
        context.restoreGState()
        context.draw(image, in: drawRect)
        return context.makeImage()
    }
}

// MARK: - Metal 3D Gaussian Splat Renderer

private struct YapSplatUniforms {
    var viewMat: simd_float4x4
    var camPosNearZ: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var viewportBlur: SIMD4<Float>
    var shMeta: SIMD4<UInt32>
    /// x = ceilingY in Y-up (clip when -pos.y > x if y > 0), y = cutawayStrength (0..1), z = centerX, w = centerZ (PLY XZ).
    var cutaway: SIMD4<Float>
    /// x = halfSpanX, y = halfSpanZ (PLY XZ inner shell threshold), z = 0, w = 0.
    var shellBounds: SIMD4<Float>
}

private struct YapSplatGeom {
    var posOpacity: SIMD4<Float>
    var scalePad: SIMD4<Float>
    var rot: SIMD4<Float>
}

private struct YapSplatIdentity: Equatable {
    let count: Int
    let shDegree: UInt8
    let firstPos: SIMD3<Float>?
    let lastPos: SIMD3<Float>?
    let firstColor: SIMD3<Float>?

    init(_ cloud: YapSplatCloud) {
        count = cloud.count
        shDegree = cloud.shDegree
        firstPos = cloud.positions.first
        lastPos = cloud.positions.last
        firstColor = cloud.colors.first
    }
}

private enum YapSplatShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct CameraUniforms {
        float4x4 viewMat;
        float4 camPosNearZ;   // xyz = camPos in PLY space, w = nearZ
        float4 intrinsics;    // fx, fy, cx, cy
        float4 viewportBlur;  // width, height, blur2d, maxSplatScale
        uint4 shMeta;         // x = shDegree, y = shStride
        float4 cutaway;       // x = ceilingY (Y-up), y = cutawayStrength (0..1), z = centerX, w = centerZ
        float4 shellBounds;   // x = halfSpanX, y = halfSpanZ
    };

    struct SplatGeom {
        float4 posOpacity;    // xyz = pos, w = sigmoid(opacity)
        float4 scalePad;      // xyz = exp(scale)
        float4 rot;           // normalized (w, x, y, z)
    };

    struct VSOut {
        float4 position [[position]];
        float2 localPos;
        float3 color;
        float opacity;
    };

    constant float SH_C0 = 0.28209479177387814f;
    constant float SH_C1 = 0.4886025119029199f;
    constant float SH_C2_0 = 1.0925484305920792f;
    constant float SH_C2_1 = -1.0925484305920792f;
    constant float SH_C2_2 = 0.31539156525252005f;
    constant float SH_C2_3 = -1.0925484305920792f;
    constant float SH_C2_4 = 0.5462742152960396f;
    constant float SH_C3_0 = -0.5900435899266435f;
    constant float SH_C3_1 = 2.890611442640554f;
    constant float SH_C3_2 = -0.4570457994644658f;
    constant float SH_C3_3 = 0.3731763325901154f;
    constant float SH_C3_4 = -0.4570457994644658f;
    constant float SH_C3_5 = 1.445305721320277f;
    constant float SH_C3_6 = -0.5900435899266435f;

    inline float3 readSH(const device half* shBuf, uint idx) {
        uint b = idx * 3;
        return float3(float(shBuf[b]), float(shBuf[b + 1]), float(shBuf[b + 2]));
    }

    inline float3 evalSH(const device half* shBuf, uint splatIdx, float3 dir, uint deg, uint stride) {
        uint base = splatIdx * stride;
        float3 res = SH_C0 * readSH(shBuf, base);
        if (deg >= 1) {
            float x = dir.x, y = dir.y, z = dir.z;
            res += SH_C1 * (-y * readSH(shBuf, base + 1) + z * readSH(shBuf, base + 2) - x * readSH(shBuf, base + 3));
            if (deg >= 2) {
                float xx = x*x, yy = y*y, zz = z*z;
                float xy = x*y, yz = y*z, xz = x*z;
                res += SH_C2_0 * xy * readSH(shBuf, base + 4)
                     + SH_C2_1 * yz * readSH(shBuf, base + 5)
                     + SH_C2_2 * (2.0f * zz - xx - yy) * readSH(shBuf, base + 6)
                     + SH_C2_3 * xz * readSH(shBuf, base + 7)
                     + SH_C2_4 * (xx - yy) * readSH(shBuf, base + 8);
                if (deg >= 3) {
                    res += SH_C3_0 * y * (3.0f * xx - yy) * readSH(shBuf, base + 9)
                         + SH_C3_1 * xy * z * readSH(shBuf, base + 10)
                         + SH_C3_2 * y * (4.0f * zz - xx - yy) * readSH(shBuf, base + 11)
                         + SH_C3_3 * z * (2.0f * zz - 3.0f * xx - 3.0f * yy) * readSH(shBuf, base + 12)
                         + SH_C3_4 * x * (4.0f * zz - xx - yy) * readSH(shBuf, base + 13)
                         + SH_C3_5 * z * (xx - yy) * readSH(shBuf, base + 14)
                         + SH_C3_6 * x * (xx - 3.0f * yy) * readSH(shBuf, base + 15);
                }
            }
        }
        return clamp(res + 0.5f, float3(0.0f), float3(1.0f));
    }

    vertex VSOut splatVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device uint* sortedIndices [[buffer(0)]],
        const device SplatGeom* splats [[buffer(1)]],
        const device half* shBuf [[buffer(2)]],
        constant CameraUniforms& u [[buffer(3)]]
    ) {
        VSOut out;
        out.position = float4(2.0f, 2.0f, 2.0f, 1.0f);
        out.localPos = float2(0.0f);
        out.color = float3(0.0f);
        out.opacity = 0.0f;

        uint idx = sortedIndices[iid];
        SplatGeom g = splats[idx];
        float opa = g.posOpacity.w;
        if (opa < 1.0f / 255.0f) return out;

        float3 pos = g.posOpacity.xyz;
        float3 scl = g.scalePad.xyz;
        float maxScale = u.viewportBlur.w;
        if (maxScale > 0.0f && max(scl.x, max(scl.y, scl.z)) > maxScale) return out;

        float cutStrength = u.cutaway.y;
        float yUp = -pos.y;
        if (cutStrength > 0.01f && yUp > u.cutaway.x) {
            float over = (yUp - u.cutaway.x) / 0.14f;
            opa *= clamp(1.0f - over * cutStrength, 0.0f, 1.0f);
            if (opa < 1.0f / 255.0f) return out;
        }

        float4 pCam4 = u.viewMat * float4(pos, 1.0f);
        float3 t = pCam4.xyz;
        if (t.z <= u.camPosNearZ.w) return out;

        float fx = u.intrinsics.x;
        float fy = u.intrinsics.y;
        float cx = u.intrinsics.z;
        float cy = u.intrinsics.w;
        float width = u.viewportBlur.x;
        float height = u.viewportBlur.y;
        float blur2d = u.viewportBlur.z;

        float r = g.rot.x, x = g.rot.y, y = g.rot.z, z = g.rot.w;
        float3x3 R = float3x3(
            float3(1.0f - 2.0f*(y*y + z*z), 2.0f*(x*y + r*z),       2.0f*(x*z - r*y)),
            float3(2.0f*(x*y - r*z),        1.0f - 2.0f*(x*x + z*z), 2.0f*(y*z + r*x)),
            float3(2.0f*(x*z + r*y),        2.0f*(y*z - r*x),        1.0f - 2.0f*(x*x + y*y))
        );

        // Automatic dollhouse cutaway: fade back-facing vertical outer wall surfels when viewing from outside/above.
        if (cutStrength > 0.01f && scl.z < min(scl.x, scl.y) * 0.40f) {
            float3 nPly = normalize(R[2]);
            if (abs(nPly.y) < 0.45f) {
                float2 rel = abs(float2(pos.x - u.cutaway.z, pos.z - u.cutaway.w));
                float shellFrac = max(
                    u.shellBounds.x > 0.1f ? rel.x / u.shellBounds.x : 0.0f,
                    u.shellBounds.y > 0.1f ? rel.y / u.shellBounds.y : 0.0f
                );
                if (shellFrac > 0.58f) {
                    float3 toCam = normalize(u.camPosNearZ.xyz - pos);
                    float facing = dot(nPly, toCam);
                    float wallFade = smoothstep(-0.08f, 0.14f, facing);
                    float shellWeight = smoothstep(0.58f, 0.80f, shellFrac) * cutStrength;
                    opa *= mix(1.0f, wallFade, shellWeight);
                    if (opa < 1.0f / 255.0f) return out;
                }
            }
        }
        float3x3 M = float3x3(R[0] * scl.x, R[1] * scl.y, R[2] * scl.z);
        float3x3 W = float3x3(u.viewMat[0].xyz, u.viewMat[1].xyz, u.viewMat[2].xyz);
        float3x3 WM = W * M;
        float3x3 Vrk = WM * transpose(WM);

        float tanFovX = 0.5f * width / fx;
        float tanFovY = 0.5f * height / fy;
        float limX = 1.3f * tanFovX;
        float limY = 1.3f * tanFovY;
        float tx = clamp(t.x / t.z, -limX, limX) * t.z;
        float ty = clamp(t.y / t.z, -limY, limY) * t.z;
        float invZ = 1.0f / t.z;
        float invZ2 = invZ * invZ;

        float3 j0 = float3(fx * invZ, 0.0f, -fx * tx * invZ2);
        float3 j1 = float3(0.0f, fy * invZ, -fy * ty * invZ2);

        float3 vj0 = Vrk * j0;
        float3 vj1 = Vrk * j1;
        float c00 = dot(j0, vj0) + blur2d;
        float c01 = dot(j0, vj1);
        float c11 = dot(j1, vj1) + blur2d;

        float det = c00 * c11 - c01 * c01;
        if (det <= 0.0f) return out;

        float mid = 0.5f * (c00 + c11);
        float disc = sqrt(max(0.01f, mid * mid - det));
        float lam1 = mid + disc;
        float lam2 = max(0.01f, mid - disc);

        float2 v1;
        if (abs(c01) > 1e-6f) {
            v1 = normalize(float2(lam1 - c11, c01));
        } else if (c00 >= c11) {
            v1 = float2(1.0f, 0.0f);
        } else {
            v1 = float2(0.0f, 1.0f);
        }
        float2 v2 = float2(-v1.y, v1.x);

        float s1 = sqrt(lam1);
        float s2 = sqrt(lam2);
        if (s1 > max(width, height) * 2.0f) return out;

        float2 centerPx = float2(fx * (t.x * invZ) + cx, fy * (t.y * invZ) + cy);
        float maxRadius = 3.5f * s1;
        if (centerPx.x + maxRadius < 0.0f || centerPx.x - maxRadius > width ||
            centerPx.y + maxRadius < 0.0f || centerPx.y - maxRadius > height) {
            return out;
        }

        const float2 corners[4] = {
            float2(-1.0f, -1.0f),
            float2( 1.0f, -1.0f),
            float2(-1.0f,  1.0f),
            float2( 1.0f,  1.0f)
        };
        float2 corner = corners[vid] * 3.5f;
        float2 px = centerPx + v1 * (corner.x * s1) + v2 * (corner.y * s2);

        float ndcX = (px.x / width) * 2.0f - 1.0f;
        float ndcY = 1.0f - (px.y / height) * 2.0f;

        out.position = float4(ndcX, ndcY, 0.0f, 1.0f);
        out.localPos = corner;
        float3 dir = normalize(pos - u.camPosNearZ.xyz);
        out.color = evalSH(shBuf, idx, dir, u.shMeta.x, u.shMeta.y);
        out.opacity = opa;
        return out;
    }

    fragment float4 splatFragment(VSOut in [[stage_in]]) {
        float r2 = dot(in.localPos, in.localPos);
        if (r2 > 12.25f) discard_fragment();
        float alpha = min(0.99f, in.opacity * exp(-0.5f * r2));
        if (alpha < 1.0f / 255.0f) discard_fragment();
        return float4(in.color * alpha, alpha);
    }
    """
}

/// Interactive pure-Metal 3D Gaussian Splatting view (SH0–SH3, exact EWA covariance, O(N) bucket depth sort).
@MainActor
final class YapSpaceSplatMetalView: MTKView, MTKViewDelegate {
    private static let bucketCount = 65_536
    private static let sharedPipeline: (device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: YapSplatShaders.source, options: nil),
              let vertexFn = library.makeFunction(name: "splatVertex"),
              let fragmentFn = library.makeFunction(name: "splatFragment") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        return (device, queue, pipeline)
    }()

    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var splatBuf: MTLBuffer?
    private var shBuf: MTLBuffer?
    private var idxBuf: MTLBuffer?
    private var splatCount = 0
    private var visibleCount = 0
    private var shDegree: UInt32 = 0
    private var shStride: UInt32 = 1

    // CPU arrays for fast O(N) 16-bit inverse-depth bucket sort.
    private var positions: [SIMD3<Float>] = []
    private var invDepths: [Float] = []
    private var visIndices: [UInt32] = []
    private var buckets: [Int] = []
    private var needsSort = true

    private var eye: SIMD3<Float> = [0, 1.5, 3]
    private var target: SIMD3<Float> = .zero
    private var fovDegrees: Float = 48
    private var ceilingCutY: Float = 1e6
    private var cutawayStrength: Float = 0
    private var plyCenterXZ: SIMD2<Float> = .zero
    private var plyHalfSpanXZ: SIMD2<Float> = .zero
    private var lastSortedForward: SIMD3<Float> = .zero
    private var lastSortedEye: SIMD3<Float> = .zero
    private var isDark = false

    static func make() -> YapSpaceSplatMetalView? {
        guard let shared = Self.sharedPipeline else { return nil }
        return YapSpaceSplatMetalView(device: shared.device, queue: shared.queue, pipeline: shared.pipeline)
    }

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState) {
        super.init(frame: .zero, device: device)
        self.commandQueue = queue
        self.pipeline = pipeline
        colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .invalid
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        delegate = self
        setDark(false)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setDark(_ dark: Bool) {
        isDark = dark
        clearColor = dark
            ? MTLClearColor(red: 0x13 / 255.0, green: 0x13 / 255.0, blue: 0x15 / 255.0, alpha: 1)
            : MTLClearColor(red: 0xF7 / 255.0, green: 0xF3 / 255.0, blue: 0xEA / 255.0, alpha: 1)
        triggerRedraw()
    }

    func setCamera(eye: SIMD3<Float>, target: SIMD3<Float>, fovDegrees: Float, cutawayStrength: Float = 0) {
        self.eye = eye
        self.target = target
        self.fovDegrees = fovDegrees
        self.cutawayStrength = cutawayStrength
        let forward = simd_normalize(target - eye)
        if simd_dot(forward, lastSortedForward) < 0.9999 || simd_distance_squared(eye, lastSortedEye) > 0.0001 {
            needsSort = true
        }
        triggerRedraw()
    }

    func setCutawayGeometry(ceilingCutY: Float, plyCenterXZ: SIMD2<Float>, plyHalfSpanXZ: SIMD2<Float>) {
        self.ceilingCutY = ceilingCutY
        self.plyCenterXZ = plyCenterXZ
        self.plyHalfSpanXZ = plyHalfSpanXZ
    }

    @inline(__always)
    private static func floatToHalfBits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        var exp = Int((bits >> 23) & 0xFF) - 127 + 15
        var mant = bits & 0x007FFFFF
        if exp <= 0 {
            if exp < -10 { return sign }
            mant = (mant | 0x00800000) >> (1 - exp)
            return sign | UInt16((mant + 0x00001000) >> 13)
        } else if exp >= 31 {
            return sign | 0x7C00
        }
        return sign | UInt16(exp << 10) | UInt16((mant + 0x00001000) >> 13)
        #endif
    }

    func load(_ rawCloud: YapSplatCloud) -> Bool {
        guard let device, rawCloud.count > 0 else { return false }
        let cloud = rawCloud.refinedAdaptiveLiDARIfUniform()
        let n = cloud.count
        let restPerChan = cloud.shRestPerChannel
        let hasRest = restPerChan > 0 && cloud.shRest.count == n * restPerChan * 3
        let strideSH = 1 + (hasRest ? restPerChan : 0)

        guard let geomBuf = device.makeBuffer(length: n * MemoryLayout<YapSplatGeom>.stride, options: .storageModeShared),
              let shBuffer = device.makeBuffer(length: n * strideSH * 3 * MemoryLayout<UInt16>.stride, options: .storageModeShared),
              let indexBuf = device.makeBuffer(length: n * MemoryLayout<UInt32>.stride, options: .storageModeShared)
        else { return false }

        let geomPtr = geomBuf.contents().bindMemory(to: YapSplatGeom.self, capacity: n)
        let shPtr = shBuffer.contents().bindMemory(to: UInt16.self, capacity: n * strideSH * 3)

        for i in 0..<n {
            let p = cloud.positions[i]
            let s = cloud.scales[i]
            let q = cloud.rotations[i]
            let opa = 1.0 / (1.0 + exp(-cloud.opacities[i]))
            // YapSplatCloud stores rotations as (x, y, z, w); Metal shader expects (w, x, y, z).
            geomPtr[i] = YapSplatGeom(
                posOpacity: SIMD4<Float>(p.x, p.y, p.z, opa),
                scalePad: SIMD4<Float>(exp(min(max(s.x, -12), 4)), exp(min(max(s.y, -12), 4)), exp(min(max(s.z, -12), 4)), 0),
                rot: SIMD4<Float>(q.w, q.x, q.y, q.z)
            )
            let dstBase = i * strideSH * 3
            let dc = cloud.colors[i]
            shPtr[dstBase + 0] = Self.floatToHalfBits(dc.x)
            shPtr[dstBase + 1] = Self.floatToHalfBits(dc.y)
            shPtr[dstBase + 2] = Self.floatToHalfBits(dc.z)
            if hasRest {
                let srcBase = i * restPerChan * 3
                let countFloats = restPerChan * 3
                for k in 0..<countFloats {
                    shPtr[dstBase + 3 + k] = Self.floatToHalfBits(cloud.shRest[srcBase + k])
                }
            }
        }

        splatBuf = geomBuf
        shBuf = shBuffer
        idxBuf = indexBuf
        splatCount = n
        visibleCount = 0
        shDegree = hasRest ? UInt32(cloud.shDegree) : 0
        shStride = UInt32(strideSH)
        positions = cloud.positions
        invDepths = [Float](repeating: 0, count: n)
        visIndices = [UInt32](repeating: 0, count: n)
        if buckets.count != Self.bucketCount { buckets = [Int](repeating: 0, count: Self.bucketCount) }
        needsSort = true
        triggerRedraw()
        return true
    }

    func clear() {
        isPaused = true
        splatBuf = nil
        shBuf = nil
        idxBuf = nil
        splatCount = 0
        visibleCount = 0
        positions = []
        invDepths = []
        visIndices = []
        buckets = []
        needsSort = false
    }

    private func triggerRedraw() {
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    /// Builds the world_PLY -> COLMAP-camera matrix (`+X` right, `+Y` down, `+Z` forward) from a Y-up orbit camera.
    private func makeUniforms(width: Float, height: Float) -> (uniforms: YapSplatUniforms, row2: SIMD4<Float>) {
        let rawForward = target - eye
        let fLen = simd_length(rawForward)
        let forward = fLen > 1e-5 ? (rawForward / fLen) : SIMD3<Float>(0, 0, -1)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var right = simd_cross(forward, worldUp)
        if simd_length_squared(right) < 1e-6 { right = SIMD3<Float>(1, 0, 0) } else { right = simd_normalize(right) }
        // In Y-up world space, cross(forward, right) points downward in the camera image (+Y in COLMAP).
        let camDown = simd_normalize(simd_cross(forward, right))

        // Map PLY point p_ply -> p_yup = (p_ply.x, -p_ply.y, -p_ply.z), then into COLMAP camera basis (right, camDown, forward).
        let rx = right.x, ry = -right.y, rz = -right.z
        let dx = camDown.x, dy = -camDown.y, dz = -camDown.z
        let fxAxis = forward.x, fyAxis = -forward.y, fzAxis = -forward.z
        let tx = -simd_dot(right, eye)
        let ty = -simd_dot(camDown, eye)
        let tz = -simd_dot(forward, eye)

        let viewMat = simd_float4x4(columns: (
            SIMD4<Float>(rx, dx, fxAxis, 0),
            SIMD4<Float>(ry, dy, fyAxis, 0),
            SIMD4<Float>(rz, dz, fzAxis, 0),
            SIMD4<Float>(tx, ty, tz, 1)
        ))
        let camPosPly = SIMD3<Float>(eye.x, -eye.y, -eye.z)
        let nearZ: Float = 0.08
        let fy = 0.5 * height / tan(fovDegrees * .pi / 360.0)
        let fx = fy
        let uniforms = YapSplatUniforms(
            viewMat: viewMat,
            camPosNearZ: SIMD4<Float>(camPosPly.x, camPosPly.y, camPosPly.z, nearZ),
            intrinsics: SIMD4<Float>(fx, fy, width * 0.5, height * 0.5),
            viewportBlur: SIMD4<Float>(width, height, 0.3, 0),
            shMeta: SIMD4<UInt32>(shDegree, shStride, 0, 0),
            cutaway: SIMD4<Float>(ceilingCutY, cutawayStrength, plyCenterXZ.x, plyCenterXZ.y),
            shellBounds: SIMD4<Float>(plyHalfSpanXZ.x, plyHalfSpanXZ.y, 0, 0)
        )
        return (uniforms, SIMD4<Float>(fxAxis, fyAxis, fzAxis, tz))
    }

    private func sortSplats(row2: SIMD4<Float>, nearZ: Float) {
        guard splatCount > 0, let idxBuf else {
            visibleCount = 0
            return
        }
        let r0 = row2.x, r1 = row2.y, r2 = row2.z, tz = row2.w
        var countVis = 0
        var minInvZ = Float.greatestFiniteMagnitude
        var maxInvZ: Float = 0

        positions.withUnsafeBufferPointer { posPtr in
            invDepths.withUnsafeMutableBufferPointer { invPtr in
                visIndices.withUnsafeMutableBufferPointer { visPtr in
                    for i in 0..<splatCount {
                        let p = posPtr[i]
                        let z = r0 * p.x + r1 * p.y + r2 * p.z + tz
                        if z <= nearZ { continue }
                        let invZ = 1.0 / z
                        if invZ < minInvZ { minInvZ = invZ }
                        if invZ > maxInvZ { maxInvZ = invZ }
                        invPtr[countVis] = invZ
                        visPtr[countVis] = UInt32(i)
                        countVis += 1
                    }
                }
            }
        }
        visibleCount = countVis
        guard countVis > 0 else { return }

        let dst = idxBuf.contents().bindMemory(to: UInt32.self, capacity: splatCount)
        let range = maxInvZ - minInvZ
        if range < 1e-7 {
            visIndices.withUnsafeBufferPointer { visPtr in
                for i in 0..<countVis { dst[i] = visPtr[i] }
            }
            return
        }

        let bucketMax = Self.bucketCount - 1
        let scale = Float(bucketMax) / range
        buckets.withUnsafeMutableBufferPointer { bPtr in
            bPtr.initialize(repeating: 0)
            invDepths.withUnsafeBufferPointer { invPtr in
                for i in 0..<countVis {
                    let b = min(max(Int((invPtr[i] - minInvZ) * scale), 0), bucketMax)
                    bPtr[b] &+= 1
                }
            }
            var running = 0
            for b in 0..<Self.bucketCount {
                let c = bPtr[b]
                bPtr[b] = running
                running &+= c
            }
            invDepths.withUnsafeBufferPointer { invPtr in
                visIndices.withUnsafeBufferPointer { visPtr in
                    for i in 0..<countVis {
                        let b = min(max(Int((invPtr[i] - minInvZ) * scale), 0), bucketMax)
                        let outIdx = bPtr[b]
                        bPtr[b] = outIdx &+ 1
                        dst[outIdx] = visPtr[i]
                    }
                }
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        triggerRedraw()
    }

    func draw(in view: MTKView) {
        guard let commandQueue, let pipeline, let splatBuf, let shBuf, let idxBuf, splatCount > 0,
              let rpd = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let width = Float(drawableSize.width), height = Float(drawableSize.height)
        guard width > 1, height > 1 else { return }

        let (uniforms, row2) = makeUniforms(width: width, height: height)
        if needsSort {
            sortSplats(row2: row2, nearZ: uniforms.camPosNearZ.w)
            lastSortedForward = simd_normalize(target - eye)
            lastSortedEye = eye
            needsSort = false
        }

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
        if visibleCount > 0 {
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(idxBuf, offset: 0, index: 0)
            enc.setVertexBuffer(splatBuf, offset: 0, index: 1)
            enc.setVertexBuffer(shBuf, offset: 0, index: 2)
            var u = uniforms
            enc.setVertexBytes(&u, length: MemoryLayout<YapSplatUniforms>.stride, index: 3)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: visibleCount)
        }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    /// Renders the current splat view to an offscreen image for Timeline snapshots.
    func snapshotImage() -> YapSpaceImage? {
        guard let device, let commandQueue, let pipeline, let splatBuf, let shBuf, let idxBuf, splatCount > 0 else { return nil }
        let w = max(1, Int(drawableSize.width)), h = max(1, Int(drawableSize.height))
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: texDesc) else { return nil }

        let (uniforms, row2) = makeUniforms(width: Float(w), height: Float(h))
        sortSplats(row2: row2, nearZ: uniforms.camPosNearZ.w)

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = clearColor

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        if visibleCount > 0 {
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(idxBuf, offset: 0, index: 0)
            enc.setVertexBuffer(splatBuf, offset: 0, index: 1)
            enc.setVertexBuffer(shBuf, offset: 0, index: 2)
            var u = uniforms
            enc.setVertexBytes(&u, length: MemoryLayout<YapSplatUniforms>.stride, index: 3)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: visibleCount)
        }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let bytesPerRow = w * 4
        var raw = Data(count: bytesPerRow * h)
        raw.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: raw as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cg, size: NSSize(width: bounds.width, height: bounds.height))
        #else
        return UIImage(cgImage: cg)
        #endif
    }
}

// MARK: - Looking at it

/// Between one RealityKit view and the next. One that is made right after another was given back stays empty for good:
/// seen on the Simulator, where a room that came back at once was never drawn, and one that came a moment later was.
@MainActor
enum YapSpaceGap {
    static let length: TimeInterval = 0.5
    private static var end: TimeInterval = 0

    /// A view was given back.
    static func begin() { end = ProcessInfo.processInfo.systemUptime + length }
    /// How long the next one has to wait.
    static var left: TimeInterval { max(0, end - ProcessInfo.processInfo.systemUptime) }
}

/// A Space seen from outside: turned with a finger or a mouse. No camera is on for it.
@MainActor
final class YapSpaceStage: ObservableObject {
    let scene = YapSpaceScene()
    /// A pin, or nil for a touch beside all of them.
    var onTap: (UUID?) -> Void = { _ in }
    /// A wall or a piece of furniture. Without it a touch there is one beside the pins.
    var onSpot: ((YapSpaceSpot) -> Void)?
    /// What of the view is under something else, at the top and at the bottom. The room is put in between.
    var covered: (top: CGFloat, bottom: CGFloat) = (0, 0) { didSet { if covered != oldValue { fit() } } }

    private var made: ARView?
    private var splatView: YapSpaceSplatMetalView?
    private var splatIdentity: YapSplatIdentity?
    private var splatDefaultMiddle: SIMD3<Float> = .zero
    private var splatDefaultDistance: Float = 2.9
    private var splatRoomRadius: Float = 2.0
    private var splatFloorY: Float = 0
    private var splatRoomHeight: Float = 0
    private weak var host: YapSpaceStageHost?
    /// Counts how often it was given back. A host from before then gets no view any more.
    private var rests = 0
    private let anchor = AnchorEntity(world: .zero)
    private let camera = PerspectiveCamera()
    private let sun = DirectionalLight()
    private var isDark = false
    private var corners: [SIMD3<Float>] = []
    private var eye: SIMD3<Float> = .zero
    private var yaw: Float = 0.32
    private var pitch: Float = 0.2
    /// As a part of how far away the whole room can be seen from.
    private var zoom: Float = 1
    private var distance: Float = 2.9
    private var middle: SIMD3<Float> = [0, 1.2, -1.1]
    private static let field: Float = 40
    private static let splatField: Float = 48

    init() {
        anchor.addChild(scene.root)
        anchor.addChild(camera)
        sun.light.intensity = 2_600
        sun.shadow = .init(maximumDistance: 30, depthBias: 3)
        anchor.addChild(sun)
        camera.camera.fieldOfViewInDegrees = Self.field
    }

    /// Made when it is first shown, and again after `rest`.
    var view: ARView {
        if let made { return made }
        #if os(macOS)
        let view = ARView(frame: .zero)
        view.addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(turn(_:))))
        view.addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(come(_:))))
        view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tap(_:))))
        #else
        let view = ARView(frame: .zero, cameraMode: .nonAR, automaticallyConfigureSession: false)
        view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(turn(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(come(_:))))
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
        #endif
        view.scene.addAnchor(anchor)
        made = view
        setDark(isDark)
        aim()
        return view
    }

    private func makeSplatView() -> YapSpaceSplatMetalView? {
        if let splatView { return splatView }
        guard let metalView = YapSpaceSplatMetalView.make() else { return nil }
        #if os(macOS)
        metalView.addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(turnSplat(_:))))
        metalView.addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(comeSplat(_:))))
        let reset = NSClickGestureRecognizer(target: self, action: #selector(resetSplatView(_:)))
        reset.numberOfClicksRequired = 2
        metalView.addGestureRecognizer(reset)
        #else
        let orbit = UIPanGestureRecognizer(target: self, action: #selector(turnSplat(_:)))
        orbit.minimumNumberOfTouches = 1
        orbit.maximumNumberOfTouches = 1
        metalView.addGestureRecognizer(orbit)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panSplat(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        metalView.addGestureRecognizer(pan)
        metalView.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(comeSplat(_:))))
        let reset = UITapGestureRecognizer(target: self, action: #selector(resetSplatView(_:)))
        reset.numberOfTapsRequired = 2
        metalView.addGestureRecognizer(reset)
        #endif
        metalView.setDark(isDark)
        splatView = metalView
        return metalView
    }

    private func releaseSplatView() {
        splatIdentity = nil
        guard let splatView else { return }
        self.splatView = nil
        splatView.clear()
        splatView.removeFromSuperview()
    }

    /// Gives the view back, with all that Metal holds for it: a camera is about to need it. What is in the room stays.
    func rest() {
        rests += 1
        releaseSplatView()
        guard let made else { return }
        self.made = nil
        YapSpaceGap.begin()
        made.scene.removeAnchor(anchor)
        made.removeFromSuperview()
    }

    /// Puts the view into its host, now or as soon as there may be another one.
    func settle(in host: YapSpaceStageHost) {
        self.host = host
        if let splatView {
            host.take(splatView)
            return
        }
        let wait = YapSpaceGap.left, rests = rests
        guard wait > 0 else { return host.take(view) }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak host] in
            guard let self, let host, self.rests == rests else { return }
            if let splatView = self.splatView {
                host.take(splatView)
                return
            }
            // Another one may have gone in the meantime.
            self.settle(in: host)
        }
    }

    /// Whoever showed it is gone. What it calls holds the page, which holds the stage: left like that every visit to a
    /// room would leave a view behind, and a camera finds no place among a few of them.
    func leave() {
        rest()
        scene.stop()
        (onTap, onSpot) = ({ _ in }, nil)
        YapSpaceFurniture.forget()
    }

    func setDark(_ isDark: Bool) {
        self.isDark = isDark
        made?.environment.background = .color(YapSpaceColor(rgb: isDark ? 0x131315 : 0xF7F3EA))
        splatView?.setDark(isDark)
    }

    /// Captures a snapshot of whichever 3D renderer (Metal splat or RealityKit schematic) is currently active.
    func snapshot(_ done: @escaping (YapSpaceImage?) -> Void) {
        if let splatView {
            done(splatView.snapshotImage())
            return
        }
        view.yapSnapshot(of: scene, done)
    }

    // MARK: What is on it

    /// A room, all of it in sight, whichever way and however far from its middle it was measured.
    func show(planes: [YapSpacePlane], objects: [YapSpaceObject] = [], isDark: Bool) {
        let wasShowingSplat = splatView != nil
        releaseSplatView()
        setDark(isDark)
        scene.show(planes: planes, objects: objects, isDark: isDark)
        let next = planes.flatMap(\.corners) + objects.flatMap(\.corners)
        if next != corners {
            corners = next
            // On the largest wall, a little from the side and from above.
            let wall = planes.first { $0.kind == .wall && $0.part == nil }?.normal ?? [0, 0, 1]
            (yaw, pitch, zoom) = (atan2(wall.x, wall.z) + 0.5, 0.62, 1)
        }
        if wasShowingSplat, let host { settle(in: host) }
        fit()
    }

    /// The same room as somebody walked through it, drawn directly in Metal with full SH0–SH3 support.
    func show(splat cloud: YapSplatCloud) -> Bool {
        guard scene.show(splat: cloud) else { return false }
        let identity = YapSplatIdentity(cloud)
        if splatIdentity == identity, let splatView {
            splatView.setDark(isDark)
            host?.take(splatView)
            aim()
            return true
        }
        guard let metalView = makeSplatView(), metalView.load(cloud) else { return false }
        splatIdentity = identity
        corners = []
        let bounds = Self.robustBounds(of: cloud)
        splatDefaultMiddle = bounds.center
        splatRoomRadius = bounds.radius
        splatFloorY = bounds.floorY
        splatRoomHeight = bounds.height
        splatDefaultDistance = max(0.85, bounds.radius * 1.38)
        let ceilingCutY: Float = bounds.height > 1.75 ? (bounds.ceilingY - 0.24) : 1e6
        metalView.setCutawayGeometry(
            ceilingCutY: ceilingCutY,
            plyCenterXZ: SIMD2<Float>(bounds.center.x, -bounds.center.z),
            plyHalfSpanXZ: bounds.halfSpanXZ
        )
        middle = splatDefaultMiddle
        distance = splatDefaultDistance
        (yaw, pitch, zoom) = (0.35, 0.38, 1)
        host?.take(metalView)
        aim()
        return true
    }

    private struct SplatBounds {
        var center: SIMD3<Float>
        var radius: Float
        var floorY: Float
        var ceilingY: Float
        var height: Float
        var halfSpanXZ: SIMD2<Float>
    }

    /// Computes robust percentile bounds in Y-up coordinates so outlier splats never push the room off-screen.
    private static func robustBounds(of cloud: YapSplatCloud) -> SplatBounds {
        let n = cloud.count
        guard n > 0 else { return SplatBounds(center: .zero, radius: 2.0, floorY: 0, ceilingY: 2.5, height: 2.5, halfSpanXZ: [2, 2]) }
        let step = max(1, n / 4_096)
        var xs: [Float] = [], ys: [Float] = [], zs: [Float] = []
        let cap = (n + step - 1) / step
        xs.reserveCapacity(cap); ys.reserveCapacity(cap); zs.reserveCapacity(cap)
        for i in stride(from: 0, to: n, by: step) {
            let p = cloud.positions[i]
            // PLY Y-down -> Y-up via 180-deg X rotation: (x, -y, -z).
            xs.append(p.x)
            ys.append(-p.y)
            zs.append(-p.z)
        }
        xs.sort(); ys.sort(); zs.sort()
        let lo = max(0, (xs.count - 1) * 5 / 100)
        let hi = min(xs.count - 1, (xs.count - 1) * 95 / 100)
        let yLo = max(0, (ys.count - 1) * 2 / 100)
        let yHi = min(ys.count - 1, (ys.count - 1) * 98 / 100)
        let minP = SIMD3<Float>(xs[lo], ys[lo], zs[lo])
        let maxP = SIMD3<Float>(xs[hi], ys[hi], zs[hi])
        let center = (minP + maxP) * 0.5
        let radius = max(0.35, simd_length(maxP - minP) * 0.5)
        let halfSpanXZ = SIMD2<Float>(max(0.25, (maxP.x - minP.x) * 0.5), max(0.25, (maxP.z - minP.z) * 0.5))
        return SplatBounds(center: center, radius: radius, floorY: ys[yLo], ceilingY: ys[yHi], height: max(0, ys[yHi] - ys[yLo]), halfSpanXZ: halfSpanXZ)
    }

    private func way(_ yaw: Float) -> (out: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>) {
        let out = SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)), right = SIMD3(cos(yaw), 0, -sin(yaw))
        return (out, right, simd_cross(out, right))
    }

    /// How much of the height of the view is free, and how far its middle is above that of the view.
    private var free: (part: Float, shift: Float, ratio: Float) {
        let activeBounds = splatView?.bounds ?? made?.bounds
        guard let bounds = activeBounds, bounds.width > 1, bounds.height > 1 else { return (1, 0, 1) }
        let height = bounds.height, part = max(0.3, (height - covered.top - covered.bottom) / height)
        return (Float(part), Float((covered.bottom - covered.top) / 2 / height), Float(bounds.width / height))
    }

    /// Far enough away for every corner, from every side.
    func fit() {
        if splatView != nil {
            distance = splatDefaultDistance
            aim()
            return
        }
        if let first = corners.first {
            let low = corners.reduce(first, simd_min), high = corners.reduce(first, simd_max), free = free
            middle = (low + high) / 2
            let up = tan(Self.field * .pi / 360) * 0.96, tall = up * free.part, wide = up * free.ratio
            var far: Float = 1
            for step in 0..<8 {
                let way = way(yaw + Float(step) * .pi / 4)
                for corner in corners {
                    let arm = corner - middle
                    far = max(far, simd_dot(arm, way.out) + max(abs(simd_dot(arm, way.right)) / wide, abs(simd_dot(arm, way.up)) / tall))
                }
            }
            distance = far
        } else { distance = 2.9 }
        aim()
    }

    private func aim() {
        let activeField = splatView != nil ? Self.splatField : Self.field
        let way = way(yaw), away = distance * zoom
        // The room goes up on the screen when whoever looks goes down.
        let target = middle - way.up * (free.shift * 2 * tan(activeField * .pi / 360) * away)
        eye = target + way.out * away
        if let splatView {
            // Enable dollhouse cutaway automatically when orbiting outside the room; smoothly disable when zoomed inside.
            let distRatio = away / max(0.5, splatRoomRadius)
            let distFade = min(max((distRatio - 0.65) / 0.40, 0), 1)
            let elevFade = min(max((pitch - 0.04) / 0.22, 0), 1)
            let cut = distFade * max(elevFade, min(max((distRatio - 1.05) / 0.35, 0), 1))
            splatView.setCamera(eye: eye, target: target, fovDegrees: Self.splatField, cutawayStrength: cut)
            return
        }
        camera.look(at: target, from: eye, relativeTo: nil)
        sun.look(at: target, from: target + way.out * 4 + way.right * 2.2 + [0, 5, 0], relativeTo: nil)
        scene.look(from: eye)
    }

    func turn(by x: Float, _ y: Float) {
        if splatView != nil {
            yaw += x
            pitch = min(max(pitch + y, -0.85), 1.48)
            aim()
            return
        }
        // All round a room of its own.
        yaw = corners.isEmpty ? min(max(yaw + x, -1.2), 1.2) : yaw + x
        pitch = min(max(pitch + y, corners.isEmpty ? -0.05 : 0.08), corners.isEmpty ? 1.2 : 1.45)
        aim()
    }

    private func pan(by dx: Float, _ dy: Float) {
        let way = way(yaw)
        let scale = distance * zoom * 0.0018
        middle += (-way.right * dx + way.up * dy) * scale
        aim()
    }

    private func come(by factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
        if splatView != nil {
            zoom = min(max(zoom / factor, 0.12), 3.2)
            aim()
            return
        }
        zoom = min(max(zoom / factor, 0.3), 1.8)
        aim()
    }

    private func touched(_ point: CGPoint) {
        guard let made else { return }
        let hit = made.hitTest(point, query: .nearest, mask: .all).first
        if let onSpot, let hit, scene.pin(of: hit.entity) == nil, let spot = scene.spot(of: hit.entity, at: hit.position, seenFrom: eye) { return onSpot(spot) }
        onTap(scene.pin(of: hit?.entity))
    }

    #if os(macOS)
    @objc private func turn(_ gesture: NSPanGestureRecognizer) {
        let move = gesture.translation(in: made)
        gesture.setTranslation(.zero, in: made)
        turn(by: Float(-move.x) * 0.006, Float(-move.y) * 0.006)
    }

    @objc private func come(_ gesture: NSMagnificationGestureRecognizer) {
        come(by: Float(1 + gesture.magnification))
        gesture.magnification = 0
    }

    @objc private func tap(_ gesture: NSClickGestureRecognizer) { touched(gesture.location(in: made)) }

    @objc private func turnSplat(_ gesture: NSPanGestureRecognizer) {
        let move = gesture.translation(in: splatView)
        gesture.setTranslation(.zero, in: splatView)
        if NSEvent.modifierFlags.contains(.option) {
            pan(by: Float(move.x), Float(-move.y))
        } else {
            turn(by: Float(-move.x) * 0.006, Float(-move.y) * 0.006)
        }
    }

    @objc private func comeSplat(_ gesture: NSMagnificationGestureRecognizer) {
        come(by: Float(1 + gesture.magnification))
        gesture.magnification = 0
    }

    @objc private func resetSplatView(_ gesture: NSClickGestureRecognizer) {
        middle = splatDefaultMiddle
        distance = splatDefaultDistance
        (yaw, pitch, zoom) = (0.35, 0.30, 1)
        aim()
    }
    #else
    @objc private func turn(_ gesture: UIPanGestureRecognizer) {
        let move = gesture.translation(in: made)
        gesture.setTranslation(.zero, in: made)
        turn(by: Float(-move.x) * 0.006, Float(move.y) * 0.006)
    }

    @objc private func come(_ gesture: UIPinchGestureRecognizer) {
        come(by: Float(gesture.scale))
        gesture.scale = 1
    }

    @objc private func tap(_ gesture: UITapGestureRecognizer) { touched(gesture.location(in: made)) }

    @objc private func turnSplat(_ gesture: UIPanGestureRecognizer) {
        let move = gesture.translation(in: splatView)
        gesture.setTranslation(.zero, in: splatView)
        turn(by: Float(-move.x) * 0.006, Float(move.y) * 0.006)
    }

    @objc private func panSplat(_ gesture: UIPanGestureRecognizer) {
        let move = gesture.translation(in: splatView)
        gesture.setTranslation(.zero, in: splatView)
        pan(by: Float(move.x), Float(move.y))
    }

    @objc private func comeSplat(_ gesture: UIPinchGestureRecognizer) {
        come(by: Float(gesture.scale))
        gesture.scale = 1
    }

    @objc private func resetSplatView(_ gesture: UITapGestureRecognizer) {
        middle = splatDefaultMiddle
        distance = splatDefaultDistance
        (yaw, pitch, zoom) = (0.35, 0.30, 1)
        aim()
    }
    #endif
}

/// Holds the view of a stage, so that it can be taken away, and fits the room whenever its size changes.
final class YapSpaceStageHost: YapSpaceNativeView {
    private let stage: YapSpaceStage
    private var size = CGSize.zero

    init(_ stage: YapSpaceStage) {
        self.stage = stage
        super.init(frame: .zero)
        stage.settle(in: self)
    }

    required init?(coder: NSCoder) { nil }

    func take(_ view: YapSpaceNativeView) {
        if subviews.count == 1, subviews.first === view {
            settle()
            return
        }
        subviews.forEach { $0.removeFromSuperview() }
        addSubview(view)
        size = .zero
        settle()
    }

    private func settle() {
        guard let view = subviews.first else { return }
        view.frame = bounds
        guard bounds.size != size, bounds.width > 1, bounds.height > 1 else { return }
        size = bounds.size
        stage.fit()
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        settle()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        settle()
    }
    #endif
}

#if os(macOS)
struct YapSpaceStageView: NSViewRepresentable {
    let stage: YapSpaceStage
    func makeNSView(context: Context) -> YapSpaceStageHost { YapSpaceStageHost(stage) }
    func updateNSView(_ view: YapSpaceStageHost, context: Context) {}
}
#else
struct YapSpaceStageView: UIViewRepresentable {
    let stage: YapSpaceStage
    func makeUIView(context: Context) -> YapSpaceStageHost { YapSpaceStageHost(stage) }
    func updateUIView(_ view: YapSpaceStageHost, context: Context) {}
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
