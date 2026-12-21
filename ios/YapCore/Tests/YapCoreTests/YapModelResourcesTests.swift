import XCTest
@testable import YapCore

/// What the speech models are allowed to cost: how often live words are decoded, which
/// audio reaches a recognizer, who goes first, what is let go of when memory is short, and
/// what one sentence of a conversation costs the disk.
final class YapModelResourcesTests: XCTestCase {
    private let rate = 16_000

    // MARK: - Strain

    func testStrainFollowsHeatBeforeLowPowerMode() {
        XCTAssertEqual(YapDeviceStrain(thermalState: .nominal, lowPowerMode: false), .normal)
        XCTAssertEqual(YapDeviceStrain(thermalState: .fair, lowPowerMode: false), .normal)
        XCTAssertEqual(YapDeviceStrain(thermalState: .fair, lowPowerMode: true), .lowPower)
        XCTAssertEqual(YapDeviceStrain(thermalState: .serious, lowPowerMode: true), .hot)
        XCTAssertEqual(YapDeviceStrain(thermalState: .critical, lowPowerMode: false), .critical)
        XCTAssertTrue(YapDeviceStrain.normal < .lowPower && .lowPower < .hot && .hot < .critical)
    }

    func testWorkThatRepeatsSlowsDownWithHeat() {
        let partials = YapDeviceStrain.allCases.map(YapPartialCadence.interval(for:))
        let bars = YapDeviceStrain.allCases.map(YapWaveformMeter.interval(for:))
        XCTAssertEqual(partials, partials.sorted())
        XCTAssertEqual(bars, bars.sorted())
        XCTAssertEqual(partials.first, 0.9, "a cool iPhone shows words as quickly as before")
        XCTAssertEqual(bars.first, YapWaveformMeter.barInterval)
    }

    func testWaveformTakesOnANewIntervalAndKeepsItsBars() {
        var meter = YapWaveformMeter()
        for tick in 0...10 { meter.ingest(level: 0.5, at: Double(tick) * 0.2) }
        let bars = meter.levels
        XCTAssertEqual(bars.count, 5)
        meter.setInterval(2)
        XCTAssertFalse(meter.ingest(level: 0.5, at: 2.6))
        XCTAssertTrue(meter.ingest(level: 0.5, at: 4.0))
        XCTAssertEqual(Array(meter.levels.prefix(5)), bars)
    }

    // MARK: - Live Words

    /// Runs the live-words loop over `seconds` of audio in which somebody speaks in
    /// `speech`, and returns when it decoded.
    private func decodes(
        seconds: Double, speech: [ClosedRange<Double>], strain: YapDeviceStrain = .normal
    ) -> [Double] {
        var cadence = YapPartialCadence()
        var found: [Double] = []
        var now = 0.0
        while true {
            now += YapPartialCadence.interval(for: strain)
            guard now <= seconds else { return found }
            let voices = speech.filter { $0.lowerBound <= now }.map { min(now, $0.upperBound) }
            let last = voices.max()
            if cadence.shouldDecode(elapsed: now, heardSpeech: last != nil, silence: last.map { now - $0 } ?? 0) {
                cadence.noteDecoded(upTo: now)
                found.append(now)
            }
        }
    }

    func testLiveWordsKeepTheirPaceWhileSomeoneTalks() {
        XCTAssertEqual(decodes(seconds: 60, speech: [0...60]).count, 66, "every 0.9 s, as before")
    }

    func testLiveWordsAreNotDecodedAgainAndAgainInAPause() {
        // Ten seconds of talking, twenty of thinking, twice.
        let found = decodes(seconds: 60, speech: [0...10, 30...40])
        let inPauses = found.filter { (11.6...30).contains($0) || $0 > 41.6 }
        XCTAssertLessThanOrEqual(inPauses.count, 14)
        XCTAssertLessThanOrEqual(found.count, 42, "66 before")
    }

    func testTheEndOfASentenceIsAlwaysDecoded() {
        for end in stride(from: 3.0, through: 12.0, by: 0.13) {
            let found = decodes(seconds: 20, speech: [0...end])
            XCTAssertTrue(
                found.contains { $0 >= end && $0 <= end + YapPartialCadence.interval + 0.01 },
                "the words said until \(end) are in the next decoding after them"
            )
        }
    }

