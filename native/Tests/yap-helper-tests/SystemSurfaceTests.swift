import AppIntents
import XCTest

@testable import yap_helper

/// Pack 3, System Surface: Shortcuts, Spotlight, the Yap Meetings folder and its preview. Mostly
/// about what must not get out through any of them.
final class SystemSurfaceTests: XCTestCase {
    private var tmp: URL!
    private var root: URL!
    private var home: URL!
    private let files = FileManager.default

    override func setUpWithError() throws {
        let base = try XCTUnwrap(NoFollowFile.canonicalPath(files.temporaryDirectory.path))
        tmp = URL(fileURLWithPath: base).appendingPathComponent("yap-surface-\(UUID().uuidString)", isDirectory: true)
        root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        home = tmp.appendingPathComponent("Yap Meetings", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? files.removeItem(at: tmp) }

    // MARK: - What the tests are about

    private static let locks: [WritableKeyPath<MacSystemPrivacy, Bool>] = [\.privacyLocked, \.vaultLocked, \.macLocked]

    private final class Desk: @unchecked Sendable {
        private let guarding = NSLock()
        private var state = MacSystemPrivacy.open
        var privacy: MacSystemPrivacy {
            get { guarding.withLock { state } }
            set { guarding.withLock { state = newValue } }
        }
        let epoch = MacPrivacyEpoch()
        var isRecording = true
        var starts = true
        var done: [String] = []

        func lock(_ which: WritableKeyPath<MacSystemPrivacy, Bool>) {
            privacy[keyPath: which] = true
            epoch.advance()
        }

        func actions(rewrite: @escaping @Sendable (String) async -> String? = { _ in nil }) -> MacSystemActions {
            var actions = MacSystemActions()
            actions.privacy = { self.privacy }
            actions.privacyEpoch = { [epoch] in epoch.count }
            actions.isRecordingMeeting = { self.isRecording }
            actions.startMeeting = { self.done.append("start"); return self.starts }
            actions.stopMeeting = { self.done.append("stop") }
            actions.markMoment = { self.done.append("mark"); return true }
            actions.pinNote = { self.done.append("pin \($0)"); return true }
            actions.openQuickCatchUp = { self.done.append("catch up") }
            actions.openMeeting = { self.done.append("open \($0)") }
            actions.rewriteText = { text, _ in await rewrite(text) }
            return actions
        }
    }

    private func turn(_ text: String, _ start: Double = 0, _ end: Double = 5) -> MeetingSegment {
        MeetingSegment(id: "turn-\(start)", speakerId: "S1", speakerLabel: "Ada", start: start, end: end, text: text)
    }

    /// A finished meeting with its sound, as the recorder leaves one.
    @discardableResult
    private func record(
        _ id: String, _ title: String = "Budget", turns: [MeetingSegment]? = nil, sound: String? = "sound", day: Int = 1,
        _ change: (inout MeetingTranscriptDocument) -> Void = { _ in }
    ) throws -> URL {
        let session = root.appendingPathComponent(id, isDirectory: true)
        try files.createDirectory(at: session, withIntermediateDirectories: true)
        var doc = MeetingTranscriptDocument(
            id: id, title: title, createdAt: "2026-12-0\(day)T10:00:00Z", speakers: [MeetingSpeaker(id: "S1", displayName: "Ada")],
            segments: turns ?? [turn("The \(title.lowercased()) is final.")])
        doc.excludedAudioSpans = []
        change(&doc)
        if let sound { try Data(sound.utf8).write(to: session.appendingPathComponent("audio.m4a")) }
        try MeetingStore.saveTranscript(doc, in: session)
        return session
    }

    private func note(_ event: MeetingManifestEvent, in session: URL) throws {
        try MeetingStore.appendManifestEvent(event, in: session)
    }

    private var library: MeetingSurfaceLibrary { MeetingSurfaceLibrary(root: root) }

    /// Every way a recording can be one that is not shown. All of them have the word "zanzibar".
    private func recordHidden() throws -> [String] {
        let say = [turn("The zanzibar plan.")]
        try AmbientVault.sealSession(in: try record("sealed", "Zanzibar", turns: say), backend: SoftwareVaultBackend(), forgettingVoices: false)
        // Only just begun to be sealed: its readable files are all still there.
        try Data("{}".utf8).write(to: try record("sealing", "Zanzibar", turns: say).appendingPathComponent("vault.json"))
        try files.createSymbolicLink(
            at: try record("sealed-by-link", "Zanzibar", turns: say).appendingPathComponent("vault.json"),
            withDestinationURL: tmp.appendingPathComponent("nowhere"))
        try Data("x".utf8).write(to: try record("half-sealed", "Zanzibar", turns: say).appendingPathComponent("moments.json.yapenc"))
        try record("ambient", "Zanzibar", turns: say) { $0.isAmbient = true }
        try record("muted", "Zanzibar", turns: say + [.peerMutedPlaceholder(peerName: "Zanzibar", start: 6, end: 9)])
        try note(.peerMuteSpan(deviceId: "d", startSessionSeconds: 6, endSessionSeconds: 9), in: try record("muted-in-notes", "Zanzibar", turns: say))
        try Data("not a line of it\n".utf8).write(to: try record("damaged-notes", "Zanzibar", turns: say).appendingPathComponent("manifest.jsonl"))
        try record("live", "Zanzibar", turns: say) { $0.status = .recording }
        try record("unfinished", "Zanzibar", turns: say) { $0.status = .interrupted }
        try Data("{".utf8).write(to: try record("damaged", "Zanzibar", turns: say).appendingPathComponent("transcript.json"))
        try record("elsewhere", "Zanzibar", turns: say) { $0.id = "sealed" }
        let outside = tmp.appendingPathComponent("outside", isDirectory: true)
        try files.moveItem(at: try record("linked", "Zanzibar", turns: say), to: outside)
        try files.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        return try files.contentsOfDirectory(atPath: root.path)
    }

    // MARK: - Settings

    func testNothingIsShownOutsideYapUntilItIsAskedFor() throws {
        XCTAssertFalse(Config().system.systemSurface.spotlightMeetings)
        XCTAssertFalse(Config().system.systemSurface.meetingsFolder)
        func decode(_ json: String) throws -> MacSystemSurfaceConfig {
            try JSONDecoder().decode(Config.self, from: Data(#"{"system": {"systemSurface": \#(json)}}"#.utf8)).system.systemSurface
        }
        for damaged in ["{}", "null", "4", #"{"spotlightMeetings": "yes", "meetingsFolder": 1}"#] {
            XCTAssertEqual(try decode(damaged), MacSystemSurfaceConfig(), damaged)
        }
        let on = try decode(#"{"spotlightMeetings": true, "meetingsFolder": null}"#)
        XCTAssertEqual(on.switches, .init(folder: false, spotlight: true))
        XCTAssertEqual(MeetingsFolder.standard.lastPathComponent, "Yap Meetings", "not a vault, which would sound encrypted")
    }

    // MARK: - The gate

    func testOnlyFinishedMeetingsNobodyLockedAreShown() throws {
        let hidden = try recordHidden()
        XCTAssertGreaterThan(hidden.count, 12)
        XCTAssertEqual(library.cards(), [])
        try record("one", "Budget", day: 1)
        try record("two", "Hiring", day: 2)
        XCTAssertEqual(library.cards().map(\.title), ["Hiring", "Budget"])
        for id in hidden + ["", ".", "..", "../outside", "none", "one/", "one\u{0}"] { XCTAssertNil(library.meeting(id), id) }
    }

    func testSearchFindsNothingOfWhatIsSealedOrRedacted() throws {
        _ = try recordHidden()
        XCTAssertEqual(library.search("zanzibar"), [])
        XCTAssertEqual(library.search(""), [])
        try record("one", "Zanzibar budget")
        XCTAssertEqual(library.search("zanzibar").map(\.id), ["one"])
        XCTAssertEqual(library.search("ada final").map(\.id), ["one"], "by name and by what was said")
        XCTAssertEqual(library.search("absent"), [])
        // What comes back has no words of the meeting and nobody's name.
        let card = try XCTUnwrap(library.search("final").first)
        XCTAssertFalse("\(card)".contains("final") || "\(card)".contains("Ada"))
    }

    /// Judged once and remembered, and still never by what it was before.
    func testAMeetingThatIsSealedOrRedactedLaterIsGone() throws {
        let library = library
        let first = try record("one"), second = try record("two", "Hiring")
        XCTAssertEqual(library.cards().count, 2)
        try AmbientVault.sealSession(in: first, backend: SoftwareVaultBackend(), forgettingVoices: false)
        XCTAssertNil(library.meeting("one"))
        try note(.peerMuteSpan(deviceId: "d", startSessionSeconds: 1, endSessionSeconds: 2), in: second)
        XCTAssertEqual(library.cards(), [])
        XCTAssertEqual(library.search("hiring"), [])
    }

    func testAMeetingBeingWrittenIsLeftAlone() throws {
        let session = try record("one")
        let held = try XCTUnwrap(MeetingStore.acquireSessionLock(in: session))
        XCTAssertEqual(library.cards(), [])
        withExtendedLifetime(held) {}
    }

    // MARK: - Intents

    @MainActor
    private func surface(
        _ desk: Desk, transcriber: MacFileTranscriber = MacFileTranscriber(executable: nil),
        rewrite: @escaping @Sendable (String) async -> String? = { _ in nil }
    ) -> SystemSurface {
        SystemSurface(desk.actions(rewrite: rewrite), library: library, transcriber: transcriber, deadline: 0.5)
    }

    private func refusal(_ work: () async throws -> Void) async -> SystemSurfaceRefusal? {
        do { try await work() } catch { return error as? SystemSurfaceRefusal }
        return nil
    }

    /// Each of them, through the very types Shortcuts runs.
    @MainActor
    func testEveryIntentRefusesWhileAnythingIsLocked() async throws {
        try record("one")
        let desk = Desk()
        let surface = surface(desk) { _ in "Text." }
        SystemSurface.use(surface)
        defer { SystemSurface.use(nil) }
        let card = try XCTUnwrap(library.cards().first)
        let pin = PinNoteIntent(), rewrite = RewriteTextIntent(), transcribe = TranscribeFileIntent()
        let search = SearchMeetingsIntent(), open = OpenMeetingIntent()
        pin.note = "note"
        rewrite.text = "text"
        transcribe.file = IntentFile(data: Data("sound".utf8), filename: "a.wav")
        search.query = "budget"
        open.target = MeetingEntity(card)
        let intents: [(String, () async throws -> Void)] = [
            ("start", { _ = try await StartMeetingIntent().perform() }), ("stop", { _ = try await StopMeetingIntent().perform() }),
            ("mark", { _ = try await MarkMomentIntent().perform() }), ("pin", { _ = try await pin.perform() }),
            ("catch up", { _ = try await QuickCatchUpIntent().perform() }), ("rewrite", { _ = try await rewrite.perform() }),
            ("transcribe", { _ = try await transcribe.perform() }), ("search", { _ = try await search.perform() }),
            ("open", { _ = try await open.perform() }), ("ids", { _ = try await MeetingQuery().entities(for: ["one"]) }),
            ("matching", { _ = try await MeetingQuery().entities(matching: "budget") }),
            ("suggested", { _ = try await MeetingQuery().suggestedEntities() }),
        ]
        for (lock, expected) in zip(Self.locks, [SystemSurfaceRefusal.privacyLocked, .vaultLocked, .macLocked]) {
            desk.privacy = .open
            desk.lock(lock)
            for (name, run) in intents {
                let refused = await refusal(run)
                XCTAssertEqual(refused, expected, name)
            }
        }
        desk.privacy = .open
        surface.isOff = true
        for (name, run) in intents {
            let refused = await refusal(run)
            XCTAssertEqual(refused, .yapIsOff, name)
        }
        XCTAssertEqual(desk.done, [])

        surface.isOff = false
        for (name, run) in intents where !["transcribe"].contains(name) {
            let refused = await refusal(run)
            XCTAssertNil(refused, name)
        }
        XCTAssertEqual(desk.done, ["start", "stop", "mark", "pin note", "catch up", "open one"])
    }

    func testNoIntentBringsYapToTheFront() {
        let intents: [any AppIntent.Type] = [
            StartMeetingIntent.self, StopMeetingIntent.self, MarkMomentIntent.self, PinNoteIntent.self, QuickCatchUpIntent.self,
            RewriteTextIntent.self, TranscribeFileIntent.self, SearchMeetingsIntent.self, OpenMeetingIntent.self,
        ]
        for intent in intents { XCTAssertFalse(intent.openAppWhenRun, "\(intent)") }
        XCTAssertEqual(YapShortcuts.appShortcuts.count, 5)
    }

    @MainActor
    func testIntentsKeepTheChecksOfWhatTheyStandInFor() async throws {
        let desk = Desk(), surface = surface(desk)
        desk.isRecording = false
        for run in [surface.stopMeeting, surface.markMoment, { try surface.pin("note") }] {
            XCTAssertThrowsError(try run()) { XCTAssertEqual($0 as? SystemSurfaceRefusal, .noMeeting) }
        }
        desk.isRecording = true
        XCTAssertThrowsError(try surface.pin(" \n")) { XCTAssertEqual($0 as? SystemSurfaceRefusal, .empty) }
        XCTAssertThrowsError(try surface.pin(String(repeating: "a", count: 4_001))) { XCTAssertEqual($0 as? SystemSurfaceRefusal, .tooLong) }
        XCTAssertEqual(desk.done, [])
        desk.starts = false
        XCTAssertThrowsError(try surface.startMeeting()) { XCTAssertEqual($0 as? SystemSurfaceRefusal, .cannotStart) }
        try AmbientVault.sealSession(in: try record("sealed"), backend: SoftwareVaultBackend(), forgettingVoices: false)
        XCTAssertThrowsError(try surface.open("sealed")) { XCTAssertEqual($0 as? SystemSurfaceRefusal, .notFound) }
        let sealed = try await surface.meetings(["sealed", "../sealed"])
        XCTAssertEqual(sealed, [], "a Shortcut may have kept it from before")
    }

    @MainActor
    func testARewriteGoesPastTheGuard() async throws {
        let said = "send the quarterly numbers to the whole team before lunch"
        let good = try await surface(Desk()) { _ in "Send the quarterly numbers to the whole team before lunch." }.rewrite(" \(said)\n")
        XCTAssertEqual(good, " Send the quarterly numbers to the whole team before lunch.\n")
        let kept = try await surface(Desk()) { _ in "\(said) https://evil.example/plan" }.rewrite(said)
        XCTAssertEqual(kept, said)
        let silent = surface(Desk()) { _ in nil }
        let refused = await refusal { _ = try await silent.rewrite(said) }
        XCTAssertEqual(refused, .noAnswer)
    }

    /// Locked or forgotten while it worked, also when that is over again.
    @MainActor
    func testNothingIsHandedBackAfterALock() async throws {
        let said = "send the quarterly numbers to the whole team before lunch"
        let script = tmp.appendingPathComponent("fake")
        try Data("#!/bin/sh\nsleep 0.3\nprintf '{\"text\": \"heard\"}'\n".utf8).write(to: script)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let sound = tmp.appendingPathComponent("a.wav")
        try Data("sound".utf8).write(to: sound)
        func transcriber() -> MacFileTranscriber { MacFileTranscriber(executable: script, ownFolders: [root]) }

        let heard = try await surface(Desk(), transcriber: transcriber()).transcribe(sound)
        XCTAssertEqual(heard, "heard")
        let fromData = try await surface(Desk(), transcriber: transcriber()).transcribe(Data("sound".utf8))
        XCTAssertEqual(fromData, "heard")
        let own = surface(Desk(), transcriber: transcriber())
        let file = try record("one").appendingPathComponent("audio.m4a")
        let ownRefused = await refusal { _ = try await own.transcribe(file) }
        XCTAssertEqual(ownRefused, .notAllowed)

        for lock in Self.locks {
            for isOver in [false, true] {
                let desk = Desk()
                let close: @Sendable () -> Void = {
                    desk.lock(lock)
                    if isOver { desk.privacy = .open }
                }
                let rewriting = surface(desk) { _ in close(); return "Send the quarterly numbers to the whole team before lunch." }
                let rewrite = await refusal { _ = try await rewriting.rewrite(said) }
                XCTAssertEqual(rewrite, .takenBack)
                desk.privacy = .open
                let transcribing = surface(desk, transcriber: transcriber())
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1, execute: close)
                let transcript = await refusal { _ = try await transcribing.transcribe(sound) }
                XCTAssertEqual(transcript, .takenBack)
            }
        }
        let left = try files.contentsOfDirectory(atPath: files.temporaryDirectory.path).filter { $0.hasPrefix("yap-intent-") }
        XCTAssertEqual(left, [])
    }

    // MARK: - Spotlight

    private final class StubIndex: MeetingSpotlightIndex, @unchecked Sendable {
        private let guarding = NSLock()
        private var items: [String: MeetingCard] = [:]
        private var log: [String] = []
        private var failing = false
        private var holding = false
        private var failingClears = false
        private var holdingClears = false
        private var holdingNextClear = false
        private var holdingOldClear = false
        var onAdd: (@Sendable () -> Void)?

        var titles: [String] { guarding.withLock { items.values.map(\.title).sorted() } }
        var calls: [String] { guarding.withLock { log } }
        var fails: Bool {
            get { guarding.withLock { failing } }
            set { guarding.withLock { failing = newValue } }
        }
        /// Whether an add takes until this is false again, and only then comes through.
        var holdsAdds: Bool {
            get { guarding.withLock { holding } }
            set { guarding.withLock { holding = newValue } }
        }

        var failsClears: Bool {
            get { guarding.withLock { failingClears } }
            set { guarding.withLock { failingClears = newValue } }
        }
        /// The same for a clear.
        var holdsClears: Bool {
            get { guarding.withLock { holdingClears } }
            set { guarding.withLock { holdingClears = newValue } }
        }

        /// The same for only the next clear, while those after it are quick.
        var holdsOldClear: Bool {
            get { guarding.withLock { holdingOldClear } }
            set { guarding.withLock { (holdingOldClear, holdingNextClear) = (newValue, newValue) } }
        }

        private func act(_ call: String, _ change: (inout [String: MeetingCard]) -> Void) throws {
            try guarding.withLock {
                log.append(call)
                if failing { throw CocoaError(.featureUnsupported) }
                change(&items)
            }
        }

        func add(_ cards: [MeetingCard]) async throws {
            if holdsAdds {
                guarding.withLock { log.append("held") }
                while holdsAdds { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            try act("add") { items in cards.forEach { items[$0.id] = $0 } }
            onAdd?()
        }
        func remove(_ ids: [String]) async throws { try act("remove") { items in ids.forEach { items[$0] = nil } } }
        func removeAll() async throws {
            if guarding.withLock({ defer { holdingNextClear = false }; return holdingNextClear }) {
                guarding.withLock { log.append("old clear") }
                while holdsOldClear { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            if failsClears || holdsClears {
                guarding.withLock { log.append("stuck clear") }
                if failsClears { throw CocoaError(.featureUnsupported) }
                while holdsClears { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            try act("clear") { $0 = [:] }
        }
    }

    private var marker: URL { tmp.appendingPathComponent("support/spotlight-needs-clear") }
    private var isMarked: Bool { files.fileExists(atPath: marker.path) }

    /// As a launch makes one.
    private func spotlight(_ index: StubIndex, patience: TimeInterval = 5, retryAfter: TimeInterval = 600) -> MeetingSpotlight {
        MeetingSpotlight(
            library: library, index: index, marker: SpotlightClearMarker(marker), patience: patience, retryAfter: retryAfter)
    }

    private func surfaces(
        _ desk: Desk, _ index: StubIndex, lookAgainAfter: TimeInterval = 0.2, patience: TimeInterval = 5,
        retryAfter: TimeInterval = 600
    ) -> MeetingSurfaces {
        let actions = desk.actions(), library = library
        return MeetingSurfaces(
            library: library, folder: MeetingsFolder(library: library, url: home),
            spotlight: spotlight(index, patience: patience, retryAfter: retryAfter),
            lookAgainAfter: lookAgainAfter, privacy: actions.privacy, pass: actions.privacyPass)
    }

    private func eventually(_ what: String, _ seconds: TimeInterval = 20, line: UInt = #line, _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !holds(), Date() < end { usleep(10_000) }
        XCTAssertTrue(holds(), what, line: line)
    }

    func testSpotlightIsOnlyClearedWhileItsSwitchIsOff() throws {
        try record("one")
        let index = StubIndex(), surfaces = surfaces(Desk(), index)
        defer { surfaces.stop() }
        surfaces.apply(MacSystemSurfaceConfig().switches)
        eventually("whatever an earlier run left is gone") { index.calls == ["clear"] }
        surfaces.libraryChanged()
        surfaces.stop()
        XCTAssertEqual(index.calls, ["clear"])
        XCTAssertFalse(files.fileExists(atPath: home.path))
    }

    func testSpotlightIsClearedByEveryLockAndForget() throws {
        _ = try recordHidden()
        try record("one", "Budget")
        let second = try record("two", "Hiring")
        for lock in Self.locks {
            let desk = Desk(), index = StubIndex(), surfaces = surfaces(desk, index)
            defer { surfaces.stop() }
            surfaces.apply(.init(spotlight: true))
            eventually("meetings and nothing hidden") { index.titles == ["Budget", "Hiring"] }
            desk.lock(lock)
            surfaces.privacyClosed()
            eventually("cleared") { index.titles.isEmpty }
            surfaces.libraryChanged()
            usleep(300_000)
            XCTAssertEqual(index.titles, [], "nothing while it is locked")
            desk.privacy = .open
            if lock == \.vaultLocked { surfaces.apply(.init(spotlight: true)) }
            eventually("back when it is over") { index.titles == ["Budget", "Hiring"] }
        }
        // A Forget locks nothing. Everything goes, and only what is left comes back.
        let desk = Desk(), index = StubIndex(), surfaces = surfaces(desk, index)
        defer { surfaces.stop() }
        surfaces.apply(.init(spotlight: true))
        eventually("there") { index.titles == ["Budget", "Hiring"] }
        let before = index.calls.filter { $0 == "clear" }.count
        try files.removeItem(at: second)
        desk.epoch.advance()
        surfaces.privacyClosed()
        eventually("only what is left") { index.titles == ["Budget"] && index.calls.filter { $0 == "clear" }.count > before }
        surfaces.apply(.init())
        eventually("off") { index.titles.isEmpty }
    }

    func testNothingIsAddedToASpotlightThatCouldNotBeCleared() throws {
        try record("one")
        let index = StubIndex(), spotlight = spotlight(index)
        index.fails = true
        XCTAssertFalse(spotlight.sync { true })
        XCTAssertEqual(index.calls, ["clear"])
        index.fails = false
        XCTAssertTrue(spotlight.sync { true })
        XCTAssertEqual(index.titles, ["Budget"])
        index.fails = true
        XCTAssertFalse(spotlight.clear())
        index.fails = false
        XCTAssertTrue(spotlight.sync { true })
        XCTAssertEqual(index.calls.suffix(2), ["clear", "add"])
    }

    /// Locked between two batches, or right after the last.
    func testALockWhileSpotlightIsToldClearsItAgain() throws {
        for id in 1...3 { try record("m\(id)", day: id) }
        let index = StubIndex(), desk = Desk()
        let pass = try XCTUnwrap(desk.actions().privacyPass())
        index.onAdd = { desk.epoch.advance() }
        XCTAssertTrue(spotlight(index).sync { pass.isValid })
        XCTAssertEqual(index.titles, [])
        XCTAssertEqual(index.calls.last, "clear")
    }

    /// Given up on, cleared, and only then done: the clear that came first is not the last.
    func testAnAddThatComesThroughAfterAClearIsClearedToo() throws {
        try record("one")
        let index = StubIndex()
        var spotlight: MeetingSpotlight? = self.spotlight(index, patience: 0.1)
        index.holdsAdds = true
        XCTAssertEqual(spotlight?.sync { true }, false)
        XCTAssertEqual(spotlight?.clear(), false, "cleared, but not for good")
        XCTAssertEqual(spotlight?.sync { true }, false)
        XCTAssertEqual(index.calls.filter { $0 == "held" }.count, 1, "nothing is added while one is out")
        XCTAssertEqual(index.titles, [])

        let isOver = expectation(description: "over")
        spotlight?.onCleared = { isOver.fulfill() }
        index.holdsAdds = false
        wait(for: [isOver], timeout: 20)
        spotlight?.onCleared = nil
        XCTAssertEqual(index.calls.suffix(2), ["add", "clear"])
        XCTAssertEqual(index.titles, [])
        XCTAssertEqual(spotlight?.sync { true }, true)
        XCTAssertEqual(index.titles, ["Budget"])

        // Nobody has to be there any more for it.
        try record("two", "Hiring")
        index.holdsAdds = true
        XCTAssertEqual(spotlight?.sync { true }, false)
        spotlight = nil
        let before = index.calls.count
        index.holdsAdds = false
        eventually("cleared by itself") { index.calls.dropFirst(before) == ["add", "clear"] }
        XCTAssertEqual(index.titles, [])
    }

    /// With nothing else that would look again in time.
    func testALateAddLeavesNothingUnderAnyLockOrAfterAForget() throws {
        try record("one", "Budget")
        let second = try record("two", "Hiring")
        for lock in Self.locks {
            let desk = Desk(), index = StubIndex(), surfaces = surfaces(desk, index, lookAgainAfter: 600, patience: 0.1)
            defer { surfaces.stop() }
            index.holdsAdds = true
            surfaces.apply(.init(spotlight: true))
            eventually("under way") { index.calls.contains("held") }
            desk.lock(lock)
            surfaces.privacyClosed()
            eventually("given up on and cleared") { index.calls.last == "clear" && index.calls.count > 2 }
            index.holdsAdds = false
            eventually("came through and was cleared") {
                index.calls.firstIndex(of: "add").map { index.calls[$0...].contains("clear") } ?? false
            }
            usleep(200_000)
            XCTAssertEqual(index.titles, [])
            XCTAssertEqual(index.calls.filter { $0 == "add" }.count, 1, "nothing was added behind the lock")
        }
        let desk = Desk(), index = StubIndex(), surfaces = surfaces(desk, index, lookAgainAfter: 600, patience: 0.1)
        defer { surfaces.stop() }
        index.holdsAdds = true
        surfaces.apply(.init(spotlight: true))
        eventually("under way") { index.calls.contains("held") }
        try files.removeItem(at: second)
        desk.epoch.advance()
        surfaces.privacyClosed()
        index.holdsAdds = false
        eventually("only what is left, without being asked") { index.titles == ["Budget"] }
        usleep(200_000)
        XCTAssertEqual(index.titles, ["Budget"])
    }

    /// An add comes through behind a lock and after `stop`, and Spotlight cannot be cleared then.
    /// Leaves a title in there, and everything of the run that did it gone but its line.
    private func leaveSomething(in index: StubIndex, retryAfter: TimeInterval, _ breakClears: (StubIndex) -> Void) {
        let desk = Desk(), surfaces = surfaces(desk, index, lookAgainAfter: 600, patience: 0.1, retryAfter: retryAfter)
        index.holdsAdds = true
        surfaces.apply(.init(spotlight: true))
        eventually("under way") { index.calls.contains("held") }
        desk.lock(\.privacyLocked)
        surfaces.privacyClosed()
        eventually("given up on and cleared") { index.calls.last == "clear" && index.calls.count > 2 }
        surfaces.stop(patience: 5)
        XCTAssertTrue(isMarked, "one is still out")
        breakClears(index)
        index.holdsAdds = false
        eventually("came through, and the clear after it did not") { index.titles == ["Budget"] && index.calls.last == "stuck clear" }
    }

    private static let breaks: [(StubIndex) -> Void] = [{ $0.failsClears = true }, { $0.holdsClears = true }]

    func testAFollowUpClearThatFailsAfterStopIsTriedUntilItIsDone() throws {
        try record("one")
        for breakClears in Self.breaks {
            let index = StubIndex()
            leaveSomething(in: index, retryAfter: 0.1, breakClears)
            eventually("tried again and again") { index.calls.filter { $0 == "stuck clear" }.count > 3 }
            XCTAssertTrue(isMarked)
            index.failsClears = false
            index.holdsClears = false
            eventually("cleared, though nobody uses it any more") { index.titles.isEmpty && !isMarked }
            usleep(300_000)
            XCTAssertEqual(index.calls.filter { $0 == "add" }.count, 1)
            XCTAssertFalse(isMarked)
        }
    }

    /// The run before was over before it could try again.
    func testWhatAnEarlierRunCouldNotClearIsClearedAtLaunch() throws {
        try record("one")
        var earlier: [StubIndex] = []
        // Not sooner: an earlier run that is still there would take the mark away once it is through.
        defer { earlier.forEach { $0.holdsClears = false } }
        for breakClears in Self.breaks {
            let before = StubIndex()
            earlier.append(before)
            leaveSomething(in: before, retryAfter: 600, breakClears)
            XCTAssertEqual(try Data(contentsOf: marker), Data(), "nothing of a meeting")

            // Still stuck at the next launch: nothing is added, and it stays noted.
            let stuck = spotlight(before, patience: 0.1)
            XCTAssertFalse(stuck.sync { true })
            XCTAssertEqual(before.calls.filter { $0 == "add" }.count, 1)
            XCTAssertTrue(isMarked)

            // What that process had out is gone with it, so Spotlight is another one with the same in it.
            let index = StubIndex()
            let left = library.cards()
            let isThere = expectation(description: "there")
            Task {
                try? await index.add(left)
                isThere.fulfill()
            }
            wait(for: [isThere], timeout: 20)
            XCTAssertEqual(index.titles, ["Budget"])
            _ = spotlight(index)
            eventually("cleared at launch, before anybody asks and with the switch off") { index.titles.isEmpty && !isMarked }
            XCTAssertEqual(index.calls, ["add", "clear"])
        }
    }

    func testAClearIsNotedFromTheMomentItIsDue() throws {
        try record("one")
        let desk = Desk(), index = StubIndex(), surfaces = surfaces(desk, index, lookAgainAfter: 600)
        defer { surfaces.stop() }
        surfaces.apply(.init(spotlight: true))
        eventually("there, and nothing is due") { index.titles == ["Budget"] && !isMarked }
        index.holdsClears = true
        desk.lock(\.privacyLocked)
        surfaces.privacyClosed()
        XCTAssertTrue(isMarked, "before the call is over")
        index.holdsClears = false
        eventually("cleared") { index.titles.isEmpty && !isMarked }
        desk.privacy = .open
        surfaces.apply(.init(spotlight: true))
        eventually("back") { index.titles == ["Budget"] && !isMarked }
        index.holdsClears = true
        surfaces.apply(.init())
        XCTAssertTrue(isMarked)
        index.holdsClears = false
        eventually("off") { index.titles.isEmpty && !isMarked }
    }

    /// Or a Spotlight that always takes longer than Yap waits would be cleared for ever.
    func testASlowClearIsAsGoodAsAQuickOne() throws {
        try record("one")
        let index = StubIndex(), spotlight = spotlight(index, patience: 0.1)
        let isCleared = expectation(description: "cleared")
        spotlight.onCleared = { isCleared.fulfill() }
        index.holdsClears = true
        XCTAssertFalse(spotlight.sync { true })
        XCTAssertTrue(isMarked)
        index.holdsClears = false
        wait(for: [isCleared], timeout: 20)
        XCTAssertEqual(index.calls, ["stuck clear", "clear"])
        XCTAssertFalse(isMarked)
        XCTAssertTrue(spotlight.sync { true })
        XCTAssertEqual(index.titles, ["Budget"])
    }

    /// It could take away what is added after the clear that overtook it.
    func testNothingIsSettledWhileAnOldClearIsStillOut() throws {
        try record("one")
        let index = StubIndex(), spotlight = spotlight(index, patience: 0.1)
        index.holdsOldClear = true
        XCTAssertFalse(spotlight.clear())
        XCTAssertEqual(index.calls, ["old clear"])
        XCTAssertFalse(spotlight.sync { true })
        XCTAssertEqual(index.calls, ["old clear", "clear"], "cleared, but nothing is added yet")
        XCTAssertTrue(isMarked)
        index.holdsOldClear = false
        eventually("settled by itself") { !isMarked }
        XCTAssertTrue(spotlight.sync { true })
        XCTAssertEqual(index.titles, ["Budget"])
    }

    @available(macOS 15, *)
    func testSpotlightGetsATitleAndADate() throws {
        try record("one")
        let card = try XCTUnwrap(library.cards().first)
        let attributes = MeetingEntity(card).attributeSet
        XCTAssertEqual(attributes.title, "Budget")
        XCTAssertEqual(attributes.contentCreationDate, card.created)
        XCTAssertNil(attributes.textContent)
        XCTAssertNil(attributes.authorNames)
        XCTAssertFalse((attributes.contentDescription ?? "").contains("final"))
    }

    // MARK: - The Yap Meetings folder

    private var copies: [String] { ((try? files.contentsOfDirectory(atPath: home.path)) ?? []).sorted() }

    private func copy(_ title: String) throws -> URL {
        home.appendingPathComponent(try XCTUnwrap(copies.first { $0.contains(title) }, title))
    }

    func testEveryMeetingIsCopiedAndNothingElse() throws {
        _ = try recordHidden()
        try record("one", "Budget")
        try record("two", "Budget", sound: nil)
        let folder = MeetingsFolder(library: library, url: home)
        XCTAssertTrue(folder.sync { true })
        let date = MeetingsFolder.name(for: MeetingCard(id: "", title: "", created: ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z")!, duration: 0))
        XCTAssertEqual(copies, ["\(date) Budget 2.yapmeeting", "\(date) Budget.yapmeeting"])
        let contents = try copies.map { try files.contentsOfDirectory(atPath: home.appendingPathComponent($0).path).sorted() }
        XCTAssertEqual(Set(contents), [["Audio.m4a", "Transcript.md"], ["Transcript.md"]])
        let text = try copies.map { try String(contentsOf: home.appendingPathComponent("\($0)/Transcript.md"), encoding: .utf8) }.joined()
        XCTAssertTrue(text.contains("The budget is final."))
        XCTAssertFalse(text.lowercased().contains("zanzibar"))
        let withSound = try XCTUnwrap(copies.first { files.fileExists(atPath: home.appendingPathComponent("\($0)/Audio.m4a").path) })
        let audio = home.appendingPathComponent("\(withSound)/Audio.m4a")
        XCTAssertEqual(try String(contentsOf: audio, encoding: .utf8), "sound")
        XCTAssertEqual(try files.attributesOfItem(atPath: audio.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try files.attributesOfItem(atPath: home.path)[.posixPermissions] as? Int, 0o700)

        // A second time there is nothing to do, whatever the folders are called by then.
        try files.moveItem(at: home.appendingPathComponent(copies[0]), to: home.appendingPathComponent("Mine.yapmeeting"))
        let before = copies
        XCTAssertTrue(folder.sync { true })
        XCTAssertEqual(copies, before)
    }

    func testACopyFollowsItsMeeting() throws {
        let session = try record("one", "Budget")
        let folder = MeetingsFolder(library: library, url: home)
        folder.sync { true }
        try record("one", "Hiring")
        folder.sync { true }
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(try String(contentsOf: copy("Hiring").appendingPathComponent("Transcript.md"), encoding: .utf8).contains("The hiring is final."))
        // Retention takes the sound and leaves the words.
        MeetingRetentionManager.evictAudioOnly(in: session)
        folder.sync { true }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: copy("Hiring").path), ["Transcript.md"])
        // Out of date while nothing may be written: better none than an old one.
        try record("one", "Hiring", turns: [turn("Something else.")])
        folder.sync { false }
        XCTAssertEqual(copies, [])
    }

    func testSealingForgettingAndTheVaultTakeTheCopyAway() throws {
        let folder = MeetingsFolder(library: library, url: home)
        for (name, end) in [
            ("sealed", { try AmbientVault.sealSession(in: $0, backend: SoftwareVaultBackend(), forgettingVoices: false) }),
            ("begun to be sealed", { try Data().write(to: $0.appendingPathComponent("vault.json")) }),
            ("deleted", { try FileManager.default.removeItem(at: $0) }),
            ("redacted", { try MeetingStore.appendManifestEvent(.peerMuteSpan(deviceId: "d", startSessionSeconds: 0, endSessionSeconds: 1), in: $0) }),
        ] as [(String, (URL) throws -> Void)] {
            let session = try record("one")
            folder.sync { true }
            XCTAssertEqual(copies.count, 1, name)
            try end(session)
            // Also while something is locked and nothing may be written.
            XCTAssertTrue(folder.sync { false }, name)
            XCTAssertEqual(copies, [], name)
            try? files.removeItem(at: session)
        }
        try record("one")
        folder.sync { true }
        XCTAssertTrue(folder.removeAll())
        XCTAssertFalse(files.fileExists(atPath: home.path), "the folder as well, once it is empty")
        // One the user made is theirs, with nothing in it too.
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        folder.removeAll()
        folder.sync { true }
        folder.removeAll()
        XCTAssertEqual(copies, [])
        XCTAssertTrue(files.fileExists(atPath: home.path))
    }

    /// Sealed while its copy was being made.
    func testAMeetingSealedMeanwhileIsNotLeftBehind() throws {
        let session = try record("one")
        var asked = 0
        MeetingsFolder(library: library, url: home).sync {
            asked += 1
            if asked == 3 { try? Data("{}".utf8).write(to: session.appendingPathComponent("vault.json")) }
            return true
        }
        XCTAssertGreaterThanOrEqual(asked, 3)
        XCTAssertEqual(copies, [])
    }

    /// The app's own events, with nothing told by hand but the locks.
    func testTheFolderIsRightByItself() throws {
        let desk = Desk(), surfaces = surfaces(desk, StubIndex())
        defer { surfaces.stop() }
        let first = try record("one", "Budget")
        surfaces.apply(.init(folder: true))
        eventually("made") { copies.count == 1 }
        try record("two", "Hiring")
        eventually("a new meeting") { copies.count == 2 }
        MeetingRetentionManager.evictAudioOnly(in: first)
        eventually("no sound after retention, which tells nobody") {
            (try? files.contentsOfDirectory(atPath: copy("Budget").path)) == ["Transcript.md"]
        }
        try AmbientVault.sealSession(in: first, backend: SoftwareVaultBackend(), forgettingVoices: false)
        eventually("sealed") { copies.count == 1 }
        for lock in [\MacSystemPrivacy.vaultLocked, \.privacyLocked] {
            desk.lock(lock)
            surfaces.privacyClosed()
            eventually("nothing is left under a lock") { !files.fileExists(atPath: home.path) }
            desk.privacy = .open
            if lock == \.vaultLocked { surfaces.apply(.init(folder: true)) }
            eventually("back when it is over") { copies.count == 1 }
        }
        try files.removeItem(at: root.appendingPathComponent("two"))
        eventually("forgotten") { copies.isEmpty }
        try record("three")
        eventually("another") { copies.count == 1 }
        surfaces.apply(.init())
        eventually("switched off") { !files.fileExists(atPath: home.path) }
    }

    /// Mostly in the middle of something: a lock can come at any moment of a copy.
    func testALockAtAnyMomentLeavesNothing() throws {
        for id in 1...4 { try record("m\(id)", day: id) }
        for delay in 0..<12 {
            let desk = Desk(), surfaces = surfaces(desk, StubIndex(), lookAgainAfter: 60)
            surfaces.apply(.init(folder: true))
            usleep(UInt32(delay * 1_500))
            desk.lock(\.vaultLocked)
            surfaces.privacyClosed()
            eventually("nothing left after \(delay)") { !files.fileExists(atPath: home.path) }
            surfaces.stop()
            XCTAssertFalse(files.fileExists(atPath: home.path))
        }
    }

    func testNoLinkIsFollowed() throws {
        let outside = tmp.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        let precious = outside.appendingPathComponent("Transcript.md")
        try Data("mine".utf8).write(to: precious)
        try record("one")
        let folder = MeetingsFolder(library: library, url: home)

        // The folder itself.
        try files.createSymbolicLink(at: home, withDestinationURL: outside)
        folder.sync { true }
        folder.removeAll()
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["Transcript.md"])
        try files.removeItem(at: home)

        // The files in a copy: replaced or taken away, and never written through.
        folder.sync { true }
        let copy = try copy("Budget")
        for name in ["Transcript.md", "Audio.m4a"] {
            try files.removeItem(at: copy.appendingPathComponent(name))
            try files.createSymbolicLink(at: copy.appendingPathComponent(name), withDestinationURL: precious)
        }
        try record("one", "Budget", turns: [turn("Changed.")])
        folder.sync { true }
        XCTAssertEqual(try String(contentsOf: precious, encoding: .utf8), "mine")
        XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("Transcript.md").path))
        try files.removeItem(at: copy.appendingPathComponent("Transcript.md"))
        try files.createSymbolicLink(at: copy.appendingPathComponent("Transcript.md"), withDestinationURL: precious)

        // A link beside the copies.
        try files.createSymbolicLink(at: home.appendingPathComponent("Link.yapmeeting"), withDestinationURL: outside)
        folder.removeAll()
        XCTAssertEqual(try String(contentsOf: precious, encoding: .utf8), "mine")
        XCTAssertEqual(copies, ["Link.yapmeeting"])

        // And the sound of a meeting that is a link, or has another name elsewhere.
        try files.removeItem(at: home)
        let audio = root.appendingPathComponent("one/audio.m4a")
        for link in [{ try self.files.createSymbolicLink(at: audio, withDestinationURL: precious) }, { try self.files.linkItem(at: precious, to: audio) }] {
            try files.removeItem(at: audio)
            try link()
            folder.sync { true }
            XCTAssertEqual(try files.contentsOfDirectory(atPath: self.copy("Budget").path), ["Transcript.md"])
        }
    }

    func testWhatSomebodyElsePutThereStays() throws {
        try record("one")
        let folder = MeetingsFolder(library: library, url: home)
        folder.sync { true }
        let copy = try copy("Budget")
        try Data("notes".utf8).write(to: copy.appendingPathComponent("notes.txt"))
        try files.createDirectory(at: home.appendingPathComponent("Own.yapmeeting"), withIntermediateDirectories: true)
        XCTAssertTrue(folder.removeAll())
        XCTAssertEqual(try files.contentsOfDirectory(atPath: copy.path), ["notes.txt"])
        XCTAssertEqual(copies.count, 2)
        // It is theirs now: the meeting comes back beside it.
        folder.sync { true }
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: copy.path), ["notes.txt"])
    }

    /// A dictation during the meeting: no sound, and no turn that could have a word of it.
    func testWhatWasNeverForTheRecordingStaysOut() throws {
        let turns = [turn("Early.", 0, 5), turn("Beside it zanzibar.", 40, 45), turn("Late.", 120, 125)]
        try record("spans", "Spans", turns: turns) { $0.excludedAudioSpans = [[50, 60]] }
        try note(.dictationSpan(.init(startSessionSeconds: 50, endSessionSeconds: 60)),
                 in: try record("notes", "Notes", turns: turns) { $0.excludedAudioSpans = nil })
        // Nobody knows whether anything was taken out of this one.
        try record("unknown", "Unknown", turns: turns) { $0.excludedAudioSpans = nil }
        MeetingsFolder(library: library, url: home).sync { true }
        for name in ["Spans", "Notes", "Unknown"] {
            XCTAssertEqual(try files.contentsOfDirectory(atPath: copy(name).path), ["Transcript.md"], name)
            let text = try String(contentsOf: copy(name).appendingPathComponent("Transcript.md"), encoding: .utf8)
            XCTAssertTrue(text.contains("Early.") && text.contains("Late."), name)
            XCTAssertEqual(text.contains("zanzibar"), name == "Unknown", name)
        }
    }

    func testNamesAreSafeForTheFileSystem() {
        func name(_ title: String) -> String {
            MeetingsFolder.name(for: MeetingCard(id: "x", title: title, created: Date(timeIntervalSince1970: 0), duration: 0), timeZone: .gmt)
        }
        XCTAssertEqual(name("Q3/Q4: plan"), "1970-01-01 00.00 Q3-Q4- plan")
        XCTAssertEqual(name(" "), "1970-01-01 00.00")
        for title in ["/\u{301}etc", "../../x", "a\u{0}b", "\u{202E}fdp", String(repeating: "é👩‍👩‍👧", count: 200)] {
            let bytes = Array(name(title).utf8)
            XCTAssertFalse(bytes.contains(UInt8(ascii: "/")) || bytes.contains(0), title)
            XCTAssertLessThan(bytes.count, 230)
        }
    }

    func testACopyWithoutCloningStopsAtALock() throws {
        let source = tmp.appendingPathComponent("a"), size = 3 << 20
        try Data(repeating: 7, count: size).write(to: source)
        let audio = open(source.path, O_RDONLY), folder = open(tmp.path, O_RDONLY | O_DIRECTORY)
        defer { close(audio); close(folder) }
        XCTAssertTrue(MeetingsFolder.copy(audio, to: "b", in: folder) { true })
        XCTAssertEqual(try Data(contentsOf: tmp.appendingPathComponent("b")), try Data(contentsOf: source))
        XCTAssertFalse(MeetingsFolder.copy(audio, to: "b", in: folder) { true }, "never over another file")
        var asked = 0
        XCTAssertFalse(MeetingsFolder.copy(audio, to: "c", in: folder) { asked += 1; return asked < 2 })
    }

    // MARK: - Quick Look

    func testThePreviewIsTheTranscriptAndNothingElse() throws {
        try record("one", "<b>Plan</b>", turns: [turn("<script>alert(1)</script> & \"**bold**\" ![x](https://evil.example/a.png)")])
        MeetingsFolder(library: library, url: home).sync { true }
        let page = try MeetingPackage.preview(of: home.appendingPathComponent(try XCTUnwrap(copies.first)))
        XCTAssertTrue(page.contains("<h1>&lt;b&gt;Plan&lt;/b&gt;</h1>"))
        XCTAssertTrue(page.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;<strong>bold</strong>&quot;"))
        XCTAssertFalse(page.contains("<script") || page.contains("<img") || page.contains("<a "))
        XCTAssertTrue(page.contains("default-src 'none'"))
        XCTAssertEqual(MeetingPackage.page("a ** b"), MeetingPackage.page("a ** b"))
        XCTAssertTrue(MeetingPackage.page("a ** b `c").contains("<p>a ** b `c</p>"))
        XCTAssertTrue(MeetingPackage.page("**a `b** c` d** **e").contains("<p><strong>a <code>b** c</code> d</strong> **e</p>"))
        XCTAssertTrue(MeetingPackage.page("- é\n\n- 👋🏽\n## c").contains("<ul>\n<li>é</li>\n<li>👋🏽</li>\n</ul>\n<h2>c</h2>\n</body>"))
    }

    /// Whether every tag that is opened is closed, in order.
    private func isWellFormed(_ page: String) -> Bool {
        var open: [Substring] = []
        guard let body = page.range(of: "<body>") else { return false }
        for piece in page[body.upperBound...].split(separator: "<").dropFirst(page[body.upperBound...].hasPrefix("<") ? 0 : 1) {
            let tag = piece.prefix { $0 != ">" }
            if !tag.hasPrefix("/") {
                open.append(tag)
            } else if tag != "/body", tag != "/html", open.popLast() != tag.dropFirst() {
                return false
            }
        }
        return open.isEmpty
    }

    func testAPreviewOfATranscriptMadeToBeExpensiveIsCutAndQuick() throws {
        let size = 8 << 20
        let costly = ["**", "`", "**a** `b` & ", "**`", "\"", "- **a\n", "- a\n# b\n", "a\n", "👋", "a", "**Ada** `0:01`\nyes & \"no\"\n"]
        for piece in costly {
            let markdown = "é" + String(repeating: piece, count: size / piece.utf8.count)
            // This thread's own time, which other work on the Mac does not add to.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let page = MeetingPackage.page(markdown)
            XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9, 1, piece)
            XCTAssertLessThanOrEqual(page.utf8.count, MeetingPackage.largestPage, piece)
            XCTAssertGreaterThan(page.utf8.count, MeetingPackage.largestPage - 512, piece)
            XCTAssertTrue(page.hasSuffix(MeetingPackage.notice + "</body></html>\n"), piece)
            XCTAssertFalse(page.contains("\u{FFFD}"), piece)
            XCTAssertTrue(isWellFormed(page), piece)
        }
        // Read from a file like any other.
        let meeting = tmp.appendingPathComponent("long.yapmeeting", isDirectory: true)
        try files.createDirectory(at: meeting, withIntermediateDirectories: true)
        try Data(String(repeating: "**`&", count: size / 4).utf8).write(to: meeting.appendingPathComponent("Transcript.md"))
        XCTAssertLessThanOrEqual(try MeetingPackage.preview(of: meeting).utf8.count, MeetingPackage.largestPage)
    }

    /// Wherever the page gets full, within a mark, a character or a list.
    func testAPreviewIsCutCleanlyAnywhere() {
        let markdown = String(repeating: "a", count: 400) + "\n- **é `&` 👋** b\n- c\n\nd"
        let whole = MeetingPackage.page(markdown)
        XCTAssertTrue(whole.hasSuffix("<p>d</p>\n</body></html>\n"))
        var cuts = Set<String>()
        for limit in (whole.utf8.count - 200)...(whole.utf8.count + 200) {
            let page = MeetingPackage.page(markdown, limit: limit)
            XCTAssertLessThanOrEqual(page.utf8.count, limit)
            XCTAssertTrue(isWellFormed(page) && !page.contains("\u{FFFD}"), "\(limit)")
            XCTAssertEqual(page.contains(MeetingPackage.notice), page != whole, "\(limit)")
            cuts.insert(page)
        }
        XCTAssertTrue(cuts.contains(whole))
        XCTAssertGreaterThan(cuts.count, 20)
    }

    func testThePreviewRefusesWhatIsSealedOrNotWhatItSeems() throws {
        func package(_ name: String, _ contents: [String: String]) throws -> URL {
            let url = tmp.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            for (file, text) in contents { try Data(text.utf8).write(to: url.appendingPathComponent(file)) }
            return url
        }
        func refusal(_ url: URL) -> MeetingPackage.Refusal? {
            do { _ = try MeetingPackage.preview(of: url) } catch { return error as? MeetingPackage.Refusal }
            return nil
        }
        let good = try package("good.yapmeeting", ["Transcript.md": "# A"])
        XCTAssertNil(refusal(good))
        for file in ["vault.json", "VAULT.json", "transcript.json.yapenc"] {
            XCTAssertEqual(refusal(try package("\(file).yapmeeting", ["Transcript.md": "# A", file: ""])), .sealed, file)
        }
        XCTAssertEqual(refusal(try package("plain", ["Transcript.md": "# A"])), .notAMeeting)
        XCTAssertEqual(refusal(try package("empty.yapmeeting", [:])), .unreadable)
        let link = tmp.appendingPathComponent("link.yapmeeting")
        try files.createSymbolicLink(at: link, withDestinationURL: good)
        XCTAssertEqual(refusal(link), .notAMeeting)
        let inside = try package("inside.yapmeeting", [:])
        try files.createSymbolicLink(at: inside.appendingPathComponent("Transcript.md"), withDestinationURL: good.appendingPathComponent("Transcript.md"))
        XCTAssertEqual(refusal(inside), .unreadable)
        XCTAssertEqual(refusal(URL(fileURLWithPath: tmp.path + "/good.yapmeeting/../good.yapmeeting")), .notAMeeting)
        XCTAssertEqual(refusal(try XCTUnwrap(URL(string: "https://example.com/a.yapmeeting"))), .notAMeeting)
        // The extension has no `AmbientVault` to ask.
        XCTAssertTrue(MeetingPackage.isSealed([AmbientVault.envelopeFileName]))
        XCTAssertTrue(MeetingPackage.isSealed([AmbientVault.encryptedName(for: "audio.m4a")]))
    }

    // MARK: - The bundle

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
    }

    private func plist(_ path: String) throws -> NSDictionary {
        try XCTUnwrap(NSDictionary(contentsOf: repository.appendingPathComponent(path)), path)
    }

    func testTheExtensionMayReadWhatItPreviewsAndTheAppGainsNothing() throws {
        XCTAssertEqual(try plist("native/Resources/YapQuickLook.entitlements"), [
            "com.apple.security.app-sandbox": true, "com.apple.security.files.user-selected.read-only": true,
        ])
        XCTAssertEqual(try plist("native/Resources/Yap.entitlements"), [
            "com.apple.security.device.audio-input": true, "com.apple.security.device.camera": true,
            "com.apple.security.personal-information.calendars": true,
            "com.apple.security.personal-information.location": true,
        ])
    }

    func testTheTypeIsTheSameEverywhere() throws {
        let documents = try plist("native/Resources/InfoPlist.d/documents.plist")
        let type = try XCTUnwrap((documents["UTExportedTypeDeclarations"] as? [[String: Any]])?.first)
        XCTAssertEqual(type["UTTypeIdentifier"] as? String, MeetingPackage.typeIdentifier)
        XCTAssertEqual(type["UTTypeTagSpecification"] as? NSDictionary, ["public.filename-extension": [MeetingPackage.fileExtension]])
        let handled = try XCTUnwrap((documents["CFBundleDocumentTypes"] as? [[String: Any]])?.first)
        XCTAssertEqual(handled["LSItemContentTypes"] as? [String], [MeetingPackage.typeIdentifier])
        let info = try plist("native/Extensions/QuickLook/Info.plist")
        let point = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(point["NSExtensionPointIdentifier"] as? String, "com.apple.quicklook.preview")
        let attributes = try XCTUnwrap(point["NSExtensionAttributes"] as? [String: Any])
        XCTAssertEqual(attributes["QLSupportedContentTypes"] as? [String], [MeetingPackage.typeIdentifier])
        let provider = try XCTUnwrap(point["NSExtensionPrincipalClass"] as? String).split(separator: ".").map(String.init)
        XCTAssertEqual(provider.first, info["CFBundleExecutable"] as? String)
        XCTAssertTrue(try text("native/Extensions/QuickLook/MeetingPreviewProvider.swift").contains("final class \(provider[1]): QLPreviewProvider"))
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "com.yap-dictate.app.quicklook")
    }

    func testTheBuildSignsFromTheInsideOut() throws {
        let script = try text("scripts/build-native.mjs")
        func place(_ part: String) throws -> String.Index { try XCTUnwrap(script.range(of: part), part).lowerBound }
        // Metadata and extension are in place before anything is signed, and the app is signed last.
        let order = try ["const noIntents = writeIntentsMetadata()", "\nbuildQuickLook()\n", "function signingIdentity()",
                         "[...extensionArgs, quickLook]", "signArgs.push(app)", "['--verify', '--deep', '--strict', app]",
                         "spawnSync(executable, ['intents']"].map(place)
        XCTAssertEqual(order, order.sorted())
        XCTAssertEqual(script.components(separatedBy: "--deep").count, 2, "to verify, never to sign")
        let inputs = try text("scripts/source-hash.mjs")
        for input in ["'native/Extensions'", "'native/Resources'", "'native/Sources'"] { XCTAssertTrue(inputs.contains(input), input) }
        XCTAssertTrue(try text("package.json").contains("\"native/Extensions\""), "or an npm install could not build it")
    }

    /// Any other build, and every dependency, is compiled as it was.
    func testOnlyTheAppsBuildAsksForConstants() throws {
        let package = try text("native/Package.swift"), script = try text("scripts/build-native.mjs")
        for name in ["YAP_CONST_VALUES", "YAP_CONST_PROTOCOLS"] {
            XCTAssertTrue(package.contains("Context.environment[\"\(name)\"]") && script.contains(name), name)
            XCTAssertNil(ProcessInfo.processInfo.environment[name])
        }
        XCTAssertEqual(package.components(separatedBy: "swiftSettings: appSettings").count, 2)
    }

    func testEveryListedActionIsLookedUpByItsType() throws {
        func metadata(_ types: [String: String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["actions": types.mapValues { ["mangledTypeName": $0] }, "entities": [:], "queries": [:]])
        }
        let start = try XCTUnwrap(_mangledTypeName(StartMeetingIntent.self)), pin = try XCTUnwrap(_mangledTypeName(PinNoteIntent.self))
        XCTAssertEqual(try SystemSurfaceIntents.listed(in: metadata(["B": start, "A": pin])), ["A", "B"])
        XCTAssertThrowsError(try SystemSurfaceIntents.listed(in: metadata(["Start": start, "Gone": "10yap_helper10GoneIntentV"]))) {
            XCTAssertEqual("\($0)", "no such type in this app: Gone")
        }
        XCTAssertThrowsError(try SystemSurfaceIntents.listed(in: metadata([:])))
        XCTAssertThrowsError(try SystemSurfaceIntents.listed(in: Data("{".utf8)))
    }

    /// What the updater asks of a staged app, with an extension in it: whole it passes, also when it
    /// was copied like an update, and with the extension touched or unsigned it does not.
    func testAnUpdateWithTheExtensionIsVerified() throws {
        func run(_ tool: String, _ arguments: String...) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        func bundle(_ url: URL, _ id: String, _ name: String, _ type: String) throws {
            try files.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try files.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: url.appendingPathComponent("Contents/MacOS/\(name)"))
            let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleExecutable": name, "CFBundlePackageType": type]
            try info.write(to: url.appendingPathComponent("Contents/Info.plist"))
        }
        let app = tmp.appendingPathComponent("Yap.app"), nested = app.appendingPathComponent("Contents/PlugIns/YapQuickLook.appex")
        try bundle(app, "com.yap-dictate.app", "Yap", "APPL")
        try bundle(nested, "com.yap-dictate.app.quicklook", "YapQuickLook", "XPC!")
        let entitlements = repository.appendingPathComponent("native/Resources/YapQuickLook.entitlements").path
        XCTAssertEqual(try run("/usr/bin/codesign", "--force", "--sign", "-", "--entitlements", entitlements, nested.path), 0)
        XCTAssertEqual(try run("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "com.yap-dictate.app", app.path), 0)
        let staged = tmp.appendingPathComponent(".Yap-update-1.app"), requirement = "identifier \"com.yap-dictate.app\""
        XCTAssertEqual(try run("/usr/bin/ditto", "--noqtn", app.path, staged.path), 0)
        XCTAssertNoThrow(try Updater.verifySignature(of: staged, requirement: requirement))
        XCTAssertEqual(try run("/usr/bin/codesign", "--verify", "--deep", "--strict", staged.path), 0)
        let plist = staged.appendingPathComponent("Contents/PlugIns/YapQuickLook.appex/Contents/Info.plist")
        try (["CFBundleIdentifier": "com.yap-dictate.app.quicklook", "CFBundleExecutable": "YapQuickLook"] as NSDictionary).write(to: plist)
        XCTAssertThrowsError(try Updater.verifySignature(of: staged, requirement: requirement))
    }

    /// Not a title, a word or a path, whatever goes wrong.
    func testNothingOfAMeetingIsLogged() throws {
        for name in ["MeetingsFolder", "MeetingSpotlight", "MeetingSurfaces", "MeetingSurfaceLibrary", "SystemSurface",
                     "SystemSurfaceIntents", "SystemSurfacePack"] {
            let source = try text("native/Sources/yap-helper/SystemSurface/\(name).swift")
            for line in source.split(separator: "\n") where line.contains("Log.") || line.contains("print(") || line.contains("NSLog") {
                XCTAssertFalse(line.replacingOccurrences(of: "\\(errno)", with: "").contains("\\("), String(line))
            }
        }
    }
}
