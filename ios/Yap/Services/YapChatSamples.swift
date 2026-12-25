#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit
import YapCore
import YapMesh

/// The Simulator has nobody near it. `-YapSampleChats 1` makes a Yapper ID and four contacts when there are none,
/// and one of them, Maya, is in the room: a second engine in this process, linked to the app's own over a pipe in
/// memory. What is on the screen then came the way everything comes. Debug builds on the Simulator only.
@MainActor
enum YapChatSamples {
    static var isAsked: Bool { UserDefaults.standard.bool(forKey: "YapSampleChats") }
    static let room = YapMeshLoopbackRoom()
    private static var maya: YapMeshEngine?
    private static var typing: Task<Void, Never>?

    /// `-YapSampleTicks 1`: each of the marks beside the time. Maya reads one message and gets the next, is gone before
    /// the one after it, and the last is shown as one her iPhone could not open, which takes four tries of a real one.
    static var showsTicks: Bool { UserDefaults.standard.bool(forKey: "YapSampleTicks") }
    private static let neverLeft = "Sent from the tunnel"

    /// A message as the page shows it.
    static func shown(_ message: YapMeshMessage) -> YapMeshMessage {
        guard showsTicks, message.isMine, message.body == .text(neverLeft) else { return message }
        var one = message
        one.state = .notSent(.refused)
        return one
    }

