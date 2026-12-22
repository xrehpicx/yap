import XCTest
@testable import YapCore

// MARK: - Whole Words: The First One

final class YapAudioPreRollRingBufferTests: XCTestCase {
    /// Times in these tests are sums of powers of two, so they are exact.
    private let rate = YapAudioPreRollRingBuffer.sampleRate

    private func armed(capacity: Int = YapAudioPreRollRingBuffer.maximumSampleCount) -> YapAudioPreRollRingBuffer {
        let ring = YapAudioPreRollRingBuffer(capacity: capacity)
        ring.arm()
        return ring
    }

    private func ramp(_ range: Range<Int>) -> [Float] {
        range.map(Float.init)
    }

    func testItHoldsAtMostEightyFiveHundredthsOfASecond() {
        XCTAssertEqual(YapAudioPreRollRingBuffer.maximumSampleCount, 13_600)
        XCTAssertEqual(Double(YapAudioPreRollRingBuffer.maximumSampleCount) / rate, 0.85, accuracy: 1e-9)
        XCTAssertEqual(YapAudioPreRollRingBuffer(capacity: 1_000_000).capacity, 13_600, "nobody can ask for more")
        XCTAssertEqual(YapAudioPreRollRingBuffer(capacity: -4).capacity, 1)

        let ring = armed()
        for index in 0..<100 {
            ring.append([Float](repeating: 1, count: 1_024), startUptime: 100 + Double(index) * 0.064)
            XCTAssertLessThanOrEqual(ring.sampleCount, 13_600)
        }
        XCTAssertEqual(ring.sampleCount, 13_600)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1).count, 13_600)
    }

    func testItWrapsAroundAndKeepsTheNewestInOrder() {
        let ring = armed(capacity: 10)
        for start in stride(from: 1, to: 28, by: 3) {
            XCTAssertTrue(ring.append(ramp(start..<(start + 3)), startUptime: 64 + Double(start) / rate))
        }
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), ramp(18..<28))
    }

    func testABufferLargerThanTheRingLeavesItsNewestPartWithTheRightTime() {
        let ring = armed(capacity: 8)
        ring.append(ramp(0..<24), startUptime: 64)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), ramp(16..<24))
        XCTAssertEqual(ring.extractSamples(sinceUptime: 64 + 20 / rate), ramp(20..<24))
    }

    func testNothingFromBeforeTheTouchIsEverReturned() {
        let ring = armed()
        // Two buffers of an eighth of a second, 2,000 samples each.
        ring.append(ramp(0..<2_000), startUptime: 512)
        ring.append(ramp(2_000..<4_000), startUptime: 512.125)

        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.0625), ramp(1_000..<4_000))
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.125), ramp(2_000..<4_000), "on the border between two")
        XCTAssertEqual(ring.extractSamples(sinceUptime: 511), ramp(0..<4_000))
        // Halfway through sample 1,000: that one began before the touch.
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.0625 + 0.5 / rate).first, 1_001)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 512.25), [], "touched after all of it")
        XCTAssertEqual(ring.extractSamples(sinceUptime: 900), [])
    }

    func testTheTouchIsRespectedForEveryTimeWhateverHasWrapped() {
        let ring = armed(capacity: 1_000)
        for index in 0..<40 {
            let first = index * 77
            ring.append(ramp(first..<(first + 77)), startUptime: 4_096 + Double(first) / rate)
        }
        let end = 40 * 77
        for touched in stride(from: 0, to: end + 50, by: 13) {
            let samples = ring.extractSamples(sinceUptime: 4_096 + Double(touched) / rate)
            XCTAssertTrue(samples.allSatisfy { Int($0) >= touched }, "touched at \(touched)")
            // Most of these times have no exact binary form. Rounding may cost the one sample
            // on the border; it must never give one too many.
            let expected = max(0, min(1_000, end - touched))
            XCTAssertTrue((max(0, expected - 1)...expected).contains(samples.count), "\(samples.count) of \(expected)")
        }
    }

    func testClearingAndDisarmingOverwriteTheAudioWithZeros() {
        for wipe in [{ $0.clear() }, { $0.disarm() }] as [(YapAudioPreRollRingBuffer) -> Void] {
            let ring = armed()
            ring.append([Float](repeating: 0.5, count: 20_000), startUptime: 64)
            XCTAssertFalse(ring.isStorageZeroed)
            wipe(ring)
            XCTAssertTrue(ring.isStorageZeroed)
            XCTAssertEqual(ring.sampleCount, 0)
            XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [])
        }
    }

    func testNothingIsTakenInUnlessItIsArmed() {
        let ring = YapAudioPreRollRingBuffer()
        XCTAssertFalse(ring.isArmed)
        XCTAssertFalse(ring.append([1, 2], startUptime: 64))
        XCTAssertTrue(ring.isStorageZeroed)
    }

    func testTimesThatMakeNoSenseGiveNothing() {
        let ring = armed()
        for uptime in [Double.nan, .infinity, -.infinity, -1] {
            XCTAssertFalse(ring.append([1, 2], startUptime: uptime), "\(uptime)")
        }
        XCTAssertFalse(ring.append([], startUptime: 64))
        ring.append([1, 2], startUptime: 64)
        for uptime in [Double.nan, .infinity, -.infinity, -1, 0, .greatestFiniteMagnitude] {
            XCTAssertEqual(ring.extractSamples(sinceUptime: uptime), [], "\(uptime)")
        }
        XCTAssertEqual(YapAudioPreRollRingBuffer.clip([1, 2], startUptime: .nan, sinceUptime: 64), [])
    }

    func testAudioAfterAGapReplacesWhatWasThere() {
        let ring = armed()
        ring.append([1, 2], startUptime: 64)
        ring.append([3, 4], startUptime: 65)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [3, 4])
        ring.append([5, 6], startUptime: 32)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1), [5, 6], "the clock went back")
    }

    func testWhatIsKeptAboutBuffersIsBoundedToo() {
        let ring = armed()
        for index in 0..<2_000 {
            ring.append([Float(index)], startUptime: 64 + Double(index) / rate)
        }
        XCTAssertEqual(ring.sampleCount, YapAudioPreRollRingBuffer.maximumChunkCount)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 1).last, 1_999)
        XCTAssertEqual(ring.extractSamples(sinceUptime: 64 + 1_990 / rate), ramp(1_990..<2_000))
    }

    func testAddingToItAllocatesNothing() throws {
        let ring = armed()
        let samples = [Float](repeating: 0.5, count: 1_600)
        ring.append(samples, startUptime: 63.9)
        let count = try YapAllocationCounter.count {
            samples.withUnsafeBufferPointer { source in
                // Not `for`: without optimization its iterator allocates.
                var index = 0
                while index < 200 {
                    ring.append(source, startUptime: 64 + Double(index) * 0.1)
                    index += 1
                }
            }
        }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(ring.sampleCount, 13_600)
    }

    func testItCanBeWipedWhileTheAudioThreadIsWriting() {
        let ring = armed()
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            switch index % 4 {
            case 0: ring.clear()
            case 1: _ = ring.extractSamples(sinceUptime: 64)
            default: ring.append([Float](repeating: 1, count: 700), startUptime: 64 + Double(index) / 64)
            }
        }
        XCTAssertLessThanOrEqual(ring.sampleCount, 13_600)
        ring.disarm()
        XCTAssertTrue(ring.isStorageZeroed)
    }

    func testItIsArmedOnlyWithAWarmMicrophoneOnScreenAndUnlocked() {
        func isArmed(_ warm: Bool, _ running: Bool, _ locked: Bool, _ onScreen: Bool) -> Bool {
            YapPreRollPolicy.isArmed(
                keepsEngineWarm: warm, isEngineRunning: running, isPrivacyLocked: locked, isInForeground: onScreen
            )
        }
        XCTAssertTrue(isArmed(true, true, false, true))
        XCTAssertFalse(isArmed(false, true, false, true))
        XCTAssertFalse(isArmed(true, false, false, true))
        XCTAssertFalse(isArmed(true, true, true, true))
        XCTAssertFalse(isArmed(true, true, false, false))
    }

    func testATouchInTheFutureOrAtNoTimeIsNoTouch() {
        XCTAssertEqual(YapPreRollPolicy.touchDown(99.5, now: 100), 99.5)
        for touch in [nil, 100.5, 0, -1, Double.nan, .infinity] {
            XCTAssertNil(YapPreRollPolicy.touchDown(touch, now: 100))
        }
    }

    func testTheStartHapticStaysMaskedBehindRecoveredAudio() {
        var plain = YapSpeechActivityTracker()
        plain.ingest(vadProbability: 1, frameEnd: 0.3)
        XCTAssertTrue(plain.heardSpeech)

        var recovered = YapSpeechActivityTracker(recovered: 0.5)
        recovered.ingest(vadProbability: 1, frameEnd: 0.7)
        XCTAssertFalse(recovered.heardSpeech, "the haptic comes at half a second in this one")
        recovered.ingest(vadProbability: 1, frameEnd: 0.8)
        XCTAssertTrue(recovered.heardSpeech)
    }

    func testTheKeyboardCommandCarriesTheTouchAndReadsOlderOnes() throws {
        let command = YapKeyboardCommand(action: .startDictation, touchDownUptime: 1_234.5)
        let copy = try JSONDecoder().decode(YapKeyboardCommand.self, from: JSONEncoder().encode(command))
        XCTAssertEqual(copy.touchDownUptime, 1_234.5)

        XCTAssertNil(YapKeyboardCommand(action: .startDictation).touchDownUptime)
        let older = #"{"id":"6F1C2C0E-4D5B-4E0B-9B0B-0F2E3C4D5E6F","action":"startDictation","timestamp":0}"#
        XCTAssertNil(try JSONDecoder().decode(YapKeyboardCommand.self, from: Data(older.utf8)).touchDownUptime)
    }
}

