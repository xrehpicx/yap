#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit
import YapCore
import YapMesh
import YapSpaces
import simd

/// The Simulator has no room and nobody in it. `-YapSampleSpaces 1` makes a Space with Dimensions, pins from two
/// people and a table with two more at it. Everything goes the way it goes with real devices, but for the radio and
/// the microphone. Debug builds on the Simulator only.
@MainActor
enum YapSpaceSamples {
    nonisolated static var isAsked: Bool { UserDefaults.standard.bool(forKey: "YapSampleSpaces") }
    private static var isAdded = false
    /// The others at the table, by device.
    nonisolated(unsafe) private static var others: [Data: YapTableSession] = [:]
    nonisolated(unsafe) private static var mine: Data?
    /// Those who are here, by Yapper ID. Priya is a contact who is not.
    private(set) static var near: Set<String> = []
    private static var timer: Timer?

    private struct Person {
        let vault: YapperVault
        let card: YapperCard
        let share: YapperShare
        let keys: YapperMeshKeys

        init(_ name: String, color: Int) throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-space-\(name)", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            vault = YapperVault(secrets: YapperMemorySecrets(), file: YapperFile(directory: folder), kind: .iPhone, isLocked: { false })
            try vault.create(name: name, color: color)
            let snapshot = try vault.snapshot()
            (card, share, keys) = (snapshot.card!, snapshot.share!, try vault.meshKeys())
        }
    }

    nonisolated static func takes(_ data: Data, _ devices: Set<Data>?) -> Bool {
        guard isAsked, let mine else { return false }
        for (device, session) in others where devices?.contains(device) != false {
            DispatchQueue.main.async { session.receive(data, from: mine) }
        }
        return true
    }

    static func addIfAsked(to app: YapAppModel) {
        guard isAsked, !isAdded, !app.yapperLock.isLocked else { return }
        isAdded = true
        // Not in the middle of a view's update: without a Keychain the Simulator keeps secrets in the defaults, and
        // SwiftUI would wait for the update to end before it lets another queue write there.
        DispatchQueue.main.async { do { try add(app) } catch { app.spaces.problem = "Sample: \(error)" } }
    }

    private static func add(_ app: YapAppModel) throws {
        app.yapper.reload()
        let maya = try Person("Maya Rao", color: 4), dev = try Person("Dev Patel", color: 1), priya = try Person("Priya Shah", color: 2)
        // From the beginning each time, or every launch adds the same two people once more.
        if app.yapper.snapshot.card != nil { app.yapper.attempt { try $0.erase() } }
        app.yapper.attempt { try $0.create(name: "Ada") }
        app.yapper.attempt { vault in
            _ = try vault.take(maya.share, trust: .scannedInPerson)
            _ = try vault.take(dev.share, trust: .verifiedInPerson)
            _ = try vault.take(priya.share, trust: .addedViaLink)
        }
        near = [maya.card.yapperID, dev.card.yapperID]
        guard let me = app.yapper.snapshot.card else { return }
        app.chats.setNearby(true)
        let spaces = app.spaces, engine = spaces.engine
        spaces.setLocked(false)
        spaces.reloadPeople()
        let old = try engine.contents().rooms.map(\.id)
        try old.forEach(engine.removeSpace)
        let scan = livingRoom(), room = try engine.addSpace(name: "Living Room", planes: scan.planes, objects: scan.objects), planes = room.surfaces
        let home = try engine.addDimension("Movie Night", access: .group, members: [maya.card, dev.card], in: room.id)
        let own = try engine.addDimension("Just Me", access: .personal, in: room.id)
        let open = try engine.addDimension("House Rules", access: .public, in: room.id)
        func put(_ content: YapSpacePin.Content, _ title: String, _ surface: YapSpaceSurface, _ index: Int, _ choose: (inout YapSpacePin) -> Void = { _ in }) throws {
            try engine.addPin(
                content, title: title, surface: surface, place: YapSpacePlacement.next(content, on: surface, in: planes, beside: index, around: scan.objects), in: home.id,
                choose)
        }
        try put(.note("sofa-so-good-24"), "Wi-Fi", .wall, 0) { $0.keepsInGroup = true }
        try put(.image(engine.keep(picture(), .jpeg)), "Ridge walk", .wall, 1) { $0.isViewOnly = false }
        try put(.preset(.star), "Best seat", .floating, 0) { $0.hidesFromSnapshots = true }
        try engine.addPin(.note("Plan the surprise for Maya"), surface: .wall, place: YapSpacePlacement.next(.note("x"), on: .wall, in: planes, beside: 0, around: scan.objects), in: own.id)
        try engine.addPin(.note("Shoes off, please"), surface: .wall, place: YapSpacePlacement.next(.note("x"), on: .wall, in: planes, beside: 0, around: scan.objects), in: open.id)
        // Maya brings something, from a device of her own.
        let files = YapSpaceMemoryFiles(), gate = YapSpaceGate { false }, keys = maya.keys
        gate.say(false)
        let hers = YapSpaceEngine(gate: gate, files: files, secrets: YapperMemorySecrets(), people: { YapSpacePeople(keys: keys, contacts: [me]) })
        engine.setHere(room.id, true)
        try hers.take(engine.catalog())
        try hers.keepOffer(room.id)
        hers.setHere(room.id, true)
        try hers.addPin(.preset(.gift), title: "For later", surface: .table, place: YapSpacePlacement.next(.preset(.gift), on: .table, in: planes, beside: 0, around: scan.objects), in: home.id)
        try hers.addPin(.preset(.heart), title: "", surface: .table, place: YapSpacePlacement.next(.preset(.heart), on: .table, in: planes, beside: 1, around: scan.objects), in: home.id)
        try engine.take(hers.catalog(only: [room.id]))
        // And a Space of somebody else's.
        let theirs = YapSpaceEngine(gate: gate, files: YapSpaceMemoryFiles(), secrets: YapperMemorySecrets(), people: { nil })
        try theirs.addSpace(name: "Corner Cafe")
        try engine.take(theirs.catalog())
        Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { _ in
            MainActor.assumeIsolated { try? engine.take(hers.catalog(only: [room.id])) }
        }
        spaces.reload()
        try table(app, [maya, dev])
    }

    /// As RoomPlan would have it: a living room with a dining corner, measured from the hand that held the iPhone.
    static func livingRoom() -> YapSpaceScan {
        let turn = simd_quatf(angle: 0.5, axis: [0, 1, 0]), away: SIMD3<Float> = [0.8, -1.35, -1.6]
        func at(_ x: Float, _ y: Float, _ z: Float, _ degrees: Float = 0) -> simd_float4x4 {
            YapSpaceTransform(position: away + turn.act([x, y, z]), rotation: turn * simd_quatf(angle: degrees * .pi / 180, axis: [0, 1, 0])).matrix
        }
        func piece(_ kind: YapSpaceObject.Kind, _ x: Float, _ z: Float, _ size: SIMD3<Float>, _ degrees: Float = 0, up: Float = 0) -> YapSpaceObject {
            .init(kind, .init(at(x, up + size.y / 2, z, degrees)), width: size.x, height: size.y, depth: size.z)
        }
        return YapSpaceScan([
            .init(.wall, at(0, 1.3, -2.3), size: [6.2, 2.6, 0]), .init(.wall, at(0, 1.3, 2.3), size: [6.2, 2.6, 0]),
            .init(.wall, at(-3.1, 1.3, 0, 90), size: [4.6, 2.6, 0]), .init(.wall, at(3.1, 1.3, 0, 90), size: [4.6, 2.6, 0]),
            .init(.wall, at(2.3, 1.02, -2.3), size: [0.9, 2.04, 0], part: .door), .init(.wall, at(-3.1, 1.5, 0.2, 90), size: [1.8, 1.2, 0], part: .window)
        ], objects: [
            piece(.television, -1.2, -2.24, [1.45, 0.82, 0.06], up: 0.72), piece(.storage, -1.2, -2.06, [2, 0.5, 0.42]), piece(.table, -1.2, -0.35, [1.1, 0.4, 0.6]),
            piece(.sofa, -1.2, 1.15, [2.2, 0.82, 0.95], 180), piece(.storage, 2.88, 0.9, [1.3, 1.9, 0.38], -90), piece(.table, 1.35, 0.35, [1.5, 0.74, 0.85]),
            piece(.chair, 0.98, -0.32, [0.46, 0.88, 0.5]), piece(.chair, 1.72, -0.32, [0.46, 0.88, 0.5]), piece(.chair, 0.98, 1.02, [0.46, 0.88, 0.5], 180),
            piece(.chair, 1.72, 1.02, [0.46, 0.88, 0.5], 180)
        ])
    }

    // MARK: The table

    private static func table(_ app: YapAppModel, _ people: [Person]) throws {
        let session = app.spaces.table.session, me = try app.yapper.vault.meshKeys()
        mine = me.deviceID
        let devices = people.map { ($0.card.identityKey, $0.keys.deviceID) } + [(me.card.identityKey, me.deviceID)]
        func near(_ device: Data) -> [YapTableSession.YapMeshNearDevice] {
            devices.filter { $0.1 != device }.map { .init(identity: $0.0, device: $0.1) }
        }
        for person in people {
            let gate = YapSpaceGate { false }, device = person.keys.deviceID, keys = person.keys
            gate.say(false)
            let other = YapTableSession(gate: gate, keys: { keys }, send: { data, to in
                for (one, session) in others where one != device && to?.contains(one) != false {
                    DispatchQueue.main.async { session.receive(data, from: device) }
                }
                if to?.contains(me.deviceID) != false { DispatchQueue.main.async { session.receive(data, from: device) } }
            })
            others[device] = other
        }
        for person in people { others[person.keys.deviceID]?.setNear(near(person.keys.deviceID)) }
        session.setNear(near(me.deviceID))
        // Nobody hears a chime here, so it is handed over.
        let play = session.playChime
        session.playChime = { token in
            play(token)
            let samples = YapTableChime.synthesize(token: token, sampleRate: 16_000)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { others.values.forEach { if $0.phase == .knocking { $0.heard(samples) } } }
        }
        // Nobody answers for a while: `-YapSampleTableWait 1`.
        let answers = Date().addingTimeInterval(UserDefaults.standard.bool(forKey: "YapSampleTableWait") ? 60 : 0)
        // Maya asks first: `-YapSampleTableInvite 1`, or after so many seconds.
        if UserDefaults.standard.double(forKey: "YapSampleTableInvite") > 0, let maya = people.first, let hers = others[maya.keys.deviceID] {
            hers.playChime = { token in
                let samples = YapTableChime.synthesize(token: token, sampleRate: 16_000)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    ([session] + others.values).forEach { if $0.phase == .knocking { $0.heard(samples) } }
                }
            }
            let wait = max(3, UserDefaults.standard.double(forKey: "YapSampleTableInvite"))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { try? hers.start(title: "Friday Planning", group: "Movie Night", inviting: [me.card] + people.dropFirst().map(\.card)) }
        }
        var said = 0, wait = 0
        let lines = [
            (0, "I found the old projector in the attic. It still works."), (1, "Then we need a white sheet. I have one."),
            (0, "Friday or Saturday?"), (1, "Saturday. I’ll bring the popcorn machine.")
        ]
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let all = people.compactMap { others[$0.keys.deviceID] }
                if Date() > answers { for other in all { if let asked = other.invitations.first, other.phase == .idle { try? other.knock(asked) } } }
                guard session.isSeated, all.allSatisfy({ $0.isSeated }) else { return }
                wait += 1
                let speaker = lines[said % lines.count].0
                for (index, other) in all.enumerated() {
                    other.note(level: index == speaker && wait % 40 > 8 ? 0.45 + 0.35 * abs(sin(Double(wait) * 0.7)) : 0.06)
                    if wait % 10 == 0 { other.tick() }
                }
                if session.levels.count < 3 { session.note(level: 0.08) }
                guard wait % 40 == 0, said < lines.count else { return }
                let now = Date()
                all[speaker].add(.init(text: lines[said].1, start: now.addingTimeInterval(-3), end: now, voice: .mine))
                said += 1
                if said == 3, let copy = YapSpacePicture.displayCopy(picture()) { try? all[0].add(photo: copy, takenAt: now) }
            }
        }
        #if DEBUG
        // Dev goes into Ghost Mode half a minute in: `-YapSampleTableGhost 1`.
        if UserDefaults.standard.bool(forKey: "YapSampleTableGhost") {
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard said >= lines.count, let dev = others[people[1].keys.deviceID] else { return }
                    dev.setOut(true)
                    timer.invalidate()
                }
            }
        }
        #endif
    }

    private static func picture() -> Data {
        let size = CGSize(width: 1_200, height: 900)
        return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.9) { context in
            let colors = [UIColor(red: 0.98, green: 0.72, blue: 0.42, alpha: 1).cgColor, UIColor(red: 0.29, green: 0.33, blue: 0.55, alpha: 1).cgColor]
            let sky = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(sky, start: CGPoint(x: 0, y: 520), end: .zero, options: .drawsBeforeStartLocation)
            for (index, shade) in [0.42, 0.28, 0.16].enumerated() {
                let ridge = UIBezierPath(), base = 480 + CGFloat(index) * 130
                ridge.move(to: CGPoint(x: 0, y: 900))
                for x in stride(from: 0, through: 1_200, by: 20) {
                    ridge.addLine(to: CGPoint(x: CGFloat(x), y: base - 70 * CGFloat(sin(Double(x) / (110 + Double(index) * 45) + Double(index) * 2))))
                }
                ridge.addLine(to: CGPoint(x: 1_200, y: 900))
                UIColor(red: shade, green: shade * 0.95, blue: shade * 1.25, alpha: 1).setFill()
                ridge.fill()
            }
        }
    }
}
#endif
