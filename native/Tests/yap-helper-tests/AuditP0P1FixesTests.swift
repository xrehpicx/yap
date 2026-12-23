import FluidAudio
import Foundation
import XCTest

@testable import yap_helper

/// Regression tests for the 12-hour local audit (P0 idle CPU leak, key-up polish deadline,
/// ambient over-splitting, crash recovery, speaker-name vocabulary, cover palette hygiene, and
/// the P2 quick fixes). Hermetic: temp directories and injected finalizers only.
final class AuditP0P1FixesTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-audit-p0p1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    private func vec(_ parts: [Float], dim: Int = 8) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        for (i, x) in parts.enumerated() { v[i] = x }
        return SpeakerVoiceprintStore.normalize(v)
    }

    private func atCosine(_ cosine: Float, dim: Int = 8) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[0] = cosine
        v[1] = (1 - cosine * cosine).squareRoot()
        return v
    }

    private func seg(_ speaker: String, _ start: Double, _ end: Double, _ text: String = "some words spoken here") -> MeetingSegment {
        MeetingSegment(speakerId: speaker, speakerLabel: speaker, start: start, end: end, text: text, channel: .mic)
    }

    private func speaker(_ id: String, _ emb: [Float]?, seconds: Double, isYou: Bool = false) -> MeetingSpeaker {
        var s = MeetingSpeaker(id: id, displayName: id, isYou: isYou)
        s.embedding = emb
        s.totalSpeakingSeconds = seconds
        return s
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    // MARK: - P0-1: pipe drains never spin on EOF

    func testPipeDrainSelfDetachesOnEOF() throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        PipeDrain.install(on: reader)
        XCTAssertNotNil(reader.readabilityHandler)
        pipe.fileHandleForWriting.write(Data("worker log line\n".utf8))
        try pipe.fileHandleForWriting.close()
        XCTAssertTrue(waitUntil { reader.readabilityHandler == nil },
                      "EOF must clear the handler so fd_monitoring can't re-fire forever")
    }

    func testPipeDrainForwardsDataBeforeEOF() throws {
        let pipe = Pipe()
        let lock = NSLock()
        var received = Data()
        PipeDrain.install(on: pipe.fileHandleForReading) { chunk in
            lock.lock(); received.append(chunk); lock.unlock()
        }
        pipe.fileHandleForWriting.write(Data("abc".utf8))
        try pipe.fileHandleForWriting.close()
        XCTAssertTrue(waitUntil { pipe.fileHandleForReading.readabilityHandler == nil })
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "abc")
    }

    func testPreviewWorkerTerminateClearsStderrHandler() {
        let client = MeetingPreviewWorkerClient()
        client.launchOverrideForTesting = ("/bin/sh", ["-c", "echo preview-warmup 1>&2; exec sleep 30"])
        XCTAssertTrue(client.launchForTesting())
        guard let stderr = client.stderrHandleForTesting else { return XCTFail("stderr handle missing") }
        XCTAssertNotNil(stderr.readabilityHandler, "drain installed while the worker runs")
        client.stop()
        XCTAssertNil(client.stderrHandleForTesting)
        XCTAssertNil(stderr.readabilityHandler, "terminate must nil the stderr readabilityHandler")
    }

    func testPreviewWorkerExitDetachesStderrHandlerWithoutStop() {
        let client = MeetingPreviewWorkerClient()
        client.launchOverrideForTesting = ("/bin/sh", ["-c", "echo bye 1>&2"])
        XCTAssertTrue(client.launchForTesting())
        guard let stderr = client.stderrHandleForTesting else { return XCTFail("stderr handle missing") }
        XCTAssertTrue(waitUntil { stderr.readabilityHandler == nil },
                      "worker exit (EOF) detaches the drain even before stop()")
        client.stop()
    }

    // MARK: - P0-2: key-up polish deadline

    private func polishContext(localPolish: Bool = true) -> TakePolishContext {
        TakePolishContext(
            take: 1, format: true, localPolish: localPolish, enableITN: false,
            bundleIdentifier: nil, inlineCode: false, learned: .empty, voiceCommands: [])
    }

    private func finalizer(polishDelayMs: UInt64) -> SpeculativePolisher.Finalizer {
        { work in
            if work.localPolish {
                try? await Task.sleep(nanoseconds: polishDelayMs * 1_000_000)
                return Dictation.Output(text: "Polished text.")
            }
            return Dictation.Output(text: "polished text")
        }
    }

    func testSlowPolishMissesDeadlineAndDeliversFormattedTextFast() async {
        let polisher = SpeculativePolisher(finalizer: finalizer(polishDelayMs: 600))
        await polisher.beginTake(7)
        let ctx = polishContext()
        let key = PolishRequestKey(takeID: 7, raw: "polished text", context: ctx, screenVersion: 0)
        let t0 = CFAbsoluteTimeGetCurrent()
        let resolution = await polisher.resolveFinalWithDeadline(key: key, context: ctx, screen: nil)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        XCTAssertLessThan(elapsedMs, 350, "slow polish must never block key-up delivery")
        guard case .deadlineFallback(let fallback) = resolution else {
            return XCTFail("expected deadline fallback, got \(resolution)")
        }
        XCTAssertEqual(fallback.output.text, "polished text", "deterministic formatting ships now")
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNil(polisher.cachedResult(for: key))
    }

    func testFastPolishWithinDeadlineIsDeliveredDirectly() async {
        let polisher = SpeculativePolisher(finalizer: finalizer(polishDelayMs: 2))
        await polisher.beginTake(8)
        let ctx = polishContext()
        let key = PolishRequestKey(takeID: 8, raw: "polished text", context: ctx, screenVersion: 0)
        let resolution = await polisher.resolveFinalWithDeadline(key: key, context: ctx, screen: nil, deadlineMs: 200)
        guard case .ready(let entry) = resolution else { return XCTFail("expected ready") }
        XCTAssertEqual(entry.output.text, "Polished text.")
    }

    func testMemoizedPolishResolvesImmediately() async {
        let polisher = SpeculativePolisher(finalizer: finalizer(polishDelayMs: 5))
        await polisher.beginTake(9)
        let ctx = polishContext()
        let key = PolishRequestKey(takeID: 9, raw: "polished text", context: ctx, screenVersion: 0)
        _ = await polisher.resolveFinal(key: key, context: ctx, screen: nil)
        let t0 = CFAbsoluteTimeGetCurrent()
        let resolution = await polisher.resolveFinalWithDeadline(key: key, context: ctx, screen: nil)
        XCTAssertLessThan((CFAbsoluteTimeGetCurrent() - t0) * 1000, 20)
        XCTAssertEqual(resolution.deliveredEntry.output.text, "Polished text.")
    }

    func testPolishOffNeverWaitsOnDeadline() async {
        let polisher = SpeculativePolisher(finalizer: finalizer(polishDelayMs: 400))
        await polisher.beginTake(10)
        let ctx = polishContext(localPolish: false)
        let key = PolishRequestKey(takeID: 10, raw: "polished text", context: ctx, screenVersion: 0)
        let resolution = await polisher.resolveFinalWithDeadline(key: key, context: ctx, screen: nil)
        guard case .ready(let entry) = resolution else { return XCTFail("expected ready") }
        XCTAssertEqual(entry.output.text, "polished text")
    }

    func testSlowRewriteCannotChangeLongDeliveryAfterReturn() async {
        let ctx = polishContext()
        let key = PolishRequestKey(takeID: 11, raw: String(repeating: "a", count: 238), context: ctx, screenVersion: 0)
        let polisher = SpeculativePolisher { work in
            if work.localPolish {
                try? await Task.sleep(nanoseconds: 100_000_000)
                return Dictation.Output(text: String(repeating: "b", count: 240))
            }
            return Dictation.Output(text: work.raw)
        }
        await polisher.beginTake(11)
        let resolution = await polisher.resolveFinalWithDeadline(key: key, context: ctx, screen: nil, deadlineMs: 5)
        guard case .deadlineFallback(let delivery) = resolution else { return XCTFail("expected fallback") }
        XCTAssertEqual(delivery.output.text, key.raw)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(polisher.cachedResult(for: key))
    }

    // MARK: - P1-1: ambient speaker over-splitting

    func testDuplicateYouClustersMerge() {
        // SPEAKER_00 + SPEAKER_32 both confirmed as You at cosine 0.708, taking turns.
        let merges = AmbientSpeakerCleanup.duplicateSelfMerges(
            selfIds: ["SPEAKER_00", "SPEAKER_32"],
            embeddings: ["SPEAKER_00": vec([1]), "SPEAKER_32": atCosine(0.708)],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_32", 40, 52)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_32": 12])
        XCTAssertEqual(merges.map(\.drop), ["SPEAKER_32"])
        XCTAssertEqual(merges.map(\.keep), ["SPEAKER_00"], "the You cluster with more speech survives")

        let distinct = AmbientSpeakerCleanup.duplicateSelfMerges(
            selfIds: ["SPEAKER_00", "SPEAKER_32"],
            embeddings: ["SPEAKER_00": vec([1]), "SPEAKER_32": atCosine(0.3)],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_32", 40, 52)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_32": 12])
        XCTAssertTrue(distinct.isEmpty, "dissimilar voices stay apart even if both were marked You")
    }

    func testGuessNamingConfirmedSpeakerMergesIntoHolder() {
        let guess = SpeakerMatchSuggestion(assumedName: "Raj", confidencePercent: 80)
        let holders = ["SPEAKER_00": "Raj"]
        let merged = AmbientSpeakerCleanup.guessedDuplicateMerges(
            guesses: ["SPEAKER_07": guess], confirmedHolders: holders,
            embeddings: ["SPEAKER_00": vec([1]), "SPEAKER_07": atCosine(0.6)],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_07", 31, 41)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_07": 10])
        XCTAssertEqual(merged.map(\.drop), ["SPEAKER_07"])
        XCTAssertEqual(merged.map(\.keep), ["SPEAKER_00"])

        // Same voice but heavy simultaneous talk (60 % of the quieter one) → two people.
        let overlapping = AmbientSpeakerCleanup.guessedDuplicateMerges(
            guesses: ["SPEAKER_07": guess], confirmedHolders: holders,
            embeddings: ["SPEAKER_00": vec([1]), "SPEAKER_07": atCosine(0.6)],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_07", 20, 30)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_07": 10])
        XCTAssertTrue(overlapping.isEmpty)

        // No voiceprint comparison: a >= 72 % guess with < 25 % overlap still merges; 65 % does not.
        let noVoice = AmbientSpeakerCleanup.guessedDuplicateMerges(
            guesses: ["SPEAKER_07": SpeakerMatchSuggestion(assumedName: "raj", confidencePercent: 75)],
            confirmedHolders: holders, embeddings: [:],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_07", 29, 39)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_07": 10])
        XCTAssertEqual(noVoice.map(\.drop), ["SPEAKER_07"])
        let weak = AmbientSpeakerCleanup.guessedDuplicateMerges(
            guesses: ["SPEAKER_07": SpeakerMatchSuggestion(assumedName: "Raj", confidencePercent: 65)],
            confirmedHolders: holders, embeddings: [:],
            segments: [seg("SPEAKER_00", 0, 30), seg("SPEAKER_07", 31, 41)],
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_07": 10])
        XCTAssertTrue(weak.isEmpty)
    }

    func testShortEmbeddinglessOrphanFoldsOnEpisodeClose() {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        let doc = MeetingTranscriptDocument(
            id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic,
            speakers: [
                speaker("A", vec([1, 0, 0]), seconds: 30),
                speaker("O", nil, seconds: 3),
                speaker("B", vec([0, 1, 0]), seconds: 30),
            ],
            segments: [seg("A", 0, 30), seg("O", 34, 37), seg("B", 80, 110)])
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 120, overlapPrefixSeconds: 0, doc: doc)
        XCTAssertEqual(st.canonical.count, 3, "a 3 s embedding-less cluster mints its own speaker live")
        XCTAssertEqual(st.foldShortEmbeddinglessOrphans(), 1)
        XCTAssertEqual(st.canonical.count, 2)
        let aId = st.committedSegments.first { $0.start < 1 }?.speakerId
        let orphanSeg = st.committedSegments.first { $0.start > 33 && $0.start < 35 }
        XCTAssertEqual(orphanSeg?.speakerId, aId, "orphan folds into the adjacent speaker 4 s away")
    }

    func testOrphanFoldRequiresUnambiguousNearbyNeighbor() {
        // Equidistant neighbors → ambiguous → stays.
        let ambiguous = AmbientSpeakerCleanup.orphanFolds(
            speakerIds: ["A", "O", "B"], hasEmbedding: ["A", "B"], protectedIds: [],
            segments: [seg("A", 0, 10), seg("O", 12, 14), seg("B", 16, 30)])
        XCTAssertTrue(ambiguous.isEmpty)
        // > 5 s from everyone → stays.
        let far = AmbientSpeakerCleanup.orphanFolds(
            speakerIds: ["A", "O"], hasEmbedding: ["A"], protectedIds: [],
            segments: [seg("A", 0, 10), seg("O", 20, 22)])
        XCTAssertTrue(far.isEmpty)
        // Named (protected) or >= 4 s → stays.
        XCTAssertTrue(AmbientSpeakerCleanup.orphanFolds(
            speakerIds: ["A", "O"], hasEmbedding: ["A"], protectedIds: ["O"],
            segments: [seg("A", 0, 10), seg("O", 11, 13)]).isEmpty)
        XCTAssertTrue(AmbientSpeakerCleanup.orphanFolds(
            speakerIds: ["A", "O"], hasEmbedding: ["A"], protectedIds: [],
            segments: [seg("A", 0, 10), seg("O", 11, 16)]).isEmpty)
    }

    // MARK: - P1-2: crash sweep completes half-finished episodes

    private func writeInterruptedEpisode(id: String) throws -> URL {
        let dir = tmpRoot.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var you0 = speaker("SPEAKER_00", vec([1]), seconds: 30, isYou: true)
        you0.displayName = "You"
        var you1 = speaker("SPEAKER_32", atCosine(0.708), seconds: 10, isYou: true)
        you1.displayName = "You"
        let other = speaker("SPEAKER_01", vec([0, 0, 1]), seconds: 20)
        let orphan = speaker("SPEAKER_09", nil, seconds: 2)
        let doc = MeetingTranscriptDocument(
            id: id, title: "Ambient", createdAt: "2026-12-10T10:00:00Z", status: .recording,
            captureMode: .singleMic,
            speakers: [you0, you1, other, orphan],
            segments: [
                seg("SPEAKER_00", 0, 30), seg("SPEAKER_32", 40, 50),
                seg("SPEAKER_01", 60, 80), seg("SPEAKER_09", 82, 84),
            ],
            isAmbient: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("recording.lock").path, contents: nil)
        return dir
    }

    func testCrashSweepRemovesStaleLockAndCompletesEpisode() throws {
        let dir = try writeInterruptedEpisode(id: "amb-crashed")
        var recovered: [MeetingTranscriptDocument] = []
        AmbientEpisodeArchiver.sweepOrphanedSpools(root: tmpRoot) { recovered.append($0) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("recording.lock").path))
        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.status, .completed)
        XCTAssertEqual(recovered.map(\.id), ["amb-crashed"], "recovered episodes get the close-time callbacks")
        XCTAssertEqual(Set(doc.speakers.map(\.id)), ["SPEAKER_00", "SPEAKER_01"],
                       "duplicate You folded and the 2 s orphan joined its neighbor")
        XCTAssertTrue(doc.segments.allSatisfy { $0.speakerId != "SPEAKER_32" && $0.speakerId != "SPEAKER_09" })

        // Idempotent: a second sweep finds nothing left to recover.
        recovered.removeAll()
        AmbientEpisodeArchiver.sweepOrphanedSpools(root: tmpRoot) { recovered.append($0) }
        XCTAssertTrue(recovered.isEmpty)
    }

    func testCrashSweepNeverTouchesLiveLockedEpisode() throws {
        let dir = try writeInterruptedEpisode(id: "amb-live")
        let lock = MeetingStore.acquireSessionLock(in: dir)
        XCTAssertNotNil(lock)
        defer { lock?.release() }
        var recovered: [MeetingTranscriptDocument] = []
        AmbientEpisodeArchiver.sweepOrphanedSpools(root: tmpRoot) { recovered.append($0) }
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.status, .recording)
    }

    func testCrashRecoveryLeavesAnEpisodeWhoseLockCannotBeCleared() throws {
        let fm = FileManager.default
        for hasSpool in [false, true] {
            let dir = try writeInterruptedEpisode(id: "amb-shut-\(hasSpool)")
            let lock = dir.appendingPathComponent("recording.lock").path
            let chunk = dir.appendingPathComponent("mic/000000.wav")
            if hasSpool {
                try fm.createDirectory(at: chunk.deletingLastPathComponent(), withIntermediateDirectories: false)
                let wav = try PCM16WAVFile(creating: chunk)
                try wav.append(int16: (0..<32_000).map { Int16(8_000 * sin(Double($0) * 0.17)) })
                wav.close(sync: true)
            }
            XCTAssertEqual(chmod(lock, 0), 0)
            let transcript = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
            let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()

            XCTAssertFalse(MeetingStore.clearStaleSessionLock(in: dir))
            XCTAssertNil(AmbientEpisodeArchiver.completeInterruptedEpisode(in: dir))
            var recovered: [MeetingTranscriptDocument] = []
            XCTAssertEqual(AmbientEpisodeArchiver.sweepOrphanedSpools(root: tmpRoot) { recovered.append($0) }, 0)
            XCTAssertTrue(recovered.isEmpty)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("transcript.json")), transcript)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), names)
            XCTAssertEqual(try fm.attributesOfItem(atPath: lock)[.posixPermissions] as? Int, 0)
            XCTAssertEqual(fm.fileExists(atPath: chunk.path), hasSpool)

            // Once the lock can be checked, the same episode is recovered.
            XCTAssertEqual(chmod(lock, 0o600), 0)
            XCTAssertEqual(
                AmbientEpisodeArchiver.sweepOrphanedSpools(root: tmpRoot) { recovered.append($0) }, hasSpool ? 1 : 0)
            XCTAssertEqual(recovered.map(\.id), [dir.lastPathComponent])
            XCTAssertFalse(fm.fileExists(atPath: lock))
            XCTAssertFalse(fm.fileExists(atPath: chunk.path))
        }
    }

    func testXCTestGuardRefusesRealSupportFolder() {
        XCTAssertTrue(TestDataGuard.isRunningUnderXCTest)
        let real = MeetingStore.rootDirectory
        XCTAssertTrue(TestDataGuard.refusesToTouch(real))
        XCTAssertTrue(TestDataGuard.refusesToTouch(real.appendingPathComponent("some-session", isDirectory: true)))
        XCTAssertTrue(TestDataGuard.refusesToTouch(AmbientTimelineStore.cuesURL))
        XCTAssertFalse(TestDataGuard.refusesToTouch(tmpRoot))
        XCTAssertFalse(TestDataGuard.refusesToTouch(real, underTest: false), "the shipping app is unaffected")
        // A sibling whose name merely starts with the support path is not inside it.
        let sibling = URL(fileURLWithPath: Paths.support.path + "-elsewhere", isDirectory: true)
        XCTAssertFalse(TestDataGuard.isInsideRealSupportDirectory(sibling))

        // Recovery refuses before any file operation (the path does not even exist).
        let ghost = real.appendingPathComponent("yap-guard-ghost-\(UUID().uuidString)", isDirectory: true)
        XCTAssertNil(AmbientEpisodeArchiver.completeInterruptedEpisode(in: ghost))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ghost.path))
    }

    func testControllerDefaultStorageIsSandboxedUnderXCTest() {
        let sandboxed = AmbientRecordingController.testSafeStorage(AmbientRecordingController.Storage())
        for url in [sandboxed.meetingsRoot, sandboxed.cuesURL, sandboxed.loopsURL] {
            XCTAssertFalse(TestDataGuard.isInsideRealSupportDirectory(url), url.path)
        }
        let isolated = AmbientRecordingController.Storage(
            meetingsRoot: tmpRoot, cuesURL: tmpRoot.appendingPathComponent("c.json"),
            loopsURL: tmpRoot.appendingPathComponent("l.json"))
        XCTAssertEqual(AmbientRecordingController.testSafeStorage(isolated).meetingsRoot, tmpRoot)
        let shipping = AmbientRecordingController.testSafeStorage(AmbientRecordingController.Storage(), underTest: false)
        XCTAssertEqual(shipping.meetingsRoot, MeetingStore.rootDirectory)

        let controller = AmbientRecordingController(hardwareEnabled: false)
        XCTAssertFalse(TestDataGuard.isInsideRealSupportDirectory(controller.storage.meetingsRoot))
    }

    // MARK: - P1-3: enrolled names bias dictation, renames keep enrolled casing

    func testEnrolledSpeakerNamesBecomeDictationVocabulary() {
        let terms = Vocabulary.speakerNameTerms(from: ["Bishal", "Hitesh Kumar", "Speaker 3", "You", "bishal", "Al", "Pooja"])
        XCTAssertEqual(terms, ["Bishal", "Hitesh", "Kumar", "Pooja"])
        let always = Vocabulary.appendingSpeakerNames(terms, to: ["Yap", "pooja"])
        XCTAssertEqual(always, ["Yap", "pooja", "Bishal", "Hitesh", "Kumar"], "user vocabulary keeps priority and casing")
        let screen = ScreenVocabulary(texts: [], always: always)
        XCTAssertTrue(screen.terms.contains("Bishal"))
    }

    func testSpeakerRenameCanonicalizesToEnrolledCasing() {
        let enrolled = ["Hitesh", "Pooja", "Mayank"]
        XCTAssertEqual(SpeakerVoiceprintStore.canonicalName(for: "hitesh", enrolled: enrolled), "Hitesh")
        XCTAssertEqual(SpeakerVoiceprintStore.canonicalName(for: "  POOJA ", enrolled: enrolled), "Pooja")
        XCTAssertEqual(SpeakerVoiceprintStore.canonicalName(for: "Shyam", enrolled: enrolled), "Shyam")
        XCTAssertEqual(SpeakerVoiceprintStore.canonicalName(for: "", enrolled: enrolled), "")
    }

    // MARK: - P1-5: cover palette hygiene

    private func coverInput() -> CoverArtInput {
        CoverArtInput(
            kind: .meeting, id: "mtg-palette", title: "Palette check", localTime: "10:00",
            durationSeconds: 60, speakers: 2, words: 120, mood: ["calm": 1.0],
            topics: ["palette"], recent: [])
    }

    func testNumericPaletteFallsBackToAestheticColors() throws {
        let response = """
        {"change":"repaint","aesthetic":"obsidian-kintsugi",
         "subject":"fractured basalt slabs with molten seams","light":"low amber ray",
         "palette":["102.5","255.0","15.0"],"texture":"glassy","line":"A line."}
        """
        let brief = try XCTUnwrap(CoverArtDirector.parseBrief(fromLLMResponse: response, input: coverInput()))
        let template = try XCTUnwrap(CoverArtDirector.motifCatalog.first { $0.aesthetic == .obsidianKintsugi })
        XCTAssertEqual(brief.palette, template.palette)
        XCTAssertFalse(brief.palette.contains { $0.contains("102") || $0.contains("255") })

        let raw = """
        {"subject":"tidal glass forms","palette":[102.5, 255.0, "15.0"],"aesthetic":"melodic-blue-tide"}
        """
        let brief2 = try XCTUnwrap(CoverArtDirector.parseBrief(fromLLMResponse: raw, input: coverInput()))
        XCTAssertFalse(brief2.palette.isEmpty)
        XCTAssertTrue(brief2.palette.allSatisfy(CoverArtDirector.isUsablePaletteName))

        XCTAssertFalse(CoverArtDirector.isUsablePaletteName("255.0"))
        XCTAssertFalse(CoverArtDirector.isUsablePaletteName("rgb 102 15 255"))
        XCTAssertTrue(CoverArtDirector.isUsablePaletteName("deep obsidian"))
    }

    func testColorDictionaryNeverCollapsesKnownWordsToSapphire() {
        let sapphireDefault = CoverColorPalette.RGBColor(r: 0.14, g: 0.36, b: 0.84)
        let names = ["yellow", "black", "silver", "slate", "graphite", "white", "obsidian", "crimson", "oxblood",
                     "terracotta", "sienna", "emerald", "amber", "gold", "indigo", "cobalt", "cyan", "violet",
                     "teal", "copper", "charcoal"]
        for name in names {
            XCTAssertNotEqual(CoverArtDirector.rgb(forColorName: "deep \(name)"), sapphireDefault, name)
        }
        XCTAssertEqual(CoverArtDirector.rgb(forColorName: "obsidian gold"), CoverArtDirector.rgb(forColorName: "gold"),
                       "a chromatic word beats a neutral one")
        XCTAssertEqual(CoverArtDirector.hueDegrees(forColorName: "burnt sienna"), 18)
    }

    func testStagingSidecarsAreRemovedWithStagingPNG() throws {
        let fm = FileManager.default
        let staging = tmpRoot.appendingPathComponent(".staging-ABC.png")
        let sidecars = [
            staging,
            CoverColorPalette.sidecarURL(for: staging),
            CoverImageMetadata.sidecarURL(for: staging),
        ]
        XCTAssertEqual(sidecars[1].lastPathComponent, ".staging-ABC-palette.json")
        for url in sidecars { fm.createFile(atPath: url.path, contents: Data("x".utf8)) }
        let cover = tmpRoot.appendingPathComponent("cover.png")
        fm.createFile(atPath: cover.path, contents: Data("png".utf8))

        LocalImageGenerator.removeStagingArtifacts(for: staging)
        let left = try fm.contentsOfDirectory(atPath: tmpRoot.path)
        XCTAssertEqual(left.filter { $0.hasPrefix(".staging-") }, [], "zero orphan staging files")
        XCTAssertTrue(left.contains("cover.png"))

        // Crash leftovers older than an hour are swept; fresh ones (another render in flight) stay.
        let old = tmpRoot.appendingPathComponent(".staging-OLD-palette.json")
        let fresh = tmpRoot.appendingPathComponent(".staging-NEW.png")
        fm.createFile(atPath: old.path, contents: Data())
        fm.createFile(atPath: fresh.path, contents: Data())
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old.path)
        LocalImageGenerator.removeStaleStagingArtifacts(in: tmpRoot)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
    }

    // MARK: - P2: single-speaker overlap, comma stutters, dictation mood floor

    func testSingleSpeakerRecordingNeverMarksOverlap() throws {
        var overlapped = seg("SPEAKER_00", 0, 5)
        overlapped.isOverlap = true
        var doc = MeetingTranscriptDocument(
            id: "solo", title: "Solo", createdAt: "", speakers: [speaker("SPEAKER_00", nil, seconds: 5)],
            segments: [overlapped])
        doc.metrics.overlapWordRatio = 0.4
        XCTAssertFalse(doc.renderMarkdown().contains("(overlap)"))

        let dir = tmpRoot.appendingPathComponent("solo", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        let saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertFalse(saved.segments.contains(where: \.isOverlap))
        XCTAssertEqual(saved.metrics.overlapWordRatio, 0)

        // Two real speakers keep their overlap flags.
        var a = seg("A", 0, 5); a.isOverlap = true
        var b = seg("B", 3, 8); b.isOverlap = true
        doc = MeetingTranscriptDocument(
            id: "duo", title: "Duo", createdAt: "",
            speakers: [speaker("A", nil, seconds: 5), speaker("B", nil, seconds: 5)], segments: [a, b])
        doc.clearOverlapIfSingleSpeaker()
        XCTAssertTrue(doc.segments.allSatisfy(\.isOverlap))
        XCTAssertTrue(doc.renderMarkdown().contains("(overlap)"))
    }

    func testCommaSplitStutterCollapsesButIntentionalRepeatsStay() {
        XCTAssertEqual(Formatter.format("write, write the tests"), "Write the tests")
        XCTAssertEqual(Formatter.format("I want to write, write the tests."), "I want to write the tests.")
        XCTAssertTrue(Formatter.format("No, no, I said Tuesday.").lowercased().hasPrefix("no, no"))
        XCTAssertTrue(Formatter.format("It was very, very good.").contains("very, very"))
        XCTAssertTrue(Formatter.format("Wait, wait for me.").contains("Wait, wait"))
        XCTAssertTrue(Formatter.format("I had had enough.").contains("had had"))
        XCTAssertEqual(Formatter.format("just just ship it"), "Just ship it")
    }

    func testDictationNeedsConfidenceForNegativeMood() {
        func s(_ pairs: [(String, Float)]) -> [SenseVoiceTagScore] {
            pairs.map { SenseVoiceTagScore(tag: $0.0, probability: $0.1) }
        }
        // A neutral command read sad at 0.47 stays Calm in dictation.
        let weakSad = s([("SAD", 0.47), ("NEUTRAL", 0.53)])
        XCTAssertEqual(MeetingEmotionTagger.tag(from: weakSad, context: .dictation)?.emotion, .neutral)
        // Meetings keep their own (0.45) threshold.
        XCTAssertEqual(MeetingEmotionTagger.tag(from: weakSad, context: .meeting)?.emotion, .sad)
        // A clear negative read still tags.
        XCTAssertEqual(MeetingEmotionTagger.tag(from: s([("SAD", 0.62), ("NEUTRAL", 0.38)]), context: .dictation)?.emotion, .sad)
        XCTAssertEqual(MeetingEmotionTagger.tag(from: s([("ANGRY", 0.5), ("NEUTRAL", 0.5)]), context: .dictation)?.emotion, .neutral)
        // Upbeat dictation sensitivity is unchanged.
        XCTAssertEqual(MeetingEmotionTagger.tag(from: s([("HAPPY", 0.38), ("NEUTRAL", 0.62)]), context: .dictation)?.emotion, .happy)
    }
}
