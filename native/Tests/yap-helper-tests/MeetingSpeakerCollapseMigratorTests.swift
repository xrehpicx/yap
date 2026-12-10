import Foundation
import XCTest

@testable import yap_helper

final class MeetingSpeakerCollapseMigratorTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-migrator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    private func makeSession(
        id: String,
        title: String = "Test Meeting",
        createdAt: String,
        status: MeetingSessionStatus = .completed,
        isCollaborative: Bool = false,
        isAmbient: Bool = false,
        segmentDurations: [Double],
        createAudio: Bool = true,
        audioKind: String = "audio.m4a"
    ) throws -> (dir: URL, doc: MeetingTranscriptDocument, summary: MeetingSessionRecord) {
        let dir = tempRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var cursor = 0.0
        let segments: [MeetingSegment] = segmentDurations.enumerated().map { idx, dur in
            let seg = MeetingSegment(
                id: "seg-\(idx)",
                speakerId: "SPEAKER_00",
                speakerLabel: "Speaker 1",
                start: cursor,
                end: cursor + dur,
                text: "Segment \(idx)",
                channel: .mic
            )
            cursor += dur + 0.5
            return seg
        }

        let collab: MeetingCollabInfo? = isCollaborative
            ? MeetingCollabInfo(
                roomId: "room-\(id)",
                hostDeviceId: "host-1",
                hostEpoch: 1,
                participants: [
                    CollabParticipantInfo(deviceId: "host-1", displayName: "Host", role: .host, joinedAtSessionSeconds: 0),
                    CollabParticipantInfo(deviceId: "peer-1", displayName: "Peer", role: .peer, joinedAtSessionSeconds: 0),
                ],
                localDeviceId: "host-1",
                role: .host
            )
            : nil

        let doc = MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: createdAt,
            endedAt: createdAt,
            status: status,
            captureMode: .singleMic,
            languageMode: .english,
            speakers: [MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", isYou: false)],
            segments: segments,
            collab: collab,
            isAmbient: isAmbient
        )
        try MeetingStore.saveTranscript(doc, in: dir)

        if createAudio {
            let dummy = Data(repeating: 0x42, count: 1024)
            if audioKind == "mic-wav" {
                let micDir = dir.appendingPathComponent("mic", isDirectory: true)
                try FileManager.default.createDirectory(at: micDir, withIntermediateDirectories: true)
                try dummy.write(to: micDir.appendingPathComponent("000000.wav"))
            } else if audioKind == "peers-wav" {
                let peerDir = dir.appendingPathComponent("peers/peer-1", isDirectory: true)
                try FileManager.default.createDirectory(at: peerDir, withIntermediateDirectories: true)
                try dummy.write(to: peerDir.appendingPathComponent("000000.wav"))
            } else {
                try dummy.write(to: dir.appendingPathComponent(audioKind))
            }
        }

        let summary = try XCTUnwrap(MeetingStore.loadSummary(in: dir))
        return (dir, doc, summary)
    }

    // MARK: - Threshold & Candidate Rules

    func testCollaborativeThresholdIs10Seconds() throws {
        let needs = try makeSession(
            id: "collab-long",
            createdAt: "2026-12-10T01:00:00Z",
            isCollaborative: true,
            segmentDurations: [4.0, 10.0, 3.0]
        )
        let clean = try makeSession(
            id: "collab-short",
            createdAt: "2026-12-10T00:50:00Z",
            isCollaborative: true,
            segmentDurations: [4.0, 9.9, 6.5]
        )

        XCTAssertTrue(MeetingSpeakerCollapseMigrator.needsSpeakerCollapseMigration(
            document: needs.doc, summary: needs.summary, directory: needs.dir))
        XCTAssertFalse(MeetingSpeakerCollapseMigrator.needsSpeakerCollapseMigration(
            document: clean.doc, summary: clean.summary, directory: clean.dir))

        let decision = MeetingSpeakerCollapseMigrator.evaluateCandidate(
            sessionId: "collab-short",
            document: clean.doc,
            summary: clean.summary,
            directory: clean.dir,
            ledger: .init())
        XCTAssertEqual(decision, .markClean)
    }

    func testSingleMicAndAmbientThresholdIs14Seconds() throws {
        let singleClean = try makeSession(
            id: "single-12s",
            createdAt: "2026-12-10T01:00:00Z",
            isCollaborative: false,
            isAmbient: true,
            segmentDurations: [5.0, 12.0, 13.9]
        )
        let singleNeeds = try makeSession(
            id: "single-14s",
            createdAt: "2026-12-10T01:10:00Z",
            isCollaborative: false,
            isAmbient: true,
            segmentDurations: [3.0, 14.0]
        )

        XCTAssertFalse(MeetingSpeakerCollapseMigrator.needsSpeakerCollapseMigration(
            document: singleClean.doc, summary: singleClean.summary, directory: singleClean.dir),
            "12-13.9 s single-mic/ambient segment is below 14 s threshold")
        XCTAssertTrue(MeetingSpeakerCollapseMigrator.needsSpeakerCollapseMigration(
            document: singleNeeds.doc, summary: singleNeeds.summary, directory: singleNeeds.dir),
            "14.0 s single-mic/ambient segment meets 14 s threshold")
    }

    func testMissingAudioMarksSkippedNoAudioAndRawChunksCountAsPlayable() throws {
        let noAudio = try makeSession(
            id: "no-audio",
            createdAt: "2026-12-10T01:00:00Z",
            isCollaborative: true,
            segmentDurations: [25.0],
            createAudio: false
        )
        let rawMic = try makeSession(
            id: "raw-mic",
            createdAt: "2026-12-10T01:05:00Z",
            isCollaborative: false,
            segmentDurations: [18.0],
            createAudio: true,
            audioKind: "mic-wav"
        )
        let rawPeers = try makeSession(
            id: "raw-peers",
            createdAt: "2026-12-10T01:10:00Z",
            isCollaborative: true,
            segmentDurations: [12.0],
            createAudio: true,
            audioKind: "peers-wav"
        )

        XCTAssertFalse(MeetingSpeakerCollapseMigrator.hasPlayableAudio(in: noAudio.dir))
        XCTAssertTrue(MeetingSpeakerCollapseMigrator.hasPlayableAudio(in: rawMic.dir))
        XCTAssertTrue(MeetingSpeakerCollapseMigrator.hasPlayableAudio(in: rawPeers.dir))

        let report = MeetingSpeakerCollapseMigrator.scanAndQueue(root: tempRoot)
        XCTAssertEqual(report.skippedNoAudioCount, 1)
        XCTAssertEqual(report.candidates.map(\.id), ["raw-peers", "raw-mic"])

        let ledger = MeetingSpeakerCollapseMigrator.loadLedger(root: tempRoot)
        XCTAssertEqual(ledger.version, 1)
        XCTAssertEqual(ledger.entries["no-audio"]?.status, .skippedNoAudio)
    }

    func testIdempotentLedgerAndNewlyFinalizedStamping() throws {
        let newlyFinalized = try makeSession(
            id: "fresh-v41",
            createdAt: "2026-12-10T02:00:00Z",
            isCollaborative: true,
            segmentDurations: [35.0]
        )
        let cleanOld = try makeSession(
            id: "clean-old",
            createdAt: "2026-12-10T01:00:00Z",
            isCollaborative: false,
            segmentDurations: [8.0]
        )
        let dirtyOld = try makeSession(
            id: "dirty-old",
            createdAt: "2026-12-10T01:30:00Z",
            isCollaborative: true,
            segmentDurations: [18.0]
        )

        // Newly finalized v0.1.41+ meeting gets stamped immediately.
        MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: newlyFinalized.doc.id, root: tempRoot)
        let stampedLedger = MeetingSpeakerCollapseMigrator.loadLedger(root: tempRoot)
        XCTAssertEqual(stampedLedger.entries["fresh-v41"]?.status, .migrated)
        XCTAssertFalse(MeetingSpeakerCollapseMigrator.needsSpeakerCollapseMigration(
            document: newlyFinalized.doc,
            summary: newlyFinalized.summary,
            directory: newlyFinalized.dir,
            ledger: stampedLedger))

        // First scan: `fresh-v41` skipped as already handled, `clean-old` marked checked_clean,
        // only `dirty-old` queued.
        let first = MeetingSpeakerCollapseMigrator.scanAndQueue(root: tempRoot)
        XCTAssertEqual(first.alreadyHandledCount, 1)
        XCTAssertEqual(first.cleanCount, 1)
        XCTAssertEqual(first.candidates.map(\.id), [dirtyOld.doc.id])

        // Mark `dirty-old` migrated and re-scan: everything is now idempotently skipped!
        MeetingSpeakerCollapseMigrator.recordStatus(.migrated, for: dirtyOld.doc.id, root: tempRoot)
        let second = MeetingSpeakerCollapseMigrator.scanAndQueue(root: tempRoot)
        XCTAssertEqual(second.candidates.count, 0)
        XCTAssertEqual(second.cleanCount, 0)
        XCTAssertEqual(second.alreadyHandledCount, 3)

        let persisted = MeetingSpeakerCollapseMigrator.loadLedger(root: tempRoot)
        XCTAssertEqual(persisted.entries[cleanOld.doc.id]?.status, .checkedClean)
        XCTAssertEqual(persisted.entries[dirtyOld.doc.id]?.status, .migrated)
        XCTAssertEqual(persisted.entries[newlyFinalized.doc.id]?.status, .migrated)
    }

    func testActiveRecordingSessionIsDeferredNotSkipped() throws {
        let active = try makeSession(
            id: "active-recording",
            createdAt: "2026-12-10T02:00:00Z",
            status: .recording,
            isCollaborative: false,
            segmentDurations: [30.0]
        )

        let report = MeetingSpeakerCollapseMigrator.scanAndQueue(root: tempRoot)
        XCTAssertEqual(report.candidates.count, 0)
        XCTAssertEqual(report.deferredActiveCount, 1)
        XCTAssertEqual(report.skippedNoAudioCount, 0)

        // Must NOT be permanently recorded in the ledger while still active.
        let ledger = MeetingSpeakerCollapseMigrator.loadLedger(root: tempRoot)
        XCTAssertNil(ledger.entries[active.doc.id])
    }

    func testBackgroundRunnerProcessesNewestFirstRespectsBusyAndUpdatesLedger() async throws {
        _ = try makeSession(
            id: "older-meeting",
            createdAt: "2026-12-10T01:00:00Z",
            isCollaborative: false,
            segmentDurations: [20.0]
        )
        _ = try makeSession(
            id: "newest-meeting",
            createdAt: "2026-12-10T02:00:00Z",
            isCollaborative: true,
            segmentDurations: [15.0]
        )

        actor Recorder {
            var busyChecks = 0
            var processedOrder: [String] = []
            var notified: [String] = []

            func checkBusy() -> Bool {
                busyChecks += 1
                // Busy on first check, idle thereafter.
                return busyChecks == 1
            }

            func recordProcessed(_ id: String) -> Bool {
                processedOrder.append(id)
                // Succeed on newest, fail on older to test both ledger outcomes.
                return id == "newest-meeting"
            }

            func recordNotified(_ id: String) {
                notified.append(id)
            }
        }

        let rec = Recorder()
        let done = expectation(description: "migration runner finished")

        let runner = MeetingSpeakerCollapseMigrationRunner()
        runner.start(
            root: tempRoot,
            initialDelaySeconds: 0.01,
            busyBackoffSeconds: 0.05,
            betweenMeetingsDelaySeconds: 0.01,
            configProvider: { Config() },
            isBusy: { await rec.checkBusy() },
            activeSessionIDs: { (nil, []) },
            onSessionMigrated: { id in
                await rec.recordNotified(id)
            },
            refinalize: { candidate, _ in
                let ok = await rec.recordProcessed(candidate.id)
                if candidate.id == "older-meeting" {
                    // Wait slightly so ledger write completes before asserting.
                    Task {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        done.fulfill()
                    }
                }
                return ok
            }
        )

        await fulfillment(of: [done], timeout: 5.0)
        // Small grace for final ledger write.
        try? await Task.sleep(nanoseconds: 100_000_000)

        let order = await rec.processedOrder
        let notified = await rec.notified
        let checks = await rec.busyChecks
        XCTAssertEqual(order, ["newest-meeting", "older-meeting"], "Must process newest meetings first")
        XCTAssertEqual(notified, ["newest-meeting"], "Should notify UI only for successfully migrated meetings")
        XCTAssertGreaterThanOrEqual(checks, 3, "Must back off when busy before starting")

        let ledger = MeetingSpeakerCollapseMigrator.loadLedger(root: tempRoot)
        XCTAssertEqual(ledger.entries["newest-meeting"]?.status, .migrated)
        XCTAssertEqual(ledger.entries["older-meeting"]?.status, .failed)
    }
}
