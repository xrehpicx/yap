import CryptoKit
import Foundation
import XCTest

@testable import yap_helper

final class AmbientVaultTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-ambient-vault-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    private func makeAmbientSession(
        title: String = "Secret product discussion",
        isAmbient: Bool = true
    ) throws -> (id: String, dir: URL, doc: MeetingTranscriptDocument) {
        let created = try MeetingStore.createSession(
            title: title, captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        let doc = MeetingTranscriptDocument(
            id: created.id,
            title: title,
            createdAt: "2026-12-09T14:00:00Z",
            endedAt: "2026-12-09T14:04:00Z",
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false),
                MeetingSpeaker(id: "S1", displayName: "Raj", isYou: true),
            ],
            segments: [
                MeetingSegment(speakerId: "S0", speakerLabel: "Pooja", start: 1, end: 5, text: "Confidential roadmap item", channel: .mixed),
                MeetingSegment(speakerId: "S1", speakerLabel: "Raj", start: 6, end: 11, text: "Keep this locked with Touch ID", channel: .mixed),
            ],
            metrics: MeetingQualityMetadata(durationSeconds: 240),
            isPinned: false,
            isAmbient: isAmbient
        )
        try MeetingStore.saveTranscript(doc, in: created.directory)
        try Data("FAKE_M4A_AUDIO_PAYLOAD_BYTES".utf8)
            .write(to: created.directory.appendingPathComponent("audio.m4a"), options: .atomic)
        WaveformCache.save(WaveformCache(binCount: 4, mic: [0.1, 0.4, 0.2, 0.8], sys: [], mixed: [0.1, 0.4, 0.2, 0.8]), in: created.directory)
        try Data("Private meeting note".utf8)
            .write(to: created.directory.appendingPathComponent("notes.md"), options: .atomic)
        let moments = [MeetingMoment(timestampSeconds: 6, sourceQuote: "Keep this locked with Touch ID")]
        try JSONEncoder().encode(moments)
            .write(to: created.directory.appendingPathComponent("moments.json"), options: .atomic)
        return (created.id, created.directory, doc)
    }

    func testSealRemovesPlaintextRedactsSummaryAndPromptsPerAccessOnUnlock() throws {
        let (_, dir, doc) = try makeAmbientSession()
        var authCalls: [(reason: String, reuse: TimeInterval)] = []
        let backend = SoftwareVaultBackend { reason, reuse in
            authCalls.append((reason, reuse))
        }

        // Sealing uses ONLY the public key — zero auth prompts.
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: backend)
        XCTAssertTrue(authCalls.isEmpty, "sealing must never prompt Touch ID")
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: dir))

        // Zero plaintext sensitive files remain on disk.
        let fm = FileManager.default
        for name in ["transcript.json", "audio.m4a", "waveform.json", "notes.md", "moments.json"] {
            XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent(name).path), "\(name) must be removed")
            XCTAssertTrue(fm.fileExists(atPath: AmbientVault.encryptedURL(for: name, in: dir).path), "\(name).yapenc must exist")
        }
        XCTAssertNil(MeetingStore.loadTranscript(in: dir), "plain loadTranscript must return nil when locked")

        // Redacted summary.json has zero leaked text/speakers/search corpus.
        let listed = MeetingStore.listSessions(root: tmpRoot, activeSessionId: "")
        XCTAssertEqual(listed.count, 1)
        let rec = try XCTUnwrap(listed.first)
        XCTAssertTrue(rec.isEncrypted)
        XCTAssertTrue(rec.isAmbient)
        XCTAssertEqual(rec.title, "Locked moment")
        XCTAssertEqual(rec.previewText, "")
        XCTAssertEqual(rec.searchIndexText, "")
        XCTAssertTrue(rec.speakerNames.isEmpty)

        // Unlock #1 prompts freshly with reuse = 0 and decrypts transcript, waveform, moments, and RAM audio.
        let unlocked = try AmbientVault.unlockSession(in: dir, reason: "Unlock moment 2:00 PM", backend: backend)
        XCTAssertEqual(authCalls.count, 1)
        XCTAssertEqual(authCalls[0].reason, "Unlock moment 2:00 PM")
        XCTAssertEqual(authCalls[0].reuse, 0, "single-moment unlock must never reuse prior Touch ID auth")
        XCTAssertEqual(unlocked.doc.title, "Secret product discussion")
        XCTAssertEqual(unlocked.doc.segments.count, 2)
        XCTAssertEqual(unlocked.waveform?.mixed, [0.1, 0.4, 0.2, 0.8])
        XCTAssertEqual(unlocked.moments.first?.sourceQuote, "Keep this locked with Touch ID")
        XCTAssertEqual(unlocked.decryptAudioData(), Data("FAKE_M4A_AUDIO_PAYLOAD_BYTES".utf8))

        // Editing while unlocked re-encrypts directly to .yapenc without leaving plaintext.
        var edited = unlocked.doc
        edited.isPinned = true
        try unlocked.saveUpdatedTranscript(edited)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))

        // Unlock #2 prompts Touch ID again and sees the saved edit.
        let unlocked2 = try AmbientVault.unlockSession(in: dir, reason: "Unlock again", backend: backend)
        XCTAssertEqual(authCalls.count, 2)
        XCTAssertTrue(unlocked2.doc.isPinned)
    }

    func testCancelWrongKeyAndTamperFailClosed() throws {
        let (_, dir, doc) = try makeAmbientSession()
        var shouldCancel = false
        let backend = SoftwareVaultBackend { _, _ in
            if shouldCancel { throw AmbientVaultError.authenticationCanceled }
        }
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: backend)

        // Canceled Touch ID fails cleanly.
        shouldCancel = true
        XCTAssertThrowsError(try AmbientVault.unlockSession(in: dir, reason: "Test", backend: backend)) { err in
            XCTAssertEqual(err as? AmbientVaultError, .authenticationCanceled)
        }

        // Different Mac's key fails with keyMismatch.
        let otherBackend = SoftwareVaultBackend()
        XCTAssertThrowsError(try AmbientVault.unlockSession(in: dir, reason: "Test", backend: otherBackend)) { err in
            XCTAssertEqual(err as? AmbientVaultError, .keyMismatch)
        }

        // Swapping audio.m4a.yapenc into transcript.json.yapenc fails AAD authentication.
        shouldCancel = false
        let audioEnc = try Data(contentsOf: AmbientVault.encryptedURL(for: "audio.m4a", in: dir))
        try audioEnc.write(to: AmbientVault.encryptedURL(for: "transcript.json", in: dir), options: .atomic)
        XCTAssertThrowsError(try AmbientVault.unlockSession(in: dir, reason: "Test", backend: backend)) { err in
            XCTAssertEqual(err as? AmbientVaultError, .decryptionFailed)
        }
    }

    func testBulkEncryptOnlyTouchesAmbientAndBulkDecryptRestoresPlaintext() throws {
        let (_, ambDir, _) = try makeAmbientSession(title: "Ambient chat", isAmbient: true)
        let (_, mtgDir, _) = try makeAmbientSession(title: "Formal standup", isAmbient: false)

        var authCalls = 0
        let backend = SoftwareVaultBackend { _, _ in authCalls += 1 }

        let encrypted = try AmbientVault.encryptAllPlaintextAmbientSessions(root: tmpRoot, backend: backend)
        XCTAssertEqual(encrypted, 1)
        XCTAssertEqual(authCalls, 0, "bulk encrypt uses public key only")
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: ambDir))
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: mtgDir), "formal meetings must stay untouched")

        let counts = AmbientVault.ambientVaultCounts(root: tmpRoot)
        XCTAssertEqual(counts.encrypted, 1)
        XCTAssertEqual(counts.plaintext, 0)

        let decrypted = try AmbientVault.decryptAllEncryptedAmbientSessions(root: tmpRoot, backend: backend)
        XCTAssertEqual(decrypted, 1)
        XCTAssertEqual(authCalls, 1)
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: ambDir))
        XCTAssertEqual(MeetingStore.loadTranscript(in: ambDir)?.title, "Ambient chat")
    }

    func testAmbientRecorderSealsEpisodesAutomaticallyWithZeroPrompts() throws {
        var authCalls = 0
        let backend = SoftwareVaultBackend { _, _ in authCalls += 1 }

        let controller = AmbientRecordingController(
            hardwareEnabled: false,
            finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: tmpRoot,
                cuesURL: tmpRoot.appendingPathComponent("cues.json"),
                loopsURL: tmpRoot.appendingPathComponent("loops.json")
            )
        )
        controller.vaultBackend = backend
        controller.sliceTranscriberOverride = { _, slice in
            MeetingTranscriptDocument(
                id: "slice-\(slice.index)",
                title: "Slice",
                createdAt: "",
                captureMode: .singleMic,
                speakers: [MeetingSpeaker(id: "A", displayName: "Speaker 1")],
                segments: [
                    MeetingSegment(
                        speakerId: "A", speakerLabel: "Speaker 1", start: 0.4, end: 2.2,
                        text: "Top secret ambient note number \(slice.index)", channel: .mic)
                ]
            )
        }
        var cfg = Config()
        cfg.ambientEnabled = true
        cfg.ambientEncryptWithSecureEnclave = true
        cfg.ambientDeferOnBatteryThermal = false
        cfg.ambientRoomAlerts = false
        cfg.ambientExtractOpenLoops = true
        cfg.ambientAgentContext = false
        cfg.meetingEmotionHeatmap = false
        controller.applyConfig(cfg)

        let deadline = Date().addingTimeInterval(10)
        while !controller.snapshot.isEnabled && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(controller.snapshot.isEnabled)

        let n = 16_000 * 3
        let samples = (0..<n).map { 0.12 * sinf(2 * .pi * 240 * Float($0) / 16_000) }
        let slice = SealedAudioSlice(
            index: 0, episodeIndex: 0, startSeconds: 100, endSeconds: 103,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: 3,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: 100, startSample: 0, endSample: Int64(n), overlapPrefixSamples: 0)
        controller.ingestSealedSliceForTesting(slice)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        XCTAssertEqual(authCalls, 0, "live recording & sealing must never prompt Touch ID")
        let sessions = MeetingStore.listSessions(root: tmpRoot, activeSessionId: "")
        XCTAssertEqual(sessions.count, 1)
        let rec = try XCTUnwrap(sessions.first)
        XCTAssertTrue(rec.isEncrypted)
        XCTAssertEqual(rec.previewText, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: rec.directoryPath).appendingPathComponent("transcript.json").path))

        // Unlocking recovers the exact spoken transcript.
        let unlocked = try AmbientVault.unlockSession(
            in: URL(fileURLWithPath: rec.directoryPath), reason: "Test unlock", backend: backend)
        XCTAssertEqual(authCalls, 1)
        XCTAssertTrue(unlocked.doc.segments.first?.text.contains("Top secret ambient note") == true)
    }

    func testHardwareSecureEnclavePublicKeyProvisionAndZeroPromptSeal() throws {
        guard SecureEnclave.isAvailable else {
            throw XCTSkip("No hardware Secure Enclave on this runner")
        }
        let keyURL = tmpRoot.appendingPathComponent("se-key.json")
        let seBackend = SecureEnclaveVaultBackend(keyFileURL: keyURL)
        let (k1, pub1) = try seBackend.ensurePublicKey()
        let (k2, pub2) = try seBackend.ensurePublicKey()
        XCTAssertEqual(k1, k2)
        XCTAssertEqual(pub1.x963Representation, pub2.x963Representation)

        let (_, dir, doc) = try makeAmbientSession(title: "Hardware SE seal test")
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: seBackend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
    }
}