// MARK: - Whole Words: Off The Audio Thread

/// Counts what the calling thread allocates, with the hook the allocation tools use.
private enum YapAllocationCounter {
    private typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    nonisolated(unsafe) private static var thread: pthread_t?
    nonisolated(unsafe) private static var counted = 0

    static func count(_ body: () -> Void) throws -> Int {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
            throw XCTSkip("this system has no malloc_logger")
        }
        let hook = symbol.assumingMemoryBound(to: Logger?.self)
        let previous = hook.pointee
        defer { hook.pointee = previous }
        thread = pthread_self()
        func measure(_ body: () -> Void) -> Int {
            counted = 0
            hook.pointee = { type, _, _, _, _, _ in
                // 2 is an allocation.
                if type & 2 != 0, pthread_equal(pthread_self(), YapAllocationCounter.thread) != 0 {
                    YapAllocationCounter.counted += 1
                }
            }
            body()
            hook.pointee = previous
            return counted
        }
        // It has to be able to see one, or a count of none says nothing.
        guard measure({ free(malloc(64)) }) > 0 else { throw XCTSkip("malloc_logger is not called") }
        return measure(body)
    }
}

final class YapAudioTapQueueTests: XCTestCase {
    private func write(
        _ queue: YapAudioTapQueue, _ samples: [Float], uptime: TimeInterval? = 1, at arrivedAt: TimeInterval = 1
    ) -> Bool {
        samples.withUnsafeBufferPointer {
            queue.write($0.baseAddress!, count: $0.count, uptime: uptime, arrivedAt: arrivedAt)
        }
    }

    private func taken(_ queue: YapAudioTapQueue) -> [Float] {
        var result: [Float] = []
        queue.take { samples, _ in result += samples }
        return result
    }

    func testClosedItCopiesNothingAndOpenItHandsOverInOrderAndWipes() {
        let queue = YapAudioTapQueue(capacity: 100)
        XCTAssertFalse(write(queue, [1, 2]), "closed until it is opened")
        XCTAssertTrue(queue.isStorageZeroed)
        queue.open()
        XCTAssertTrue(write(queue, [1, 2], uptime: 5))
        XCTAssertTrue(write(queue, [3], uptime: nil))
        XCTAssertFalse(queue.isStorageZeroed)
        var uptimes: [TimeInterval?] = []
        queue.take { _, packet in uptimes.append(packet.uptime) }
        XCTAssertEqual(uptimes, [5, nil])
        XCTAssertTrue(queue.isStorageZeroed)
        XCTAssertEqual(taken(queue), [])
    }

