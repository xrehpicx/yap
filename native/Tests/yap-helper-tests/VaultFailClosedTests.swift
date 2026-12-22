import CryptoKit
import XCTest

@testable import yap_helper

/// The Ambient Vault never falls back to a readable file: what cannot be sealed is not written.
final class VaultFailClosedTests: XCTestCase {
    private static let secret = "xylophone merger"
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("yap-vault-closed-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    /// Seals until told not to, as a Secure Enclave that stops answering would.
    private final class FlakyBackend: AmbientVaultKeyBackend, @unchecked Sendable {
        let real = SoftwareVaultBackend()
        var fails: Bool
        var available = true
        init(fails: Bool) { self.fails = fails }
        var isHardwareBacked: Bool { false }
        var isAvailable: Bool { available }
        func ensurePublicKey() throws -> (keyId: String, publicKey: P256.KeyAgreement.PublicKey) {
            if fails { throw AmbientVaultError.keyStorageFailed("xylophone merger at /Users/someone") }
            return try real.ensurePublicKey()
        }
        func unwrapDEK(envelope: AmbientVaultEnvelope, reason: String, allowAuthReuseSeconds: TimeInterval) throws -> SymmetricKey {
            try real.unwrapDEK(envelope: envelope, reason: reason, allowAuthReuseSeconds: allowAuthReuseSeconds)
        }
    }

    // MARK: Fixtures

    private func files() -> [String] {
        let found = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        return found.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.path)
    }

    private func assertNothingReadable(file: StaticString = #filePath, line: UInt = #line) {
        for path in files() {
            let name = (path as NSString).lastPathComponent
            for readable in ["transcript.json", "transcript.md", "transcript.rttm", "embeddings.json", "notes.md",
                             "moments.json", "live.jsonl", "manifest.jsonl", "title.generated", "title.txt", "waveform.json", "audio.m4a"] {
                XCTAssertNotEqual(name, readable, file: file, line: line)
            }
            XCTAssertFalse(name.hasSuffix(".wav"), "\(name) is spooled audio", file: file, line: line)
            let data = fm.contents(atPath: path) ?? Data()
            XCTAssertNil(data.range(of: Data("xylophone".utf8)), "\(name) holds what was said", file: file, line: line)
        }
    }

