import Foundation
import XCTest

@testable import yap_helper

final class HookV2Tests: XCTestCase {
    private var root: URL!
    private var keys: InMemoryHookKeyProvider!
    private var store: HookStore!
    private var history: HookRunHistory!
    private var engines: [HookEngine] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-hook-v2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        keys = InMemoryHookKeyProvider()
        store = HookStore(url: root.appendingPathComponent("config/hooks.json"), keyProvider: keys)
        history = HookRunHistory(url: root.appendingPathComponent("hooks-history.jsonl"))
    }

    override func tearDownWithError() throws {
        for engine in engines {
            engine.waitUntilIdle(timeout: 5)
            engine.stop()
        }
        engines = []
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: Helpers

    private func install(_ hooks: [EventHook], approve: Bool = true) throws {
        try store.mutate { doc in doc.hooks.append(contentsOf: hooks) }
        if approve { for h in hooks { try store.approve(id: h.id) } }
    }

    private func makeEngine(
        historyEnabled: Bool = true, configure: (HookEngine) -> Void = { _ in }
    ) -> HookEngine {
        let engine = HookEngine(
            store: store, history: history, yapBinaryPath: "/usr/bin/true", configDirectory: root,
            watchFilesystem: false, callbackQueue: DispatchQueue(label: "hook-v2-tests-callback"))
        configure(engine)
        engine.start(hooksEnabled: true, historyEnabled: historyEnabled)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        engines.append(engine)
        return engine
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func alertEvent(label: String = "Door knock", key: String? = nil) -> HookEvent {
        var alert = AmbientAlertEvent(
            kind: .roomSound, symbol: "door.left.hand.closed", title: label, detail: "", at: Date(), confidence: 0.9)
        alert.label = label
        var event = HookEvent.ambientAlert(alert)
        if let key { event.coalesceKey = key }
        return event
    }

    private func sampleLoop(
        id: String = "loop-1", text: String = "Send this to Priya", completed: Bool = false,
        lines: [AmbientOpenLoop.ContextLine]? = nil, title: String = "Q4 planning"
    ) -> AmbientOpenLoop {
        AmbientOpenLoop(
            id: id, text: text, withSpeaker: "Priya", sessionId: "session-1", sessionTitle: title,
            timestampSeconds: 30, createdAt: "2026-12-09T10:00:00Z", completed: completed,
            contextLines: lines ?? [
                .init(speaker: "Priya", text: "Can you share the Q4 benchmark deck?", isMatch: false),
                .init(speaker: "You", text: "I'll send this to Priya after.", isMatch: true),
            ])
    }

    /// Collects action callbacks from the engine's callback queue.
    private final class ActionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func wire(_ engine: HookEngine, into log: ActionLog) {
        engine.onNotify = { n, o in log.add("notify:\(o.hookId):\(n.title)|\(n.body)|\(n.actions.count)") }
        engine.onHUD = { h, _ in log.add("hud:\(h.title)") }
        engine.onSpeak = { text, _ in log.add("speak:\(text)") }
        engine.onAnnotateOpenLoop = { id, summary, _ in log.add("annotate:\(id):\(summary)") }
        engine.onOpenURL = { url, _ in log.add("open:\(url.absoluteString)") }
    }

    private func waitForCallbacks(_ engine: HookEngine) {
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        // Callbacks are hopped onto the callback queue after the run finishes.
        Thread.sleep(forTimeInterval: 0.2)
    }

    // MARK: HookResponse parsing

    func testResponseParsesTheLastYapLineOnly() throws {
        let stdout = """
            starting…
            {"yap": 1, "hud": {"title": "first"}}
            {"not": "yap"}
            {"yap": 1, "notify": {"title": "Done", "body": "Summary ready"}, "speak": "All set"}
            trailing log line
            """
        let r = try XCTUnwrap(HookResponse.parse(stdout: stdout))
        XCTAssertEqual(r.notify?.title, "Done")
        XCTAssertEqual(r.notify?.body, "Summary ready")
        XCTAssertEqual(r.speak, "All set")
        XCTAssertNil(r.hud, "only the last yap line counts")
        XCTAssertEqual(r.kinds, [.notify, .speak])

        XCTAssertNil(HookResponse.parse(stdout: #"{"yap": 2, "speak": "hi"}"#))
        XCTAssertNil(HookResponse.parse(stdout: #"{"yap": true, "speak": "hi"}"#))
        XCTAssertNil(HookResponse.parse(stdout: #"{"yap": 1}"#), "nothing usable")
        XCTAssertNil(HookResponse.parse(stdout: "plain text"))
    }

    func testResponseFieldsAreCappedAndStrippedOfControlCharacters() throws {
        let long = String(repeating: "a", count: 500)
        let json = #"{"yap": 1, "notify": {"title": "Hi\u0007 there‮", "body": "\#(long)"}, "speak": "line one\nline two\u0000"}"#
        let r = try XCTUnwrap(HookResponse.parse(stdout: json))
        XCTAssertEqual(r.notify?.title, "Hi there")
        XCTAssertEqual(r.notify?.body.count, HookResponse.maxFieldLength)
        XCTAssertEqual(r.speak, "line one line two")
        XCTAssertNil(HookResponse.sanitize("\u{0001}\u{0002}   "), "nothing left after stripping")
    }

    func testURLAllowlist() {
        for ok in [
            "https://example.com/doc", "obsidian://open?vault=Work&file=Q4", "things:///add?title=Deck",
            "raycast://extensions/foo", "shortcuts://run-shortcut?name=Log", "x-yap://loops",
        ] {
            XCTAssertNotNil(HookResponse.allowedURL(ok), ok)
        }
        for bad in [
            "file:///etc/passwd", "javascript:alert(1)", "http://example.com", "https://", "ssh://host",
            "https://user:pass@example.com", "https://exa mple.com", "vnc://host", "",
            "https://example.com/\u{202E}gpj.exe",
        ] {
            XCTAssertNil(HookResponse.allowedURL(bad), bad)
        }
        let json = #"{"yap": 1, "open": "file:///Applications/Calculator.app"}"#
        XCTAssertNil(HookResponse.parse(stdout: json), "a rejected URL leaves nothing to do")
    }

    func testNotifyActionsAndHUDClamping() throws {
        let json = """
            {"yap": 1, "notify": {"title": "T", "body": "B", "actions": [\
            {"label": "Copy", "copy": "text"}, {"label": "Open", "open": "https://a.example"},\
            {"label": "Bad", "open": "javascript:x"}, {"label": "", "copy": "x"},\
            {"label": "Three", "copy": "3"}, {"label": "Four", "open": "things:///show"},\
            {"label": "Five", "copy": "5"}]},\
            "hud": {"title": "Quick", "seconds": 0.1}}
            """
        let r = try XCTUnwrap(HookResponse.parse(stdout: json))
        let actions = try XCTUnwrap(r.notify?.actions)
        XCTAssertEqual(actions.map(\.label), ["Copy", "Open", "Three", "Four"], "invalid dropped, capped at 4")
        XCTAssertEqual(actions[1].open?.absoluteString, "https://a.example")
        XCTAssertEqual(r.hud?.seconds, 1)
        let long = try XCTUnwrap(HookResponse.parse(stdout: #"{"yap": 1, "hud": {"title": "x", "seconds": 99}}"#))
        XCTAssertEqual(long.hud?.seconds, 10)
        let restricted = r.restricted(to: [.hud])
        XCTAssertNil(restricted.notify)
        XCTAssertEqual(restricted.kinds, [.hud])
    }

    // MARK: Seal covers actions and ambient text

    func testSealCoversActionsAmbientTextAndCooldown() throws {
        try install([EventHook(id: "act", events: [.ambientAlert], command: "true", actions: [.notify])])
        func status() throws -> HookApprovalStatus {
            store.approvalStatus(for: try XCTUnwrap(store.load().document.hooks.first))
        }
        XCTAssertEqual(try status(), .approved)

        try store.mutate { $0.hooks[0].actions = [.notify, .speak] }
        XCTAssertEqual(try status(), .invalidSeal, "an approved hook can never add an action")
        try store.mutate { $0.hooks[0].actions = [.notify] }
        XCTAssertEqual(try status(), .approved)

        try store.mutate { $0.hooks[0].allowAmbientText = true }
        XCTAssertEqual(try status(), .invalidSeal, "ambient text is a new permission")
        try store.mutate { $0.hooks[0].allowAmbientText = false }
        XCTAssertEqual(try status(), .approved)

        try store.mutate { $0.hooks[0].cooldownSeconds = 1 }
        XCTAssertEqual(try status(), .invalidSeal)
        try store.mutate { $0.hooks[0].cooldownSeconds = nil }

        try store.mutate { $0.hooks[0].filter = HookFilter(hours: HookHourRange(from: 9, to: 17)) }
        XCTAssertEqual(try status(), .invalidSeal, "typed filters are sealed too")
    }

    func testSealsFromBeforeV2StayValid() throws {
        let hook = EventHook(id: "old", events: [.meetingFinalized], command: "true", filter: HookFilter(minWordCount: 5))
        let json = String(decoding: try store.canonicalSigningData(for: hook), as: UTF8.self)
        for key in ["actions", "allowAmbientText", "cooldownSeconds", "kinds", "hours", "sources", "speakers"] {
            XCTAssertFalse(json.contains("\"\(key)\""), "\(key) must be omitted when unset: \(json)")
        }
    }

    func testUnknownActionMakesTheEntryInvalid() throws {
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = """
            {"schemaVersion": 1, "enabled": true, "hooks": [
              {"id": "ok", "events": ["ambient.alert"], "command": "true", "actions": ["notify"]},
              {"id": "bad", "events": ["ambient.alert"], "command": "true", "actions": ["notify", "shell"]},
              {"id": "badhours", "events": ["ambient.alert"], "command": "true", "filter": {"hours": {"from": 25, "to": 3}}}
            ]}
            """
        try Data(text.utf8).write(to: store.url)
        chmod(store.url.path, 0o600)
        let loaded = store.load()
        XCTAssertEqual(loaded.document.hooks.map(\.id), ["ok"])
        XCTAssertEqual(loaded.invalidEntryCount, 2)
    }

    // MARK: Filters

    func testTypedFilters() {
        let kinds = HookFilter(kinds: ["room_sound"])
        XCTAssertTrue(HookEngine.filterMatches(kinds, context: HookFilterContext(kinds: ["room_sound", "Door knock"])))
        XCTAssertTrue(HookEngine.filterMatches(HookFilter(kinds: ["door knock"]), context: HookFilterContext(kinds: ["room_sound", "Door knock"])))
        XCTAssertFalse(HookEngine.filterMatches(kinds, context: HookFilterContext(kinds: ["name_call"])))
        XCTAssertTrue(HookEngine.filterMatches(kinds, context: HookFilterContext()), "no kind dimension: ignored")

        let speakers = HookFilter(speakers: ["Priya"])
        XCTAssertTrue(HookEngine.filterMatches(speakers, context: HookFilterContext(speakers: ["priya"])))
        XCTAssertTrue(HookEngine.filterMatches(speakers, context: HookFilterContext(speakers: ["Priya ?"])))
        XCTAssertFalse(HookEngine.filterMatches(speakers, context: HookFilterContext(speakers: ["Bishal"])))
        XCTAssertFalse(HookEngine.filterMatches(speakers, context: HookFilterContext(speakers: [])), "speaker unknown")

        let confident = HookFilter(minConfidence: 0.8)
        XCTAssertTrue(HookEngine.filterMatches(confident, context: HookFilterContext(confidence: 0.85)))
        XCTAssertFalse(HookEngine.filterMatches(confident, context: HookFilterContext(confidence: 0.75)))
        XCTAssertTrue(HookEngine.filterMatches(confident, context: HookFilterContext()))

        let sure = HookFilter(includeUnsure: false)
        XCTAssertFalse(HookEngine.filterMatches(sure, context: HookFilterContext(isUnsure: true)))
        XCTAssertTrue(HookEngine.filterMatches(sure, context: HookFilterContext(isUnsure: false)))
        XCTAssertTrue(HookEngine.filterMatches(HookFilter(includeUnsure: true), context: HookFilterContext(isUnsure: true)))

        let sources = HookFilter(sources: ["meeting", "collab"])
        XCTAssertTrue(HookEngine.filterMatches(sources, context: HookFilterContext(source: .collab)))
        XCTAssertFalse(HookEngine.filterMatches(sources, context: HookFilterContext(source: .ambient)))
    }

    func testHourRangesWrapPastMidnight() throws {
        let night = HookFilter(hours: HookHourRange(from: 23, to: 6))
        for hour in [23, 0, 2, 6] {
            XCTAssertTrue(HookEngine.filterMatches(night, context: HookFilterContext(localHour: hour)), "\(hour)")
        }
        for hour in [7, 12, 22] {
            XCTAssertFalse(HookEngine.filterMatches(night, context: HookFilterContext(localHour: hour)), "\(hour)")
        }
        let day = HookHourRange(from: 9, to: 17)
        XCTAssertTrue(day.contains(hour: 9))
        XCTAssertTrue(day.contains(hour: 17))
        XCTAssertFalse(day.contains(hour: 18))
        XCTAssertFalse(day.contains(hour: 8))
        XCTAssertEqual(HookHourRange.parse("23-6"), HookHourRange(from: 23, to: 6))
        XCTAssertNil(HookHourRange.parse("24-6"))
        XCTAssertNil(HookHourRange.parse("night"))
        XCTAssertThrowsError(try JSONDecoder().decode(HookHourRange.self, from: Data(#"{"from": 3, "to": 30}"#.utf8)))
    }

    // MARK: Coalescing and cooldowns

    func testNewerQueuedRunReplacesOlderOneWithTheSameCoalesceKey() throws {
        let log = root.appendingPathComponent("coalesce.log")
        try install([
            EventHook(id: "slow", events: [.ambientAlert], command: "echo \"$YAP_EVENT_ID\" >> '\(log.path)'; sleep 0.4")
        ])
        let engine = makeEngine()
        let first = alertEvent(key: "room_sound:Door knock")
        engine.emit(first)
        Thread.sleep(forTimeInterval: 0.15)  // first is running now
        let burst = (0..<5).map { _ in alertEvent(key: "room_sound:Door knock") }
        burst.forEach(engine.emit)
        let other = alertEvent(label: "Phone ring", key: "room_sound:Phone ring")
        engine.emit(other)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertEqual(lines(log), [first.id, burst.last!.id, other.id])
        XCTAssertNil(store.load().document.hooks.first?.autoDisabledReason)
    }

    func testCooldownDropsNoisyEventsWithoutTrippingTheBreaker() throws {
        let log = root.appendingPathComponent("cooldown.log")
        try install([
            EventHook(
                id: "calm", events: [.ambientAlert], command: "echo \"$YAP_EVENT_ID\" >> '\(log.path)'",
                cooldownSeconds: 60)
        ])
        let engine = makeEngine()
        let knocks = (0..<(HookEngine.rateLimitRuns + 8)).map { _ in alertEvent(key: "room_sound:Door knock") }
        knocks.forEach(engine.emit)
        let ring = alertEvent(label: "Phone ring", key: "room_sound:Phone ring")
        engine.emit(ring)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertEqual(lines(log), [knocks[0].id, ring.id], "one run per key per cooldown")
        let hook = try XCTUnwrap(store.load().document.hooks.first)
        XCTAssertNil(hook.autoDisabledReason, "cooldown drops never reach the circuit breaker")
        XCTAssertEqual(history.recent(limit: 50).count, 2, "cooldown drops are not logged as runs")
    }

    // MARK: Actions

    func testApprovedActionsReachCallbacksAndUnapprovedOnesDoNot() throws {
        let response = root.appendingPathComponent("response.txt")
        try Data(
            ("log line\n" + #"{"yap": 1, "notify": {"title": "Loop", "body": "Created", "actions": [{"label": "Copy", "copy": "x"}]}, "hud": {"title": "nope"}, "speak": "New loop", "annotate": {"contextSummary": "Q4 benchmark deck"}, "open": "https://example.com"}"#
                + "\n").utf8
        ).write(to: response)
        try install([
            EventHook(
                id: "loops", events: [.openLoopChanged], command: "cat '\(response.path)'",
                actions: [.notify, .speak, .annotate])
        ])
        let log = ActionLog()
        let engine = makeEngine { self.wire($0, into: log) }
        engine.emit(.openLoopChanged(loop: sampleLoop(id: "loop-a"), change: .created, source: .meeting, transcriptPath: nil))
        engine.emit(.openLoopChanged(loop: sampleLoop(id: "loop-b"), change: .created, source: .meeting, transcriptPath: nil))
        waitForCallbacks(engine)
        let all = log.all
        XCTAssertEqual(all.filter { $0.hasPrefix("notify:loops:Loop|Created|1") }.count, 2)
        XCTAssertEqual(all.filter { $0.hasPrefix("speak:") }, ["speak:New loop"], "speak is limited to once per 2 min")
        XCTAssertEqual(
            Set(all.filter { $0.hasPrefix("annotate:") }),
            ["annotate:loop-a:Q4 benchmark deck", "annotate:loop-b:Q4 benchmark deck"],
            "annotations target the event's own loop")
        XCTAssertFalse(all.contains { $0.hasPrefix("hud:") || $0.hasPrefix("open:") }, "not approved: \(all)")
        let runs = history.recent(limit: 5)
        XCTAssertEqual(runs.first?.responseActions, ["annotate", "notify", "speak"])
        XCTAssertNil(runs.first?.stdoutSnippet, "open_loop.changed stdout is never stored")
    }

    func testFailedRunsAndUnsupportedEventsNeverAct() throws {
        try install([
            EventHook(
                id: "fails", events: [.ambientAlert],
                command: #"echo '{"yap": 1, "notify": {"title": "x"}}'; exit 2"#, actions: [.notify]),
            EventHook(
                id: "privacy", events: [.privacyForgotten],
                command: #"echo '{"yap": 1, "notify": {"title": "x"}}'"#, actions: [.notify]),
            EventHook(
                id: "analyzed", events: [.dictationAnalyzed],
                command: #"echo '{"yap": 1, "notify": {"title": "mood"}, "speak": "no"}'"#, actions: [.notify, .speak]),
        ])
        let log = ActionLog()
        let engine = makeEngine { self.wire($0, into: log) }
        engine.emit(alertEvent())
        engine.emit(.privacyForgotten(sessionIds: ["s"], loopIds: [], window: "15m"))
        engine.emit(.dictationAnalyzed(
            historyAt: nil, text: "hello", appBundleID: nil, emotion: "happy", emotionScore: 0.9, isYou: true,
            otherSpeaker: nil, sent: false))
        waitForCallbacks(engine)
        XCTAssertEqual(log.all, ["notify:analyzed:mood||0"], "dictation.analyzed supports notify/hud only")
    }

    func testManualTestRunsReportButNeverAct() throws {
        try install(
            [EventHook(
                id: "pending", events: [.ambientAlert], command: #"echo '{"yap": 1, "speak": "hello"}'"#,
                actions: [.speak])], approve: false)
        let log = ActionLog()
        let engine = makeEngine { self.wire($0, into: log) }
        let done = expectation(description: "test run")
        var record: HookRunRecord?
        engine.test(hookId: "pending") { record = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        waitForCallbacks(engine)
        XCTAssertEqual(record?.responseActions, ["speak"])
        XCTAssertNotNil(record?.stdoutSnippet, "test runs keep output for debugging")
        XCTAssertTrue(log.all.isEmpty)
    }

    // MARK: P0 events

    func testAllNewEventsHaveFixturesAndSerialize() throws {
        let hook = EventHook(id: "h", events: HookEventType.allCases, command: "true")
        let expected: [HookEventType: Set<String>] = [
            .openLoopChanged: ["change", "loopId", "text", "sessionId", "sessionTitle", "source", "contextLines"],
            .ambientAlert: ["kind", "label", "confidence", "at"],
            .voiceCommand: ["ruleId", "phrase", "remainingText", "appBundleID", "delivered"],
            .dictationAnalyzed: ["historyAt", "text", "emotion", "emotionScore", "isYou", "wordCount", "localHour", "sent"],
            .privacyForgotten: ["sessionIds", "loopIds", "window", "at"],
        ]
        for (type, keys) in expected {
            let event = HookEngine.makeTestEvent(type: type, meetingId: nil, depth: 1)
            XCTAssertEqual(event.type, type)
            XCTAssertEqual(event.depth, 1)
            let data = HookEnvelope(event: event, hook: hook, isTest: true).encoded()
            XCTAssertLessThanOrEqual(data.count, HookEnvelope.maxBytes + 1)
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(obj["event"] as? String, type.rawValue)
            let payload = try XCTUnwrap(obj["data"] as? [String: Any])
            XCTAssertTrue(keys.isSubset(of: Set(payload.keys)), "\(type.rawValue): \(payload.keys.sorted())")
            XCTAssertTrue(type.isSensitive)
            XCTAssertFalse(type.isMeetingScoped)
        }
        let forgotten = HookEngine.makeTestEvent(type: .privacyForgotten, meetingId: nil)
        XCTAssertEqual(Set(forgotten.data.keys), ["sessionIds", "loopIds", "window", "at"], "no transcript content")
    }

    func testAmbientTextNeedsOptIn() throws {
        let plain = EventHook(id: "plain", events: [.openLoopChanged, .ambientAlert], command: "true")
        var opted = plain
        opted.allowAmbientText = true

        let ambientLoop = HookEvent.openLoopChanged(
            loop: sampleLoop(), change: .created, source: .ambient, transcriptPath: nil)
        XCTAssertNil(HookEnvelope(event: ambientLoop, hook: plain, isTest: false).data["contextLines"])
        XCTAssertNotNil(HookEnvelope(event: ambientLoop, hook: opted, isTest: false).data["contextLines"])
        XCTAssertNotNil(HookEnvelope(event: ambientLoop, hook: plain, isTest: false).data["text"])

        let meetingLoop = HookEvent.openLoopChanged(
            loop: sampleLoop(), change: .completed, source: .meeting, transcriptPath: "/tmp/t.json")
        XCTAssertNotNil(HookEnvelope(event: meetingLoop, hook: plain, isTest: false).data["contextLines"])
        XCTAssertEqual(meetingLoop.coalesceKey, "completed:loop-1")
        XCTAssertEqual(meetingLoop.context.kinds, ["completed"])

        var call = AmbientAlertEvent(
            kind: .nameCall, symbol: "person.wave.2.fill", title: "Priya called your name", detail: "", at: Date())
        call.caller = "Priya"
        call.snippet = "Raj, got a sec?"
        call.sessionId = "session-1"
        let alert = HookEvent.ambientAlert(call)
        XCTAssertEqual(alert.coalesceKey, "name_call:Name call")
        XCTAssertNil(HookEnvelope(event: alert, hook: plain, isTest: false).data["snippet"])
        XCTAssertEqual(HookEnvelope(event: alert, hook: opted, isTest: false).data["snippet"], .string("Raj, got a sec?"))
        XCTAssertEqual(HookEnvelope(event: alert, hook: plain, isTest: false).data["caller"], .string("Priya"))
    }

    func testVoiceCommandAndDictationAnalyzedContexts() {
        let rule = VoiceCommandRule(id: "log-it", phrase: "log that", action: .hook)
        let vc = HookEvent.voiceCommand(rule: rule, remainingText: "ship the beta", appBundleID: "com.apple.Notes", delivered: true)
        XCTAssertTrue(HookEngine.filterMatches(HookFilter(kinds: ["log-it"]), context: vc.context))
        XCTAssertFalse(HookEngine.filterMatches(HookFilter(kinds: ["other"]), context: vc.context))
        XCTAssertFalse(HookEngine.filterMatches(HookFilter(appBundleIDs: ["com.apple.TextEdit"]), context: vc.context))
        XCTAssertFalse(VoiceCommandRule.Action.hook.suppressesTrailingSpace)
        XCTAssertFalse(PostPasteAction(action: .hook).sendsKeys)

        let analyzed = HookEvent.dictationAnalyzed(
            historyAt: nil, text: "hi there", appBundleID: nil, emotion: "happy", emotionScore: 0.91, isYou: false,
            otherSpeaker: "Priya", sent: true)
        XCTAssertEqual(analyzed.data["isYou"], .bool(false))
        XCTAssertEqual(analyzed.data["otherSpeaker"], .string("Priya"))
        XCTAssertEqual(analyzed.data["wordCount"], .int(2))
        XCTAssertTrue(HookEngine.filterMatches(HookFilter(speakers: ["priya"]), context: analyzed.context))
        XCTAssertTrue(HookEngine.filterMatches(HookFilter(sources: ["dictation"]), context: analyzed.context))
    }

    func testDictationAnalyzedFollowsHistorySetting() throws {
        let marker = root.appendingPathComponent("analyzed")
        try install([
            EventHook(id: "strict", events: [.dictationAnalyzed], command: "touch '\(marker.path)-strict'"),
            EventHook(
                id: "opt-in", events: [.dictationAnalyzed], command: "touch '\(marker.path)-optin'",
                allowWhenHistoryOff: true),
        ])
        let engine = makeEngine(historyEnabled: false)
        XCTAssertTrue(engine.wantsEvent(.dictationAnalyzed, historyEnabled: false))
        XCTAssertFalse(engine.wantsEvent(.voiceCommand, historyEnabled: true))
        engine.emit(HookEngine.makeTestEvent(type: .dictationAnalyzed, meetingId: nil))
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path + "-strict"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path + "-optin"))
    }

    func testSensitiveEventsNeverStoreStdout() throws {
        try install([EventHook(id: "echo", events: [.ambientAlert, .voiceCommand], command: "echo secret")])
        let engine = makeEngine()
        engine.emit(alertEvent())
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        let run = try XCTUnwrap(history.recent(limit: 1).first)
        XCTAssertEqual(run.status, .succeeded)
        XCTAssertNil(run.stdoutSnippet)
    }

    func testOpenLoopBridgeFindsCreatedLoopsAndReadsSources() {
        let a = sampleLoop(id: "a")
        let b = sampleLoop(id: "b")
        XCTAssertEqual(OpenLoopHookBridge.createdLoops(previousIds: ["a"], current: [a, b]).map(\.id), ["b"])
        XCTAssertTrue(OpenLoopHookBridge.createdLoops(previousIds: ["a", "b"], current: [a]).isEmpty)
        let events = OpenLoopHookBridge.events(
            for: [(loop: a, change: .created)], meetingsRoot: root.appendingPathComponent("Meetings"))
        XCTAssertEqual(events.first?.data["source"], .string("ambient"), "unknown sessions get the strict rules")
        XCTAssertEqual(events.first?.ambientTextKeys, ["contextLines"])
    }

    func testLoopsCLIResolvesIdPrefixes() {
        let loops = [sampleLoop(id: "session-1-30-111"), sampleLoop(id: "session-1-30-222"), sampleLoop(id: "other")]
        XCTAssertEqual(try LoopsCLI.resolve("other", in: loops).get(), "other")
        XCTAssertEqual(try LoopsCLI.resolve("session-1-30-2", in: loops).get(), "session-1-30-222")
        XCTAssertThrowsError(try LoopsCLI.resolve("session-1", in: loops).get())
        XCTAssertThrowsError(try LoopsCLI.resolve("nope", in: loops).get())
    }

    // MARK: OpenLoopContextResolver

    func testVagueReferenceDetection() {
        for vague in ["Send this to Priya", "Share the link", "Fix that", "Look into it", "Order the blue one",
                      "Forward them to Bishal", "Sort out the stuff", "Check the thing"]
        {
            XCTAssertTrue(OpenLoopContextResolver.needsResolution(vague), vague)
        }
        for clear in ["Send Q4 benchmark deck to Priya", "Book flights to Delhi", "Call the dentist"] {
            XCTAssertFalse(OpenLoopContextResolver.needsResolution(clear), clear)
        }
        XCTAssertTrue(OpenLoopContextResolver.isCandidate(sampleLoop()))
        XCTAssertFalse(OpenLoopContextResolver.isCandidate(sampleLoop(completed: true)))
        XCTAssertFalse(OpenLoopContextResolver.isCandidate(sampleLoop(text: "Book flights to Delhi")))
        XCTAssertFalse(
            OpenLoopContextResolver.isCandidate(sampleLoop(lines: [], title: "Ambient — Dec 9, 9:46 AM")),
            "nothing to resolve from")
        XCTAssertEqual(OpenLoopContextResolver.accept("Send Priya the Figma link", original: "Send this"), "Send Priya the Figma link")
        XCTAssertNil(OpenLoopContextResolver.accept("Send it to Priya", original: "Send this to Priya"))
        XCTAssertNil(OpenLoopContextResolver.accept("send this to priya", original: "Send this to Priya"))
    }

    func testResolverRewritesVagueLoopsOnlyWhileTheEngineIsWarm() async throws {
        let url = root.appendingPathComponent("open-loops.json")
        let vague = sampleLoop(id: "vague")
        let clear = sampleLoop(id: "clear", text: "Book flights to Delhi")
        AmbientOpenLoopStore.save([vague, clear], to: url)

        let calls = ActionLog()
        let cold = OpenLoopContextResolver(
            url: url, isEngineRunning: { false },
            resolve: { clause, _, _ in calls.add(clause); return "Send Q4 benchmark deck to Priya" })
        let none = await cold.resolve([vague, clear])
        XCTAssertNil(none)
        XCTAssertTrue(calls.all.isEmpty, "never cold-starts the model")

        let warm = OpenLoopContextResolver(
            url: url, isEngineRunning: { true },
            resolve: { clause, turns, title in
                calls.add("\(clause)|\(turns.count)|\(title)")
                return "Send Q4 benchmark deck to Priya"
            })
        let resolved = await warm.resolve([vague, clear])
        let updated = try XCTUnwrap(resolved)
        XCTAssertEqual(calls.all, ["Send this to Priya|2|Q4 planning"], "only the vague loop is sent")
        let stored = try XCTUnwrap(updated.first { $0.id == "vague" })
        XCTAssertEqual(stored.text, "Send Q4 benchmark deck to Priya")
        XCTAssertEqual(stored.originalText, "Send this to Priya")
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).first { $0.id == "vague" }?.text, stored.text)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).first { $0.id == "clear" }?.text, "Book flights to Delhi")

        // Resolved loops are not resolved again, and a dismissal covers the original wording too.
        let again = await warm.resolve(AmbientOpenLoopStore.load(from: url))
        XCTAssertNil(again)
        AmbientOpenLoopStore.delete(id: "vague", in: url)
        let dismissed = AmbientOpenLoopStore.loadDismissedKeys(for: url)
        XCTAssertTrue(dismissed.contains(AmbientOpenLoopStore.dedupeKey(sessionId: "session-1", text: "Send this to Priya")))
    }

    func testResolverRejectsStillVagueAnswersAndStaleText() async throws {
        let url = root.appendingPathComponent("open-loops.json")
        AmbientOpenLoopStore.save([sampleLoop(id: "v")], to: url)
        let vagueAnswer = OpenLoopContextResolver(url: url, isEngineRunning: { true }, resolve: { _, _, _ in "Send it to her" })
        let rejected = await vagueAnswer.resolve([sampleLoop(id: "v")])
        XCTAssertNil(rejected)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).first?.text, "Send this to Priya")

        XCTAssertNil(
            AmbientOpenLoopStore.applyResolvedText(id: "v", expectedText: "something else", resolved: "Send deck", in: url),
            "the user edited it meanwhile")
        let annotated = try XCTUnwrap(AmbientOpenLoopStore.setContextSummary(id: "v", summary: "Q4 benchmark deck", in: url))
        XCTAssertEqual(annotated.first?.contextSummary, "Q4 benchmark deck")
        XCTAssertNil(AmbientOpenLoopStore.setContextSummary(id: "missing", summary: "x", in: url))
    }
}
