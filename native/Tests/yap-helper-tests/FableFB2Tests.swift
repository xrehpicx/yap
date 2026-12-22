import XCTest
@testable import yap_helper

final class FableFB2Tests: XCTestCase {
    private let open = MacSeamlessPrivacyState.unlocked
    /// Every way the locks can stand in which nothing may get out.
    private let shut: [MacSeamlessPrivacyState?] = [
        nil,
        .locked,
        MacSeamlessPrivacyState(privacyLockEnabled: true, vaultLocked: false),
        MacSeamlessPrivacyState(privacyLockEnabled: false, vaultLocked: true)
    ]

    // MARK: - Knock to Keep

    /// Strength over time, sampled at 100 Hz: a hum of 0.01 and what `knocks` adds to it.
    private func tapped(
        _ detector: inout MacKnockDetector, at knocks: [Double], strength: [Double] = [],
        from start: Double = 0, until end: Double, length: Double = 0.03
    ) -> [MacKnockKeepTrigger] {
        var out: [MacKnockKeepTrigger] = []
        for step in 0..<Int(((end - start) * 100).rounded()) {
            let time = start + Double(step) / 100
            var value = 0.01
            for (index, knock) in knocks.enumerated() where time >= knock - 0.001 && time < knock + length - 0.001 {
                value = index < strength.count ? strength[index] : 1
            }
            if let trigger = detector.ingest(strength: value, at: time, locks: open) { out.append(trigger) }
        }
        return out
    }

    func testTwoTapsKeepTheMomentOnce() throws {
        var detector = MacKnockDetector(tuning: .deviceTap)
        let triggers = tapped(&detector, at: [1, 1.25], until: 5)
        XCTAssertEqual(triggers.count, 1)
        let trigger = try XCTUnwrap(triggers.first)
        XCTAssertEqual(trigger.firstKnockAt, 1, accuracy: 0.011)
        XCTAssertEqual(trigger.secondKnockAt, 1.25, accuracy: 0.011)
        XCTAssertEqual(trigger.confirmedAt, 1.57, accuracy: 0.03)
    }

    func testTheSameSamplesAlwaysGiveTheSameAnswer() {
        var one = MacKnockDetector(tuning: .deviceTap)
        var other = one
        XCTAssertEqual(tapped(&one, at: [1, 1.3, 4, 4.2], until: 8), tapped(&other, at: [1, 1.3, 4, 4.2], until: 8))
        XCTAssertEqual(one, other)
    }