    func testClosingWipesWhatIsWaiting() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open()
        XCTAssertTrue(write(queue, [1, 2]))
        queue.closeAndDiscard()
        XCTAssertTrue(queue.isStorageZeroed)
        XCTAssertFalse(write(queue, [3]))
        queue.open()
        XCTAssertEqual(taken(queue), [])
    }

    func testNothingThatArrivesAtTheClosingTimeOrLaterIsTaken() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open(closesAt: 10.3)
        XCTAssertTrue(write(queue, [1], at: 10.29))
        XCTAssertFalse(write(queue, [2], at: 10.3))
        XCTAssertFalse(write(queue, [3], at: 11))
        XCTAssertEqual(taken(queue), [1])
        queue.open()
        XCTAssertTrue(write(queue, [4], at: 12), "opened again")
    }

    func testWhatMayWaitIsBounded() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open(limit: 10)
        XCTAssertTrue(write(queue, [Float](repeating: 1, count: 40)), "one buffer always fits")
        XCTAssertFalse(write(queue, [2]))
        XCTAssertEqual(taken(queue).count, 40)
        XCTAssertEqual(queue.refusedPacketCount, 1)
        XCTAssertFalse(write(queue, [Float](repeating: 1, count: 101)))
    }

    func testAReaderInTheWayCostsTheWriterNothing() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open()
        XCTAssertTrue(write(queue, [1], at: 1))
        queue.whileHoldingFirstLane {
            XCTAssertTrue(write(queue, [2], at: 2), "neither waits nor is lost")
        }
        XCTAssertTrue(write(queue, [3], at: 3))
        XCTAssertEqual(taken(queue), [1, 2, 3])
    }

    func testSmallBuffersAreHandedOverTogether() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open()
        for index in 1...7 {
            XCTAssertTrue(write(queue, [Float(index)], uptime: Double(index), at: Double(index)))
        }
        var pieces: [[Float]] = []
        var uptimes: [TimeInterval?] = []
        queue.take(joiningUpTo: 3, where: { _, next in next.arrivedAt != 5 }) { samples, packet in
            pieces.append(Array(samples))
            uptimes.append(packet.uptime)
        }
        XCTAssertEqual(pieces, [[1, 2, 3], [4], [5, 6, 7]])
        XCTAssertEqual(uptimes, [1, 4, 5], "the time of the first")
        XCTAssertTrue(queue.isStorageZeroed)
        // One that went into the other lane in between keeps its place.
        XCTAssertTrue(write(queue, [1], at: 1))
        queue.whileHoldingFirstLane { XCTAssertTrue(write(queue, [2], at: 2)) }
        XCTAssertTrue(write(queue, [3], at: 3))
        var order: [Float] = []
        queue.take(joiningUpTo: 100) { samples, _ in order += samples }
        XCTAssertEqual(order, [1, 2, 3])
    }

    func testEverySecondSampleOfInterleavedAudio() {
        let queue = YapAudioTapQueue(capacity: 100)
        queue.open()
        [Float]([1, 9, 2, 9, 3, 9]).withUnsafeBufferPointer {
            XCTAssertTrue(queue.write($0.baseAddress!, count: 3, stride: 2, uptime: nil))
        }
        XCTAssertEqual(taken(queue), [1, 2, 3])
    }

    func testWritingAllocatesNothing() throws {
        let queue = YapAudioTapQueue()
        queue.open()
        let samples = [Float](repeating: 0.5, count: 1_024)
        _ = write(queue, samples)
        var written = 0
        let count = try YapAllocationCounter.count {
            samples.withUnsafeBufferPointer { source in
                while written < 150, queue.write(source.baseAddress!, count: 1_024, uptime: 1) {
                    written += 1
                }
            }
        }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(written, 150)
    }

    func testNothingIsLostOrReorderedBetweenTwoThreads() {
        let queue = YapAudioTapQueue()
        queue.open()
        let total = 20_000
        // Fewer may be waiting than there is room for. What is lost then was lost to the
        // reader being in the way, and not to a full queue while this Mac was busy.
        let room = DispatchSemaphore(value: YapAudioTapQueue.maximumPacketCount - 100)
        let finished = expectation(description: "written")
        // Written by one thread, and read once that is done.
        nonisolated(unsafe) var lost = 0
        let writer = Thread {
            for index in 0..<total {
                room.wait()
                var value = Float(index)
                if !queue.write(&value, count: 1, uptime: nil) {
                    lost += 1
                    room.signal()
                }
            }
            finished.fulfill()
        }
        writer.start()
        var received: [Float] = []
        while !writer.isFinished {
            queue.take { samples, _ in
                received += samples
                room.signal()
            }
        }
        wait(for: [finished], timeout: 30)
        queue.take { samples, _ in
            received += samples
            // A semaphore that is let go of below its first value is a crash.
            room.signal()
        }
        XCTAssertEqual(queue.refusedPacketCount, 0)
        XCTAssertEqual(received, received.sorted())
        XCTAssertEqual(received.count + lost, total)
        // Against a reader that never rests, which the app has none of.
        XCTAssertLessThanOrEqual(lost, total / 1_000)
    }
}

// MARK: - Whole Words: The Last One

final class YapReleaseTailTests: XCTestCase {
    private func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
        (0..<Int(seconds * 16_000)).map { amplitude * sin(Float($0) * 0.15) }
    }

    private func quiet(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    /// Runs the wait as the speech service does, with `rest` still to come from the
    /// microphone. Returns how long the dictation stayed open.
    private func hold(after spoken: [Float], rest: [Float]) -> TimeInterval {
        var meter = YapReleaseSilenceMeter()
        meter.ingest(spoken)
        var held = 0.0
        var cursor = 0
        while YapReleaseTailPolicy.remainingHold(silenceSeconds: meter.silenceSeconds, heldSeconds: held) > 0 {
            held += 0.02
            let next = min(rest.count, cursor + 320)
            meter.ingest(Array(rest[cursor..<next]))
            cursor = next
        }
        return held
    }

    func testAfterAPauseItEndsAtOnce() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0.12, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 5, heldSeconds: 0), 0)
        XCTAssertEqual(hold(after: tone(1) + quiet(0.4), rest: quiet(1)), 0)
    }

    func testWithNothingSaidThereIsNothingToWaitFor() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: nil, heldSeconds: 0), 0)
        XCTAssertEqual(hold(after: quiet(1), rest: tone(1)), 0)
    }

    func testMidWordItWaitsForAHundredAndTwentyMillisecondsOfQuiet() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0), 0.12, accuracy: 1e-9)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0.05, heldSeconds: 0.1), 0.07, accuracy: 1e-9)
        XCTAssertEqual(hold(after: tone(1), rest: quiet(1)), 0.12, accuracy: 0.021)
        XCTAssertEqual(hold(after: tone(1), rest: tone(0.1) + quiet(1)), 0.22, accuracy: 0.021)
    }

    func testItNeverWaitsLongerThanThreeHundredMilliseconds() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0.3), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: 0.25), 0.05, accuracy: 1e-9)
        XCTAssertEqual(hold(after: tone(1), rest: tone(3)), 0.3, accuracy: 0.021)
        // The microphone has gone: no more audio, and it still ends.
        XCTAssertEqual(hold(after: tone(1), rest: []), 0.3, accuracy: 0.021)
    }

    func testNumbersThatMakeNoSenseEndItAtOnceOrStayWithinTheCap() {
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: .nan, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: .infinity, heldSeconds: 0), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: 0, heldSeconds: .nan), 0)
        XCTAssertEqual(YapReleaseTailPolicy.remainingHold(silenceSeconds: -3, heldSeconds: -3), 0.12, accuracy: 1e-9)
    }

    func testNoMoreThanThreeHundredMillisecondsOfAudioIsEverAdded() {
        XCTAssertEqual(YapReleaseTail.maximumSampleCount, 4_800)
        var tail = YapReleaseTail(releasedAt: 100)
        XCTAssertEqual(tail.closesAt, 100.3, accuracy: 1e-9)
        XCTAssertFalse(tail.isOver(silenceSeconds: 0))
        // Somebody who never stops talking, and nobody looking until it is far too late.
        XCTAssertEqual(tail.admit(1_600, arrivedAt: 100), 1_600)
        XCTAssertEqual(tail.admit(1_600, arrivedAt: 100.1), 1_600)
        XCTAssertFalse(tail.isOver(silenceSeconds: 0))
        XCTAssertEqual(tail.admit(160_000, arrivedAt: 100.2), 1_600)
        XCTAssertEqual(tail.admit(1, arrivedAt: 100.29), 0)
        XCTAssertTrue(tail.isOver(silenceSeconds: 0))
        XCTAssertTrue(YapReleaseTail(releasedAt: 1).isOver(silenceSeconds: 0.12))
        XCTAssertTrue(YapReleaseTail(releasedAt: 1).isOver(silenceSeconds: nil))
    }

    func testTheMeterReadsTheSameHoweverTheAudioArrives() throws {
        let audio = tone(0.5) + quiet(0.1)
        var whole = YapReleaseSilenceMeter()
        whole.ingest(audio)
        var pieces = YapReleaseSilenceMeter()
        for start in stride(from: 0, to: audio.count, by: 341) {
            pieces.ingest(Array(audio[start..<min(audio.count, start + 341)]))
        }
        XCTAssertEqual(whole, pieces)
        XCTAssertEqual(try XCTUnwrap(whole.silenceSeconds), 0.1, accuracy: 0.02)

        // One click is not a voice.
        var click = YapReleaseSilenceMeter()
        click.ingest(quiet(0.3) + tone(0.02, amplitude: 0.9) + quiet(0.02))
        XCTAssertNil(click.silenceSeconds)
    }
}

