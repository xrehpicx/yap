import Combine
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Spaces as the screen has them, on the main thread. Empty under Privacy Lock from the same turn on in which it
/// goes on, with nobody hosting and nobody looking around.
open class YapSpaceDesk: ObservableObject, @unchecked Sendable {
    @Published public private(set) var isLocked = true
    @Published public private(set) var contents = YapSpaceEngine.Contents()
    /// The Dimension that is open, and what is in it.
    @Published public private(set) var opened: UUID?
    @Published public private(set) var pins: [YapSpacePin] = []
    @Published public private(set) var isHosting = false
    @Published public var problem: String?

    public let engine: YapSpaceEngine
    public let gate: YapSpaceGate
    private let host: YapSpaceHost
    private let visitor: YapSpaceVisitor
    /// The page is in front of somebody.
    private var isShown = false
    private var turn = 0
    private var timer: Timer?

    /// - Parameters:
    ///   - isGhost: this person's Ghost Mode, from any thread. Nil when it cannot be told.
    ///   - usesPeerToPeer: off in a test.
    public init(engine: YapSpaceEngine, gate: YapSpaceGate, usesPeerToPeer: Bool = true, isGhost: @escaping @Sendable () -> Bool?) {
        self.engine = engine
        self.gate = gate
        host = YapSpaceHost(engine: engine, usesPeerToPeer: usesPeerToPeer) { [gate, weak engine] in
            YapSpaceHosting.isAllowed(isPrivacyLocked: gate.isLocked, isGhost: isGhost(), isHostOn: engine?.isHostOn)
        }
        // Looking around tells the network that somebody is here, so a ghost does not.
        visitor = YapSpaceVisitor(engine: engine, usesPeerToPeer: usesPeerToPeer) { [gate] in !gate.isLocked && isGhost() == false }
        engine.observe { [weak self] in DispatchQueue.main.async { self?.reload() } }
    }

    // MARK: Privacy Lock

    /// With the lock on nothing is shown, hosted, looked for or in memory when this returns.
    open func setLocked(_ locked: Bool) {
        if locked || gate.isSavedLocked {
            gate.say(true)
            host.stop()
            visitor.stop()
            engine.lock()
            letGo()
        } else {
            gate.say(false)
            isLocked = false
            settle()
            reload()
        }
    }

    open func letGo() {
        turn += 1
        timer?.invalidate()
        timer = nil
        contents = YapSpaceEngine.Contents()
        opened = nil
        pins = []
        isHosting = false
        problem = nil
        isLocked = true
        YapSpaceTemporary.empty()
    }

    // MARK: Coming and going

    /// Somebody looks at Spaces, or no longer does. Nothing is looked for otherwise.
    public func setShown(_ shown: Bool) {
        isShown = shown
        settle()
        if shown { reload() }
    }

