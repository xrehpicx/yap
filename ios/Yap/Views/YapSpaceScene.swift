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
        clearRoom()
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

    /// Gives the view back, with all that Metal holds for it: a camera is about to need it. What is in the room stays.
    func rest() {
        rests += 1
        guard let made else { return }
        self.made = nil
        YapSpaceGap.begin()
        made.scene.removeAnchor(anchor)
        made.removeFromSuperview()
    }

    /// Puts the view into its host, now or as soon as there may be another one.
    func settle(in host: YapSpaceStageHost) {
        let wait = YapSpaceGap.left, rests = rests
        guard wait > 0 else { return host.take(view) }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak host] in
            guard let self, let host, self.rests == rests else { return }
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
    }

    // MARK: What is on it

    /// A room, all of it in sight, whichever way and however far from its middle it was measured.
    func show(planes: [YapSpacePlane], objects: [YapSpaceObject] = [], isDark: Bool) {
        setDark(isDark)
        scene.show(planes: planes, objects: objects, isDark: isDark)
        let next = planes.flatMap(\.corners) + objects.flatMap(\.corners)
        if next != corners {
            corners = next
            // On the largest wall, a little from the side and from above.
            let wall = planes.first { $0.kind == .wall && $0.part == nil }?.normal ?? [0, 0, 1]
            (yaw, pitch, zoom) = (atan2(wall.x, wall.z) + 0.5, 0.62, 1)
        }
        fit()
    }

    /// The same room as somebody walked through it. False where that cannot be drawn.
    func show(splat cloud: YapSplatCloud) -> Bool {
        guard scene.show(splat: cloud) else { return false }
        corners = []
        (yaw, pitch, zoom, middle) = (0.32, 0.2, 1, [0, 1.2, -1.1])
        fit()
        return true
    }

    private func way(_ yaw: Float) -> (out: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>) {
        let out = SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)), right = SIMD3(cos(yaw), 0, -sin(yaw))
        return (out, right, simd_cross(out, right))
    }

    /// How much of the height of the view is free, and how far its middle is above that of the view.
    private var free: (part: Float, shift: Float, ratio: Float) {
        guard let bounds = made?.bounds, bounds.width > 1, bounds.height > 1 else { return (1, 0, 1) }
        let height = bounds.height, part = max(0.3, (height - covered.top - covered.bottom) / height)
        return (Float(part), Float((covered.bottom - covered.top) / 2 / height), Float(bounds.width / height))
    }

    /// Far enough away for every corner, from every side.
    func fit() {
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
        let way = way(yaw), away = distance * zoom
        // The room goes up on the screen when whoever looks goes down.
        let target = middle - way.up * (free.shift * 2 * tan(Self.field * .pi / 360) * away)
        eye = target + way.out * away
        camera.look(at: target, from: eye, relativeTo: nil)
        sun.look(at: target, from: target + way.out * 4 + way.right * 2.2 + [0, 5, 0], relativeTo: nil)
        scene.look(from: eye)
    }

    func turn(by x: Float, _ y: Float) {
        // All round a room of its own. A splat has no walls to take away.
        yaw = corners.isEmpty ? min(max(yaw + x, -1.2), 1.2) : yaw + x
        pitch = min(max(pitch + y, corners.isEmpty ? -0.05 : 0.08), corners.isEmpty ? 1.2 : 1.45)
        aim()
    }

    private func come(by factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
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

    func take(_ view: ARView) {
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