final class YapReleaseCutoffTests: XCTestCase {
    /// The capture as the app has it: the queue the microphone writes to, and the recording
    /// that is made of what the cutoff lets through.
    private final class Recording {
        let queue = YapAudioTapQueue()
        let cutoff = YapReleaseCutoff()
        private(set) var samples: [Float] = []

        init() {
            queue.open()
        }

        func deliver(_ value: Float, count: Int = 1_600, at arrivedAt: TimeInterval) {
            [Float](repeating: value, count: count).withUnsafeBufferPointer {
                _ = queue.write($0.baseAddress!, count: $0.count, uptime: nil, arrivedAt: arrivedAt)
            }
        }

        func drain() {
            queue.take(joiningUpTo: 1_600, where: { !self.cutoff.divides($0.arrivedAt, $1.arrivedAt) }) { audio, packet in
                samples += audio.prefix(cutoff.admit(audio.count, arrivedAt: packet.arrivedAt))
            }
        }
    }

    /// The main thread ends the dictation and is held up at once, before the queue is told
    /// when to close and before anybody has looked at what is in it. A second of audio,
    /// ten buffers of 1,600 samples, comes in meanwhile.
    func testAMainThreadThatStallsRightAfterTheReleaseAddsNoMoreThanThreeHundredMilliseconds() {
        for readerKeepsUp in [false, true] {
            let recording = Recording()
            recording.deliver(1, at: 99.9)
            recording.deliver(1, at: 99.99)
            XCTAssertEqual(recording.cutoff.release(clock: { 100 }), 100)
            for index in 0..<10 {
                recording.deliver(2, at: 100.05 + Double(index) * 0.1)
                if readerKeepsUp { recording.drain() }
            }
            recording.drain()
            XCTAssertEqual(recording.samples.filter { $0 == 1 }.count, 3_200, "said before the release")
            let added = recording.samples.filter { $0 == 2 }.count
            XCTAssertLessThanOrEqual(added, 4_800)
            XCTAssertEqual(added, 4_800, "what came in the 300 ms is kept")
        }
    }

    func testWhatArrivesTooLateIsNotAddedEvenWhenThereIsRoomForIt() {
        let recording = Recording()
        _ = recording.cutoff.release(clock: { 100 })
        recording.deliver(2, count: 100, at: 100.1)
        recording.deliver(3, count: 100, at: 100.3)
        recording.deliver(3, count: 100, at: 101)
        recording.drain()
        XCTAssertEqual(recording.samples, [Float](repeating: 2, count: 100))
    }

    func testSmallBuffersAcrossTheReleaseAreNotCountedAsOne() {
        // A hundredth of a second at a time, as a sink delivers it.
        let recording = Recording()
        for index in 0..<100 {
            recording.deliver(index < 50 ? 1 : 2, count: 160, at: 99.5 + (Double(index) + 0.5) * 0.01)
        }
        _ = recording.cutoff.release(clock: { 100 })
        recording.drain()
        XCTAssertEqual(recording.samples.filter { $0 == 1 }.count, 8_000)
        XCTAssertEqual(recording.samples.filter { $0 == 2 }.count, 4_800)
    }

    func testTheFirstReleaseCountsUntilTheNextDictation() {
        let cutoff = YapReleaseCutoff()
        XCTAssertNil(cutoff.tail)
        XCTAssertEqual(cutoff.admit(9_999, arrivedAt: 5), 9_999)
        XCTAssertFalse(cutoff.divides(1, 1_000))
        XCTAssertEqual(cutoff.release(clock: { 100 }), 100)
        XCTAssertEqual(cutoff.release(clock: { 200 }), 100)
        XCTAssertTrue(cutoff.divides(99.9, 100))
        XCTAssertTrue(cutoff.divides(100.2, 100.3))
        XCTAssertFalse(cutoff.divides(100, 100.2))
        cutoff.reset()
        XCTAssertNil(cutoff.tail)
        XCTAssertEqual(cutoff.admit(9_999, arrivedAt: 500), 9_999)
    }

    /// Whoever takes a buffer in that arrived after the release knows of the release, even
    /// when the thread that made it is stopped between reading the clock and saying so.
    func testNobodySeesAudioFromAfterTheReleaseWithoutTheRelease() {
        let cutoff = YapReleaseCutoff()
        let reading = DispatchSemaphore(value: 0)
        let finished = expectation(description: "released")
        Thread.detachNewThread {
            _ = cutoff.release(clock: {
                let now = YapAudioTapQueue.now()
                reading.signal()
                Thread.sleep(forTimeInterval: 0.05)
                return now
            })
            finished.fulfill()
        }
        reading.wait()
        XCTAssertEqual(cutoff.admit(16_000, arrivedAt: YapAudioTapQueue.now()), 4_800)
        wait(for: [finished], timeout: 10)
    }
}

// MARK: - Whole Words: As The App Has It