    /// Ghost Mode, the host switch or the page has changed.
    public func settle() {
        guard !isLocked, !gate.isLocked else {
            host.stop()
            visitor.stop()
            if isHosting { isHosting = false }
            return
        }
        host.settle()
        if isHosting != host.isRunning { isHosting = host.isRunning }
        if isShown { visitor.start() } else { visitor.stop() }
        let isNeeded = isShown || isHosting
        if isNeeded, timer == nil {
            let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !isNeeded {
            timer?.invalidate()
            timer = nil
        }
    }

    private func tick() {
        // The lock may have been saved by somebody who has not told this desk.
        guard !gate.isLocked else { return setLocked(true) }
        engine.settle()
        host.settle()
        if isHosting != host.isRunning { isHosting = host.isRunning }
        reload()
    }

    /// The app is put away. Nobody can be here then, and a phone does not host.
    public func suspend() {
        host.stop()
        visitor.stop()
        timer?.invalidate()
        timer = nil
        if isHosting { isHosting = false }
    }

    // MARK: Reading

    /// Somebody made a Yapper ID, or a contact came or went.
    public func reloadPeople() {
        guard !isLocked else { return }
        engine.reloadPeople()
        settle()
        reload()
    }

    public func reload() {
        guard !isLocked else { return }
        guard !gate.isLocked else { return setLocked(true) }
        do {
            let next = try engine.contents()
            if next != contents { contents = next }
            guard let opened else { return }
            guard next.rooms.contains(where: { $0.dimensions.contains { $0.id == opened } }) else { return close() }
            let shown = try engine.pins(in: opened)
            if shown != pins { pins = shown }
        } catch YapSpaces.Failure.locked { setLocked(true) } catch { problem = YapSpaceWords.problem(error) }
    }

    public func room(_ id: String) -> YapSpaceRoom? { contents.rooms.first { $0.id == id } }

    public func dimension(_ id: UUID?) -> YapDimension? {
        contents.rooms.lazy.flatMap(\.dimensions).first { $0.id == id }
    }

    open func open(_ dimension: UUID?) {
        guard opened != dimension else { return }
        close()
        guard let dimension else { return }
        opened = dimension
        reload()
        visitor.goRoundNow()
    }

    public func close() {
        opened = nil
        pins = []
        YapSpaceTemporary.empty()
    }

    /// This person walks into a Space, or out of it.
    public func setHere(_ space: String, _ isHere: Bool) {
        engine.setHere(space, isHere)
        visitor.goRoundNow()
    }

    /// The device-local raw RGB-D capture bundle for a Space, if recorded on this device.
    public func scanBundle(for space: String) -> YapSpaceAsset? {
        guard !isLocked, !gate.isLocked else { return nil }
        return try? engine.scanBundle(for: space)
    }

    /// Device-local encrypted instant-recognition signature for a Space (empty/nil under Privacy Lock).
    public func signature(for space: String) -> YapSpaceSignature? {
        guard !isLocked, !gate.isLocked else { return nil }
        return try? engine.signature(for: space)
    }

    /// All device-local Space signatures for instant visual/place matching (empty under Privacy Lock).
    public func allSignatures() -> [String: YapSpaceSignature] {
        guard !isLocked, !gate.isLocked else { return [:] }
        return (try? engine.allSignatures()) ?? [:]
    }

    /// Merges newly observed visual prints or HMAC place tokens into a Space's local signature.
    public func mergeSignature(visualPrints: [Data], placeTokens: [String]? = nil, for space: String) {
        guard !isLocked, !gate.isLocked else { return }
        _ = try? engine.mergeSignature(visualPrints: visualPrints, placeTokens: placeTokens, for: space)
    }

    /// The file, or nil while it is on its way.
    public func data(of asset: YapSpaceAsset) -> Data? {
        guard !isLocked else { return nil }
        if let data = try? engine.data(of: asset) { return data }
        visitor.fetch(asset)
        return nil
    }

    public func authorName(of pin: YapSpacePin) -> String {
        guard let opened, pin.author != engine.me else { return "You" }
        return (try? engine.author(of: pin, in: opened))??.name ?? "Somebody"
    }

    // MARK: Changing

    /// Runs a change and says so when it could not be made.
    @discardableResult
    public func attempt<T>(_ body: (YapSpaceEngine) throws -> T) -> T? {
        guard !isLocked else { return nil }
        problem = nil
        do {
            let value = try body(engine)
            settle()
            reload()
            return value
        } catch YapSpaces.Failure.locked { setLocked(true) } catch { problem = YapSpaceWords.problem(error) }
        return nil
    }

    public func setHost(_ isOn: Bool) { attempt { try $0.setHostOn(isOn) } }

    // MARK: A room that was scanned

    /// What a first Dimension is called.
    public static let firstName = "Personal"

    /// A room that somebody just walked through, with a Dimension of their own in it from the start.
    ///
    /// - Parameters:
    ///   - map: what ARKit finds the room by again. Without one the room is as good to look at.
    ///   - splat: optional binary `.ply` 3D Gaussian splat captured alongside the room scan.
    @discardableResult
    public func add(_ scan: YapSpaceScan, name: String, map: Data?, splat: Data? = nil, scanBundle: Data? = nil, signature: YapSpaceSignature? = nil) -> YapSpace? {
        attempt { engine in
            let space = try engine.addSpace(name: name, planes: scan.planes, objects: scan.objects, map: Self.keep(map, engine), personal: Self.firstName)
            if let keptSplat = Self.keepSplat(splat, engine),
               let first = try? engine.contents().rooms.first(where: { $0.id == space.id })?.dimensions.first(where: { $0.owner == engine.me }) {
                _ = try? engine.changeDimension(first.id, look: .some(YapSpaceLook(splat: keptSplat)))
            }
            if let scanBundle { _ = try? engine.keepScanBundle(scanBundle, for: space.id) }
            if let signature, !signature.isEmpty { _ = try? engine.saveSignature(signature, for: space.id) }
            return space
        }
    }

    /// The same room, walked through once more. A camera measures from where it is switched on, so the map goes with
    /// the walls it belongs to, and this person's pins are put up again on the new ones.
    @discardableResult
    public func replace(_ id: String, with scan: YapSpaceScan, map: Data?, splat: Data? = nil, scanBundle: Data? = nil, signature: YapSpaceSignature? = nil) -> Bool {
        let hasDimension = room(id)?.dimensions.isEmpty == false
        let done: Void? = attempt { engine in
            try engine.changeSpace(id, planes: scan.planes, objects: scan.objects, map: .some(Self.keep(map, engine)), movesPins: true)
            // The room is written down by now. That there is no place for a Dimension does not undo it, and the page has
            // a button for one.
            if !hasDimension, engine.me != nil { _ = try? engine.addDimension(Self.firstName, access: .personal, in: id) }
            if let keptSplat = Self.keepSplat(splat, engine),
               let mine = try? engine.contents().rooms.first(where: { $0.id == id })?.dimensions.filter({ $0.owner == engine.me }) {
                for dim in mine {
                    _ = try? engine.changeDimension(dim.id, look: .some(YapSpaceLook(splat: keptSplat, photos: dim.look?.photos ?? [])))
                }
            }
            if let scanBundle { _ = try? engine.keepScanBundle(scanBundle, for: id) }
            if let signature, !signature.isEmpty { _ = try? engine.saveSignature(signature, for: id) }
        }
        return done != nil
    }

    /// One that is too large to keep is no reason to lose the room.
    private static func keep(_ map: Data?, _ engine: YapSpaceEngine) throws -> YapSpaceAsset? {
        guard let map else { return nil }
        do { return try engine.keep(map, .map) } catch YapSpaces.Failure.tooLarge { return nil }
    }

    /// A splat that is too large or malformed is no reason to lose the room scan.
    private static func keepSplat(_ splat: Data?, _ engine: YapSpaceEngine) -> YapSpaceAsset? {
        guard let splat else { return nil }
        return try? engine.keep(splat, .splat)
    }
}

/// Files a player or RealityKit can only read from the disk. In a folder of their own that is emptied when the
/// Dimension is closed, when Privacy Lock goes on, and when Yap is opened.
public enum YapSpaceTemporary {
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-space-open", isDirectory: true)

