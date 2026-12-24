import XCTest
@testable import YapCore

/// What the app does with `YapSpotlightIndexPolicy`: what it hands over, how it is written, and where
/// a link leads.
final class YapSpotlightTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_766_000_000)
    private let meetingID = UUID()

    // MARK: - The Index

    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private actor Index: YapSpotlightIndex {
        private(set) var items: [String: YapSpotlightItem] = [:]
        private(set) var calls: [String] = []
        private var failures: Set<String> = []
        /// Does not say whether it emptied itself, and has not.
        private var isSilent = false
        func fallSilent(_ silent: Bool) { isSilent = silent }
        private var gate: CheckedContinuation<Void, Never>?
        private var isHeld = false
        private var beforeAdding: (@Sendable () -> Void)?

        func fail(_ call: String, _ fails: Bool) { if fails { failures.insert(call) } else { failures.remove(call) } }
        func holdNextAdd() { isHeld = true }
        private var isClearingHeld = false
        func holdNextClearing() { isClearingHeld = true }
        func whenAdding(_ body: @escaping @Sendable () -> Void) { beforeAdding = body }
        var isWaiting: Bool { gate != nil }
        func letGo() {
            gate?.resume()
            gate = nil
        }
        /// Left there by an earlier run.
        func leave(_ item: YapSpotlightItem) { items[item.uniqueIdentifier] = item }

        private func note(_ call: String) throws {
            calls.append(call)
            if failures.contains(call) { throw CocoaError(.fileWriteUnknown) }
        }

        func add(_ added: [YapSpotlightItem]) async throws {
            try note("add")
            beforeAdding?()
            if isHeld {
                isHeld = false
                await withCheckedContinuation { gate = $0 }
            }
            for item in added { items[item.uniqueIdentifier] = item }
        }

        func remove(_ identifiers: [String]) async throws {
            try note("remove")
            identifiers.forEach { items[$0] = nil }
        }

        func removeAll() async throws {
            try note("removeAll")
            if isClearingHeld {
                isClearingHeld = false
                await withCheckedContinuation { gate = $0 }
            }
            if isSilent { throw YapSpotlightNoAnswer() }
            items = [:]
        }
    }

    private func content(_ titles: [UUID: String]) -> YapSpotlightContent {
        YapSpotlightContent(meetings: titles.map { YapSpotlightMeeting(id: $0, title: $1, startedAt: now) })
    }

    private func settle(_ condition: () async -> Bool, line: UInt = #line) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("it never was", line: line)
    }

    func testOnlyWhatChangedIsWritten() async {
        let index = Index(), indexer = YapSpotlightIndexer(index: index) { false }
        let other = UUID()
        await index.leave(YapSpotlightIndexPolicy.directive(
            meetings: [.init(id: UUID(), title: "Deleted since", startedAt: now)],
            isPrivacyLocked: false, isVaultLocked: false, spotlightIndexingEnabled: true
        ).items[0])
        await indexer.update(content([meetingID: "Design Review", other: "Standup"]))
        var titles = await index.items.values.map(\.title).sorted()
        XCTAssertEqual(titles, ["Design Review", "Standup"], "an earlier run's are gone")
        var calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "add"])

        await indexer.update(content([meetingID: "Design Review", other: "Standup"]))
        calls = await index.calls
        XCTAssertEqual(calls.count, 2, "nothing is different")
        await indexer.update(content([meetingID: "Beta Review"]))
        titles = await index.items.values.map(\.title)
        XCTAssertEqual(titles, ["Beta Review"])
        calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "add", "remove", "add"])
    }

    func testPrivacyLockEmptiesTheIndexAndKeepsItEmpty() async {
        let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index) { lock.isOn }
        await indexer.update(content([meetingID: "Design Review"]))
        lock.isOn = true
        await indexer.purge()
        var items = await index.items
        XCTAssertTrue(items.isEmpty)
        await indexer.update(content([meetingID: "Design Review"]))
        items = await index.items
        XCTAssertTrue(items.isEmpty)
        let calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "add", "remove", "removeAll"])

        lock.isOn = false
        await indexer.update(content([meetingID: "Design Review"]))
        items = await index.items
        XCTAssertEqual(items.count, 1)

        // Nobody said that the lock is on: the next change finds out.
        lock.isOn = true
        await indexer.update(content([meetingID: "Beta Review"]))
        items = await index.items
        XCTAssertTrue(items.isEmpty)
    }

    func testALockAtLaunchClearsWhatAnEarlierRunLeft() async {
        let index = Index(), indexer = YapSpotlightIndexer(index: index) { true }
        await index.leave(YapSpotlightIndexPolicy.directive(
            meetings: [.init(id: meetingID, title: "Left", startedAt: now)],
            isPrivacyLocked: false, isVaultLocked: false, spotlightIndexingEnabled: true
        ).items[0])
        await indexer.purge()
        let items = await index.items
        XCTAssertTrue(items.isEmpty)
    }

    /// The lock comes on while entries are on their way: before they arrive, and right behind them.
    func testALockInTheMiddleOfAWriteLeavesNothing() async {
        let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index) { lock.isOn }
        await index.holdNextAdd()
        let words = content([meetingID: "Design Review"])
        let writing = Task { await indexer.update(words) }
        await settle { await index.isWaiting }
        lock.isOn = true
        await indexer.purge()
        let calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "add", "remove", "removeAll"], "it does not wait for what is under way")
        await index.letGo()
        await writing.value
        let items = await index.items
        XCTAssertTrue(items.isEmpty, "what came through late is taken out again")

        // Many: the lock is asked before each batch, and not only at the start.
        let many = Index(), other = Lock(), second = YapSpotlightIndexer(index: many) { other.isOn }
        await many.whenAdding { other.isOn = true }
        await second.update(content(Dictionary(uniqueKeysWithValues: (0..<250).map { (UUID(), "Meeting \($0)") })))
        let added = await many.calls.filter { $0 == "add" }.count
        XCTAssertEqual(added, 1)
        let left = await many.items
        XCTAssertTrue(left.isEmpty)
    }

    func testAnIndexThatCannotBeEmptiedIsTriedAgain() async {
        let index = Index(), lock = Lock()
        let indexer = YapSpotlightIndexer(index: index, retryDelay: 0.02) { lock.isOn }
        await indexer.update(content([meetingID: "Design Review"]))
        lock.isOn = true
        await index.fail("removeAll", true)
        await index.fail("remove", true)
        await indexer.purge()
        var items = await index.items
        XCTAssertEqual(items.count, 1)
        await index.fail("removeAll", false)
        await index.fail("remove", false)
        await settle { await index.items.isEmpty }

        // A write that failed: from the start, by itself.
        lock.isOn = false
        await index.fail("add", true)
        await indexer.update(content([meetingID: "Beta Review"]))
        items = await index.items
        XCTAssertTrue(items.isEmpty)
        await index.fail("add", false)
        await settle { await index.items.count == 1 }
    }

    /// As the iOS 27.3 Simulator has it. Without a lock that keeps nothing out of Search, and with one
    /// what Yap put there goes by name, and nothing is added until Spotlight has said that it is empty.
    func testASpotlightThatDoesNotAnswerStopsNothingAndUnlocksNothing() async {
        let index = Index(), lock = Lock()
        let indexer = YapSpotlightIndexer(index: index, retryDelay: 0.02) { lock.isOn }
        await index.fallSilent(true)
        await indexer.update(content([meetingID: "Design Review"]))
        var items = await index.items
        XCTAssertEqual(items.count, 1)

        lock.isOn = true
        await indexer.purge()
        items = await index.items
        XCTAssertTrue(items.isEmpty)
        let tries = await index.calls.count
        await settle { await index.calls.count > tries + 1 }
        await indexer.update(content([meetingID: "Design Review"]))
        items = await index.items
        XCTAssertTrue(items.isEmpty)
        await index.fallSilent(false)
        lock.isOn = false
        await indexer.update(content([meetingID: "Design Review"]))
        await settle { await index.items.count == 1 }
    }

    private var left: YapSpotlightItem {
        YapSpotlightIndexPolicy.directive(
            meetings: [.init(id: UUID(), title: "Left", startedAt: now)],
            isPrivacyLocked: false, isVaultLocked: false, spotlightIndexingEnabled: true
        ).items[0]
    }

    /// With the lock off and nothing to add, a Spotlight that does not answer is let be. That it is
    /// empty has not been said, and once the lock is on it is asked until it says so.
    func testAnIndexThatNeverSaidItIsEmptyIsClearedWhenTheLockComesOn() async {
        for isFoundOut in [false, true] {
            let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index) { lock.isOn }
            await index.leave(left)
            await index.fallSilent(true)
            await indexer.update(YapSpotlightContent())
            var items = await index.items
            XCTAssertEqual(items.count, 1)
            await index.fallSilent(false)
            lock.isOn = true
            // Told of the lock, or finding it on with the next change.
            if isFoundOut { await indexer.update(YapSpotlightContent()) } else { await indexer.purge() }
            items = await index.items
            XCTAssertTrue(items.isEmpty)
            // Now it has said so: asked once, and not each time Yap comes forward.
            await indexer.purge()
            var calls = await index.calls
            XCTAssertEqual(calls, ["removeAll", "removeAll"], "and never for no names at all")
            // Unless there is reason to think that it is not.
            await index.leave(left)
            await indexer.purge(again: true)
            items = await index.items
            XCTAssertTrue(items.isEmpty)
            calls = await index.calls
            XCTAssertEqual(calls.count, 3)
        }
    }

    /// Something was added and taken out by name since: what is in there is not known to be nothing.
    func testAnIndexThatWasWrittenToIsNoLongerConfirmedEmpty() async {
        let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index) { lock.isOn }
        await indexer.update(content([meetingID: "Design Review"]))
        await indexer.update(YapSpotlightContent())
        lock.isOn = true
        await indexer.purge()
        let calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "add", "remove", "removeAll"])
    }

    /// The lock comes on while the first clearing is under way: the second does not wait behind a
    /// removal of nothing.
    func testALockDuringTheFirstClearingGoesStraightToClearing() async {
        let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index) { lock.isOn }
        await index.holdNextClearing()
        let words = content([meetingID: "Design Review"])
        let writing = Task { await indexer.update(words) }
        await settle { await index.isWaiting }
        lock.isOn = true
        await indexer.purge()
        var calls = await index.calls
        XCTAssertEqual(calls, ["removeAll", "removeAll"])
        await index.letGo()
        await writing.value
        calls = await index.calls
        XCTAssertFalse(calls.contains("add"))
        XCTAssertFalse(calls.contains("remove"))
    }

    func testANewTryTakesThePlaceOfTheOneThatWaits() async {
        let index = Index(), lock = Lock(), indexer = YapSpotlightIndexer(index: index, retryDelay: 600) { lock.isOn }
        await index.fail("removeAll", true)
        await indexer.update(content([meetingID: "Design Review"]))
        var waits = await indexer.isRetryPending
        XCTAssertTrue(waits)
        await index.fail("removeAll", false)
        lock.isOn = true
        await indexer.purge()
        waits = await indexer.isRetryPending
        XCTAssertFalse(waits)
    }

    // MARK: - What Is Handed Over

    func testTheContentIsWhatWasRecordedHereAndIsNoSecret() throws {
        let recording = UUID(), ambient = YapTranscriptTurn(speaker: "Leo", text: "I lost my job", timestamp: now - 90_000)
        let turns = [
            YapTranscriptTurn(speaker: "Maya", text: "The beta ships in March", timestamp: now + 5, source: .meeting, sessionId: meetingID),
            YapTranscriptTurn(speaker: "Speaker 2", text: "Agreed", timestamp: now + 9, source: .meeting, sessionId: meetingID),
            ambient,
        ]
        let sessions = [
            YapMeetingSession(id: meetingID, title: "Design Review", startedAt: now, endedAt: now + 600),
            YapMeetingSession(id: recording, title: "Now", startedAt: now + 1_000),
        ]
        let vibes = YapLocalVibesBuilder.snapshot(mac: nil, turns: turns, dictations: [], sessions: sessions, privacyLockEnabled: false, now: now + 2_000).meetings
        func entries(locked: Bool) -> [YapMeetingLibraryEntry] {
            YapMeetingLibrary.entries(
                sessions: sessions, vibes: vibes, turns: turns, recordingMeeting: recording, privacyLockEnabled: locked, now: now + 2_000)
        }
        XCTAssertTrue(entries(locked: false).contains(where: \.isAmbient))
        func photo(_ kind: YapVisualMomentKind, _ text: String?, locked: Bool = false) -> YapVisualMoment {
            YapVisualMoment(
                capturedAt: now + 60, kind: kind, meetingId: meetingID, ocrText: text,
                protection: locked ? YapVisualProtection(isLocked: true) : nil)
        }
        let content = YapSpotlightContent(
            entries: entries(locked: false),
            bookmarks: [
                YapMomentBookmark(timestamp: now + 125, source: .meeting, sessionId: meetingID, offsetSeconds: 125),
                YapMomentBookmark(timestamp: now - 90_000, source: .ambient, offsetSeconds: 5),
            ],
            visualMoments: [
                photo(.whiteboard, "Launch plan"), photo(.whiteboard, nil), photo(.ambientPhoto, "A letter"),
                photo(.slide, "Salaries", locked: true),
            ]
        )
        XCTAssertEqual(content.meetings.map(\.title), ["Design Review"], "not one being recorded, nor what Ambient heard")
        XCTAssertEqual(content.meetings.first?.participants, ["Maya"])
        XCTAssertEqual(content.moments.map(\.offsetSeconds), [125])
        XCTAssertEqual(content.whiteboards.map(\.caption), ["Launch plan"])

        let items = YapSpotlightIndexPolicy.directive(
            meetings: content.meetings, moments: content.moments, whiteboards: content.whiteboards,
            isPrivacyLocked: false, isVaultLocked: false, spotlightIndexingEnabled: true
        ).items
        XCTAssertEqual(items.count, 3)
        let said = items.map { "\($0.title) \($0.contentDescription) \($0.keywords)" }.joined()
        for words in ["lost my job", "Leo", "Salaries", "A letter"] { XCTAssertFalse(said.contains(words), words) }
        for item in items {
            let link = try XCTUnwrap(YapSpotlightLink.url(forItemIdentifier: item.uniqueIdentifier))
            XCTAssertEqual(YapSpotlightLink.destination(for: link)?.meetingID, meetingID)
        }
    }

    // MARK: - Links to a Moment

    func testAMomentsLinkIsReadBackAndNothingElseIs() throws {
        let id = UUID(), link = YapSpotlightLink.moment(id)
        XCTAssertEqual(link.absoluteString, "yap://moment/\(id.uuidString.lowercased())")
        XCTAssertEqual(YapSpotlightLink.momentID(for: link), id)
        XCTAssertNil(YapSpotlightLink.destination(for: link))
        for bad in [
            "yap://moment", "yap://moment/", "yap://moment/x", "yap://moment/\(id)?t=1", "yap://moment/\(id)/", "yap://moment/\(id)#a",
            "yap://moment//\(id)", "yap://meeting/\(id)", "https://moment/\(id)", "yap://user@moment/\(id)",
        ] {
            XCTAssertNil(YapSpotlightLink.momentID(for: try XCTUnwrap(URL(string: bad))), bad)
        }
    }

    func testAMomentIsFoundWhereverItIs() throws {
        let first = YapTranscriptTurn(speaker: "Maya", text: "Book the restaurant", timestamp: now)
        let second = YapTranscriptTurn(speaker: "You", text: "I will do it tonight", timestamp: now + 20)
        let photo = YapVisualMoment(capturedAt: now + 86_400, kind: .ambientPhoto)
        let inMeeting = YapMomentBookmark(timestamp: now + 40, source: .meeting, sessionId: meetingID, offsetSeconds: 42.7)
        let heard = YapMomentBookmark(timestamp: now + 10, source: .ambient)
        let alone = YapMomentBookmark(timestamp: now - 400_000, source: .ambient)
        let marks = [inMeeting, heard, alone]
        var timeline = YapAmbientTimelineSnapshot()
        timeline.update(days: YapAmbientTimeline.days(turns: [first, second], bookmarks: marks, visualMoments: [photo]))
        func place(_ id: UUID, meetings: Set<UUID>? = nil) -> YapSpotlightMomentPlace? {
            YapSpotlightMomentPlace(of: id, bookmarks: marks, meetings: meetings ?? [meetingID], timeline: timeline)
        }
        let day = YapVibesDates.dayKey(for: now, calendar: .current)
        let episode = YapSpotlightMomentPlace.ambient(day: day, itemID: "episode-" + first.id.uuidString.lowercased())
        for id in [first.id, second.id, heard.id] { XCTAssertEqual(place(id), episode) }
        XCTAssertEqual(place(photo.id), .photo(photo.id))
        XCTAssertEqual(
            place(alone.id),
            .ambient(day: YapVibesDates.dayKey(for: alone.timestamp, calendar: .current), itemID: "mark-" + alone.id.uuidString))
        XCTAssertEqual(place(inMeeting.id), .meeting(.init(meetingID: meetingID, seconds: 42)))
        XCTAssertNil(place(inMeeting.id, meetings: []), "its meeting was deleted")
        XCTAssertNil(place(UUID()))
    }

    // MARK: - The App

    private let ios: URL = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }

    private func body(_ start: String, in path: String) throws -> String {
        let text = try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
        let rest = text[try XCTUnwrap(text.range(of: start), start).upperBound...]
        return String(rest.prefix(upTo: try XCTUnwrap(rest.range(of: "\n    }\n"), start).lowerBound))
    }

    func testLinksLeadToTheMeetingAndTheMoment() throws {
        let bridge = "Yap/Services/YapDictationBridge.swift"
        let links = try body("func handleIncomingURL(_ url: URL) {", in: bridge)
        XCTAssertTrue(links.contains("if let place = YapSpotlightLink.destination(for: url) {\n                open(place)"))
        XCTAssertTrue(links.contains("case \"moment\":\n            openMoment(YapSpotlightLink.momentID(for: url))"))
        let open = try body("func open(_ place: YapSpotlightLink.Destination) {", in: bridge)
        XCTAssertTrue(open.contains("route: .meeting(YapMeetingLibrary.localID(place.meetingID))"))
        // Under Privacy Lock no meeting's page is opened, nor the one being recorded, and no moment.
        let locked = try XCTUnwrap(open.range(of: """
                    guard !isPrivacyLockOnOrUnknown else {
                        linkedPlace = nil
                        showMeetingsTab(.meetings)
                        return
                    }
            """))
        for page in ["activeMeeting", "route: .live", "route: .meeting("] {
            XCTAssertLessThan(locked.upperBound, try XCTUnwrap(open.range(of: page), page).lowerBound)
        }
        XCTAssertTrue(try body("private func openMoment(_ id: UUID?) {", in: bridge).contains("isPrivacyLockOnOrUnknown ? nil"))
        XCTAssertTrue(try body("var isPrivacyLockOnOrUnknown: Bool {", in: bridge)
            .contains("settings.privacyLockEnabled || store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown"))
        XCTAssertTrue(try body("private func goToLinkedPlace(", in: "Yap/Views/MeetingDetailView.swift").contains("playback.seek(to:"))
        // The strip over the rail has none of the rows' ids, or the page would scroll to the strip.
        let rows = try String(contentsOf: ios.appendingPathComponent("Yap/Views/AmbientTimelineRows.swift"), encoding: .utf8)
        XCTAssertFalse(rows.contains("ForEach(items) {"))
        let app = try String(contentsOf: ios.appendingPathComponent("Yap/YapApp.swift"), encoding: .utf8)
        // An entry that is still there under the lock opens nothing, whatever it is of.
        let tap = app[try XCTUnwrap(app.range(of: ".onContinueUserActivity(CSSearchableItemActionType)")).upperBound...]
        let gate = try XCTUnwrap(tap.range(of: """
                                guard !model.isPrivacyLockOnOrUnknown else {
                                    return YapSpotlightService.shared.setPrivacyLocked(true)
                                }
            """))
        XCTAssertLessThan(gate.upperBound, try XCTUnwrap(tap.range(of: "handleIncomingURL(")).lowerBound)
    }

    func testTheLockReachesSpotlightInTheSameTurn() throws {
        XCTAssertTrue(try body("private func applyPrivacyLockEffects(", in: "Yap/Services/YapDictationBridge.swift")
            .contains("YapSpotlightService.shared.setPrivacyLocked(settings.privacyLockEnabled)"))
        let service = "Yap/Services/YapSpotlightService.swift"
        XCTAssertTrue(try body("func setPrivacyLocked(_ isLocked: Bool) {", in: service).contains("if isLocked { purge(again: true) }"))
        XCTAssertTrue(try body("func attach(to app: YapAppModel) {", in: service).contains("if lock.isLocked { purge() }"))
        let text = try String(contentsOf: ios.appendingPathComponent(service), encoding: .utf8)
        XCTAssertTrue(text.contains("private let lock = YapPrivacyLockState()"))
        XCTAssertFalse(text.contains("yapLog"))
    }

    /// What Spotlight, the voices and Sync History go by.
    func testTheLockIsOnWhenEitherSaysSoOrThereIsNoTelling() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-lock-\(UUID())")
        let suite = "yap-lock-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let lock = YapPrivacyLockState()
        XCTAssertTrue(lock.isLocked)
        lock.set(false)
        XCTAssertTrue(lock.isLocked, "there is nothing to read yet")
        lock.attach(store)
        XCTAssertFalse(lock.isLocked, "a new install")
        lock.set(true)
        XCTAssertTrue(lock.isLocked, "not saved yet")
        lock.set(false)

        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertTrue(lock.isLocked, "saved, and nobody has said so here")
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(YapPrivacyLockState(store: store, isLocked: false).isLocked)
        try Data("{".utf8).write(to: folder.appendingPathComponent("yap.shared.settings.v1.json"))
        XCTAssertTrue(lock.isLocked, "there is no telling")
    }

    /// CoreSpotlight is the app's alone: in one file of its, and in no extension nor in what they link.
    func testNoExtensionHasSpotlight() throws {
        for folder in ["Shared", "YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "YapCore/Sources"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path))
            for case let name as String in files where name.hasSuffix(".swift") {
                let text = try String(contentsOf: ios.appendingPathComponent("\(folder)/\(name)"), encoding: .utf8)
                XCTAssertFalse(text.contains("import CoreSpotlight"), name)
            }
        }
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertEqual(project.components(separatedBy: "/* YapSpotlightService.swift in Sources */,").count, 2, "one target")
        let entry = try XCTUnwrap(project.range(of: "/* YapSpotlightService.swift in Sources */,"))
        let list = project[..<entry.lowerBound]
        let phase = try XCTUnwrap(list.range(of: "isa = PBXSourcesBuildPhase;", options: .backwards))
        XCTAssertTrue(project[phase.upperBound...].prefix(60_000).contains("/* YapApp.swift in Sources */"))
        XCTAssertFalse(list[phase.upperBound...].contains("End PBXSourcesBuildPhase"))
    }
}