final class YapWholeWordsWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func slice(_ text: String, from start: String, to end: String) throws -> Substring {
        let first = try XCTUnwrap(text.range(of: start), start)
        let last = try XCTUnwrap(text.range(of: end, range: first.upperBound..<text.endIndex), end)
        return text[first.lowerBound..<last.lowerBound]
    }

    func testTheBufferIsWipedWithTheMicrophoneTheLockAndTheScreen() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(speech.contains("private(set) var keepsEngineWarm = false {\n        didSet { updatePreRoll() }"))
        XCTAssertTrue(try slice(speech, from: "var isEngineHot: Bool = false {", to: "noteAmbientCapturePause()").contains("updatePreRoll()"))
        // Locked, and off screen, until told otherwise.
        XCTAssertTrue(speech.contains("private var isPrivacyLocked = true"))
        XCTAssertTrue(speech.contains("private var isInForeground = false"))
        // In the same turn, not in a task of its own.
        let background = try slice(speech, from: "func handleDidEnterBackground()", to: "private func observeAudioSystem()")
        XCTAssertTrue(background.contains("MainActor.assumeIsolated"))
        XCTAssertFalse(background.contains("Task"))

        let model = try source("Yap/Services/YapDictationBridge.swift")
        let lock = try slice(model, from: "private func applyPrivacyLockEffects(", to: "if effects.stopsReadAloud")
        XCTAssertTrue(lock.contains("speechService.setPrivacyLocked(settings.privacyLockEnabled)"))
        XCTAssertTrue(model.contains("touchDownUptime: command.touchDownUptime"))
    }

    func testADictationOpenedPausedOrWithoutATouchRecoversNothing() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let begin = try slice(speech, from: "    func begin(\n", to: "func setPreRollArmed(")
        XCTAssertTrue(begin.contains("if let touchDown, !paused {"))
        XCTAssertTrue(begin.contains("preRoll.clear()"))
    }

    func testOnlyTheUserEndingADictationHoldsItOpen() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let stop = try slice(speech, from: "func stopDictation(reason:", to: "private func finishOnDevice(")
        XCTAssertTrue(stop.contains("guard reason == .user, box.holdOpenForLastWord("))
        // The cutoff is the first thing that happens, ahead of the log and every callback.
        let body = try XCTUnwrap(stop.range(of: "{\n")).upperBound
        let first = stop[body...].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.hasPrefix("//") }
        XCTAssertEqual(first, "let releasedAt = box.release()")
        // Cancelled while it is held open: nothing is read.
        XCTAssertTrue(stop.contains("guard self.active?.id == id else { return }"))
        // The stop sound comes after the microphone has closed, so it is never recorded.
        let closed = try XCTUnwrap(stop.range(of: "let samples = box.end()"))
        XCTAssertNotNil(stop.range(of: "dictation.onCaptureStopped?()", range: closed.upperBound..<stop.endIndex))
    }

    func testTheAudioCallbackOnlyCopiesAndReadsNoObjects() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let ambient = try source("Yap/Services/YapAmbientCapture.swift")
        // A tap is handed objects, and there is no reading those without Objective-C.
        for text in [speech, ambient] {
            for call in ["installTap(", "AVAudioNodeTapBlock", "time: AVAudioTime", "AVAudioTime.seconds("] {
                XCTAssertFalse(text.contains(call), call)
            }
        }
        XCTAssertTrue(speech.contains("receiverBlock: Self.makeReceiver("))
        XCTAssertTrue(speech.contains("engine.connect(input, to: sink, format: format)"))
        let callback = try slice(speech, from: "private static func makeReceiver(", to: "private enum SessionRelease")
        XCTAssertTrue(callback.contains("box.write(data, frameCount: frameCount, at: time, source: source)"))
        XCTAssertTrue(callback.contains("ambient.write(data, frameCount: frameCount, at: time, source: ambientSource)"))
        // Both boxes pass it straight on, and the feed copies it into memory it has.
        for box in [speech, ambient] {
            XCTAssertTrue(box.contains("        feed.write(data, frameCount: frameCount, at: time, source: source)\n    }\n"))
        }
        let write = try slice(ambient, from: "    func write(\n", to: "// MARK: Under The Owner's Lock")
        let queue = try source("YapCore/Sources/YapCore/YapAudioTapQueue.swift")
        let copying = try slice(queue, from: "// MARK: The Audio Thread", to: "// MARK: The Reading Side")
        for part in [callback, write, copying] {
            for call in ["lock()", "unfair_lock_lock", "AVAudioPCMBuffer(", "Array(", "[Float]", ".async", ".sync",
                         "signal", "yapLog("] {
                XCTAssertFalse(part.contains(call), call)
            }
        }
    }

    /// The privacy boundary does not rest on what the hardware means by its time stamp.
    func testAudioIsNeverTakenToBeNewerThanItCanBe() throws {
        let feed = try source("Yap/Services/YapAmbientCapture.swift")
        XCTAssertTrue(feed.contains("packet.uptime.map { min($0, packet.arrivedAt - Double(packet.count) / rate) }"))
    }

    func testTheConverterIsFedInPiecesItDoesNotHoldBack() throws {
        let feed = try source("Yap/Services/YapAmbientCapture.swift")
        XCTAssertTrue(feed.contains("private static let pieceFrames = 1_024\n"))
        XCTAssertTrue(feed.contains("let frames = min(samples.count - offset, Self.pieceFrames)"))
    }

    func testTheLastWordIsShutWithoutTheMainThread() throws {
        let speech = try source("Yap/Services/YapSpeechService.swift")
        let hold = try slice(speech, from: "func holdOpenForLastWord(", to: "/// Forgets the tail of the capture that was.")
        XCTAssertTrue(hold.contains("DispatchSource.makeTimerSource(flags: .strict, queue: feed.queue)"))
        XCTAssertFalse(hold.contains("MainActor"))
        XCTAssertFalse(hold.contains(".main"))
        XCTAssertTrue(speech.contains("feed.open(closesAt: tail?.closesAt ?? .infinity, isUrgent: tail != nil)"))
        XCTAssertTrue(speech.contains("feed.drain(dividing: cutoff.divides) { audio in"))
        XCTAssertTrue(speech.contains("let admitted = cutoff.admit(samples.count, arrivedAt: audio.arrivedAt)"))
    }

    func testDeliveredTextIsResolvedAndStoredTextIsNot() throws {
        let model = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(model.contains("YapRelativeDateResolver.textForDelivery(text, startedAt: startedAt, endedAt: endedAt)"))
        XCTAssertTrue(model.contains("self?.context?.endedAt = Date()"))

        let deliver = try slice(model, from: "private func deliverDictation(", to: "private func failDictation(")
        let stored = try XCTUnwrap(deliver.range(of: "store.appendDictation(item)"))
        let resolved = try XCTUnwrap(deliver.range(of: "let delivered = context.textForDelivery(formatted)"))
        XCTAssertLessThan(stored.lowerBound, resolved.lowerBound)
        XCTAssertTrue(deliver[..<stored.lowerBound].contains("formattedText: formatted,"))
        // Every way out: the keyboard, the clipboard, the island, the Mac and the sandbox.
        let out = deliver[resolved.upperBound...]
        for way in ["finalText: delivered,", "UIPasteboard.general.string = delivered", "deliverIslandDictation(outgoing,",
                    "deliverToMac(outgoing)", "quickDictate = .copied(delivered)", "context.onSandboxResult?(delivered)"] {
            XCTAssertTrue(out.contains(way), way)
        }
        XCTAssertFalse(out.contains("= formatted\n"))
        XCTAssertFalse(out.contains("(formatted)"))

        let unpolished = try slice(model, from: "private func keepUnpolishedDictation(", to: "private var isIslandDeliveryPending")
        XCTAssertTrue(unpolished.contains("formattedText: text,"))
        XCTAssertTrue(unpolished.contains("UIPasteboard.general.string = delivered"))
    }

    func testNothingOfItIsWrittenOrLoggedAndYapCoreStaysOnFoundation() throws {
        for file in ["YapAudioPreRollRingBuffer", "YapAudioTapQueue", "YapRelativeDateResolver", "YapCodeScanner", "YapTextUnits"] {
            let text = try source("YapCore/Sources/YapCore/\(file).swift")
            let imports = text.components(separatedBy: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], file)
            for call in ["yapLog(", "print(", "write(to", "FileManager", "UserDefaults", "NSDataDetector("] {
                XCTAssertFalse(text.contains(call), "\(file): \(call)")
            }
        }
    }
}