    public static func url(_ asset: YapSpaceAsset, _ data: Data, named: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        let stem: String
        if let named {
            let cleaned = named.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "-" }
            let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            stem = collapsed.isEmpty ? asset.hash : String(collapsed.prefix(48))
        } else {
            stem = asset.hash
        }
        let url = folder.appendingPathComponent("\(stem).\(asset.format.fileExtension)")
        if named != nil || !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        }
        return url
    }

    public static func empty() { try? FileManager.default.removeItem(at: folder) }
}

public enum YapSpaceWords {
    public static func problem(_ error: Error) -> String {
        switch error as? YapSpaces.Failure {
        case .noIdentity: return "Set up My Yapper ID first. It says whose pins are whose."
        case .notAllowed: return "Only whoever made this can change it."
        case .tooLarge: return "That file is too large."
        case .malformed: return "That can’t be used here."
        case .full: return "There’s no more room in here."
        case .unreadable: return "Your Spaces can’t be opened. Nothing was changed."
        case .notHere: return "It isn’t on this device any more."
        case .locked: return "Privacy Lock is on."
        default: return "That didn’t work. Try again."
        }
    }

    public static func pins(_ count: Int) -> String { count == 1 ? "1 pin" : "\(count) pins" }
    public static func dimensions(_ count: Int) -> String { count == 1 ? "1 Dimension" : "\(count) Dimensions" }

    /// "Ada, Ben and 2 others".
    public static func names(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        case 3: return "\(names[0]), \(names[1]) and \(names[2])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) others"
        }
    }

    /// Never who, and never why.
    public static func absent(_ count: Int) -> String { count == 1 ? "1 person is sitting out" : "\(count) people are sitting out" }
}