    func testAVoiceTheDetectorMissesIsStillRead() {
        // Never "heard": read at full rate at first, so the dictation is not given up on
        // as silence, and now and then for as long as it lasts.
        let found = decodes(seconds: 60, speech: [])
        XCTAssertGreaterThanOrEqual(found.filter { $0 <= 6 }.count, 6)
        let gaps = zip(found, found.dropFirst()).map { $1 - $0 }
        XCTAssertLessThanOrEqual(gaps.max() ?? 99, YapPartialCadence.quietInterval + 0.91)
    }

    func testHeatHalvesTheLiveDecodingAtLeast() {
        let cool = decodes(seconds: 60, speech: [0...60]).count
        XCTAssertLessThanOrEqual(decodes(seconds: 60, speech: [0...60], strain: .hot).count * 2, cool)
        XCTAssertLessThanOrEqual(decodes(seconds: 60, speech: [0...60], strain: .critical).count * 4, cool)
    }

    func testNoLiveDecodingTakesTwoRunsOfTheEncoder() {
        // The loop looks every 0.9 s; a tail over the limit is cut before it is read.
        var committed = 0
        var total = 0
        while total < rate * 300 {
            total += Int(0.9 * Double(rate))
            var tail = [Float](repeating: 0.2, count: total - committed)
            if let cut = YapPartialTranscript.cutOffset(tail: tail) {
                XCTAssertTrue(YapSpeechWindow.isSingleRun(audioSeconds: Double(cut) / Double(rate)))
                committed += cut
                tail.removeFirst(cut)
            }
            XCTAssertTrue(YapSpeechWindow.isSingleRun(audioSeconds: Double(tail.count) / Double(rate)))
        }
        XCTAssertGreaterThan(committed, rate * 250)
    }

    func testTheVoiceLoopSleepsUntilItsChunkIsThere() {
        XCTAssertEqual(YapChunkWait.seconds(missingSamples: 3_200, sampleRate: 16_000, isPaused: false), 0.2, accuracy: 0.001)
        XCTAssertEqual(YapChunkWait.seconds(missingSamples: 0, sampleRate: 16_000, isPaused: false), 0.04)
        XCTAssertEqual(YapChunkWait.seconds(missingSamples: 100_000, sampleRate: 16_000, isPaused: false), 0.25)
        XCTAssertEqual(YapChunkWait.seconds(missingSamples: 10, sampleRate: 16_000, isPaused: true), 0.25)
    }

    // MARK: - Is There A Voice In It

    func testOnlyAnUtteranceWithNoVoiceAnywhereIsLeftOut() async {
        var asked = 0
        let noise = await YapVoiceGate.mayHoldVoice(sampleCount: 40_000, chunkSize: 4_096) { range in
            asked += 1
            XCTAssertLessThanOrEqual(range.upperBound, 40_000)
            return 0.11
        }
        XCTAssertFalse(noise)
        XCTAssertEqual(asked, 10, "all of it was listened to")

        let lateWord = await YapVoiceGate.mayHoldVoice(sampleCount: 40_000, chunkSize: 4_096) { range in
            range.upperBound == 40_000 ? 0.2 : 0.02
        }
        XCTAssertTrue(lateWord, "a word in the last tenth of a second counts")
    }

    func testTheVoiceGateStopsAtTheFirstVoiceAndLetsThroughWhatItCannotJudge() async {
        var asked = 0
        let speech = await YapVoiceGate.mayHoldVoice(sampleCount: 288_000, chunkSize: 4_096) { _ in
            asked += 1
            return 0.9
        }
        XCTAssertTrue(speech)
        XCTAssertEqual(asked, 1)
        let failed = await YapVoiceGate.mayHoldVoice(sampleCount: 40_000, chunkSize: 4_096) { _ in nil }
        XCTAssertTrue(failed)
        let empty = await YapVoiceGate.mayHoldVoice(sampleCount: 0, chunkSize: 4_096) { _ in 0 }
        XCTAssertTrue(empty)
    }

    // MARK: - The Sound Tagger