    func testASingleBumpKeepsNothing() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        XCTAssertEqual(tapped(&detector, at: [1, 3, 5], until: 8), [])
    }

    func testTooCloseTooFarAndTooManyKeepNothing() {
        for knocks in [[1, 1.08], [1, 1.7], [1, 1.25, 1.5], [1, 1.25, 1.5, 1.75]] {
            var detector = MacKnockDetector(tuning: .deviceTap)
            XCTAssertEqual(tapped(&detector, at: knocks, until: 5), [], "\(knocks)")
        }
    }

    func testTypingKeepsNothing() {
        for interval in [0.09, 0.14, 0.2, 0.28] {
            var detector = MacKnockDetector(tuning: .deviceTap)
            let keys = (0..<60).map { 1 + Double($0) * interval }
            XCTAssertEqual(tapped(&detector, at: keys, until: 25), [], "\(interval)")
        }
    }

    func testALightTouchAfterAHardKnockIsNotTheSecond() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        XCTAssertEqual(tapped(&detector, at: [1, 1.25], strength: [4, 0.6], until: 4), [])
    }

    func testPickingThePhoneUpKeepsNothing() {
        // Two slow swells, as strong as a knock.
        var detector = MacKnockDetector(tuning: .deviceTap)
        for step in 0..<500 {
            let time = Double(step) / 100
            let swell = time > 1 && time < 1.8 ? abs(sin((time - 1) * .pi / 0.4)) * 1.5 : 0
            XCTAssertNil(detector.ingest(strength: 0.01 + swell, at: time, locks: open))
        }
    }

    func testACooldownFollowsATrigger() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        XCTAssertEqual(tapped(&detector, at: [1, 1.25, 2, 2.25], until: 4).count, 1)
        XCTAssertEqual(tapped(&detector, at: [5, 5.25], from: 4, until: 7).count, 1)
    }

    func testAnyLockThrowsAwayWhatWasHeard() {
        for locks in shut {
            var detector = MacKnockDetector(tuning: .deviceTap)
            XCTAssertEqual(tapped(&detector, at: [1], until: 1.2), [])
            XCTAssertNil(detector.ingest(strength: 0.01, at: 1.2, locks: locks))
            XCTAssertEqual(detector, MacKnockDetector(tuning: .deviceTap))
            // The second knock alone, after unlocking, is a single one.
            XCTAssertEqual(tapped(&detector, at: [1.25], from: 1.21, until: 3), [])
        }
    }

    func testAnEmptyBufferStillObeysTheLocks() {
        let empty = UnsafeBufferPointer<Float>(start: nil, count: 0)
        func triggers(locks: MacSeamlessPrivacyState?, sampleRate: Double) -> Int {
            var detector = MacKnockDetector(tuning: .deviceTap)
            XCTAssertEqual(tapped(&detector, at: [1], until: 1.2), [])
            detector.ingest(samples: empty, sampleRate: sampleRate, startingAt: 1.2, locks: locks) { _ in XCTFail() }
            if locks != open { XCTAssertEqual(detector, MacKnockDetector(tuning: .deviceTap)) }
            return tapped(&detector, at: [1.25], from: 1.2, until: 3).count
        }
        // Unlocked, it changes nothing: the two knocks are a double one.
        XCTAssertEqual(triggers(locks: open, sampleRate: 16_000), 1)
        for locks in shut {
            for rate in [16_000, 0, .nan] { XCTAssertEqual(triggers(locks: locks, sampleRate: rate), 0) }
        }
    }

    func testBrokenSamplesDoNotTrapAndDoNotCount() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        let odd = [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 0]
        for strength in odd {
            for time in odd { XCTAssertNil(detector.ingest(strength: strength, at: time, locks: open)) }
        }
        XCTAssertFalse(MacKnockDetector.magnitude(x: 1e300, y: 0, z: 0).isFinite)
        XCTAssertEqual(MacKnockDetector.magnitude(x: 2, y: 3, z: 6), 7)
        XCTAssertEqual(tapped(&detector, at: [11, 11.25], from: 10, until: 13).count, 1)

        // Something broken in the middle of it: whatever it was is not known.
        detector.reset()
        XCTAssertEqual(tapped(&detector, at: [1], until: 1.15), [])
        XCTAssertNil(detector.ingest(strength: .nan, at: 1.15, locks: open))
        XCTAssertEqual(tapped(&detector, at: [1.25], from: 1.16, until: 3), [])
    }

    func testLateSamplesAreDroppedAndARestartedClockIsFollowed() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        XCTAssertEqual(tapped(&detector, at: [1], until: 1.15), [])
        XCTAssertNil(detector.ingest(strength: 9, at: 1.1, locks: open))
        XCTAssertNil(detector.ingest(strength: 9, at: 1.14, locks: open))
        XCTAssertEqual(tapped(&detector, at: [1.25], from: 1.15, until: 3).count, 1)
        // The phone restarted: its clock is at zero again.
        XCTAssertEqual(tapped(&detector, at: [1, 1.25], until: 3).count, 1)
    }

    func testMissingSamplesEndTheGesture() {
        var detector = MacKnockDetector(tuning: .deviceTap)
        XCTAssertEqual(tapped(&detector, at: [1], until: 1.05), [])
        XCTAssertEqual(tapped(&detector, at: [1.25], from: 1.2, until: 3), [])
    }

    func testABrokenTuningIsNeverAKnock() {
        for path in [\MacKnockDetector.Tuning.knockStrength, \.quietStrength, \.riseSeconds, \.settleSeconds, \.longestSampleGap] {
            var tuning = MacKnockDetector.Tuning.deviceTap
            tuning[keyPath: path] = .nan
            var detector = MacKnockDetector(tuning: tuning)
            XCTAssertEqual(tapped(&detector, at: [1, 1.25], until: 4), [])
        }
    }

    /// What a microphone hears, in buffers of 1,024 samples.
    private func heard(seconds: Double, _ sound: (Double) -> Double) -> [MacKnockKeepTrigger] {
        let rate = 16_000.0
        let samples = (0..<Int(seconds * rate)).map { Float(sound(Double($0) / rate)) }
        var detector = MacKnockDetector(tuning: .deskKnock)
        var out: [MacKnockKeepTrigger] = []
        samples.withUnsafeBufferPointer { all in
            for start in stride(from: 0, to: all.count, by: 1_024) {
                let buffer = UnsafeBufferPointer(rebasing: all[start..<min(all.count, start + 1_024)])
                detector.ingest(samples: buffer, sampleRate: rate, startingAt: Double(start) / rate, locks: open) {
                    out.append($0)
                }
            }
        }
        return out
    }

    private func knock(_ time: Double, at start: Double) -> Double {
        time < start ? 0 : 0.6 * exp(-(time - start) / 0.012) * sin((time - start) * 2 * .pi * 220 + 1)
    }

    func testTwoKnocksOnTheDeskAreHeard() throws {
        let triggers = heard(seconds: 3) { 0.004 * sin($0 * 700) + self.knock($0, at: 1) + self.knock($0, at: 1.28) }
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(try XCTUnwrap(triggers.first).firstKnockAt, 1, accuracy: 0.011)
    }

    func testTalkingIsNoKnock() {
        // Syllables of a fifth of a second, four a second, and two of them alone.
        XCTAssertEqual(heard(seconds: 6) { time in
            let syllable = max(0, sin(time * 2 * .pi * 4))
            return 0.4 * syllable * sin(time * 2 * .pi * 150)
        }, [])
        XCTAssertEqual(heard(seconds: 4) { time in
            let isTalking = (1..<1.18).contains(time) || (1.35..<1.53).contains(time)
            return isTalking ? 0.4 * sin(time * 2 * .pi * 150) : 0
        }, [])
    }

    func testABrokenBufferIsNoKnock() {
        var detector = MacKnockDetector(tuning: .deskKnock)
        let samples = [Float](repeating: .nan, count: 512)
        samples.withUnsafeBufferPointer { buffer in
            for rate in [16_000, 0, -1, .nan, .infinity, 1e300] {
                detector.ingest(samples: buffer, sampleRate: rate, startingAt: .nan, locks: open) { _ in XCTFail() }
            }
            detector.ingest(samples: UnsafeBufferPointer(start: nil, count: 0), sampleRate: 16_000, startingAt: 0, locks: open) { _ in XCTFail() }
        }
    }

    // MARK: - The Deck is the Meter

    private func run(
        _ meter: inout MacAnalogMeter, level: Double, from start: Double = 0, seconds: Double, rate: Double = 60
    ) -> MacMeterFrame {
        var frame = meter.advance(level: level, at: start)
        for step in 1...max(1, Int((seconds * rate).rounded())) {
            frame = meter.advance(level: level, at: start + Double(step) / rate)
        }
        return frame
    }

    func testTheNeedleIsInTheSamePlaceAtAnyFrameRate() {
        var slow = MacAnalogMeter()
        var fast = MacAnalogMeter()
        for (level, from) in [(0.5, 0.0), (0.02, 0.1)] {
            let one = run(&slow, level: level, from: from, seconds: 0.1, rate: 60)
            let other = run(&fast, level: level, from: from, seconds: 0.1, rate: 120)
            XCTAssertEqual(one.position, other.position, accuracy: 1e-3)
        }
    }

    func testTheNeedleGoesUpFasterThanItComesDown() {
        var meter = MacAnalogMeter()
        let up = run(&meter, level: 1, seconds: 0.1).position
        XCTAssertGreaterThan(up, 0.85)
        let down = run(&meter, level: 0, from: 0.1, seconds: 0.1).position
        XCTAssertGreaterThan(down, up * 0.5)
        XCTAssertLessThan(down, up)
        XCTAssertEqual(run(&meter, level: 0, from: 0.2, seconds: 5).litSegments, 0)
    }

    func testThePeakStaysAndThenFalls() throws {
        var meter = MacAnalogMeter(segmentCount: 20)
        let top = try XCTUnwrap(run(&meter, level: 0.5, seconds: 1).peakPosition)
        let held = run(&meter, level: 0, from: 1, seconds: 1)
        XCTAssertEqual(try XCTUnwrap(held.peakPosition), top, accuracy: 1e-9)
        XCTAssertEqual(held.peakSegment, Int((top * 20).rounded()) - 1)
        XCTAssertNotEqual(held.lamp(at: try XCTUnwrap(held.peakSegment)), .off)
        let falling = run(&meter, level: 0, from: 2, seconds: 0.7)
        XCTAssertEqual(try XCTUnwrap(falling.peakPosition), top - 0.3, accuracy: 0.02)
        let gone = run(&meter, level: 0, from: 2.7, seconds: 3)
        XCTAssertLessThan(try XCTUnwrap(gone.peakPosition), 0.001)
        XCTAssertNil(gone.peakSegment)
    }

    func testTheClipLightStaysOnForAWhile() {
        var meter = MacAnalogMeter()
        XCTAssertFalse(meter.advance(level: 0.5, peak: 0.9, at: 0).isClipping)
        XCTAssertTrue(meter.advance(level: 0.5, peak: 1.4, at: 0.01).isClipping)
        XCTAssertTrue(meter.advance(level: 0.1, at: 2.9).isClipping)
        XCTAssertFalse(meter.advance(level: 0.1, at: 3.1).isClipping)
        XCTAssertTrue(meter.advance(level: 1, at: 3.2).isClipping)
        meter.clearClip()
        XCTAssertFalse(meter.advance(level: 0.1, at: 3.3).isClipping)
    }

    func testAQuietRoomRestsTheNeedle() {
        // About -50 dB of air conditioning.
        var meter = MacAnalogMeter()
        let early = run(&meter, level: 0.003, seconds: 0.3)
        XCTAssertGreaterThan(early.position, 0)
        let settled = run(&meter, level: 0.003, from: 0.3, seconds: 12)
        XCTAssertEqual(settled.litSegments, 0)
        XCTAssertLessThan(settled.position, 0.01)
        XCTAssertEqual(settled.bottomDecibels, -44.5, accuracy: 0.5)
        // Talking is not taken for the room, however long it goes on.
        XCTAssertEqual(run(&meter, level: 0.2, from: 13, seconds: 60).bottomDecibels, settled.bottomDecibels)
    }

    func testReducedMotionStandsStill() {
        var meter = MacAnalogMeter()
        var positions = Set<Double>()
        var changes = 0
        var last: Double?
        for step in 0..<600 {
            let time = Double(step) / 60
            let level = 0.05 + 0.4 * abs(sin(time * 9))
            let frame = meter.advance(level: level, at: time, reducedMotion: true)
            XCTAssertNil(frame.peakPosition)
            XCTAssertNil(frame.peakSegment)
            XCTAssertEqual(frame.position, frame.readout.position)
            positions.insert(frame.position)
            if let last, last != frame.position { changes += 1 }
            last = frame.position
        }
        XCTAssertLessThanOrEqual(positions.count, MacMeterReadout.allCases.count)
        XCTAssertLessThanOrEqual(changes, 10)
    }

    func testTheLampsGoFromGreenToRed() {
        var meter = MacAnalogMeter(segmentCount: 20)
        let frame = run(&meter, level: 1, seconds: 2)
        XCTAssertEqual(frame.litSegments, 20)
        XCTAssertEqual(frame.lamp(at: 0), .green)
        XCTAssertEqual(frame.lamp(at: 16), .amber)
        XCTAssertEqual(frame.lamp(at: 19), .red)
        for index in [-1, 20, Int.min, Int.max] { XCTAssertEqual(frame.lamp(at: index), .off) }
        XCTAssertEqual(frame.needleDegrees, 50, accuracy: 0.01)
    }

    func testANeedleStandingStillLightsNoLampOnAndOff() {
        var meter = MacAnalogMeter()
        _ = run(&meter, level: 0.1, seconds: 2)
        var lit = Set<Int>()
        for step in 1...240 {
            lit.insert(meter.advance(level: step % 2 == 0 ? 0.1 : 0.103, at: 2 + Double(step) / 120).litSegments)
        }
        XCTAssertEqual(lit.count, 1)
    }

    func testNothingBreaksTheMeter() {
        let odd = [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, -0.5, 0, 5e-324, 1]
        for count in [Int.min, 0, 1, 14, Int.max] {
            var meter = MacAnalogMeter(segmentCount: count, ballistics: .init(
                attackSeconds: 0, releaseSeconds: .nan, peakHoldSeconds: -1, peakFallPerSecond: .infinity, clipHoldSeconds: 1e300
            ))
            for level in odd {
                for time in odd {
                    let frame = meter.advance(level: level, peak: time, at: time)
                    XCTAssertTrue((0...1).contains(frame.position))
                    XCTAssertTrue((0...1).contains(frame.peakPosition ?? -1))
                    XCTAssertTrue((0...frame.segmentCount).contains(frame.litSegments))
                    XCTAssertTrue((0..<frame.segmentCount).contains(frame.peakSegment ?? 0))
                    XCTAssertTrue((-60 ... -34).contains(frame.bottomDecibels))
                }
            }
        }
    }

    func testAFrameHoldsNothingOnTheHeap() {
        // Plain numbers all the way down: there is nothing in either that could be allocated.
        XCTAssertTrue(_isPOD(MacAnalogMeter.self))
        XCTAssertTrue(_isPOD(MacMeterFrame.self))
        XCTAssertTrue(_isPOD(MacKnockDetector.self))
    }

    // MARK: - Yap Knows Its Own Speakers

    func testYapIsHeardForAsLongAsItPlaysAndALittleLonger() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.3)
        XCTAssertEqual(gate.verdict(from: 0, to: 5), .clear)
        let token = try XCTUnwrap(gate.begin(.speech, at: 10))
        XCTAssertTrue(gate.isAudible(at: 12))
        XCTAssertFalse(gate.isAudible(at: 9.9))
        gate.end(token, at: 14)
        XCTAssertTrue(gate.isAudible(at: 14.29))
        XCTAssertFalse(gate.isAudible(at: 14.31))
        XCTAssertEqual(gate.verdict(from: 11, to: 13), .own)
        XCTAssertEqual(gate.verdict(from: 14.1, to: 16), .partlyOwn)
        XCTAssertEqual(gate.verdict(from: 14.4, to: 16), .clear)
    }

    func testWhatWasSaidAroundYapIsKept() {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        gate.begin(.effect, at: 2, expectedDuration: 0.1)
        gate.begin(.playback, at: 4, expectedDuration: 1)
        let spans = gate.clearSpans(from: 1, to: 6)
        XCTAssertEqual(spans.count, 3)
        for (span, wanted) in zip(spans, [(1, 2), (2.3, 4), (5.2, 6)] as [(Double, Double)]) {
            XCTAssertEqual(span.start, wanted.0, accuracy: 1e-9)
            XCTAssertEqual(span.end, wanted.1, accuracy: 1e-9)
        }
    }

    func testSoundsOverEachOtherEndOneByOne() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.25)
        let brief = try XCTUnwrap(gate.begin(.speech, at: 0))
        let chime = try XCTUnwrap(gate.begin(.effect, at: 1))
        gate.end(chime, at: 1.2)
        XCTAssertTrue(gate.isAudible(at: 3))
        gate.end(brief, at: 5)
        gate.end(brief, at: 20)
        gate.renew(brief, at: 20)
        XCTAssertFalse(gate.isAudible(at: 20))
        XCTAssertFalse(gate.isAudible(at: 5.3))
    }

    func testAForgottenEndDoesNotLeaveYapDeaf() throws {
        for expected in [nil, .infinity, .nan, 1e300, -4] as [Double?] {
            for sound in MacOwnSound.allCases {
                var gate = MacOwnVoiceGate()
                gate.begin(sound, at: 0, expectedDuration: expected)
                XCTAssertFalse(gate.isAudible(at: MacOwnVoiceGate.longestLease + 1.1))
            }
        }
        var gate = MacOwnVoiceGate()
        let token = try XCTUnwrap(gate.begin(.playback, at: 0, expectedDuration: 100))
        for time in stride(from: 90.0, through: 500, by: 90) { gate.renew(token, at: time, expectedDuration: 100) }
        XCTAssertEqual(gate.verdict(from: 0, to: 500), .own)
        XCTAssertFalse(gate.isAudible(at: 551))
        // Said long after: what was heard in between stays somebody's.
        gate.end(token, at: 580)
        XCTAssertFalse(gate.isAudible(at: 570))
    }

    func testARenewalThatComesTooLateDoesNotReachBack() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        let token = try XCTUnwrap(gate.begin(.playback, at: 0, expectedDuration: 10))
        gate.renew(token, at: 20, expectedDuration: 10)
        XCTAssertFalse(gate.isAudible(at: 15))
        XCTAssertTrue(gate.isAudible(at: 25))
        gate.end(token, at: 26)
        XCTAssertFalse(gate.isAudible(at: 27))
    }

    func testAClockThatStartsOverKeepsOnlyWhatIsStillHeard() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.3)
        gate.begin(.effect, at: 990, expectedDuration: 1)
        let token = try XCTUnwrap(gate.begin(.speech, at: 1_000, expectedDuration: 20))
        gate.observe(1_005)
        // It counts on the new clock at once, and on that one alone when it is sure.
        for time in [3.0, 5, 8] {
            gate.observe(time)
            XCTAssertTrue(gate.isAudible(at: 17.9))
            XCTAssertFalse(gate.isAudible(at: 18.4))
            XCTAssertEqual(gate.isAudible(at: 1_002), time < 8)
        }
        XCTAssertEqual(gate.windowCount, 1)
        gate.end(token, at: 9)
        XCTAssertFalse(gate.isAudible(at: 10))

        // It had just ended: the room still rings.
        gate.observe(9.1)
        for time in [0.0, 5] {
            gate.observe(time)
            XCTAssertTrue(gate.isAudible(at: 0.1))
            XCTAssertFalse(gate.isAudible(at: 0.4))
        }
    }

    func testAnEndThatIsToldLateOnlyEndsItsOwnSound() throws {
        var gate = MacOwnVoiceGate()
        let first = try XCTUnwrap(gate.begin(.effect, at: 0, expectedDuration: 1))
        gate.begin(.speech, at: 0.2, expectedDuration: 5)
        gate.observe(4)
        gate.end(first, at: 0.8)
        gate.observe(4.1)
        XCTAssertTrue(gate.isAudible(at: 4.1))
        XCTAssertEqual(gate.verdict(from: 0, to: 5.4), .own)
        XCTAssertFalse(gate.isAudible(at: 5.5))

        // It ends when it said it did, not when that was heard of, and never before it began.
        for (told, end) in [(0.8, 0.8), (-3, 0)] {
            var gate = MacOwnVoiceGate(tailSeconds: 0.2)
            let token = try XCTUnwrap(gate.begin(.playback, at: 0, expectedDuration: 10))
            gate.observe(4)
            gate.end(token, at: told)
            XCTAssertTrue(gate.isAudible(at: end + 0.1))
            XCTAssertFalse(gate.isAudible(at: end + 0.3))
        }
    }

    func testARenewalThatIsToldLateOnlyRenewsItsOwnSound() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        let music = try XCTUnwrap(gate.begin(.playback, at: 0, expectedDuration: 2))
        gate.begin(.speech, at: 0.2, expectedDuration: 5)
        gate.observe(4)
        gate.renew(music, at: 1, expectedDuration: 6)
        gate.observe(4.1)
        XCTAssertEqual(gate.verdict(from: 0, to: 7.1), .own)
        XCTAssertFalse(gate.isAudible(at: 7.3))
        // It has said something newer since, and that stands.
        gate.renew(music, at: 5, expectedDuration: 10)
        let renewed = gate
        gate.renew(music, at: 3, expectedDuration: 1)
        XCTAssertEqual(gate, renewed)
        // The speech was left alone by all of it.
        gate.end(music, at: 1)
        XCTAssertEqual(gate.verdict(from: 0, to: 5.3), .own)
        XCTAssertFalse(gate.isAudible(at: 5.5))
    }

    func testOneTimeThatComesLateChangesNothing() {
        var gate = MacOwnVoiceGate()
        gate.begin(.speech, at: 0.2, expectedDuration: 5)
        gate.observe(4)
        var undisturbed = gate
        for (late, next) in [(0.8, 4.1), (3.4, 4.2), (-900, 4.3)] {
            gate.observe(late)
            XCTAssertTrue(gate.isAudible(at: next))
            gate.observe(next)
            undisturbed.observe(next)
            XCTAssertEqual(gate, undisturbed)
        }
        // A beginning that is told late is put where it belongs.
        gate.begin(.effect, at: -2, expectedDuration: 0.1)
        XCTAssertTrue(gate.isAudible(at: 4.4))
        gate.observe(4.4)
        XCTAssertTrue(gate.isAudible(at: -1.9))
        XCTAssertFalse(gate.isAudible(at: -1))
        XCTAssertTrue(gate.isAudible(at: 5.4))
        XCTAssertFalse(gate.isAudible(at: 5.5))
    }

    func testWhatBeginsRightAfterTheClockStartedOverIsKept() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        let old = try XCTUnwrap(gate.begin(.playback, at: 1_000, expectedDuration: 10))
        gate.begin(.speech, at: 1_000, expectedDuration: 7)
        gate.observe(1_005)
        let new = try XCTUnwrap(gate.begin(.effect, at: 3, expectedDuration: 1))
        gate.renew(new, at: 3.2, expectedDuration: 3)
        gate.end(old, at: 3.3)
        XCTAssertTrue(gate.isAudible(at: 3.3))
        gate.observe(8)
        // The speech had two seconds left, the new sound goes on until 6.2, the old one is gone.
        XCTAssertEqual(gate.windowCount, 2)
        XCTAssertEqual(gate.verdict(from: 3, to: 6.3), .own)
        XCTAssertFalse(gate.isAudible(at: 6.5))
        gate.end(new, at: 4)
        XCTAssertTrue(gate.isAudible(at: 5.1))
        XCTAssertFalse(gate.isAudible(at: 5.3))
        XCTAssertFalse(gate.isAudible(at: 1_001))
    }

    func testSeveralLateTimesInARowCutNothingShort() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        gate.begin(.speech, at: 0.2, expectedDuration: 20)
        gate.observe(10)
        for step in 0..<40 { gate.observe(1 + Double(step) / 10) }
        XCTAssertTrue(gate.isAudible(at: 10.1))
        gate.observe(10.1)
        XCTAssertEqual(gate.verdict(from: 0.2, to: 20.3), .own)
        XCTAssertFalse(gate.isAudible(at: 20.5))
    }

    func testAPlayerThatGoesOnOnANewClockIsHeardThere() throws {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        let token = try XCTUnwrap(gate.begin(.playback, at: 1_000, expectedDuration: 100))
        gate.observe(1_050)
        // Nobody but the player says a word.
        gate.renew(token, at: 3, expectedDuration: 100)
        XCTAssertTrue(gate.isAudible(at: 60))
        gate.renew(token, at: 90, expectedDuration: 100)
        XCTAssertTrue(gate.isAudible(at: 150))
        gate.end(token, at: 160)
        XCTAssertFalse(gate.isAudible(at: 161))
        gate.observe(161)
        gate.observe(166)
        XCTAssertEqual(gate.verdict(from: 3, to: 160), .own)
        XCTAssertFalse(gate.isAudible(at: 162))
    }

    func testAFullGateDoesNotJoinSoundsOfTwoClocks() {
        for late in [1, 100, 400] {
            var gate = MacOwnVoiceGate()
            for index in 0..<200 { gate.begin(.playback, at: 1_000 + Double(index) / 1_000, expectedDuration: 50) }
            for index in 0..<late { gate.begin(.playback, at: 3 + Double(index) / 1_000, expectedDuration: 5) }
            XCTAssertLessThanOrEqual(gate.windowCount, MacOwnVoiceGate.capacity)
            XCTAssertTrue(gate.isAudible(at: 4))
            XCTAssertFalse(gate.isAudible(at: 500))
            XCTAssertEqual(gate.verdict(from: 1_000, to: 1_050), .own)
        }
    }

    func testTheGateNeverGrowsAndNeverClaimsASilence() {
        var gate = MacOwnVoiceGate(tailSeconds: 0.2)
        for tick in 0..<5_000 {
            gate.begin(.effect, at: Double(tick), expectedDuration: 0.05)
            XCTAssertLessThanOrEqual(gate.windowCount, MacOwnVoiceGate.capacity)
        }
        for tick in 4_000..<4_999 { XCTAssertFalse(gate.isAudible(at: Double(tick) + 0.6)) }
        XCTAssertTrue(gate.isAudible(at: 4_990.1))
        gate.observe(4_999 + MacOwnVoiceGate.memorySeconds + 1)
        XCTAssertEqual(gate.windowCount, 0)
    }

    func testMoreSoundsAtOnceThanFitAreAllStillYap() {
        var gate = MacOwnVoiceGate()
        for index in 0..<1_000 { gate.begin(.playback, at: Double(index) / 1_000, expectedDuration: 5) }
        XCTAssertLessThanOrEqual(gate.windowCount, MacOwnVoiceGate.capacity)
        XCTAssertEqual(gate.verdict(from: 0, to: 6.1), .own)
        XCTAssertFalse(gate.isAudible(at: 6.5))
    }

    /// A gate with room for two more, and nothing in it that can still be heard.
    private func almostFullGate() -> MacOwnVoiceGate {
        var gate = MacOwnVoiceGate()
        for index in 0..<126 { gate.begin(.effect, at: Double(index - 127), expectedDuration: 0.1) }
        XCTAssertEqual(gate.windowCount, MacOwnVoiceGate.capacity - 2)
        return gate
    }

    func testMakingRoomLeavesEveryPlayerItsOwnSound() throws {
        for endsSecond in [true, false] {
            var gate = almostFullGate()
            let first = try XCTUnwrap(gate.begin(.playback, at: 0, expectedDuration: 100))
            let second = try XCTUnwrap(gate.begin(.speech, at: 0.1, expectedDuration: 200))
            gate.begin(.effect, at: 0.2, expectedDuration: 0.1)
            XCTAssertLessThanOrEqual(gate.windowCount, MacOwnVoiceGate.capacity)
            gate.end(endsSecond ? second : first, at: 1)
            XCTAssertTrue(gate.isAudible(at: 50))
            XCTAssertEqual(gate.verdict(from: 0, to: 99), .own)
            // And the other one can still say that it stopped.
            gate.end(endsSecond ? first : second, at: 60)
            XCTAssertTrue(gate.isAudible(at: 59))
            XCTAssertFalse(gate.isAudible(at: 61))
        }
    }

    func testMakingRoomAfterBothRanOutKeepsWhatWasHeard() throws {
        // However late it is told.
        for told in [128.2, 1] {
            var gate = almostFullGate()
            gate.begin(.playback, at: 0, expectedDuration: 100)
            let second = try XCTUnwrap(gate.begin(.speech, at: 0.1, expectedDuration: 200))
            gate.begin(.effect, at: 128, expectedDuration: 0.1)
            gate.end(second, at: told)
            XCTAssertTrue(gate.isAudible(at: 50))
            XCTAssertTrue(gate.isAudible(at: 128.1))
        }
    }

    func testEndingOneOfTooManyNeverCutsAnotherShort() throws {
        var gate = MacOwnVoiceGate()
        var players: [(token: MacOwnVoiceGate.Token, end: Double)] = []
        for index in 0..<300 {
            let start = Double(index) / 1_000
            let duration = 10 + Double((index * 37) % 100)
            players.append((try XCTUnwrap(gate.begin(.playback, at: start, expectedDuration: duration)), start + duration))
            XCTAssertLessThanOrEqual(gate.windowCount, MacOwnVoiceGate.capacity)
        }
        // Whoever would have played the longest stops first, and the others play on.
        players.sort { $0.end > $1.end }
        let longest = try XCTUnwrap(players.first)
        for (index, player) in players.enumerated().dropLast() {
            gate.end(player.token, at: 1 + Double(index) / 1_000)
            XCTAssertTrue(gate.isAudible(at: players[index + 1].end), "\(index)")
        }
        // Those that lost their place cannot be ended, but run out by themselves.
        XCTAssertFalse(gate.isAudible(at: longest.end))
        XCTAssertFalse(gate.isAudible(at: 0.3 + MacOwnVoiceGate.longestLease + MacOwnVoiceGate.standardTail))
    }

    func testTimesThatAreNoTimes() {
        var gate = MacOwnVoiceGate(tailSeconds: .nan)
        XCTAssertEqual(gate.tailSeconds, MacOwnVoiceGate.standardTail)
        XCTAssertEqual(MacOwnVoiceGate(tailSeconds: 90).tailSeconds, 1)
        XCTAssertNil(gate.begin(.speech, at: .nan))
        XCTAssertEqual(gate.verdict(from: .nan, to: 1), .clear)
        gate.begin(.speech, at: 5)
        XCTAssertNotNil(gate.begin(.speech, at: .infinity))
        XCTAssertEqual(gate.verdict(from: .nan, to: 1), .own)
        XCTAssertEqual(gate.verdict(from: 6, to: 5), .own)
        XCTAssertEqual(gate.clearSpans(from: -.infinity, to: .infinity), [])
        XCTAssertFalse(gate.isAudible(at: .nan))
        gate.observe(1e300)
        XCTAssertTrue(gate.isAudible(at: 6))
    }

    // MARK: - Proof by Ear

    private let quote = "We’ll ship the café build on Friday."
    private let source = MacProofSource(id: "meeting-1", recordedSeconds: 600)

    private func anchor(from start: Double = 100, to end: Double = 104) throws -> MacProofAnchor {
        try XCTUnwrap(MacProofByEar.bind(
            claimID: "promise-7", kind: .promise, quote: quote, from: start, to: end, in: source, locks: open
        ).anchor)
    }

    func testAProofLeadsBackToItsSeconds() throws {
        let clip = try XCTUnwrap(MacProofByEar.check(anchor(), quote: quote, in: source, locks: open).clip)
        XCTAssertEqual(clip.playFromSeconds, 98.5)
        XCTAssertEqual(clip.startSeconds, 100)
        XCTAssertEqual(clip.endSeconds, 104)
        XCTAssertEqual(clip.scrubFraction, 100.0 / 600, accuracy: 1e-12)
        XCTAssertEqual(MacProofByEar.check(try anchor(from: 0.5, to: 2), quote: quote, in: source, locks: open).clip?.playFromSeconds, 0)
    }

    func testAnyLockGivesNothingAway() throws {
        let anchor = try anchor()
        for locks in shut {
            XCTAssertEqual(MacProofByEar.check(anchor, quote: quote, in: source, locks: locks), .locked)
            XCTAssertNil(MacProofByEar.check(anchor, quote: quote, in: source, locks: locks).clip)
            // Not even that the proof would not hold.
            XCTAssertEqual(MacProofByEar.check(anchor, quote: "Something else", in: source, locks: locks), .locked)
            XCTAssertEqual(MacProofByEar.bind(
                claimID: "", kind: .quote, quote: "", from: .nan, to: 0, in: source, locks: locks
            ), .locked)
        }
    }

    func testAnAnchorDescribesItselfWithoutSecondsOrWords() throws {
        let anchor = try anchor(from: 123.456, to: 129.875)
        var dumped = ""
        dump(anchor, to: &dumped)
        dump(MacProofBinding.bound(anchor), to: &dumped)
        for text in ["\(anchor)", String(reflecting: anchor), dumped] {
            for secret in ["123", "129", "meeting-1", "café"] { XCTAssertFalse(text.contains(secret), text) }
        }
    }

    /// The same anchor has the same seal on the iPhone: `YapFableFB2Tests` has this very test.
    func testTheSealIsTheSameOnBothSides() throws {
        let data = try JSONEncoder().encode(anchor())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["seal"] as? String, "945e3d399383de7e95ce1c8278636f511d52b1f0c015d68c0dd308d73a8bf599")
        XCTAssertEqual(json["startMilliseconds"] as? Int, 100_000)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("ship"))
        XCTAssertEqual(try JSONDecoder().decode(MacProofAnchor.self, from: data), try anchor())
    }

    func testOtherWordsOrOtherSecondsAreNoProof() throws {
        let anchor = try anchor()
        XCTAssertEqual(MacProofByEar.check(anchor, quote: quote + "!", in: source, locks: open), .refused(.altered))
        // The same words with the accent as a character of its own.
        XCTAssertNotNil(MacProofByEar.check(anchor, quote: quote.decomposedStringWithCanonicalMapping, in: source, locks: open).clip)

        let data = try JSONEncoder().encode(anchor)
        let changes: [(String, Any)] = [
            ("startMilliseconds", 99_000), ("endMilliseconds", 105_000), ("leadInMilliseconds", 0),
            ("recordedMilliseconds", 600_001), ("kind", "quote"), ("claimID", "promise-8"), ("sourceID", "meeting-2")
        ]
        for (key, value) in changes {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            json[key] = value
            let changed = try JSONDecoder().decode(MacProofAnchor.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(MacProofByEar.check(changed, quote: quote, in: source, locks: open), .refused(.altered), key)
        }
    }

    func testAnAnchorThatMakesNoSenseIsNotRead() throws {
        let data = try JSONEncoder().encode(anchor())
        let changes: [(String, Any)] = [
            ("startMilliseconds", -1), ("startMilliseconds", 104_000), ("endMilliseconds", Int64.max),
            ("recordedMilliseconds", Int64.max), ("leadInMilliseconds", Int64.min), ("seal", ""),
            ("claimID", ""), ("sourceID", "a\u{0}b"), ("kind", "rumour")
        ]
        for (key, value) in changes {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            json[key] = value
            let changed = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(MacProofAnchor.self, from: changed), key)
        }
    }

    func testCutsMoveTheProofOrTakeItAway() throws {
        let anchor = try anchor()
        func check(_ playable: Double, _ removed: [(Double, Double)]) -> MacProofCheck {
            MacProofByEar.check(anchor, quote: quote, in: MacProofSource(
                id: "meeting-1", recordedSeconds: 600, playableSeconds: playable,
                removed: removed.map { MacSoundSpan(start: $0.0, end: $0.1) }
            ), locks: open)
        }
        // Thirty seconds in front, given twice over and out of order, and some behind.
        let moved = try XCTUnwrap(check(550, [(500, 520), (20, 40), (10, 30), (100, 100)]).clip)
        XCTAssertEqual(moved.startSeconds, 70)
        XCTAssertEqual(moved.endSeconds, 74)
        XCTAssertEqual(moved.playFromSeconds, 68.5)
        // Right up to the words on both sides.
        XCTAssertEqual(check(580, [(90, 100), (104, 114)]).clip?.startSeconds, 90)
        XCTAssertEqual(check(599, [(101, 102)]), .refused(.removed))
        XCTAssertEqual(check(590, [(95, 105)]), .refused(.removed))
        XCTAssertEqual(check(0, [(0, 600)]), .refused(.recordingChanged))
        // Shorter than what is known to be cut: something else happened to it.
        XCTAssertEqual(check(550, []), .refused(.recordingChanged))
        XCTAssertEqual(check(600, [(10, 40)]), .refused(.recordingChanged))
        for span in [(Double.nan, 4.0), (5, .infinity), (9, 3), (-1, 2)] {
            XCTAssertEqual(check(600, [span]), .refused(.recordingChanged))
        }
        XCTAssertEqual(check(600, Array(repeating: (1, 1), count: 5_000)), .refused(.recordingChanged))
    }

    func testAnotherRecordingIsNoProof() throws {
        let anchor = try anchor()
        let other = MacProofSource(id: "meeting-2", recordedSeconds: 600)
        XCTAssertEqual(MacProofByEar.check(anchor, quote: quote, in: other, locks: open), .refused(.otherRecording))
        for recorded in [599, 0, .nan, .infinity, 1e300] {
            let changed = MacProofSource(id: "meeting-1", recordedSeconds: recorded)
            XCTAssertEqual(MacProofByEar.check(anchor, quote: quote, in: changed, locks: open), .refused(.recordingChanged))
        }
    }

    func testOnlyWhatCanBeHeardIsBound() {
        func bind(
            _ start: Double, _ end: Double, claim: String = "c", quote: String = "Yes", leadIn: Double = 1.5
        ) -> MacProofBinding {
            MacProofByEar.bind(
                claimID: claim, kind: .decision, quote: quote, from: start, to: end, in: source, leadIn: leadIn, locks: open
            )
        }
        for (start, end) in [
            (5, 5), (6, 5), (-1, 5), (.nan, 5), (1, .nan), (1, .infinity), (1, 1e300),
            (599, 601), (600, 600.4), (0, 600.1 + 0.5), (1.0001, 1.0002)
        ] as [(Double, Double)] {
            XCTAssertEqual(bind(start, end), .refused(.outsideRecording), "\(start) \(end)")
        }
        XCTAssertNotNil(bind(598, 600.4).anchor)
        XCTAssertEqual(bind(1, 2, claim: ""), .refused(.invalidClaim))
        XCTAssertEqual(bind(1, 2, claim: "a\nb"), .refused(.invalidClaim))
        XCTAssertEqual(bind(1, 2, quote: " \n"), .refused(.invalidClaim))
        XCTAssertEqual(bind(1, 2, quote: String(repeating: "a", count: 40_000)), .refused(.invalidClaim))
        for (leadIn, from) in [(-5, 50), (99, 40), (.nan, 48.5), (.infinity, 48.5)] as [(Double, Double)] {
            let anchor = bind(50, 51, leadIn: leadIn).anchor
            XCTAssertEqual(anchor.flatMap { MacProofByEar.check($0, quote: "Yes", in: source, locks: open).clip }?.playFromSeconds, from)
        }
    }
}