    private func makeController(_ backend: AmbientVaultKeyBackend, vault: Bool = true) -> AmbientRecordingController {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                loopsURL: root.appendingPathComponent("loops.json")))
        controller.vaultBackend = backend
        controller.sliceTranscriberOverride = { _, slice in
            MeetingTranscriptDocument(
                id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic,
                speakers: [MeetingSpeaker(id: "A", displayName: "Speaker 1", embedding: [1, 0, 0])],
                segments: [MeetingSegment(
                    speakerId: "A", speakerLabel: "Speaker 1", start: 0.4, end: 2.2,
                    text: "Raj \(Self.secret) part\(slice.index)", channel: .mic)])
        }
        apply(vault: vault, to: controller)
        return controller
    }

    private func apply(vault: Bool, to controller: AmbientRecordingController) {
        var config = Config()
        config.ambientEnabled = true
        config.ambientEncryptWithSecureEnclave = vault
        config.ambientDeferOnBatteryThermal = false
        config.ambientRoomAlerts = true
        config.ambientAlertNames = "Raj"
        config.ambientExtractOpenLoops = true
        config.ambientAgentContext = false
        config.meetingEmotionHeatmap = false
        controller.applyConfig(config)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
    }

    private func speak(_ index: Int, to controller: AmbientRecordingController) {
        let count = 16_000 * 3
        let start = Double(index) * 3
        controller.ingestSealedSliceForTesting(SealedAudioSlice(
            index: index, episodeIndex: 0, startSeconds: 100 + start, endSeconds: 103 + start,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: 3,
            primarySamples: (0..<count).map { 0.12 * sinf(2 * .pi * 240 * Float($0) / 16_000) },
            secondaryMicSamples: nil, episodeStartSeconds: 100, startSample: Int64(index * count),
            endSample: Int64((index + 1) * count), overlapPrefixSamples: 0))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
    }

    private func close(_ controller: AmbientRecordingController) {
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
    }

    private func onlySession() throws -> URL {
        let sessions = MeetingStore.listSessions(root: root, activeSessionId: "")
        XCTAssertEqual(sessions.count, 1)
        return MeetingStore.sessionDirectory(id: try XCTUnwrap(sessions.first).id, root: root)
    }

    private func savedSession(ambient: Bool = true) throws -> (dir: URL, doc: MeetingTranscriptDocument) {
        let made = try MeetingStore.createSession(
            title: "Budget", captureMode: .singleMic, languageMode: .auto, root: root)
        let doc = MeetingTranscriptDocument(
            id: made.id, title: "Budget \(Self.secret)", createdAt: "2026-12-09T14:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja")],
            segments: [MeetingSegment(speakerId: "S0", start: 1, end: 5, text: "The \(Self.secret)")],
            isAmbient: ambient)
        try MeetingStore.saveTranscript(doc, in: made.directory)
        MeetingStore.saveSpeakerEmbeddings(["S0": [1, 0]], in: made.directory)
        return (made.directory, doc)
    }

    // MARK: Recording

    func testARecordingThatCannotBeSealedLeavesNothingReadable() {
        let controller = makeController(FlakyBackend(fails: true))
        speak(0, to: controller)
        assertNothingReadable()
        // Says so, without the words or the system's message.
        let shown = controller.snapshot.lastFinalizeError ?? ""
        XCTAssertTrue(shown.contains("key-storage-failed"), shown)
        XCTAssertFalse(shown.contains("xylophone"))
        close(controller)
        assertNothingReadable()
        XCTAssertEqual(MeetingStore.listSessions(root: root, activeSessionId: "").count, 0)
    }

    func testNoSecureEnclaveIsAFailureNotAReasonToSaveReadable() {
        let backend = FlakyBackend(fails: false)
        backend.available = false
        let controller = makeController(backend)
        speak(0, to: controller)
        close(controller)
        assertNothingReadable()
    }

    func testTheWordsAreSealedOnceTheVaultWorksAgain() throws {
        let backend = FlakyBackend(fails: true)
        let controller = makeController(backend)
        speak(0, to: controller)
        backend.fails = false
        speak(1, to: controller)
        close(controller)
        assertNothingReadable()
        let doc = try AmbientVault.unlockSession(in: onlySession(), reason: "test", backend: backend).doc
        let text = doc.segments.map(\.text).joined(separator: " ")
        XCTAssertTrue(text.contains("part0") && text.contains("part1"), text)
    }

    func testALaterFailureKeepsWhatWasSealedAndAddsNothingReadable() throws {
        let backend = FlakyBackend(fails: false)
        let controller = makeController(backend)
        speak(0, to: controller)
        let dir = try onlySession()
        let sealed = AmbientVault.encryptedURL(for: "transcript.json", in: dir)
        let before = try Data(contentsOf: sealed)
        // Nothing can be renamed over a folder, so the next seal fails part way.
        let blocked = AmbientVault.encryptedURL(for: "transcript.json", in: dir)
        try fm.moveItem(at: sealed, to: dir.appendingPathComponent("kept"))
        try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
        speak(1, to: controller)
        close(controller)
        assertNothingReadable()
        try fm.removeItem(at: blocked)
        try before.write(to: sealed)
        let doc = try AmbientVault.unlockSession(in: dir, reason: "test", backend: backend).doc
        XCTAssertTrue(doc.segments.contains { $0.text.contains("part0") })
    }

    func testASealedRecordingLeavesNoSpoolOrQuote() throws {
        let backend = FlakyBackend(fails: false)
        let controller = makeController(backend)
        speak(0, to: controller)
        close(controller)
        assertNothingReadable()
        let session = try AmbientVault.unlockSession(in: onlySession(), reason: "test", backend: backend)
        // Some Macs report no free space at all for this, and then no audio is recorded.
        let free = AmbientEpisodeSpool.availableCapacity(at: root) ?? .max
        if free >= AmbientEpisodeSpool.minimumFreeBytes {
            XCTAssertNotNil(session.decryptAudioData())
        }
    }

    func testAnEditWhileRecordingDoesNotLoseTheKey() throws {
        let backend = FlakyBackend(fails: false)
        let controller = makeController(backend)
        speak(0, to: controller)
        let dir = try onlySession()
        let pinned = expectation(description: "pinned")
        controller.setPinned(sessionId: dir.lastPathComponent, pinned: true) { _ in pinned.fulfill() }
        wait(for: [pinned], timeout: 30)
        speak(1, to: controller)
        close(controller)
        let doc = try AmbientVault.unlockSession(in: dir, reason: "test", backend: backend).doc
        XCTAssertTrue(doc.isPinned)
        XCTAssertTrue(doc.segments.contains { $0.text.contains("part1") })
        assertNothingReadable()
    }

    /// Giving two speakers one name merges them. The record of that names somebody, so it is sealed.
    func testMergingNamedSpeakersWritesNoNameInTheOpen() throws {
        let controller = makeController(FlakyBackend(fails: false))
        controller.sliceTranscriberOverride = { _, slice in
            MeetingTranscriptDocument(
                id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic,
                speakers: [
                    MeetingSpeaker(id: "A", displayName: "Speaker 1", embedding: [1, 0, 0]),
                    MeetingSpeaker(id: "B", displayName: "Speaker 2", embedding: [0, 1, 0]),
                ],
                segments: [
                    MeetingSegment(speakerId: "A", speakerLabel: "Speaker 1", start: 0.2, end: 1.4,
                                   text: "\(Self.secret) part\(slice.index)", channel: .mic),
                    MeetingSegment(speakerId: "B", speakerLabel: "Speaker 2", start: 1.6, end: 2.8,
                                   text: "another answer about it", channel: .mic),
                ])
        }
        speak(0, to: controller)
        let id = try onlySession().lastPathComponent
        for (speaker, left) in [("SPEAKER_00", 2), ("SPEAKER_01", 1)] {
            let done = expectation(description: speaker)
            controller.applySpeakerEdit(
                sessionId: id, speakerId: speaker, name: "Asha xylophone", enrollVoiceprint: false
            ) { doc in
                XCTAssertEqual(doc?.speakers.count, left)
                XCTAssertEqual(doc?.speakerRenames.values.sorted(), ["Asha xylophone"])
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            XCTAssertTrue(controller.waitUntilQuiescentForTesting())
            assertNothingReadable()
        }
        speak(1, to: controller)
        assertNothingReadable()
        close(controller)
        assertNothingReadable()
    }

    func testAMomentSavedBeforeTheVaultWasOnSurvivesAFailedSeal() throws {
        let controller = makeController(FlakyBackend(fails: true), vault: false)
        speak(0, to: controller)
        let dir = try onlySession()
        let before = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
        apply(vault: true, to: controller)
        speak(1, to: controller)
        close(controller)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("transcript.json")), before)
        XCTAssertFalse(files().contains { fm.contents(atPath: $0)?.range(of: Data("part1".utf8)) != nil })
    }

    // MARK: Sealing a saved moment

    func testSealingTakesTheReadableRenderingsToo() throws {
        let (dir, _) = try savedSession()
        let backend = SoftwareVaultBackend()
        _ = try AmbientVault.encryptAllPlaintextAmbientSessions(root: root, backend: backend)
        assertNothingReadable()
        try AmbientVault.decryptSessionPermanently(in: dir, reason: "test", backend: backend)
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8).contains(Self.secret))
        XCTAssertEqual(MeetingStore.loadSpeakerEmbeddings(in: dir), ["S0": [1, 0]])
    }

    func testBulkSealAndDecryptLeaveASessionWhoseLockCannotBeChecked() throws {
        let (dir, _) = try savedSession()
        let backend = SoftwareVaultBackend()
        let lock = dir.appendingPathComponent("recording.lock").path
        func contents() throws -> [String: Data] {
            let names = try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != "recording.lock" }
            return Dictionary(uniqueKeysWithValues: names.map { ($0, fm.contents(atPath: dir.path + "/" + $0) ?? Data()) })
        }
        func lockUnreadably() {
            XCTAssertTrue(fm.createFile(atPath: lock, contents: nil))
            XCTAssertEqual(chmod(lock, 0), 0)
        }

        lockUnreadably()
        let readable = try contents()
        XCTAssertEqual(try AmbientVault.encryptAllPlaintextAmbientSessions(root: root, backend: backend), 0)
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: dir))
        XCTAssertEqual(try contents(), readable)
        try fm.removeItem(atPath: lock)
        XCTAssertEqual(try AmbientVault.encryptAllPlaintextAmbientSessions(root: root, backend: backend), 1)

        lockUnreadably()
        let sealed = try contents()
        XCTAssertEqual(try AmbientVault.decryptAllEncryptedAmbientSessions(root: root, backend: backend), 0)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: dir))
        XCTAssertEqual(try contents(), sealed)
        assertNothingReadable()
        try fm.removeItem(atPath: lock)
        XCTAssertEqual(try AmbientVault.decryptAllEncryptedAmbientSessions(root: root, backend: backend), 1)
    }

    func testAFailedSealLeavesASavedMomentWholeAndUnsealed() throws {
        let (dir, doc) = try savedSession()
        // Fails after the transcript has been sealed.
        try fm.createDirectory(
            at: AmbientVault.encryptedURL(for: "embeddings.json", in: dir), withIntermediateDirectories: false)
        XCTAssertThrowsError(try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend()))
        XCTAssertFalse(AmbientVault.isSessionEncrypted(in: dir))
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.title, doc.title)
        XCTAssertEqual(MeetingStore.loadSummary(in: dir)?.title, doc.title)
        XCTAssertFalse(fm.fileExists(atPath: AmbientVault.encryptedURL(for: "transcript.json", in: dir).path))
        XCTAssertThrowsError(
            try AmbientVault.encryptAllPlaintextAmbientSessions(root: root, backend: SoftwareVaultBackend()),
            "a moment left readable is not reported as locked")
    }

    func testNothingReadableIsWrittenIntoASealedSession() throws {
        let (dir, doc) = try savedSession()
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend())
        XCTAssertThrowsError(try MeetingStore.saveTranscript(doc, in: dir))
        XCTAssertThrowsError(try MeetingStore.saveSummary(
            MeetingStore.summaryRecord(for: doc, directoryPath: dir.path), in: dir))
        XCTAssertThrowsError(try MeetingStore.appendLiveSegment(doc.segments[0], in: dir))
        XCTAssertThrowsError(try MeetingStore.appendManifestEvent(
            .speakerRenamed(speakerId: "S0", displayName: Self.secret), in: dir))
        MeetingStore.saveNotes(Self.secret, in: dir)
        MeetingStore.saveTitleOverride(Self.secret, in: dir)
        MeetingStore.saveGeneratedTitle(MeetingGeneratedTitle(title: Self.secret, source: .final, wordCount: 9), in: dir)
        MeetingStore.saveMoments([MeetingMoment(timestampSeconds: 1, sourceQuote: Self.secret)], in: dir)
        MeetingStore.saveSpeakerEmbeddings(["S0": [1, 0]], in: dir)
        assertNothingReadable()
    }

    func testARecordMarkedEncryptedIsRedactedBeforeItIsWritten() throws {
        let (dir, doc) = try savedSession()
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend())
        var record = MeetingStore.summaryRecord(for: doc, directoryPath: dir.path)
        record.isEncrypted = true
        record.soundLabels = [Self.secret]
        record.searchIndexText = Self.secret
        record.asrEngine = Self.secret
        XCTAssertTrue(record.title.contains(Self.secret) && record.previewText.contains(Self.secret))
        try MeetingStore.saveSummary(record, in: dir)
        assertNothingReadable()
        XCTAssertEqual(
            MeetingStore.loadSummary(in: dir), AmbientVault.redactedSummaryRecord(from: record, directoryPath: dir.path))
        XCTAssertFalse(try String(contentsOf: dir.appendingPathComponent("summary.json"), encoding: .utf8).contains("Pooja"))
    }

    func testCleanupTakesAudioAndHalfWrittenFilesButNothingSealed() throws {
        let (dir, doc) = try savedSession()
        try Data("sound".utf8).write(to: dir.appendingPathComponent("audio.m4a"))
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend())
        func contents() throws -> [String: Data] {
            Dictionary(uniqueKeysWithValues: files().map { ($0, fm.contents(atPath: $0) ?? Data()) })
        }
        let sealed = try contents()
        for name in ["vault.json", "summary.json", "transcript.json.yapenc", "audio.m4a.yapenc"] {
            XCTAssertTrue(sealed.keys.contains { $0.hasSuffix("/" + name) }, name)
        }
        try fm.createDirectory(at: dir.appendingPathComponent("peers/one"), withIntermediateDirectories: true)
        for name in [
            "audio.m4a.tmp", "audio.wav.tmp", "audio.m4a", "AUDIO.WAV", "take.pcm", "take.caf", "audio.m4a.part",
            ".transcript.json.0a1b2c3d.tmp", "mic/chunk_0000.wav", "sys/chunk_0000.wav", "final/mix.caf",
            "peers/one/000001.wav", "transcript.md",
        ] {
            try Data(Self.secret.utf8).write(to: dir.appendingPathComponent(name))
        }
        AmbientVault.removeUnsealedArtifacts(in: dir)
        XCTAssertEqual(try contents(), sealed)
    }

    func testSealingTakesPlaybackAudioLeftHalfMade() throws {
        let (dir, doc) = try savedSession()
        for name in ["audio.m4a.tmp", "audio.wav.tmp"] {
            try Data(Self.secret.utf8).write(to: dir.appendingPathComponent(name))
        }
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend())
        assertNothingReadable()
    }

    // MARK: Links

    func testALinkInTheFolderIsNeitherFollowedNorWrittenThrough() throws {
        let (dir, doc) = try savedSession()
        let outside = fm.temporaryDirectory.appendingPathComponent("yap-outside-\(UUID().uuidString)")
        try Data("outside".utf8).write(to: outside)
        defer { try? fm.removeItem(at: outside) }
        let transcript = dir.appendingPathComponent("transcript.json")
        try fm.removeItem(at: transcript)
        try fm.createSymbolicLink(at: transcript, withDestinationURL: outside)
        try MeetingStore.saveTranscript(doc, in: dir)
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("live.jsonl"), withDestinationURL: outside)
        XCTAssertThrowsError(try MeetingStore.appendLiveSegment(doc.segments[0], in: dir))
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))

        try fm.createSymbolicLink(at: dir.appendingPathComponent("notes.md"), withDestinationURL: outside)
        _ = try AmbientVault.sealSession(in: dir, doc: doc, backend: SoftwareVaultBackend())
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
        XCTAssertFalse(fm.fileExists(atPath: AmbientVault.encryptedURL(for: "notes.md", in: dir).path))
    }

    func testALinkedSessionFolderIsRefused() throws {
        let (dir, doc) = try savedSession()
        let link = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir)
        XCTAssertThrowsError(try MeetingStore.saveTranscript(doc, in: link))
        XCTAssertThrowsError(try AmbientVault.sealSession(in: link, doc: doc, backend: SoftwareVaultBackend()))
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.title, doc.title)
    }

    // MARK: Logs

    func testLogLinesNeverTakeATitle() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        for name in ["App.swift", "Meeting/AmbientRecordingController.swift", "Meeting/AmbientVault.swift"] {
            let lines = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
                .components(separatedBy: "\n").filter { $0.contains("Log.info(") }
            XCTAssertFalse(lines.isEmpty)
            for line in lines {
                // An interpolated value that is a title, or the text or notes of something.
                XCTAssertNil(
                    line.range(of: #"\\\([^)]*\b(title|transcript|notes|snippet|quote)\b(?!\.fixes)[^)]*\)"#, options: .regularExpression),
                    "\(name): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        let vault = try String(contentsOf: sources.appendingPathComponent("Meeting/AmbientVault.swift"), encoding: .utf8)
        XCTAssertFalse(vault.components(separatedBy: "\n").contains {
            $0.contains("Log.info(") && $0.contains("localizedDescription")
        })
    }
}
