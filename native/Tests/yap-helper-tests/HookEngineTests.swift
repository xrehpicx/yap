import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import yap_helper

final class HookEngineTests: XCTestCase {
    private var root: URL!
    private var hooksURL: URL!
    private var keys: InMemoryHookKeyProvider!
    private var store: HookStore!
    private var history: HookRunHistory!
    private var engines: [HookEngine] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-hook-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        hooksURL = root.appendingPathComponent("config/hooks.json")
        keys = InMemoryHookKeyProvider()
        store = HookStore(url: hooksURL, keyProvider: keys)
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

    private func writeRaw(_ text: String, mode: mode_t = 0o600) throws {
        try FileManager.default.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: hooksURL)
        chmod(hooksURL.path, mode)
    }

    private func mode(of url: URL) -> mode_t {
        var st = stat()
        stat(url.path, &st)
        return st.st_mode & 0o777
    }

    /// Adds hooks and approves them (unless `approve` is false).
    private func install(_ hooks: [EventHook], approve: Bool = true) throws {
        try store.mutate { doc in doc.hooks.append(contentsOf: hooks) }
        if approve { for h in hooks { try store.approve(id: h.id) } }
    }

    private func makeEngine(notesDebounce: TimeInterval = 10, historyEnabled: Bool = true) -> HookEngine {
        let engine = HookEngine(
            store: store, history: history, yapBinaryPath: "/usr/bin/true", configDirectory: root,
            notesDebounce: notesDebounce, watchFilesystem: false,
            callbackQueue: DispatchQueue(label: "hook-tests-callback"))
        engine.start(hooksEnabled: true, historyEnabled: historyEnabled)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        engines.append(engine)
        return engine
    }

    private func sampleEvent(_ type: HookEventType = .meetingFinalized, depth: Int = 0, duration: Double? = 300) -> HookEvent {
        HookEvent(
            type: type, depth: depth, data: ["meetingId": .string("m1")],
            context: HookFilterContext(durationSeconds: duration, wordCount: 500), meetingId: "m1",
            meetingDirectory: root.appendingPathComponent("Meetings/m1").path)
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    // MARK: HookStore

    func testResilientDecodeKeepsHealthyHooksAndPreservesBrokenEntries() throws {
        try writeRaw(
            """
            {"schemaVersion":1,"enabled":true,"hooks":[
              {"id":"good","events":["meeting.finalized"],"command":"echo ok"},
              {"id":"no-command","events":["meeting.finalized"]},
              {"id":"bad-event","events":["meeting.exploded"],"command":"echo"},
              "not an object"
            ]}
            """)
        let loaded = store.load()
        XCTAssertFalse(loaded.failedClosed)
        XCTAssertEqual(loaded.document.hooks.map(\.id), ["good"])
        XCTAssertEqual(loaded.invalidEntryCount, 3)

        try store.mutate { $0.hooks.append(EventHook(id: "second", events: [.meetingStarted], command: "true")) }
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any]
        XCTAssertEqual((raw?["hooks"] as? [Any])?.count, 5, "malformed entries are kept verbatim, never wiped")
        XCTAssertEqual(store.load().document.hooks.map(\.id), ["good", "second"])
    }

    func testFailsClosedOnSyntaxErrorAndNeverOverwrites() throws {
        let broken = "{ \"enabled\": true, \"hooks\": [ "
        try writeRaw(broken)
        let loaded = store.load()
        XCTAssertTrue(loaded.failedClosed)
        XCTAssertFalse(loaded.document.enabled)
        XCTAssertThrowsError(try store.mutate { $0.enabled = true })
        XCTAssertEqual(try String(contentsOf: hooksURL, encoding: .utf8), broken)
    }

    func testFailsClosedOnLoosePermissionsOrUnreadableKillSwitch() throws {
        try writeRaw(#"{"enabled":true,"hooks":[]}"#, mode: 0o644)
        XCTAssertTrue(store.load().failedClosed)
        XCTAssertThrowsError(try store.mutate { $0.enabled = false })

        try writeRaw(#"{"enabled":"yes","hooks":[]}"#)
        let loaded = store.load()
        XCTAssertTrue(loaded.failedClosed, "an unreadable kill switch must never count as on")
        XCTAssertFalse(loaded.document.enabled)
    }

    func testAtomicWriteIsPrivateAndLockFileIsNeverUnlinked() throws {
        try store.mutate { $0.hooks.append(EventHook(id: "a", events: [.meetingStopped], command: "true")) }
        XCTAssertEqual(mode(of: hooksURL), 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        try store.mutate { $0.enabled = false }
        XCTAssertEqual(mode(of: hooksURL), 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: hooksURL.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    // MARK: Approval seal

    func testExternallyAddedHookIsPendingUntilApprovedAndEditsInvalidateTheSeal() throws {
        let hook = EventHook(
            id: "sum", name: "Summarize", events: [.meetingFinalized], command: "echo hi",
            env: ["PATH": "/usr/bin"], filter: HookFilter(minDurationSeconds: 60))
        try install([hook], approve: false)
        XCTAssertEqual(store.approvalStatus(for: store.load().document.hooks[0]), .pending)

        try store.approve(id: "sum")
        let approved = store.load().document.hooks[0]
        XCTAssertEqual(store.approvalStatus(for: approved), .approved)
        XCTAssertEqual(approved.approvalSeal?.count, 64)

        // Cosmetic and runtime fields do not need re-approval.
        var renamed = approved
        renamed.name = "Other"
        renamed.enabled = false
        renamed.autoDisabledReason = "x"
        XCTAssertEqual(store.approvalStatus(for: renamed), .approved)

        let edits: [(inout EventHook) -> Void] = [
            { $0.command = "rm -rf ~" },
            { $0.events = [.meetingFinalized, .dictationCompleted] },
            { $0.env = ["PATH": "/tmp"] },
            { $0.workingDirectory = "/tmp" },
            { $0.filter = nil },
            { $0.allowWhenHistoryOff = true },
        ]
        for edit in edits {
            var changed = approved
            edit(&changed)
            XCTAssertEqual(store.approvalStatus(for: changed), .invalidSeal)
        }

        // A seal made with another key (another Mac, or forged) is not valid here.
        let otherStore = HookStore(url: hooksURL, keyProvider: InMemoryHookKeyProvider())
        XCTAssertEqual(otherStore.approvalStatus(for: approved), .invalidSeal)
    }

    // MARK: Process runner

    func testRunnerDeliversStdinAndOnlySafeYapEnvironment() throws {
        let hook = EventHook(
            id: "env-check", events: [.meetingFinalized],
            command: #"read -r line; printf '%s|%s|%s|%s|%s|' "$YAP_EVENT" "$YAP_HOOK_ID" "${YAP_MEETING_TITLE-unset}" "$YAP_IS_TEST" "$YAP_HOOK_DEPTH"; printf '%s' "$line" | head -c 40"#,
            env: ["YAP_EVENT": "spoofed", "CUSTOM": "1"])
        let record = HookEngine.execute(
            hook: hook, event: sampleEvent(depth: 1), isTest: true, runner: PosixHookProcessRunner.shared,
            yapBinaryPath: "/usr/bin/true", configDirectory: root)
        XCTAssertEqual(record.status, .succeeded)
        let out = try XCTUnwrap(record.stdoutSnippet)
        XCTAssertTrue(out.hasPrefix("meeting.finalized|env-check|unset|1|2|{"), out)
        XCTAssertTrue(out.contains("\"data\""), out)

        let env = HookEngine.environment(
            for: hook, event: sampleEvent(), isTest: false, yapBinaryPath: "/x/Yap", configDirectory: root)
        XCTAssertEqual(env["YAP_EVENT"], "meeting.finalized", "hooks cannot spoof YAP_* variables")
        XCTAssertEqual(env["CUSTOM"], "1")
        XCTAssertEqual(env["YAP_BIN"], "/x/Yap")
        XCTAssertNotNil(env["YAP_TRANSCRIPT_PATH"])
        XCTAssertNil(env["YAP_MEETING_TITLE"])
        XCTAssertTrue(env["PATH"]?.contains("/usr/bin") == true)
    }

    func testTimeoutKillsTheWholeProcessGroup() throws {
        let pidFile = root.appendingPathComponent("grandchild.pid")
        let request = HookProcessRequest(
            command: "sleep 30 & echo $! > '\(pidFile.path)'; wait",
            workingDirectory: root.path, environment: ["PATH": "/usr/bin:/bin"], stdin: Data(),
            timeoutSeconds: 0.6, killGraceSeconds: 0.3)
        let started = Date()
        let result = PosixHookProcessRunner.shared.run(request)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        var alive = true
        for _ in 0..<50 {
            if kill(pid, 0) != 0 {
                alive = false
                break
            }
            usleep(20_000)
        }
        XCTAssertFalse(alive, "the backgrounded grandchild must die with the group")
    }

    func testEarlyExitLargeOutputAndExit127() throws {
        // A child that never reads its stdin must not hurt the parent (no SIGPIPE, no deadlock).
        let quick = PosixHookProcessRunner.shared.run(
            HookProcessRequest(
                command: "exit 0", workingDirectory: root.path, environment: ["PATH": "/usr/bin:/bin"],
                stdin: Data(repeating: 0x41, count: 512 * 1024), timeoutSeconds: 5))
        XCTAssertEqual(quick.exitCode, 0)

        let big = PosixHookProcessRunner.shared.run(
            HookProcessRequest(
                command: "yes yap | head -c 200000", workingDirectory: root.path,
                environment: ["PATH": "/usr/bin:/bin"], stdin: Data(), timeoutSeconds: 5))
        XCTAssertEqual(big.exitCode, 0)
        XCTAssertTrue(big.stdoutTruncated)
        XCTAssertLessThanOrEqual(big.stdout.utf8.count, 2048 + 3)

        let missing = HookEngine.execute(
            hook: EventHook(id: "missing", events: [.meetingStarted], command: "definitely-not-a-real-command-yap"),
            event: sampleEvent(.meetingStarted), isTest: false, runner: PosixHookProcessRunner.shared,
            yapBinaryPath: "/usr/bin/true", configDirectory: root)
        XCTAssertEqual(missing.exitCode, 127)
        XCTAssertEqual(missing.status, .failed)
        XCTAssertTrue(missing.diagnosticHint?.hasPrefix("Command not found (exit 127). PATH was:") == true)
    }

    // MARK: Engine

    func testFilterMatching() {
        let f = HookFilter(minDurationSeconds: 60, minWordCount: 100, appBundleIDs: ["com.apple.TextEdit"], panelIds: ["todo"])
        XCTAssertTrue(HookEngine.filterMatches(nil, context: HookFilterContext()))
        XCTAssertFalse(HookEngine.filterMatches(f, context: HookFilterContext(durationSeconds: 30)))
        XCTAssertTrue(HookEngine.filterMatches(f, context: HookFilterContext(durationSeconds: 90, wordCount: 200)))
        XCTAssertFalse(HookEngine.filterMatches(f, context: HookFilterContext(durationSeconds: 90, wordCount: 20)))
        // Dimensions an event does not carry are ignored.
        XCTAssertTrue(HookEngine.filterMatches(f, context: HookFilterContext()))
        XCTAssertTrue(HookEngine.filterMatches(f, context: HookFilterContext(panelId: "todo")))
        XCTAssertFalse(HookEngine.filterMatches(f, context: HookFilterContext(panelId: "other")))
        XCTAssertTrue(
            HookEngine.filterMatches(f, context: HookFilterContext(appBundleID: "com.apple.textedit", hasAppDimension: true)))
        XCTAssertFalse(
            HookEngine.filterMatches(f, context: HookFilterContext(appBundleID: "com.tinyspeck.slackmacgap", hasAppDimension: true)))
        XCTAssertFalse(HookEngine.filterMatches(f, context: HookFilterContext(hasAppDimension: true)))
    }

    func testRunsSeriallyPerHookInOrderAndRespectsFilters() throws {
        let log = root.appendingPathComponent("order.log")
        try install([
            EventHook(
                id: "order", events: [.meetingFinalized],
                command: "echo \"$YAP_EVENT_ID\" >> '\(log.path)'; sleep 0.05",
                filter: HookFilter(minDurationSeconds: 60))
        ])
        let engine = makeEngine()
        let events = (0..<4).map { _ in sampleEvent() }
        events.forEach(engine.emit)
        engine.emit(sampleEvent(duration: 10))  // filtered out
        engine.emit(sampleEvent(.meetingStarted))  // not subscribed
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertEqual(lines(log), events.map(\.id))
        XCTAssertEqual(history.recent(limit: 10).filter { $0.status == .succeeded }.count, 4)
    }

    func testPendingHooksAreSkippedAndDepthGuardStopsLoops() throws {
        let marker = root.appendingPathComponent("ran")
        try install([EventHook(id: "pending", events: [.meetingStopped], command: "touch '\(marker.path)'")], approve: false)
        try install([EventHook(id: "deep", events: [.meetingFinalized], command: "touch '\(marker.path)'")])
        let engine = makeEngine()
        engine.emit(sampleEvent(.meetingStopped))
        engine.emit(sampleEvent(.meetingFinalized, depth: HookEngine.maxDepth))
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let statuses = Set(history.recent(limit: 10).map(\.status))
        XCTAssertEqual(statuses, [.skippedUnapproved, .skippedDepth])
    }

    func testCircuitBreakerTripsOnConsecutiveFailures() throws {
        try install([EventHook(id: "flaky", events: [.meetingFinalized], command: "exit 3")])
        let engine = makeEngine()
        for _ in 0..<7 { engine.emit(sampleEvent()) }
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        let hook = try XCTUnwrap(store.load().document.hooks.first)
        XCTAssertNotNil(hook.autoDisabledReason, "persisted to hooks.json")
        XCTAssertEqual(history.recent(limit: 20).filter { $0.status == .failed }.count, HookEngine.maxConsecutiveFailures)
        XCTAssertEqual(store.approvalStatus(for: hook), .approved, "auto-disable does not touch the approval")
    }

    func testCircuitBreakerTripsOnRunawayRate() throws {
        try install([EventHook(id: "chatty", events: [.meetingMomentAdded], command: "true")])
        let engine = makeEngine()
        for _ in 0..<(HookEngine.rateLimitRuns + 3) { engine.emit(sampleEvent(.meetingMomentAdded)) }
        XCTAssertTrue(engine.waitUntilIdle(timeout: 10))
        XCTAssertEqual(history.recent(limit: 50).filter { $0.status == .succeeded }.count, HookEngine.rateLimitRuns)
        XCTAssertNotNil(store.load().document.hooks.first?.autoDisabledReason)
    }

    func testDictationPrivacy() throws {
        let marker = root.appendingPathComponent("dictated")
        try install([
            EventHook(id: "strict", events: [.dictationCompleted], command: "echo secret; touch '\(marker.path)-strict'"),
            EventHook(
                id: "opt-in", events: [.dictationCompleted], command: "echo secret; touch '\(marker.path)-optin'",
                allowWhenHistoryOff: true),
        ])
        let engine = makeEngine(historyEnabled: false)
        XCTAssertTrue(engine.hasApprovedDictationHooks)
        engine.emit(.dictationCompleted(text: "hello there", appBundleID: "com.apple.TextEdit", delivery: "pasted", audioSeconds: 1, sent: false))
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path + "-strict"), "history off skips the hook")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path + "-optin"))
        let record = try XCTUnwrap(history.recent(limit: 5).first)
        XCTAssertEqual(record.status, .succeeded)
        XCTAssertNil(record.stdoutSnippet, "dictation hook output is never stored")
    }

    func testDictationFlagIsFalseWithoutApprovedSubscribers() throws {
        try install([EventHook(id: "d", events: [.dictationCompleted], command: "true")], approve: false)
        let engine = makeEngine()
        XCTAssertFalse(engine.hasApprovedDictationHooks)
        engine.approve(id: "d")
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertTrue(engine.hasApprovedDictationHooks)
        engine.updateSettings(hooksEnabled: false, historyEnabled: true)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertFalse(engine.hasApprovedDictationHooks, "the kill switch clears the hot-path flag")
    }

    func testNotesUpdatedIsDebouncedAndDeduplicatedByContent() throws {
        let log = root.appendingPathComponent("notes.log")
        try install([EventHook(id: "notes", events: [.meetingNotesUpdated], command: "echo run >> '\(log.path)'")])
        let engine = makeEngine(notesDebounce: 0.3)
        engine.notesChanged(meetingId: "m1", notes: "a")
        engine.notesChanged(meetingId: "m1", notes: "ab")
        engine.notesChanged(meetingId: "m1", notes: "abc")
        usleep(700_000)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertEqual(lines(log).count, 1, "a burst of edits fires once")

        engine.notesChanged(meetingId: "m1", notes: "abc")
        usleep(700_000)
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertEqual(lines(log).count, 1, "unchanged content never fires again")

        engine.notesChanged(meetingId: "m1", notes: "abcd")
        engine.flushNotes(meetingId: "m1")
        XCTAssertTrue(engine.waitUntilIdle(timeout: 5))
        XCTAssertEqual(lines(log).count, 2, "closing the meeting flushes immediately")
    }

    func testManualTestRunsPendingHookWithTestFlag() throws {
        try install([EventHook(id: "t", events: [.meetingStarted], command: "printf %s \"$YAP_IS_TEST\"")], approve: false)
        let engine = makeEngine()
        let done = expectation(description: "test")
        var result: HookRunRecord?
        engine.test(hookId: "t") { record in
            result = record
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(result?.status, .succeeded)
        XCTAssertEqual(result?.stdoutSnippet, "1")
        XCTAssertEqual(result?.isTestRun, true)
    }

    func testEnvelopeStaysUnderEightKilobytes() throws {
        let event = HookEvent.dictationCompleted(
            text: String(repeating: "very long dictation ", count: 2000), appBundleID: nil, delivery: "pasted",
            audioSeconds: 30, sent: false)
        let data = HookEnvelope(event: event, hook: EventHook(id: "x", events: [.dictationCompleted], command: "true"), isTest: false)
            .encoded()
        XCTAssertLessThanOrEqual(data.count, HookEnvelope.maxBytes + 1)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: data))
    }

    func testHistoryRotatesAndReadsNewestFirst() throws {
        for i in 0..<5 {
            history.append(
                HookRunRecord(
                    id: "\(i)", hookId: i % 2 == 0 ? "even" : "odd", hookName: "h", event: .meetingStarted, eventId: "e",
                    startedAt: HookClock.now(), durationMs: i, exitCode: 0, status: .succeeded, stdoutSnippet: nil,
                    stderrSnippet: nil, diagnosticHint: nil, isTestRun: false))
        }
        XCTAssertEqual(history.recent(limit: 3).map(\.id), ["4", "3", "2"])
        XCTAssertEqual(history.recent(limit: 10, hookId: "odd").map(\.id), ["3", "1"])
        XCTAssertEqual(mode(of: history.url), 0o600)
        history.clear()
        XCTAssertTrue(history.recent(limit: 10).isEmpty)
    }
}
