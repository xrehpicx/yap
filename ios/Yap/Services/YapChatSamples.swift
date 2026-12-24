#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit
import YapCore
import YapMesh

/// The Simulator has nobody near it. `-YapSampleChats 1` makes a Yapper ID and three contacts when there are none,
/// and one of them, Maya, is in the room: a second engine in this process, linked to the app's own over a pipe in
/// memory. What is on the screen then came the way everything comes. Debug builds on the Simulator only.
@MainActor
enum YapChatSamples {
    static var isAsked: Bool { UserDefaults.standard.bool(forKey: "YapSampleChats") }
    static let room = YapMeshLoopbackRoom()
    private static var maya: YapMeshEngine?

    /// `-YapSampleLyla "What happened today?|And yesterday?"`: the sample conversations when there are none, and these
    /// asked of Lyla one after the other, answered the way everything is answered.
    private static func askLylaIfAsked(_ app: YapAppModel) {
        guard let asks = UserDefaults.standard.string(forKey: "YapSampleLyla"), !hasAsked else { return }
        hasAsked = true
        if app.turns.isEmpty { app.seedSampleConversation() }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            app.askLyla()
            for text in asks.split(separator: "|") { app.askLyla(String(text)) }
        }
    }

    private static var hasAsked = false

    static func addIfAsked(to app: YapAppModel, _ chats: YapChatsModel) {
        askLylaIfAsked(app)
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
        app.yapper.attempt { vault in
            try vault.create(name: "Ada")
            _ = try vault.take(maya.share, trust: .scannedInPerson)
            _ = try vault.take(dev.share, trust: .addedViaLink)
            _ = try vault.take(sana.share, trust: .verifiedInPerson)
        }
        guard let me = app.yapper.snapshot.card, let share = app.yapper.snapshot.share else { return }
        _ = try maya.vault.take(share, trust: .scannedInPerson)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sample-mesh", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let engine = YapMeshEngine(
            gate: YapMeshGate { false }, folder: YapMeshFolder(directory: folder), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), app: "sample",
            people: { YapMeshPeople(keys: try maya.vault.meshKeys(), contacts: [me]) },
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
        try await engine.send("Got it. Leaving at six?", to: me)
        app.selectedTab = .chats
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