    /// `-YapSampleMakima "What happened today?|And yesterday?"`: the sample conversations when there are none, and these
    /// asked of Makima one after the other, answered the way everything is answered.
    private static func askMakimaIfAsked(_ app: YapAppModel) {
        guard let asks = UserDefaults.standard.string(forKey: "YapSampleMakima"), !hasAsked else { return }
        hasAsked = true
        if app.turns.isEmpty { app.seedSampleConversation() }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            app.askMakima()
            for text in asks.split(separator: "|") { app.askMakima(String(text)) }
        }
    }

    private static var hasAsked = false

    static func addIfAsked(to app: YapAppModel, _ chats: YapChatsModel) {
        askMakimaIfAsked(app)
        guard isAsked, maya == nil else { return }
        Task { try? await add(app, chats) }
    }

    private struct Person {
        let vault: YapperVault
        let card: YapperCard
        let share: YapperShare

        init(_ name: String, color: Int, kind: YapperDeviceKind = .iPhone) throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sample-\(name)", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            vault = YapperVault(secrets: YapperMemorySecrets(), file: YapperFile(directory: folder), kind: kind, isLocked: { false })
            try vault.create(name: name, color: color)
            let snapshot = try vault.snapshot()
            (card, share) = (snapshot.card!, snapshot.share!)
        }
    }

    private static func add(_ app: YapAppModel, _ chats: YapChatsModel) async throws {
        app.yapper.reload()
        guard app.yapper.snapshot.card == nil else { return }
        let maya = try Person("Maya Rao", color: 4), dev = try Person("Dev Patel", color: 1), sana = try Person("Sana", color: 5)
        // From a link alone, and so in no group.
        let noor = try Person("Noor", color: 2)
        app.yapper.attempt { vault in
            try vault.create(name: "Ada")
            _ = try vault.take(maya.share, trust: .scannedInPerson)
            _ = try vault.take(dev.share, trust: .scannedInPerson)
            _ = try vault.take(sana.share, trust: .verifiedInPerson)
            _ = try vault.take(noor.share, trust: .addedViaLink)
        }
        guard let me = app.yapper.snapshot.card, let share = app.yapper.snapshot.share else { return }
        _ = try maya.vault.take(share, trust: .scannedInPerson)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sample-mesh", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let engine = YapMeshEngine(
            gate: YapMeshGate { false }, folder: YapMeshFolder(directory: folder), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), app: "sample",
            people: { YapMeshPeople(keys: try maya.vault.meshKeys(), contacts: [me], met: []) },
            conditions: { YapMeshConditions(isPrivacyLocked: false, visibility: YapperVisibility(), isGhostModeOn: false, isNearbyOn: true) })
        self.maya = engine
        engine.unlock()
        chats.setNearby(true)
        chats.wake()
        let mine = chats.engine
        try await mine.send("Are we still on for Saturday?", to: dev.card)
        try await mine.send("See you there", to: sana.card)
        let first = try await engine.send("Are you coming tonight?", to: me)
        try await until { try await mine.messages(with: maya.card).count == 1 }
        try await mine.react(first, "❤️")
        try await mine.send("On my way", to: maya.card, replyTo: first)
        try await engine.send(voice("Bring the tripod if you can find it, and the good jacket. It gets cold up there.", 12), to: me)
        if var photo = await photo() {
            photo.caption = "From the ridge"
            photo.expires = Date().addingTimeInterval(6 * 86_400)
            try await engine.send(photo, to: me)
            let gone = try await mine.send(photo, to: maya.card)
            try await mine.delete(gone)
        }
        try await engine.send(moment(), to: me)
        var clip = voice("", 12)
        (clip.kind, clip.source, clip.title, clip.start, clip.end) = (.clip, .meeting, "Trip planning", 40, 52)
        fill(&clip)
        try await mine.send(clip, to: maya.card)
        let asked = try await engine.send("Got it. Leaving at six?", to: me)
        try await addGroup(mine, engine, maya: maya.card, dev: dev.card, me: me, chats)
        try await addShort(mine, engine, maya: maya.card, me: me, after: asked)
        app.selectedTab = .chats
        // `-YapSampleChat trip` opens the group, and `maya` the other one.
        switch UserDefaults.standard.string(forKey: "YapSampleChat") {
        case "trip": if let trip = chats.conversations.first(where: { $0.group != nil }) { chats.show(trip.peer) }
        case "maya": chats.show(maya.card.yapperID)
        default: break
        }
    }

    /// A group with a meeting, a large file that was stopped half way, a video, and somebody's screenshot.
    private static func addGroup(
        _ mine: YapMeshEngine, _ engine: YapMeshEngine, maya: YapperCard, dev: YapperCard, me: YapperCard, _ chats: YapChatsModel
    ) async throws {
        let id = try await mine.makeGroup("Lake Trip", with: [maya, dev]), group = YapMeshAddress.group(id)
        try await until { try await engine.conversations().contains { $0.id == id } }
        try await engine.joinGroup(id)
        let question = try await mine.send("Who can bring the big tent?", to: group)
        try await until { try await engine.messages(in: group).contains { $0.id == question } }
        try await engine.send("Me. Here is how we split it all.", to: group, replyTo: question)
        let start = Date().addingTimeInterval(-90_000), folder = try YapChatMediaService.folder()
        let meeting = YapMeshMeeting(
            title: "Trip Planning", startedAt: start, duration: 1_480, notes: "Lake road, not the highway. Maya brings the tent, Dev the stove. Leave at six.",
            lines: [("You", "Shall we take the lake road?"), ("Dev", "Only if we stop for the view."), ("You", "Then we leave at six.")].enumerated().map {
                .init(speaker: $1.0, text: $1.1, time: start + Double($0) * 9, isMe: $1.0 == "You")
            }).named("Maya Rao")
        let shared = try meeting.outgoing(audio: nil, in: folder)
        try await engine.send(shared, to: group)
        let map = folder.appendingPathComponent("map")
        try Data(repeating: 7, count: 48_000_000).write(to: map)
        var file = YapMeshOutgoing(kind: .file, file: Data(), mime: "application/pdf", source: .library, time: Date())
        (file.url, file.name, file.maySave) = (map, "Lake District Map.pdf", true)
        let large = try await engine.send(file, to: group)
        try await until { try await mine.messages(in: group).contains { $0.id == large } }
        try await mine.fetch(large)
        for _ in 0..<2_000 {
            guard case .media(let media)? = try await mine.messages(in: group).first(where: { $0.id == large })?.body else { break }
            if case .coming(let part) = media.standing, part > 0.25 {
                try await mine.pause(large)
                break
            }
        }
        if var photo = await photo() {
            (photo.caption, photo.maySave) = ("Our spot", true)
            try await engine.send(photo, to: group)
        }
        try await engine.tellOfScreenshot(in: group)
        try await until { try await mine.messages(in: group).last?.body == .event(.screenshotTaken) }
        for url in [shared.url, map].compactMap({ $0 }) { YapChatMediaService.discard(url) }
        chats.reload()
        try await until { await MainActor.run { chats.conversations.contains { $0.group != nil } } }
    }

    /// Short ones, an answer to one of hers, and how each stands. `-YapSampleTyping 1` has her go on typing.
    private static func addShort(_ mine: YapMeshEngine, _ engine: YapMeshEngine, maya: YapperCard, me: YapperCard, after asked: Data) async throws {
        try await until { try await mine.messages(with: maya).contains { $0.id == asked } }
        let ok = try await mine.send("ok", to: maya, replyTo: asked)
        try await until { try await engine.messages(with: me).contains { $0.id == ok } }
        try await engine.markRead(me)
        try await until {
            if case .read? = try await mine.messages(with: maya).first(where: { $0.id == ok })?.state { return true } else { return false }
        }
        try await engine.send("helo", to: me)
        let gate = try await mine.send("See you at the gate", to: maya)
        try await until {
            if case .delivered? = try await mine.messages(with: maya).first(where: { $0.id == gate })?.state { return true } else { return false }
        }
        if UserDefaults.standard.bool(forKey: "YapSampleTyping") {
            typing = Task {
                while !Task.isCancelled {
                    engine.tell(.typing, to: me)
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
        guard showsTicks else { return }
        // She is out of reach from here on.
        engine.lock()
        try await Task.sleep(for: .milliseconds(600))
        try await mine.send("Running five minutes late", to: maya)
        try await mine.send(neverLeft, to: maya)
    }

    private static func until(_ isSo: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await isSo() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func voice(_ words: String, _ seconds: Double) -> YapMeshOutgoing {
        let samples = (0..<Int(seconds * 16_000)).map { index -> Float in
            let time = Double(index) / 16_000
            return Float(sin(time * 1_400) * abs(sin(time * 2.1) * sin(time * 5.3 + 1)) * 0.4)
        }
        var note = YapMeshOutgoing(
            kind: .voice, file: YapMeshVoiceCodec.encode(samples) ?? Data(), mime: YapMeshVoiceCodec.mime, source: .microphone, time: Date())
        (note.duration, note.waveform, note.voices) = (seconds, YapMeshWaveform.make(samples), 1)
        if !words.isEmpty { note.transcript = .init(words, language: "en", engine: "Parakeet") }
        return note
    }

    private static func fill(_ outgoing: inout YapMeshOutgoing) {
        let start = Date().addingTimeInterval(-7_200)
        let lines = [("You", "Shall we take the lake road?"), ("Arjun", "Only if we stop for the view."), ("Speaker 2", "And for lunch.")]
        YapMeshShare.fill(&outgoing, with: lines.enumerated().map { index, line in
            YapMeshSpoken(speaker: line.0, text: line.1, time: start + Double(index) * 6, isMe: index == 0, isUnnamed: index == 2)
        }, myName: "Maya", givesNames: true)
    }

    private static func moment() -> YapMeshOutgoing {
        var one = YapMeshOutgoing(kind: .moment, file: Data(), mime: "", source: .ambient, time: Date().addingTimeInterval(-7_200))
        one.duration = 90
        fill(&one)
        return one
    }

    private static func photo() async -> YapMeshOutgoing? {
        let size = CGSize(width: 1_500, height: 1_000)
        let data = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.9) { context in
            let colors = [UIColor(red: 0.96, green: 0.65, blue: 0.36, alpha: 1).cgColor, UIColor(red: 0.24, green: 0.29, blue: 0.5, alpha: 1).cgColor]
            if let sky = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil) {
                context.cgContext.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            UIColor(white: 1, alpha: 0.9).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 1_020, y: 210, width: 180, height: 180))
            UIColor(red: 0.1, green: 0.13, blue: 0.22, alpha: 1).setFill()
            let hills = UIBezierPath()
            hills.move(to: CGPoint(x: 0, y: 1_000))
            for (x, y) in [(0, 720), (380, 520), (700, 740), (1_080, 570), (1_500, 780), (1_500, 1_000)] { hills.addLine(to: CGPoint(x: x, y: y)) }
            hills.fill()
        }
        guard let photo = YapChatMediaService.photo(data) else { return nil }
        var one = YapMeshOutgoing(kind: .photo, file: photo.file, mime: "image/jpeg", source: .camera, time: Date())
        (one.width, one.height, one.thumbnail) = (photo.width, photo.height, photo.thumbnail)
        return one
    }
}
#endif
