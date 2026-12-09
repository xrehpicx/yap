import Foundation
import XCTest

@testable import yap_helper

final class AmbientTimelineTests: XCTestCase {
    // MARK: Helpers

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ message: String = "condition",
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("Timed out waiting for \(message)")
    }

    private func slice(_ index: Int) -> SealedAudioSlice {
        SealedAudioSlice(
            index: index,
            episodeIndex: 0,
            startSeconds: Double(index) * 10,
            endSeconds: Double(index) * 10 + 8,
            overlapPrefixSeconds: 0,
            trigger: .silence,
            confirmedSpeechSeconds: 6,
            primarySamples: [Float](repeating: 0, count: 1_600),
            secondaryMicSamples: nil
        )
    }

    private func ambientConfig(enabled: Bool) -> Config {
        var c = Config()
        c.ambientEnabled = enabled
        c.paused = false
        c.ambientDeferOnBatteryThermal = false
        c.ambientRoomAlerts = false
        c.ambientExtractOpenLoops = false
        c.ambientAgentContext = false
        return c
    }

    private func record(
        id: String,
        start: Date,
        seconds: Double,
        isAmbient: Bool = true,
        preview: String = "hello there"
    ) -> MeetingSessionRecord {
        let iso = ISO8601DateFormatter()
        return MeetingSessionRecord(
            id: id,
            title: "Ambient — test",
            createdAt: iso.string(from: start),
            endedAt: iso.string(from: start.addingTimeInterval(seconds)),
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            durationSeconds: seconds,
            speakerCount: 1,
            wordCount: 12,
            asrEngine: "",
            diarizerEngine: "",
            previewText: preview,
            directoryPath: "/tmp/\(id)",
            speakerNames: [],
            soundLabels: [],
            searchIndexText: preview,
            isAmbient: isAmbient
        )
    }

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-\(name)-\(UUID().uuidString.prefix(8)).json")
    }

    // MARK: 1. Graceful stop finalization

    func testToggleOffFinalizesQueuedSlicesBeforeTerminatingWorker() {
        let controller = AmbientRecordingController(hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated))
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var events: [String] = []
        func log(_ e: String) { lock.lock(); events.append(e); lock.unlock() }
        func snapshotEvents() -> [String] { lock.lock(); defer { lock.unlock() }; return events }

        controller.sliceFinalizerOverride = { slice in
            if slice.index == 0 { release.wait() }
            log("committed-\(slice.index)")
            return .committed(sessionId: "amb-test")
        }
        controller.onWorkerTerminated = { reason in log("terminate-\(reason)") }

        controller.applyConfig(ambientConfig(enabled: true))
        waitUntil(timeout: 10, "enabled") { controller.snapshot.isEnabled }

        controller.ingestSealedSliceForTesting(slice(0))
        controller.ingestSealedSliceForTesting(slice(1))
        // One in flight (blocked) + one queued must both count — the old code reported 1 here.
        waitUntil(timeout: 10, "2 pending slices") { controller.snapshot.pendingSlicesCount == 2 }

        controller.applyConfig(ambientConfig(enabled: false))
        waitUntil(timeout: 10, ".finalizing(2)") {
            controller.snapshot.phase == .finalizing(remainingSlices: 2)
        }
        XCTAssertFalse(controller.snapshot.isEnabled)
        XCTAssertTrue(controller.snapshot.isRunningOrFinalizing)
        XCTAssertFalse(controller.snapshot.phase.isEffectivelyIdleForUpdate)
        XCTAssertFalse(controller.allowsAutoUpdateNow)
        XCTAssertFalse(snapshotEvents().contains { $0.hasPrefix("terminate") },
                       "worker must not be killed while slices are in flight")

        release.signal()
        waitUntil(timeout: 10, ".off after drain") { controller.snapshot.phase == .off }

        let final = snapshotEvents()
        XCTAssertEqual(Array(final.prefix(3)), ["committed-0", "committed-1", "terminate-drained"])
        XCTAssertEqual(controller.snapshot.pendingSlicesCount, 0)
        XCTAssertEqual(controller.snapshot.lastSealedSessionId, "amb-test")
        XCTAssertNotNil(controller.snapshot.lastSealedAt)
        XCTAssertTrue(controller.allowsAutoUpdateNow)
    }

    func testFinalizeFailureIsSurfacedInSnapshot() {
        let controller = AmbientRecordingController(hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated))
        controller.sliceFinalizerOverride = { _ in .failed("worker crashed") }
        controller.applyConfig(ambientConfig(enabled: true))
        waitUntil(timeout: 10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(slice(0))
        waitUntil(timeout: 10, "error surfaced") { controller.snapshot.lastFinalizeError == "worker crashed" }
        XCTAssertEqual(controller.snapshot.pendingSlicesCount, 0)
        XCTAssertEqual(controller.snapshot.phase, .idleListening)
    }

    // MARK: 2. Timeline store

    func testCuePersistenceAndPrivacyPrune() {
        let url = tempURL("cues")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date()

        let knock = AmbientAlertEvent(kind: .roomSound, symbol: "door.left.hand.closed", title: "Door knock",
                                      detail: "Heard in room · 86%", at: now.addingTimeInterval(-3_600), confidence: 0.86)
        let name = AmbientAlertEvent(kind: .nameCall, symbol: "person.wave.2.fill", title: "Mayank called your name",
                                     detail: "“Raj, quick q”", at: now.addingTimeInterval(-60))
        let stale = AmbientAlertEvent(kind: .roomSound, symbol: "bell", title: "Alarm or siren", detail: "",
                                      at: now.addingTimeInterval(-40 * 86_400))

        AmbientTimelineStore.recordCue(stale, sessionId: nil, now: now, in: url)
        AmbientTimelineStore.recordCue(knock, sessionId: nil, now: now, in: url)
        let cues = AmbientTimelineStore.recordCue(name, sessionId: "amb-1", now: now, in: url)

        // Retention drops the 40-day-old cue; newest first; round-trips through disk.
        XCTAssertEqual(cues.map(\.title), ["Mayank called your name", "Door knock"])
        let reloaded = AmbientTimelineStore.loadCues(from: url)
        XCTAssertEqual(reloaded, cues)
        XCTAssertEqual(reloaded.last?.confidence ?? 0, 0.86, accuracy: 0.0001)
        XCTAssertTrue(reloaded[0].isNameCall)

        // Forgetting a session drops its name-call cue (which quotes speech) but keeps unrelated cues.
        let afterSession = AmbientTimelineStore.pruneCues(sessionIds: ["amb-1"], in: url)
        XCTAssertEqual(afterSession.map(\.title), ["Door knock"])

        // "Forget last hour" style cutoff drops everything heard since.
        let afterWindow = AmbientTimelineStore.pruneCues(since: now.addingTimeInterval(-2 * 3_600), in: url)
        XCTAssertTrue(afterWindow.isEmpty)
        XCTAssertTrue(AmbientTimelineStore.loadCues(from: url).isEmpty)
    }

    func testForgetMomentPrunesSessionFolderOpenLoopsAndCuesInsideSpan() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-forget-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let loopsURL = tempURL("loops")
        let cuesURL = tempURL("cues")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: loopsURL)
            try? FileManager.default.removeItem(at: cuesURL)
        }
        let created = try MeetingStore.createSession(title: "Ambient — x", captureMode: .singleMic, languageMode: .auto, root: root)
        let start = Date().addingTimeInterval(-600)
        let span = start...start.addingTimeInterval(120)

        AmbientOpenLoopStore.save([
            AmbientOpenLoop(id: "l1", text: "I'll send the link", withSpeaker: nil, sessionId: created.id,
                            sessionTitle: "x", timestampSeconds: 3, createdAt: "", completed: false),
            AmbientOpenLoop(id: "l2", text: "I'll book the room", withSpeaker: nil, sessionId: "other",
                            sessionTitle: "y", timestampSeconds: 3, createdAt: "", completed: false),
        ], to: loopsURL)
        AmbientTimelineStore.recordCue(
            AmbientAlertEvent(kind: .roomSound, symbol: "bell", title: "Door knock", detail: "", at: start.addingTimeInterval(30)),
            sessionId: nil, in: cuesURL)
        AmbientTimelineStore.recordCue(
            AmbientAlertEvent(kind: .roomSound, symbol: "bell", title: "Phone ringing", detail: "", at: start.addingTimeInterval(-900)),
            sessionId: nil, in: cuesURL)

        let result = AmbientTimelineStore.forgetMoment(id: created.id, span: span, root: root, loopsURL: loopsURL, cuesURL: cuesURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.directory.path))
        XCTAssertEqual(result.loops.map(\.id), ["l2"])
        XCTAssertEqual(result.cues.map(\.title), ["Phone ringing"])
    }

    func testQuietGapsDayGroupingAndStats() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!
        let prevDay = cal.date(byAdding: .day, value: -1, to: day)!
        func at(_ h: Int, _ m: Int, on d: Date = day) -> Date {
            cal.date(byAdding: .minute, value: h * 60 + m, to: d)!
        }

        let sessions = [
            record(id: "a", start: at(9, 0), seconds: 120),       // 9:00–9:02
            record(id: "b", start: at(9, 4), seconds: 60),        // 2 min gap → no quiet note
            record(id: "c", start: at(10, 0), seconds: 180),      // 9:05 → 10:00 = 55m quiet
            record(id: "y", start: at(15, 0, on: prevDay), seconds: 60),
            record(id: "formal", start: at(11, 0), seconds: 600, isAmbient: false),
        ]
        let loops = [AmbientOpenLoop(id: "l", text: "I'll ping Sam", withSpeaker: nil, sessionId: "c",
                                     sessionTitle: "", timestampSeconds: 0, createdAt: "", completed: false)]
        let moments = AmbientTimelineStore.moments(from: sessions, loops: loops)
        XCTAssertEqual(Set(moments.map(\.id)), ["a", "b", "c", "y"], "formal meetings never appear on the timeline")
        XCTAssertEqual(moments.first { $0.id == "c" }?.openLoops.count, 1)

        let cue = AmbientTimelineCue(id: "k", kind: "roomSound", symbol: "bell", title: "Door knock", detail: "",
                                     at: at(10, 20), sessionId: nil, confidence: 0.9)
        let days = AmbientTimelineStore.activeDays(moments: moments, cues: [cue], calendar: cal)
        XCTAssertEqual(days, [day, prevDay])

        let items = AmbientTimelineStore.dayItems(for: day, moments: moments, cues: [cue], calendar: cal)
        // Newest first: cue 10:20, (17m quiet 10:03–10:20), c 10:00, (55m quiet 9:05–10:00), b, a
        let ids = items.map(\.id)
        XCTAssertEqual(ids.first, "c-k")
        XCTAssertEqual(ids.filter { $0.hasPrefix("m-") }, ["m-c", "m-b", "m-a"])
        let quiets = items.compactMap { item -> AmbientQuietGap? in
            if case .quiet(let q) = item { return q }
            return nil
        }
        XCTAssertEqual(quiets.map { Int($0.durationSeconds / 60) }, [17, 55])
        XCTAssertEqual(ids, ["c-k", quiets[0].id, "m-c", quiets[1].id, "m-b", "m-a"],
                       "each quiet note sits between the two items it separates")

        let stats = AmbientTimelineStore.stats(for: items)
        XCTAssertEqual(stats.moments, 3)
        XCTAssertEqual(stats.cues, 1)
        XCTAssertEqual(stats.openLoops, 1)
        XCTAssertEqual(stats.speechSeconds, 360, accuracy: 0.5)
        XCTAssertEqual(stats.quietSeconds, 72 * 60, accuracy: 0.5)

        // Below threshold → no quiet notes at all.
        XCTAssertTrue(AmbientTimelineStore.quietGaps(between: items, threshold: 4 * 3600).isEmpty)
    }

    // MARK: 3. Promote to Meeting

    func testPromoteToMeetingFlipsIsAmbientOnDiskAndInListing() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-promote-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try MeetingStore.createSession(title: "Ambient — Dec 9, 9:46 AM", captureMode: .singleMic, languageMode: .auto, root: root)
        var doc = MeetingTranscriptDocument(
            id: created.id,
            title: "Ambient — Dec 9, 9:46 AM",
            createdAt: created.createdAt,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 4, text: "Let's ship the timeline today", channel: .mic)]
        )
        doc.isAmbient = true
        try MeetingStore.saveTranscript(doc, in: created.directory)

        let before = MeetingStore.listSessions(root: root, activeSessionId: "")
        XCTAssertEqual(before.map(\.isAmbient), [true])
        XCTAssertTrue(before.formalMeetings.isEmpty)

        let promoted = AmbientTimelineStore.promoteToMeeting(id: created.id, root: root)
        XCTAssertEqual(promoted?.isAmbient, false)
        XCTAssertEqual(promoted?.title, "Conversation — Dec 9, 9:46 AM")
        XCTAssertEqual(MeetingStore.loadTranscript(in: created.directory)?.isAmbient, false)

        let after = MeetingStore.listSessions(root: root, activeSessionId: "")
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after[0].isAmbient, false)
        XCTAssertEqual(after.formalMeetings.map(\.id), [created.id])
        XCTAssertTrue(after.ambientMoments.isEmpty)

        // Idempotent.
        XCTAssertEqual(AmbientTimelineStore.promoteToMeeting(id: created.id, root: root)?.isAmbient, false)
        XCTAssertNil(AmbientTimelineStore.promoteToMeeting(id: "missing", root: root))
    }

    // MARK: 4. MEETINGS filtering

    func testFormalMeetingsExcludeAmbientSessions() {
        let now = Date()
        let sessions = [
            record(id: "amb-1", start: now, seconds: 30),
            record(id: "standup", start: now, seconds: 900, isAmbient: false),
            record(id: "amb-2", start: now, seconds: 45),
            record(id: "review", start: now, seconds: 1_800, isAmbient: false),
        ]
        XCTAssertEqual(sessions.formalMeetings.map(\.id), ["standup", "review"])
        XCTAssertEqual(sessions.ambientMoments.map(\.id), ["amb-1", "amb-2"])
    }
}