    func testTheTaggerRunsOnlyForSomebody() {
        for strain in YapDeviceStrain.allCases {
            XCTAssertNil(YapSoundEventRules.hop(strain: strain, tagsTurns: false, alertsWanted: false))
            XCTAssertNotNil(YapSoundEventRules.hop(strain: strain, tagsTurns: false, alertsWanted: true), "an alarm is always listened for")
        }
        XCTAssertEqual(YapSoundEventRules.hop(strain: .normal, tagsTurns: true, alertsWanted: false), YapSoundEventRules.hopSamples)
        XCTAssertNil(YapSoundEventRules.hop(strain: .critical, tagsTurns: true, alertsWanted: false))
    }

    func testAHotTaggerRunsHalfAsOftenOverTheSameAudio() throws {
        let samples = rate * 18
        let hop = try XCTUnwrap(YapSoundEventRules.hop(strain: .hot, tagsTurns: true, alertsWanted: false))
        let cool = YapSoundEventRules.windowOffsets(sampleCount: samples)
        let hot = YapSoundEventRules.windowOffsets(sampleCount: samples, hop: hop)
        XCTAssertLessThanOrEqual(hot.count, cool.count / 2 + 1)
        for (offset, next) in zip(hot, hot.dropFirst()) {
            XCTAssertLessThanOrEqual(next - offset, YapSoundEventRules.windowSamples)
        }
        // An end shorter than 0.4 s gets no window of its own, as ever.
        XCTAssertGreaterThan((hot.last ?? 0) + YapSoundEventRules.windowSamples, samples - rate * 2 / 5)
    }

    // MARK: - A Dictation Goes First

    private func settle() async {
        try? await Task.sleep(nanoseconds: 60_000_000)
    }

    /// Starts waiting for a turn; the flag goes up when it is given.
    private func waiter(_ gate: YapConversationDecodeGate, limit: TimeInterval = 30) -> YapOneAnswer<Bool> {
        let turn = YapOneAnswer<Bool>()
        Task.detached { turn.give(await gate.waitForTurn(limit: limit)) }
        return turn
    }

    func testAConversationIsRecognizedAtOnceWithoutADictation() async {
        let gate = YapConversationDecodeGate()
        gate.setCapturing(true)
        let waited = await gate.waitForTurn()
        XCTAssertFalse(waited)
    }

    func testAConversationWaitsForTheDictationToEnd() async {
        let gate = YapConversationDecodeGate()
        gate.setCapturing(true)
        gate.setDictating(true)
        let turn = waiter(gate)
        await settle()
        XCTAssertFalse(turn.isAnswered)
        gate.setDictating(false)
        let waited = await turn.wait()
        XCTAssertTrue(waited)
    }

    func testAMeetingBeingSavedIsNotHeldUpByADictation() async {
        let gate = YapConversationDecodeGate()
        gate.setCapturing(true)
        gate.setDictating(true)
        let turn = waiter(gate)
        await settle()
        gate.beginUrgent()
        _ = await turn.wait()
        let whileUrgent = await gate.waitForTurn()
        XCTAssertFalse(whileUrgent, "nor is the next utterance of it")
        gate.endUrgent()
        XCTAssertTrue(gate.isHolding, "with the meeting saved the dictation goes first again")
        gate.endUrgent()
        XCTAssertTrue(gate.isHolding, "one end too many changes nothing")
    }

    func testWhatIsLeftOfAStoppedCaptureIsReadAtOnce() async {
        let gate = YapConversationDecodeGate()
        gate.setCapturing(true)
        gate.setDictating(true)
        let turn = waiter(gate)
        await settle()
        gate.setCapturing(false)
        _ = await turn.wait()
        XCTAssertFalse(gate.isHolding)
    }