// MARK: - Tomorrow, Resolved

final class YapRelativeDateResolverTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func calendar(_ zone: String = "America/Los_Angeles") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        return calendar
    }

    private func date(_ text: String, _ calendar: Calendar) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return try XCTUnwrap(formatter.date(from: text), text)
    }

    /// Said on Monday, December 14, 2026 and used on Thursday the 17th, unless told otherwise.
    private func resolve(
        _ text: String,
        said: String = "2026-12-14 10:00",
        now: String = "2026-12-17 09:00",
        zone: String = "America/Los_Angeles",
        locale: Locale? = nil
    ) throws -> String {
        let calendar = try calendar(zone)
        return YapRelativeDateResolver.resolve(
            text: text,
            recordedAt: try date(said, calendar),
            now: try date(now, calendar),
            calendar: calendar,
            locale: locale ?? english
        )
    }

    private func assertUntouched(_ texts: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for text in texts {
            XCTAssertEqual(try resolve(text), text, file: file, line: line)
        }
    }

    func testMondaysTomorrowIsTuesdayOnThursday() throws {
        XCTAssertEqual(try resolve("I'll send it tomorrow"), "I'll send it Tuesday")
        XCTAssertEqual(try resolve("I sent it yesterday."), "I sent it Sunday.")
        XCTAssertEqual(try resolve("Shipping today!"), "Shipping Monday!")
        XCTAssertEqual(try resolve("See you tonight"), "See you Monday night")
        XCTAssertEqual(try resolve("We met this morning, briefly"), "We met Monday morning, briefly")
        XCTAssertEqual(try resolve("Free this evening?"), "Free Monday evening?")
        XCTAssertEqual(try resolve("Call me tomorrow morning at 9"), "Call me Tuesday morning at 9")
        XCTAssertEqual(try resolve("the day after tomorrow works"), "Wednesday works")
        XCTAssertEqual(try resolve("It broke the day before yesterday"), "It broke Saturday")
    }

    func testOnTheDayItWasSaidNothingChanges() throws {
        let text = "Tomorrow, not today. Maybe tonight."
        XCTAssertEqual(try resolve(text, now: "2026-12-14 23:59"), text)
        XCTAssertEqual(try resolve(text, now: "2026-12-14 10:00"), text)
        XCTAssertEqual(try resolve(text, now: "2026-12-10 10:00"), text, "said later than now")
    }

    func testADayThatIsTodayOrTomorrowByNowIsCalledThat() throws {
        XCTAssertEqual(try resolve("I'll send it tomorrow", now: "2026-12-15 08:00"), "I'll send it today")
        XCTAssertEqual(try resolve("Tomorrow morning is best", now: "2026-12-15 08:00"), "This morning is best")
        XCTAssertEqual(try resolve("Dinner tomorrow night", now: "2026-12-15 08:00"), "Dinner tonight")
        XCTAssertEqual(try resolve("the day after tomorrow", now: "2026-12-15 08:00"), "tomorrow")
    }

    func testCaseAndPunctuationAreKept() throws {
        XCTAssertEqual(try resolve("Tomorrow, I'll call. Yesterday I didn't."), "Tuesday, I'll call. Sunday I didn't.")
        XCTAssertEqual(try resolve("SEND IT TOMORROW!"), "SEND IT TUESDAY!")
        XCTAssertEqual(try resolve("(tomorrow)—“today”…"), "(Tuesday)—“Monday”…")
        XCTAssertEqual(try resolve("tomorrow's build, today’s notes"), "Tuesday's build, Monday’s notes")
        XCTAssertEqual(try resolve("Plan:\n- Tomorrow: ship 🚀\n- today or tomorrow"), "Plan:\n- Tuesday: ship 🚀\n- Monday or Tuesday")
        XCTAssertEqual(try resolve("  tomorrow  "), "  Tuesday  ")
    }

    func testWhatCouldMeanAnotherDayIsLeftAlone() throws {
        try assertUntouched([
            "", "Nothing about days here.",
            "Let's do next Friday", "this Friday", "last night was fun", "in two days", "next week", "this weekend",
            "a tomorrow-ish plan", "todays", "https://yap.app/today", "mail today@yap.app", "today.com",
            "I read it in USA Today", "USA TODAY", "Watch The Day After Tomorrow", "The Today Show",
            "like there's no tomorrow", "here today, gone tomorrow",
            "tomorrow, Tuesday, at noon", "tomorrow morning, Tuesday", "tomorrow week"
        ])
        // Only the part that is certain.
        XCTAssertEqual(try resolve("Not next Friday but tomorrow"), "Not next Friday but Tuesday")
        XCTAssertEqual(try resolve("I'm gone tomorrow"), "I'm gone Tuesday")
    }

    func testLinksAddressesAndCodeAreNeverChanged() throws {
        try assertUntouched([
            "https://example.org/?when=tomorrow", "https://example.org/path?day=today&next=tomorrow",
            "HTTPS://EXAMPLE.ORG/?WHEN=TOMORROW", "<https://example.org/?when=tomorrow>",
            "(https://example.org/?when=tomorrow).", "https://example.org/?q=a+tomorrow", "https://example.org/#today",
            "https://example.org/?q=due%20tomorrow", "https://example.org/a,tomorrow,b", "https://example.org/(tomorrow)",
            "[the plan](https://example.org/?when=tomorrow)", "example.org?tomorrow", "example.org:tomorrow",
            "www.tomorrow-news.com", "yap://open?day=today", "mailto:me@yap.app?subject=today", "C:\\tomorrow",
            "when=tomorrow", "{tomorrow}", "$tomorrow", "days[today]", "due(tomorrow)", "is:due-today", "run `due tomorrow` now"
        ])
        // Only the link stays as it is.
        XCTAssertEqual(
            try resolve("Tomorrow, see https://example.org/?when=tomorrow today."),
            "Tuesday, see https://example.org/?when=tomorrow Monday."
        )
        XCTAssertEqual(try resolve("Ready today? Yes: tomorrow; \"tomorrow\"."), "Ready Monday? Yes: Tuesday; \"Tuesday\".")
    }

    func testCodeIsNeverChanged() throws {
        // The four from the review.
        try assertUntouched([
            "let tomorrow = 42", "const today = new Date()", "if (tomorrow) { return today; }", "var arr = [today]"
        ])
        // Backticks, however many.
        try assertUntouched([
            "`tomorrow`", "``tomorrow``", "`` a ` tomorrow ``", "```tomorrow```", "Run ``let x = `due` tomorrow`` now",
            "```\nsend it tomorrow\n```", "```swift\ntomorrow\n\ntoday\n```", "~~~\ntomorrow is here\n~~~",
            "````\n```\ntomorrow\n```\ntoday\n````", "```\nnever closed, tomorrow"
        ])
        // Declarations and statements.
        try assertUntouched([
            "let tomorrow: Date", "let tomorrow;", "var tomorrow", "private var today: Date?", "static let today = Date()",
            "func tomorrow() -> Date", "func today", "def tomorrow():", "def tomorrow(self):", "class tomorrow {",
            "class tomorrow", "struct today: Codable {", "enum tomorrow { case a }", "type today = string", "return today;",
            "return tomorrow", "  return today + 1", "foo(); return today;", "return isLate ? tomorrow : today;",
            "return (today)", "import today", "import tomorrow from './days'", "import { today } from \"./days\"",
            "from days import today", "export default today", "export { today, tomorrow }", "throw tomorrow;", "today;"
        ])
        // Assigning and comparing.
        try assertUntouched([
            "x = tomorrow", "tomorrow = x", "day = \"tomorrow\"", "tomorrow == x", "x === today", "today !== x",
            "today != tomorrow", "x <= today", "today += 1", "today++", "const day = late ? tomorrow : today",
            "this.day = pick(late, today)", "String day = late ? tomorrow : today;", "late && today", "x := today",
            "let [today, tomorrow] = days", "WHERE due = today"
        ])
        // Calls, conditions, blocks, lists and closures.
        try assertUntouched([
            "print(today)", "print(day, today)", "plan( today )", "days[ tomorrow ]", "[today]", "[today, tomorrow]",
            "[\"today\", \"tomorrow\"]", "if (tomorrow) return;", "if(tomorrow)", "if (late && tomorrow)", "} else if (tomorrow) {",
            "while (today) { wait }", "if tomorrow {", "if tomorrow:", "x => today", "tomorrow => 3", "() -> today",
            "(day, today) => day", "{ today }", "{\"due\": \"tomorrow\"}", "function f() {\n  // back tomorrow\n  return today\n}"
        ])
        // Only the code stays as it is.
        XCTAssertEqual(
            try resolve("Tomorrow I'll fix `let tomorrow = 1` and ``today``, not today."),
            "Tuesday I'll fix `let tomorrow = 1` and ``today``, not Monday."
        )
        XCTAssertEqual(
            try resolve("Ship tomorrow:\n```\nlet today = 1\n```\nThanks, back today"),
            "Ship Tuesday:\n```\nlet today = 1\n```\nThanks, back Monday"
        )
        XCTAssertEqual(try resolve("Try this tomorrow.\nlet today = 1\nDone today."), "Try this Tuesday.\nlet today = 1\nDone Monday.")
    }

    func testSentencesThatLookALittleLikeCodeAreStillSentences() throws {
        for (text, expected) in [
            ("Let's meet (tomorrow) at 3", "Let's meet (Tuesday) at 3"),
            ("tomorrow, I'll send it", "Tuesday, I'll send it"),
            ("Let's meet (maybe tomorrow, maybe not) at 3", "Let's meet (maybe Tuesday, maybe not) at 3"),
            ("Let me know if (tomorrow) works", "Let me know if (Tuesday) works"),
            ("If (tomorrow) works, say so", "If (Tuesday) works, say so"),
            ("I have class tomorrow", "I have class Tuesday"),
            ("I have class tomorrow; gym after", "I have class Tuesday; gym after"),
            ("I'll return tomorrow.", "I'll return Tuesday."),
            ("I'll return tomorrow; she won't", "I'll return Tuesday; she won't"),
            ("Return tomorrow", "Return Tuesday"),
            ("Return it today or tomorrow.", "Return it Monday or Tuesday."),
            ("Let today be the day", "Let Monday be the day"),
            ("let tomorrow be better", "let Tuesday be better"),
            ("Can you type today's date?", "Can you type Monday's date?"),
            ("They import tomorrow and export today.", "They import Tuesday and export Monday."),
            ("Just in case tomorrow is busy", "Just in case Tuesday is busy"),
            ("While today was fun, tomorrow won't be", "While Monday was fun, Tuesday won't be"),
            ("For tomorrow: bring snacks", "For Tuesday: bring snacks"),
            ("Tomorrow; not today", "Tuesday; not Monday"),
            ("See you tomorrow :) or today =)", "See you Tuesday :) or Monday =)"),
            ("I'm sad :( see you tomorrow (or today)", "I'm sad :( see you Tuesday (or Monday)"),
            ("Bring item(s) tomorrow", "Bring item(s) Tuesday"),
            ("1) call Raj tomorrow\n2) rest today", "1) call Raj Tuesday\n2) rest Monday"),
            ("- [ ] call Raj tomorrow\n- [x] done today", "- [ ] call Raj Tuesday\n- [x] done Monday"),
            ("[He said he'd come tomorrow]", "[He said he'd come Tuesday]"),
            ("Hi {name}, see you tomorrow", "Hi {name}, see you Tuesday"),
            ("Salt & pepper today & tomorrow", "Salt & pepper Monday & Tuesday"),
            ("If x = 3, we ship tomorrow", "If x = 3, we ship Tuesday"),
            ("rock `n roll tomorrow", "rock `n roll Tuesday"),
            ("Done today? Yes; tomorrow - maybe", "Done Monday? Yes; Tuesday - maybe")
        ] {
            XCTAssertEqual(try resolve(text), expected)
        }
    }

    /// The patterns must not take forever on a text that is made to make them.
    func testALongTextFullOfPunctuationIsReadQuickly() throws {
        for piece in ["`", "(", "[", "{", " ", "= ", "a = ", "&& ", "if (", "a,", "return ", "`a``"] {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = try resolve(String(repeating: piece, count: 5_000) + " tomorrow")
            let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000_000
            XCTAssertLessThan(seconds, 5, piece)
        }
    }

    /// What it takes of this thread's own time, which other work on the Mac does not add to.
    /// The best of a few, as a busy Mac slows that down too. One that is far off is not tried
    /// again: it used to take more than a minute.
    private func milliseconds(within limit: Double, _ body: () throws -> Void) rethrows -> Double {
        var best = Double.infinity
        for _ in 0..<10 where best >= limit {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            try body()
            best = min(best, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000)
            if best > limit * 20 { break }
        }
        return best
    }

    func testFiveThousandTomorrowsInOneLineAreResolvedAtOnce() throws {
        let text = String(repeating: "tomorrow ", count: 5_000)
        var result = ""
        let time = try milliseconds(within: 100) { result = try resolve(text) }
        print("5,000 tomorrows: \(time) ms")
        XCTAssertTrue(result == String(repeating: "Tuesday ", count: 5_000))
        XCTAssertLessThan(time, 100)
    }

    /// Each has a word to look at 5,000 times, in a line that gives every check something to
    /// read. None may read the line again for each.
    func testFiveThousandDaysAmongCodeAreResolvedAtOnceToo() throws {
        for (piece, expected) in [
            ("tomorrow,", "Tuesday,"),
            ("Tomorrow. ", "Tuesday. "),
            ("tomorrow\n", "Tuesday\n"),
            ("no tomorrow ", "no tomorrow "),
            ("`tomorrow` ", "`tomorrow` "),
            ("[so tomorrow ", "[so Tuesday "),
            ("[so tomorrow] ", "[so Tuesday] "),
            ("f(tomorrow) ", "f(tomorrow) "),
            ("tomorrow          ", "Tuesday          "),
            ("a/tomorrow ", "a/tomorrow "),
            ("{return tomorrow ? a ", "{return Tuesday ? a "),
            ("if (tomorrow ", "if (Tuesday "),
            ("```\ntomorrow\n```\n", "```\ntomorrow\n```\n")
        ] {
            var result = ""
            let time = try milliseconds(within: 500) { result = try resolve(String(repeating: piece, count: 5_000)) }
            XCTAssertTrue(result == String(repeating: expected, count: 5_000), piece)
            XCTAssertLessThan(time, 500, piece)
        }
    }

    func testNamesAndSayingsStayInAnyCapitals() throws {
        let phrases = [
            "The Day After Tomorrow", "Day After Tomorrow", "Tomorrow Never Dies", "Tomorrow Never Knows",
            "USA Today", "The Today Show", "The Tonight Show", "Edge of Tomorrow", "The Tomorrow War",
            "No Tomorrow", "Here Today, Gone Tomorrow", "Tomorrow Is Another Day", "Yesterday Once More"
        ]
        try assertUntouched(phrases)
        try assertUntouched(phrases.map { $0.uppercased() })
        try assertUntouched(phrases.map { "WATCH " + $0.uppercased() + "!" })
        // In small letters "the day after tomorrow" is a day like any other.
        try assertUntouched(phrases.dropFirst(2).map { $0.lowercased() })
        try assertUntouched(["THE Day after TOMORROW", "tomorrow NEVER dies", "tomorrow\nnever dies", "I WASN'T BORN YESTERDAY"])
        XCTAssertEqual(try resolve("The day after tomorrow works"), "Wednesday works")
        XCTAssertEqual(try resolve("I never said tomorrow"), "I never said Tuesday")
    }

    /// What `YapAppModel` hands over, by way of the same call.
    private func deliver(_ text: String, started: String, ended: String?, now: String) throws -> String {
        let calendar = try calendar()
        return YapRelativeDateResolver.textForDelivery(
            text, startedAt: try date(started, calendar), endedAt: try ended.map { try date($0, calendar) },
            now: try date(now, calendar), calendar: calendar, locale: english
        )
    }

    func testADictationIsHandedOverAsItWasSaidUnlessTheDayHasChanged() throws {
        let text = "I'll send it tomorrow"
        XCTAssertEqual(try deliver(text, started: "2026-12-14 10:00", ended: "2026-12-14 10:01", now: "2026-12-14 10:01"), text)
        // Said just before midnight and handed over just after it.
        XCTAssertEqual(
            try deliver(text, started: "2026-12-14 23:58", ended: "2026-12-14 23:59", now: "2026-12-15 00:00"), "I'll send it today"
        )
        // iOS suspended Yap in the middle of the clean-up.
        XCTAssertEqual(
            try deliver(text, started: "2026-12-14 23:00", ended: "2026-12-14 23:01", now: "2026-12-17 08:00"), "I'll send it Tuesday"
        )
        // Still talking at midnight: on which side "tomorrow" was said, nobody knows.
        XCTAssertEqual(try deliver(text, started: "2026-12-14 23:58", ended: "2026-12-15 00:02", now: "2026-12-15 00:03"), text)
        XCTAssertEqual(try deliver(text, started: "2026-12-14 23:58", ended: nil, now: "2026-12-15 00:03"), text)
        XCTAssertEqual(try deliver("No days in it.", started: "2026-12-14 23:58", ended: "2026-12-14 23:59", now: "2026-12-15 00:00"), "No days in it.")
    }

    func testAfterMidnightTomorrowIsAnyonesGuess() throws {
        XCTAssertEqual(try resolve("I'll do it tomorrow", said: "2026-12-14 01:30"), "I'll do it tomorrow")
        XCTAssertEqual(try resolve("I'll do it tomorrow", said: "2026-12-14 04:00"), "I'll do it Tuesday")
    }

    func testAcrossAWeekendItIsADayAndAfterAWeekADate() throws {
        // Friday's tomorrow, on Tuesday.
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-11 10:00", now: "2026-12-15 10:00"), "Saturday")
        XCTAssertEqual(try resolve("today", now: "2026-12-20 10:00"), "Monday", "six days ago")
        XCTAssertEqual(try resolve("today", now: "2026-12-21 10:00"), "December 14", "a week ago it would read as today's name")
        XCTAssertEqual(try resolve("Dinner tonight.", now: "2026-12-28 10:00"), "Dinner the night of December 14.")
        XCTAssertEqual(
            try resolve("today", now: "2026-12-28 10:00", locale: Locale(identifier: "en_GB")), "14 December"
        )
    }

    func testAcrossTheNewYear() throws {
        // Thursday, December 31.
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-31 10:00", now: "2027-01-03 10:00"), "Friday")
        XCTAssertEqual(try resolve("tomorrow", said: "2026-12-31 10:00", now: "2027-01-20 10:00"), "January 1")
        XCTAssertEqual(try resolve("today", said: "2026-12-31 10:00", now: "2027-01-20 10:00"), "December 31, 2026")
        XCTAssertEqual(try resolve("yesterday", said: "2028-03-01 10:00", now: "2028-03-20 10:00"), "February 29")
    }

    func testDaysAreCountedByTheCalendarWhenTheClocksChange() throws {
        // Los Angeles: March 14, 2027 has 23 hours and November 1, 2026 has 25.
        XCTAssertEqual(try resolve("tomorrow", said: "2027-03-13 23:30", now: "2027-03-15 00:15"), "Sunday")
        XCTAssertEqual(try resolve("tomorrow", said: "2027-03-13 23:30", now: "2027-03-14 23:30"), "today")
        XCTAssertEqual(try resolve("tomorrow", said: "2026-10-31 23:30", now: "2026-11-02 00:15"), "Sunday")
        // Santiago puts its clocks forward at midnight: September 6, 2026 begins at one.
        XCTAssertEqual(
            try resolve("tomorrow", said: "2026-09-05 12:00", now: "2026-09-08 12:00", zone: "America/Santiago"), "Sunday"
        )
    }

    func testTheCalendarsTimeZoneSaysWhichDayItIs() throws {
        let pacific = try calendar()
        let tokyo = try calendar("Asia/Tokyo")
        let said = try date("2026-12-14 20:00", pacific)
        let now = try date("2026-12-17 20:00", pacific)
        func resolved(_ calendar: Calendar) -> String {
            YapRelativeDateResolver.resolve(text: "tomorrow", recordedAt: said, now: now, calendar: calendar, locale: english)
        }
        XCTAssertEqual(resolved(pacific), "Tuesday")
        XCTAssertEqual(resolved(tokyo), "Wednesday", "it was Tuesday afternoon there")
    }

    func testOnlyEnglishIsRewrittenAndBrokenDatesAreHarmless() throws {
        XCTAssertEqual(try resolve("tomorrow", locale: Locale(identifier: "de_DE")), "tomorrow")
        let calendar = try calendar()
        for broken in [Date(timeIntervalSinceReferenceDate: .nan), .distantPast.addingTimeInterval(-1e15),
                       Date(timeIntervalSinceReferenceDate: .infinity)] {
            XCTAssertEqual(YapRelativeDateResolver.resolve(
                text: "tomorrow", recordedAt: broken, now: Date(), calendar: calendar, locale: english
            ), "tomorrow")
        }
    }
}