    func testNothingIsHeldForLongerThanTheLimit() async {
        let gate = YapConversationDecodeGate()
        gate.setCapturing(true)
        gate.setDictating(true)
        let startedAt = Date()
        await gate.waitForTurn(limit: 0.1)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 0.09)
        XCTAssertTrue(gate.isHolding)
    }

    // MARK: - Letting Go Of Models

    func testMemoryWarningTakesEverythingFromAnIdleApp() {
        XCTAssertEqual(YapModelRelease.underMemoryPressure(YapModelDemand()), Set(YapHeldModel.allCases))
    }

    func testMemoryWarningTakesNothingFromADictation() {
        for cpu in [false, true] {
            let demand = YapModelDemand(isDictating: true, isCapturing: true, recognizesOnCPU: cpu)
            XCTAssertEqual(YapModelRelease.underMemoryPressure(demand), [])
        }
    }

    func testMemoryWarningLeavesAConversationTheCopyItIsReadBy() {
        let onEngine = YapModelRelease.underMemoryPressure(YapModelDemand(isCapturing: true))
        XCTAssertFalse(onEngine.contains(.recognizer))
        XCTAssertTrue(onEngine.isSuperset(of: [.recognizerCPU, .formatters, .polishSession]))
        // Where the Neural Engine does not answer in the background, the CPU copy is the
        // one in use. It used to be the one given up, to be loaded again a sentence later.
        let onCPU = YapModelRelease.underMemoryPressure(YapModelDemand(isCapturing: true, recognizesOnCPU: true))
        XCTAssertFalse(onCPU.contains(.recognizerCPU))
        XCTAssertTrue(onCPU.contains(.recognizer))
    }

    func testTheIdleCPUCopyGoesDuringAConversationThatDoesNotNeedIt() {
        XCTAssertTrue(YapModelRelease.releasesIdleCPUCopy(YapModelDemand()))
        XCTAssertTrue(YapModelRelease.releasesIdleCPUCopy(YapModelDemand(isCapturing: true)))
        XCTAssertFalse(YapModelRelease.releasesIdleCPUCopy(YapModelDemand(isCapturing: true, recognizesOnCPU: true)))
        XCTAssertFalse(YapModelRelease.releasesIdleCPUCopy(YapModelDemand(isDictating: true)))
    }

    func testAModelInUseIsNotLetGoOf() {
        let lease = YapModelLease()
        var releases = 0
        lease.use {
            lease.use {}
            XCTAssertFalse(lease.releaseIfIdle { releases += 1 })
        }
        XCTAssertEqual(releases, 0)
        XCTAssertTrue(lease.releaseIfIdle { releases += 1 })
        XCTAssertEqual(releases, 1)
    }

    func testALeaseHoldsAcrossThreads() {
        final class Model: @unchecked Sendable { var isLoaded = false }
        let lease = YapModelLease(), model = Model(), lock = NSLock()
        let missing = NSCountedSet()
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            if index % 5 == 0 {
                lease.releaseIfIdle { lock.withLock { model.isLoaded = false } }
            } else {
                lease.use {
                    lock.withLock { model.isLoaded = true }
                    for _ in 0..<20 where !lock.withLock({ model.isLoaded }) {
                        lock.withLock { missing.add("gone") }
                    }
                }
            }
        }
        XCTAssertEqual(missing.count(for: "gone"), 0)
    }

    // MARK: - Audio In Memory

    func testARecordingNeverHasStorageForMoreThanABlockItDoesNotUse() {
        var blocks = YapSampleBlocks()
        let buffer = (0..<1_600).map { Float($0) }
        var worst = 0
        // Ten minutes, the longest dictation there is.
        for _ in 0..<6_000 {
            buffer.withUnsafeBufferPointer { blocks.append($0) }
            worst = max(worst, blocks.capacity - blocks.count)
        }
        XCTAssertEqual(blocks.count, rate * 600)
        XCTAssertLessThanOrEqual(worst, YapSampleBlocks.blockSize)
        let all = blocks.takeAll()
        XCTAssertEqual(all.count, rate * 600)
        XCTAssertEqual(all[1_600 * 4_321 + 7], 7)
        XCTAssertEqual(blocks.count, 0)
        XCTAssertEqual(blocks.capacity, 0)
    }

    func testCopiesAcrossBlocksAreExact() {
        var blocks = YapSampleBlocks()
        let source = (0..<100_000).map { Float($0) }
        var index = 0
        for size in [1, 341, 32_768, 5, 40_000, 26_885] {
            Array(source[index..<(index + size)]).withUnsafeBufferPointer { blocks.append($0) }
            index += size
        }
        XCTAssertEqual(index, source.count)
        let edge = YapSampleBlocks.blockSize
        for range in [0..<1, (edge - 1)..<(edge + 1), 10..<99_999, (edge * 2)..<(edge * 2 + 1), 0..<100_000] {
            XCTAssertEqual(blocks.copy(range), Array(source[range]))
        }
        XCTAssertEqual(blocks.copy(99_990..<200_000), Array(source[99_990...]))
        XCTAssertEqual(blocks.copy(200_000..<300_000), [])
        XCTAssertEqual(blocks.takeAll(), source)
    }

    func testTheRecordingReadsTheSameThroughItsGate() {
        var capture = YapGatedSampleBuffer()
        let generation = capture.begin(paused: false)
        let source = (0..<70_000).map { Float($0) }
        XCTAssertTrue(capture.append(source, generation: generation))
        XCTAssertEqual(capture.count, 70_000)
        XCTAssertEqual(capture.samples, source)
        XCTAssertEqual(capture.copy(32_000..<33_000), Array(source[32_000..<33_000]))
        XCTAssertEqual(capture.end(), source)
        XCTAssertEqual(capture.count, 0)
    }

    func testTheSegmenterKeepsExactlyTheLastOfTheQuietBeforeSpeech() throws {
        // Every sample is its own number, so what is kept can be told apart.
        let quiet = (0..<rate * 7).map { Float($0) * 1e-8 }
        let speech = (0..<rate * 2).map { 0.3 * sinf(Float($0) * 0.2) }
        for size in [64, 320, 341, 1_024, 4_800] {
            var segmenter = YapUtteranceSegmenter()
            let audio = quiet + speech + [Float](repeating: 0, count: rate * 2)
            var found: [YapUtterance] = []
            for start in stride(from: 0, to: audio.count, by: size) {
                found += segmenter.append(Array(audio[start..<min(audio.count, start + size)]))
                XCTAssertLessThanOrEqual(segmenter.bufferedSampleCount, rate * 5)
            }
            let utterance = try XCTUnwrap(found.first)
            XCTAssertEqual(found.count, 1)
            XCTAssertEqual(Array(utterance.samples.prefix(4_800)), Array(quiet.suffix(4_800)), "buffers of \(size)")
            XCTAssertEqual(utterance.startOffset, 6.7, accuracy: 0.0001)
        }
    }

    // MARK: - What A Sentence Costs The Disk

    private func makeStore() throws -> (store: YapSharedStore, directory: URL, defaults: UserDefaults) {
        let suite = "com.yap.tests.resources.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        return (store, directory, defaults)
    }

    private func turn(_ index: Int) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: "Speaker 1", text: "Sentence number \(index).",
            timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)), source: .ambient
        )
    }

    func testOneSentenceDecodesTheTimelineOnce() throws {
        let (store, _, _) = try makeStore()
        store.saveTurns((0..<500).map(turn))
        store.keepDecodedValues()
        _ = store.loadTurns()
        let before = store.decodeCount
        for index in 500..<520 {
            // What the app does for each: append, read back, and read again when the
            // notice of its own save comes round.
            store.appendTurn(turn(index))
            let turns = store.loadTurns()
            XCTAssertEqual(turns.last?.text, "Sentence number \(index).")
            XCTAssertEqual(store.loadTurns(), turns)
        }
        XCTAssertEqual(store.decodeCount - before, 20, "once a sentence; three times before")
    }

    func testAnotherProcessesSaveIsSeenAtOnce() throws {
        let (store, directory, defaults) = try makeStore()
        store.keepDecodedValues()
        let other = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        store.saveTurns([turn(1)])
        XCTAssertEqual(store.loadTurns().count, 1)
        for count in 2...30 {
            other.saveTurns((0..<count).map(turn))
            XCTAssertEqual(store.loadTurns().count, count)
        }
        // The same length of file, written in the same moment.
        other.saveTurns([turn(7)])
        XCTAssertEqual(store.loadTurns().map(\.text), ["Sentence number 7."])
        other.saveTurns([turn(8)])
        XCTAssertEqual(store.loadTurns().map(\.text), ["Sentence number 8."])
        store.deleteTurn(id: try XCTUnwrap(store.loadTurns().first).id)
        XCTAssertEqual(store.loadTurns(), [])
    }

    func testTheTimelineIsNotKeptTwice() throws {
        let (store, directory, defaults) = try makeStore()
        let key = "yap.shared.turns.v1"
        defaults.set(Data("[]".utf8), forKey: key)
        store.saveTurns([turn(1)])
        XCTAssertNil(defaults.object(forKey: key), "the copy an earlier build left goes with the first save")
        XCTAssertEqual(store.loadTurns().count, 1)

        // Where the file cannot be written, the defaults still have it.
        try FileManager.default.removeItem(at: directory)
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: nil))
        store.saveTurns([turn(1), turn(2)])
        XCTAssertNotNil(defaults.object(forKey: key))
        XCTAssertEqual(store.loadTurns().count, 2)
    }

    // MARK: - Where The App Asks

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The part of `text` between two markers, both of which have to be there.
    private func part(of text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), start)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
        return String(text[from.lowerBound..<to.lowerBound])
    }

    func testTheConversationLoopWaitsThenListensForAVoiceThenRecognizes() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let loop = try part(of: speech, from: "private func beginAmbientCapture(", to: "private nonisolated static func detectSounds(")
        let steps = ["for await captured in utterances", "await gate.waitForTurn()", "mayHoldVoice(captured.utterance.samples)",
                     "text = await self.transcribe(", "drains.end(captured.meetingId)\n            }", "releaseConversationModels()"]
        let places = try steps.map { try XCTUnwrap(loop.range(of: $0), $0).lowerBound }
        XCTAssertEqual(places, places.sorted())
        XCTAssertFalse(
            try part(of: speech, from: "func stopAmbientCapture() {", to: "private func transcribe(").contains("releaseConversationModels"),
            "released there, the last utterance loaded the tagger again for good"
        )
    }

    func testEveryDictationTakesAndGivesBackTheRecognizer() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(speech.contains("active = dictation\n        conversationGate.setDictating(true)"))
        // The one place a dictation ends: finished, failed, cancelled or replaced.
        XCTAssertTrue(speech.contains("active = nil\n        conversationGate.setDictating(false)"))
        XCTAssertEqual(speech.components(separatedBy: "active = nil\n").count - 1, 1)
        let drain = try part(of: speech, from: "func awaitAmbientDrain(", to: "return drained")
        XCTAssertTrue(drain.contains("beginUrgent()") && drain.contains("defer { conversationGate.endUrgent() }"))
    }

    func testTheFinalTranscriptionLooksAtNeitherHeatNorCadence() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let final = try part(of: speech, from: "private func transcribeWithParakeet(", to: "private enum ModelReadiness")
        XCTAssertFalse(final.contains("YapDeviceStrain") || final.contains("YapPartialCadence"))
    }

    // MARK: - Sending A Conversation To The Mac

    func testAConversationInAPocketIsSyncedOnceAMinute() {
        func syncs(inBackground: Bool, strain: YapDeviceStrain = .normal) -> Int {
            var last: Double?
            var due: Double?
            var count = 0
            // A turn every ten seconds for an hour.
            for now in 0..<3_600 {
                let now = Double(now)
                if let at = due, now >= at { count += 1; last = now; due = nil }
                guard Int(now) % 10 == 0 else { continue }
                let delay = YapConversationSync.delay(inBackground: inBackground, strain: strain, sinceLastSync: last.map { now - $0 })
                if delay > YapConversationSync.settle, let at = due, at <= now + delay { continue }
                due = now + delay
            }
            return count
        }
        XCTAssertGreaterThan(syncs(inBackground: false), 350, "on screen the Mac follows as before")
        XCTAssertLessThanOrEqual(syncs(inBackground: true), 61)
        XCTAssertGreaterThanOrEqual(syncs(inBackground: true), 50)
        XCTAssertLessThanOrEqual(syncs(inBackground: false, strain: .hot), 61)
    }

    func testTheFirstTurnAfterAWhileIsNotHeldBack() {
        XCTAssertEqual(YapConversationSync.delay(inBackground: true, strain: .normal, sinceLastSync: nil), YapConversationSync.settle)
        XCTAssertEqual(YapConversationSync.delay(inBackground: true, strain: .normal, sinceLastSync: 600), YapConversationSync.settle)
        XCTAssertEqual(YapConversationSync.delay(inBackground: true, strain: .normal, sinceLastSync: 20), 40)
        XCTAssertEqual(YapConversationSync.delay(inBackground: true, strain: .normal, sinceLastSync: -5), YapConversationSync.settle)
    }
}
