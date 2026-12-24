import CryptoKit
import XCTest
@testable import YapCore

/// Ghost Mode: what is on the air, whose it is, and what a device nearby takes back for it.
/// `GhostTests.swift` in yap-helper holds the Mac to the same golden vectors.
@MainActor
final class YapGhostTests: XCTestCase {
    private enum Golden {
        // BEGIN GOLDEN VECTORS (scripts/ghost-vectors.mjs)
        static let tokenHashes = [
            "abc484881ffa8f11edfe8e7b4487af64a4f5d2d29747f11baff87f1534ca62b3",
            "d06146d8b72b608e9b18225d053cb9f487e3563b3764f0eed4937940961dc114",
        ]
        static let active = "0101000102030405060708090a0b0c0d0e0fafc9f5c139e15dc3cc646df5339eb964eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        static let ending = "0100000102030405060708090a0b0c0d0e0fafc9f5c139e15dc3cc646df5339eb964eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        // END GOLDEN VECTORS
    }

    private typealias Engine = YapGhostWindowEngine
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    // MARK: The Frame

    func testFramesAreTheGoldenOnes() throws {
        let nonce = Data(0..<16), filler = { Data(repeating: 0xEE, count: 8) }
        for keyring in [YapGhostKeyring(tokenHashes: Golden.tokenHashes), YapGhostKeyring(tokens: ["ghost-token-a", "ghost-token-b"])] {
            XCTAssertEqual(hex(keyring.frame(isActive: true, nonce: nonce, filler: filler).data), Golden.active)
            XCTAssertEqual(hex(keyring.frame(isActive: false, nonce: nonce, filler: filler).data), Golden.ending)
        }
    }

    func testAFrameIsReadBackAndNothingElseIs() throws {
        let frame = YapGhostKeyring(tokens: ["a"]).frame(isActive: true)
        XCTAssertEqual(frame.data.count, 50)
        XCTAssertEqual(YapGhostFrame(frame.data), frame)
        // A slice of a longer buffer has indices of its own.
        XCTAssertEqual(YapGhostFrame((Data([9, 9]) + frame.data).dropFirst(2)), frame)
        var other = frame.data
        other[0] = 2
        for data in [Data(), frame.data.dropLast(), frame.data + [0], other] { XCTAssertNil(YapGhostFrame(data)) }
    }

    func testOnlyAPairedDeviceIsOwn() {
        let phone = YapGhostKeyring(tokens: ["one", "two", "three", "four", "five", "one"])
        for token in ["one", "two", "three", "four"] {
            XCTAssertTrue(YapGhostKeyring(tokens: ["other", token]).recognises(phone.frame(isActive: true)), token)
        }
        XCTAssertFalse(YapGhostKeyring(tokens: ["five"]).recognises(phone.frame(isActive: true)), "there are four slots")
        for stranger in [YapGhostKeyring(tokens: ["six"]), YapGhostKeyring(roots: []), YapGhostKeyring(tokenHashes: ["zz", "abc"])] {
            XCTAssertFalse(stranger.recognises(phone.frame(isActive: true)))
        }
        let nobody = YapGhostKeyring(roots: [])
        for _ in 0..<200 { XCTAssertFalse(phone.recognises(nobody.frame(isActive: true))) }
        XCTAssertEqual("\(phone)", "YapGhostKeyring(5)")
        XCTAssertTrue(Mirror(reflecting: phone).children.isEmpty)
    }

    func testTenThousandFramesHaveNothingInCommon() {
        for tokens in [[], ["one"], ["one", "two", "three", "four", "five"]] {
            let keyring = YapGhostKeyring(tokens: tokens)
            var nonces = Set<Data>(), tags = Set<Data>()
            for _ in 0..<10_000 {
                let frame = keyring.frame(isActive: true)
                XCTAssertEqual(frame.tags.count, 4)
                XCTAssertEqual(frame.data.count, 50)
                nonces.insert(frame.nonce)
                tags.formUnion(frame.tags)
            }
            XCTAssertEqual(nonces.count, 10_000)
            XCTAssertEqual(tags.count, 40_000)
        }
    }

    // MARK: The Window

    func testAnOwnDeviceIsHeldForAndReleased() {
        var engine = Engine()
        let mine = UUID()
        XCTAssertEqual(engine.sighted(mine, rssi: -60, at: at(0)), [.hold])
        XCTAssertEqual(engine.phase, .holding)
        XCTAssertEqual(engine.read(mine, .own, at: at(1)), [.release])
        XCTAssertEqual(engine.phase, .clear)
        // Seen again and again, it is not asked again.
        for second in 2..<100 { XCTAssertEqual(engine.sighted(mine, rssi: -40, at: at(Double(second))), []) }
    }

    func testAStrangerOpensAndEndingCloses() {
        var engine = Engine()
        let ghost = UUID()
        XCTAssertEqual(engine.sighted(ghost, rssi: -70, at: at(0)), [.hold])
        XCTAssertEqual(engine.read(ghost, .other(isActive: true), at: at(1)), [.open(cutoff: at(-20))])
        XCTAssertEqual(engine.phase, .ghosted)
        XCTAssertEqual(engine.sighted(ghost, rssi: -70, at: at(100)), [.close, .hold], "not seen for a hundred seconds")

        engine = Engine()
        _ = engine.sighted(ghost, rssi: -70, at: at(0))
        _ = engine.read(ghost, .other(isActive: true), at: at(1))
        XCTAssertEqual(engine.read(ghost, .other(isActive: false), at: at(10)), [])
        XCTAssertEqual(engine.phase, .tail)
        XCTAssertEqual(engine.nextDeadline, at(15))
        // Being seen, or saying it again, does not draw it out.
        XCTAssertEqual(engine.sighted(ghost, rssi: -40, at: at(13)), [])
        XCTAssertEqual(engine.read(ghost, .other(isActive: false), at: at(14)), [])
        XCTAssertEqual(engine.tick(at: at(14.9)), [])
        XCTAssertEqual(engine.tick(at: at(15)), [.close])
        XCTAssertEqual(engine.phase, .clear)
    }

    func testItClosesTwentySecondsAfterItWasLastSeen() {
        var engine = Engine()
        let ghost = UUID()
        _ = engine.sighted(ghost, rssi: -70, at: at(0))
        _ = engine.read(ghost, .other(isActive: true), at: at(1))
        XCTAssertEqual(engine.sighted(ghost, rssi: -82, at: at(15)), [])
        // Too far away to count, and "not known".
        XCTAssertEqual(engine.sighted(ghost, rssi: -83, at: at(30)), [])
        XCTAssertEqual(engine.sighted(ghost, rssi: 127, at: at(31)), [])
        XCTAssertEqual(engine.phase, .tail)
        XCTAssertEqual(engine.nextDeadline, at(35))
        XCTAssertEqual(engine.tick(at: at(34.9)), [])
        XCTAssertEqual(engine.tick(at: at(35)), [.close])
    }

    func testOneThatCannotBeReadIsNotTakenForOwn() {
        for reading in [Engine.Reading.unreadable, .other(isActive: false)] {
            var engine = Engine()
            let ghost = UUID()
            _ = engine.sighted(ghost, rssi: -60, at: at(0))
            XCTAssertEqual(engine.read(ghost, reading, at: at(1)), [.open(cutoff: at(-20))])
        }
        var engine = Engine()
        _ = engine.sighted(UUID(), rssi: -60, at: at(0))
        XCTAssertEqual(engine.tick(at: at(2.4)), [])
        XCTAssertEqual(engine.tick(at: at(2.5)), [.open(cutoff: at(-20))])
        // It was one's own after all.
        engine = Engine()
        let mine = UUID()
        _ = engine.sighted(mine, rssi: -60, at: at(0))
        _ = engine.tick(at: at(3))
        XCTAssertEqual(engine.read(mine, .own, at: at(4)), [.close])
    }

    func testFarAwayIsNobody() {
        var engine = Engine()
        for rssi in [-73, -100, 127, 20] { XCTAssertEqual(engine.sighted(UUID(), rssi: rssi, at: at(0)), []) }
        XCTAssertEqual(engine.phase, .clear)
        XCTAssertNil(engine.nextDeadline)
    }

    func testTheCutoffIsNeverMoreThanThirtySecondsBack() {
        XCTAssertEqual(Engine.cutoff(firstSighting: at(0), now: at(2.5)), at(-20))
        XCTAssertEqual(Engine.cutoff(firstSighting: at(0), now: at(10)), at(-20))
        XCTAssertEqual(Engine.cutoff(firstSighting: at(0), now: at(500)), at(470))
        // The app was not run for a minute with a beacon unread.
        var engine = Engine()
        _ = engine.sighted(UUID(), rssi: -60, at: at(0))
        XCTAssertEqual(engine.tick(at: at(60)), [.open(cutoff: at(30)), .close], "nobody is left to close it later")
        XCTAssertEqual(engine.phase, .clear)
    }

    func testSeveralAreWaitedOut() {
        var engine = Engine()
        let mine = UUID(), first = UUID(), second = UUID()
        XCTAssertEqual(engine.sighted(mine, rssi: -60, at: at(0)), [.hold])
        XCTAssertEqual(engine.sighted(first, rssi: -60, at: at(1)), [])
        XCTAssertEqual(engine.read(mine, .own, at: at(1.5)), [], "the other is still unread")
        XCTAssertEqual(engine.read(first, .other(isActive: true), at: at(2)), [.open(cutoff: at(-19))])
        XCTAssertEqual(engine.sighted(second, rssi: -60, at: at(5)), [])
        XCTAssertEqual(engine.read(second, .other(isActive: true), at: at(6)), [], "nothing more is taken back")
        XCTAssertEqual(engine.read(first, .other(isActive: false), at: at(7)), [])
        XCTAssertEqual(engine.tick(at: at(13)), [])
        XCTAssertEqual(engine.read(second, .other(isActive: false), at: at(14)), [])
        XCTAssertEqual(engine.tick(at: at(19)), [.close])
    }

    func testAnyNumberOfBeaconsIsNoMoreThanOne() {
        var engine = Engine()
        var opened = 0
        for index in 0..<5_000 {
            let source = UUID(), now = at(Double(index) / 100)
            let effects = engine.sighted(source, rssi: -50, at: now) + engine.read(source, .other(isActive: true), at: now)
            for case .open(let cutoff) in effects {
                opened += 1
                XCTAssertGreaterThanOrEqual(cutoff, now.addingTimeInterval(-30))
            }
        }
        XCTAssertEqual(opened, 1)
    }

    func testStoppingGivesBackWhatIsHeld() {
        var engine = Engine()
        XCTAssertEqual(engine.stop(), [])
        _ = engine.sighted(UUID(), rssi: -60, at: at(0))
        XCTAssertEqual(engine.settleHold(at: at(1)), [.open(cutoff: at(-20))])
        XCTAssertEqual(engine.stop(), [.close])
        XCTAssertEqual(engine, Engine())
    }

    /// They turned it off, and on again. Their beacon was seen all the while.
    func testOneThatEndedAndIsTurnedOnAgainIsNotOverlooked() {
        func ended() -> (Engine, UUID) {
            var engine = Engine()
            let ghost = UUID()
            _ = engine.sighted(ghost, rssi: -60, at: at(0))
            _ = engine.read(ghost, .other(isActive: true), at: at(1))
            _ = engine.read(ghost, .other(isActive: false), at: at(10))
            XCTAssertEqual(engine.tick(at: at(15)), [.close])
            return (engine, ghost)
        }
        // Said to be on, and not to be read.
        for reading in [Engine.Reading.other(isActive: true), .unreadable] {
            var (engine, ghost) = ended()
            XCTAssertEqual(engine.sighted(ghost, rssi: -60, at: at(18)), [], "it may still say that it is ending")
            XCTAssertEqual(engine.read(ghost, reading, at: at(19)), [.open(cutoff: at(-1))])
            XCTAssertEqual(engine.phase, .ghosted)
        }
        // Never read again: being seen does not keep it known as one that has ended.
        var (engine, ghost) = ended()
        var effects: [Engine.Effect] = []
        for second in stride(from: 16.0, through: 30, by: 1) { effects += engine.sighted(ghost, rssi: -60, at: at(second)) }
        XCTAssertEqual(effects, [.hold, .open(cutoff: at(5))])
        // While it says that it is ending, that is all it is.
        (engine, ghost) = ended()
        for second in stride(from: 16.0, to: 10 + YapGhostSession.endingServe, by: 0.5) {
            XCTAssertEqual(engine.sighted(ghost, rssi: -60, at: at(second)), [])
            XCTAssertEqual(engine.read(ghost, .other(isActive: false), at: at(second)), [])
        }
        XCTAssertGreaterThan(Engine.endedMemory, YapGhostSession.endingServe)
        XCTAssertLessThan(Engine.endedMemory, Engine.preRoll)
    }

    /// A new beacon every few milliseconds, and none of them ever read.
    func testAFloodOfUnreadBeaconsIsNotHeldForForever() {
        var engine = Engine()
        var effects: [Engine.Effect] = []
        for index in 0..<65 { effects += engine.sighted(UUID(), rssi: -60, at: at(Double(index) / 100)) }
        XCTAssertEqual(effects, [.hold, .open(cutoff: at(-20))])
        XCTAssertEqual(engine.phase, .ghosted)
        for index in 65..<2_000 { XCTAssertEqual(engine.sighted(UUID(), rssi: -60, at: at(Double(index) / 100)), []) }
        // Read as somebody's own, one more changes nothing about the rest.
        engine = Engine()
        for _ in 0..<64 { _ = engine.sighted(UUID(), rssi: -60, at: at(0)) }
        XCTAssertEqual(engine.read(UUID(), .own, at: at(1)), [.open(cutoff: at(-20))])
        XCTAssertEqual(engine.tick(at: at(20)), [.close])
    }

    // MARK: What Waits

    func testWhatWaitsGoesOnOnceNothingIsHeld() async {
        let gate = YapGhostGate()
        await gate.settled()
        gate.set(true)
        var passed = 0
        let waiting = (0..<3).map { _ in Task { @MainActor in
            await gate.settled()
            XCTAssertFalse(gate.isHeld)
            passed += 1
        } }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(passed, 0)
        gate.set(false)
        // Somebody else turns up before any of them has gone on.
        gate.set(true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(passed, 0)
        gate.set(false)
        for one in waiting { await one.value }
        XCTAssertEqual(passed, 3)
    }

    /// Eighteen seconds without a pause, the cutoff in the middle of them.
    func testASentenceIsKeptUpToTheCutoffAndNoFurther() throws {
        var quarantine = YapGhostQuarantine()
        let samples = (0..<(18 * 16_000)).map { Float($0 % 2 == 0 ? 0.2 : -0.2) * (1 + Float($0) / 1e6) }
        let whole = YapUtterance(samples: samples, startOffset: 7, speechDuration: 17, reason: .maxDuration)
        XCTAssertEqual(quarantine.kept(of: whole, startedAt: at(-25)), whole)
        quarantine.open(from: at(-20), at: at(0))
        let kept = try XCTUnwrap(quarantine.kept(of: whole, startedAt: at(-25)))
        XCTAssertEqual(kept.samples, Array(samples.prefix(5 * 16_000)))
        XCTAssertEqual(kept.startOffset, 7)
        XCTAssertEqual(kept.speechDuration, 5, accuracy: 0.03)
        XCTAssertEqual(quarantine.kept(of: kept, startedAt: at(-25)), kept, "and no less the second time")
        // Over before it, from inside it, and after the window.
        XCTAssertEqual(quarantine.kept(of: whole, startedAt: at(-38)), whole)
        XCTAssertNil(quarantine.kept(of: whole, startedAt: at(-20)))
        XCTAssertNil(quarantine.kept(of: whole, startedAt: at(-3)))
        XCTAssertEqual(quarantine.kept(of: whole, startedAt: at(1)), whole)
        // Nothing but quiet, or a syllable, was said before it.
        var late = whole
        late.samples.replaceSubrange(0..<(5 * 16_000), with: repeatElement(0.001, count: 5 * 16_000))
        XCTAssertNil(quarantine.kept(of: late, startedAt: at(-25)))
        XCTAssertNil(quarantine.kept(of: whole, startedAt: at(-20.2)))
    }

    /// Turns are taken out of a meeting while its speakers are being worked out.
    // MARK: What Has Just Been Read

    /// Gone when no window reaches it any more, also when nobody says anything after it.
    func testAudioThatWasReadGoesByItself() throws {
        let life = YapGhostRecentReads<String>.lifetime
        var reads = YapGhostRecentReads<String>()
        reads.add("one", as: UUID(), startedAt: at(0), duration: 5, isLocked: false, at: at(6))
        reads.add("two", as: UUID(), startedAt: at(10), duration: 5, isLocked: false, at: at(16))
        reads.add("long ago", as: UUID(), startedAt: at(-life), duration: 5, isLocked: false, at: at(16))
        XCTAssertEqual(reads.nextExpiry, at(life))
        reads.expire(at: at(life))
        XCTAssertEqual(reads.nextExpiry, at(10 + life))
        // The clock was set back a day: it does not stay for one.
        reads.expire(at: at(-86_400))
        XCTAssertEqual(reads.nextExpiry, at(-86_400 + life))
        reads.expire(at: at(-86_400 + life))
        XCTAssertTrue(reads.isEmpty)
        XCTAssertNil(reads.nextExpiry)
        // And one from the future does not either.
        reads.add("ahead", as: UUID(), startedAt: at(5_000), duration: 5, isLocked: false, at: at(0))
        XCTAssertEqual(reads.nextExpiry, at(life))
    }

    func testAWindowTakesWhatGoesOnPastItsCutoff() {
        var reads = YapGhostRecentReads<String>()
        let ids = (0..<3).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            reads.add("\(index)", as: id, startedAt: at(Double(index) * 10), duration: 8, isLocked: false, at: at(29))
        }
        let taken = reads.take(from: at(14))
        XCTAssertEqual(taken.turns, [ids[1], ids[2]])
        XCTAssertEqual(taken.again, ["1"], "only that one began before it")
        XCTAssertTrue(reads.isEmpty)
    }

    /// No sample is left the moment the lock goes on. A turn that a window cuts into still goes: it
    /// cannot be read again, so all of it does.
    func testPrivacyLockLeavesNoAudioAndLosesNoTurn() {
        var reads = YapGhostRecentReads<String>()
        let before = UUID(), under = UUID()
        reads.add("before", as: before, startedAt: at(0), duration: 8, isLocked: false, at: at(9))
        XCTAssertTrue(reads.holdsAudio)
        reads.lock()
        XCTAssertFalse(reads.holdsAudio)
        reads.add("under", as: under, startedAt: at(10), duration: 8, isLocked: true, at: at(19))
        XCTAssertFalse(reads.holdsAudio)
        var other = reads
        let taken = other.take(from: at(5))
        XCTAssertEqual(taken.turns, [before, under])
        XCTAssertEqual(taken.again, [])

        // The app has yet to hear of the lock, which is read anew each time.
        reads.clear()
        reads.add("before", as: before, startedAt: at(0), duration: 8, isLocked: false, at: at(9))
        reads.add("under", as: under, startedAt: at(10), duration: 8, isLocked: true, at: at(19))
        XCTAssertFalse(reads.holdsAudio)
    }

    /// Settings that are there and cannot be read: the radio takes the lock to be on.
    func testALockThatCannotBeReadIsOn() throws {
        let store = try makeStore()
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        try Data("not json".utf8).write(to: store.containerURL.appendingPathComponent("yap.shared.settings.v1.json"))
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        var reads = YapGhostRecentReads<String>()
        reads.add("words", as: UUID(), startedAt: at(0), duration: 1, isLocked: store.loadPrivacyLockEnabled(), at: at(1))
        XCTAssertFalse(reads.holdsAudio)
    }

    func testNoVoiceIsWorkedOutWithATurnThatIsGone() async throws {
        let meeting = UUID(), kept = (0..<6).map { _ in UUID() }, late = [UUID(), UUID()]
        var session = YapMeetingSpeakerSession(meetingID: meeting)
        for (take, turn) in kept.enumerated() {
            _ = session.speaker(for: YapVoiceFingerprint.scripted(voice: take % 2, take: take), turnID: turn)
        }
        let without = session
        for (take, turn) in late.enumerated() {
            _ = session.speaker(for: YapVoiceFingerprint.scripted(voice: 2, take: take), turnID: turn)
        }
        XCTAssertEqual(Set(session.refinedAssignments().map(\.turnID)), Set(kept + late))

        // The second time it is asked for, the window has opened.
        for isDeleted in [false, true] {
            var current: YapMeetingSpeakerSession? = session, asked = 0
            let ask: @MainActor () async -> YapMeetingSpeakerSession? = {
                asked += 1
                if asked == 2 {
                    late.forEach { current?.remove(turnID: $0) }
                    if isDeleted { current = nil }
                }
                return current
            }
            let assignments = await YapMeetingSpeakerSession.settledAssignments(of: ask)
            XCTAssertEqual(assignments, isDeleted ? nil : without.refinedAssignments())
        }

        let assignments = session.refinedAssignments()
        var current = session, asked = 0
        let answer = await YapMeetingSpeakerSession.settledVoices(assignments, heardAt: start) {
            asked += 1
            if asked == 2 { late.forEach { current.remove(turnID: $0) } }
            return current
        }
        let voices = try XCTUnwrap(answer)
        XCTAssertEqual(asked, 3)
        XCTAssertEqual(Set(voices.flatMap(\.turnIDs)), Set(kept))
        XCTAssertEqual(voices.count, 2, "the third was only ever heard in the window")
        XCTAssertEqual(voices.map(\.vector), without.heardVoices(assignments, heardAt: start).map(\.vector))
    }

    // MARK: The Switch

    private final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    func testItTurnsItselfOffAndSaysSo() throws {
        let clock = Clock(), radio = YapGhostFakeTransport(), keyring = YapGhostKeyring(tokens: ["one"])
        var saved: [YapGhostState] = []
        func session(_ stored: YapGhostState?) -> YapGhostSession {
            YapGhostSession(stored: stored, transport: radio, keyring: { keyring }, save: { saved.append($0) }, now: { clock.now })
        }
        for (duration, length) in [(YapGhostDuration.oneHour, 3_600.0), (.twoHours, 7_200)] {
            let ghost = session(nil), began = clock.now
            XCTAssertTrue(ghost.turnOn(for: duration))
            XCTAssertEqual(ghost.state, YapGhostState(active: true, expiresAt: began.addingTimeInterval(length)))
            XCTAssertEqual(ghost.nextDeadline, began.addingTimeInterval(length))
            let frames = try (0..<2).map { _ in try XCTUnwrap(YapGhostFrame(XCTUnwrap(radio.serve?()))) }
            XCTAssertNotEqual(frames[0], frames[1])
            XCTAssertTrue(frames.allSatisfy { $0.isActive && keyring.recognises($0) })
            clock.now = began.addingTimeInterval(length)
            XCTAssertEqual(YapGhostFrame(try XCTUnwrap(radio.serve?()))?.isActive, false, "before any timer has fired")
            ghost.tick()
            XCTAssertEqual(ghost.state, YapGhostState())
            XCTAssertTrue(radio.isAnnouncing, "that it is ending")
            clock.now += YapGhostSession.endingServe
            ghost.tick()
            XCTAssertFalse(radio.isAnnouncing)
            XCTAssertNil(ghost.nextDeadline)
        }
        XCTAssertTrue(session(nil).turnOn(for: .untilOff))
        XCTAssertEqual(saved.last, YapGhostState(active: true))
        // All that is saved, and what becomes of it when Yap is opened again.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(YapGhostState(active: true, expiresAt: clock.now))) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["active", "expiresAt"])
        XCTAssertTrue(session(YapGhostState(active: true, expiresAt: clock.now + 5)).isOn)
        XCTAssertFalse(session(YapGhostState(active: true, expiresAt: clock.now - 5)).isOn)
        XCTAssertEqual(saved.last, YapGhostState())
    }

    func testItIsNotOnWhileNobodyCanBeTold() {
        for radio in [nil, YapGhostFakeTransport()] {
            radio?.isAvailable = false
            let ghost = YapGhostSession(stored: nil, transport: radio, keyring: { YapGhostKeyring(roots: []) }, save: { _ in XCTFail() })
            XCTAssertFalse(ghost.turnOn(for: .oneHour))
            XCTAssertFalse(ghost.isOn)
            XCTAssertFalse(ghost.isAnnouncing)
        }
    }

    func testItSaysNeitherWhoNorHowMany() {
        XCTAssertEqual(YapGhostCopy.ambientPaused, "Ambient paused — Ghost Mode active nearby")
        XCTAssertEqual(YapGhostCopy.announcing, "Announcing to nearby Yap devices")
        XCTAssertEqual(YapGhostDuration.allCases.map(\.label), ["1 hr", "2 hrs", "Until off"])
        let state = YapGhostState(active: true, expiresAt: at(60))
        XCTAssertEqual(YapGhostCopy.status(state, at: at(0)) { _ in "3 PM" }, "Announcing to nearby Yap devices until 3 PM")
        XCTAssertEqual(YapGhostCopy.status(state, at: at(61)) { _ in "3 PM" }, "Off")
    }

    // MARK: One Device And Another

    /// A device that records, with the store and the rules the app has.
    private final class Recorder: YapGhostCapture {
        let store: YapSharedStore
        var core = YapAmbientCaptureCore()
        var holds = YapAmbientHolds()
        var quarantine = YapGhostQuarantine()
        var steps: [String] = []
        let clock: Clock

        init(store: YapSharedStore, clock: Clock) {
            self.store = store
            self.clock = clock
            core.begin(pausedFor: holds.begin(pausedFor: []))
        }

        func holdWindow() { steps.append("hold") }
        func releaseWindow() { steps.append("release") }
        func dropWindow(from cutoff: Date) {
            steps.append("drop")
            quarantine.open(from: cutoff, at: clock.now)
            XCTAssertNil(core.setPaused(holds.setGhost(true), reason: .user, discarding: true))
            store.deleteTurns(ids: YapGhostQuarantine.taken(from: store.loadTurns(), since: cutoff).map(\.id))
        }
        func endWindow() {
            steps.append("end")
            _ = core.setPaused(holds.setGhost(false), reason: .user)
        }
    }

    private func makeStore() throws -> YapSharedStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ghost-\(UUID().uuidString)", isDirectory: true)
        let name = "yap-ghost-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        return YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
    }

    private func turns(speakers: [String]) -> [YapTranscriptTurn] {
        (0..<12).map { index in
            YapTranscriptTurn(
                id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!,
                speaker: speakers[index % speakers.count], text: "Line \(index)", timestamp: at(Double(index) * 10 - 110),
                source: .ambient, origin: index == 11 ? .mac : nil)
        }
    }

    private func meet(
        _ recorder: Recorder, keys: [String], ghostKeys: [String]
    ) -> (receiver: YapGhostReceiver, session: YapGhostSession, sender: YapGhostFakeTransport, radio: YapGhostFakeTransport) {
        let sender = YapGhostFakeTransport(), radio = YapGhostFakeTransport(), clock = recorder.clock
        let session = YapGhostSession(
            stored: nil, transport: sender, keyring: { YapGhostKeyring(tokens: ghostKeys) }, save: { _ in }, now: { clock.now })
        let receiver = YapGhostReceiver(
            transport: radio, keyring: { YapGhostKeyring(tokens: keys) }, capture: recorder, now: { clock.now })
        session.turnOn(for: .oneHour)
        return (receiver, session, sender, radio)
    }

    func testAStrangersRecordingStopsAndStartsAgain() throws {
        let clock = Clock(), store = try makeStore()
        store.saveTurns(turns(speakers: ["Speaker 1"]))
        let before = store.loadTurns(), recorder = Recorder(store: store, clock: clock)
        let (receiver, session, sender, radio) = meet(recorder, keys: ["theirs"], ghostKeys: ["mine"])
        radio.meet(sender)
        XCTAssertEqual(recorder.steps, [], "nothing is being recorded, and nobody listens")
        receiver.setCapturing(true)
        _ = recorder.core.append([Float](repeating: 0.2, count: 16_000 * 3))
        XCTAssertNotNil(recorder.core.currentUtteranceStart)
        radio.meet(sender)
        XCTAssertEqual(recorder.steps, ["hold", "drop"])
        XCTAssertTrue(receiver.isPaused)
        XCTAssertFalse(recorder.core.admitsAudio)
        XCTAssertNil(recorder.core.currentUtteranceStart)

        // From twenty seconds back on it is gone and stays gone. The rest is as it was, and so is
        // what the Mac recorded.
        let after = store.loadTurns()
        XCTAssertEqual(after, before.filter { $0.timestamp < at(-20) || $0.origin == .mac })
        XCTAssertEqual(after.count, 10)
        XCTAssertEqual(
            Set(store.loadSyncState().deletedTurnIds ?? []), Set(before.map(\.id)).subtracting(after.map(\.id)))
        // Words that are only made out now.
        for (seconds, isGone) in [(-20.1, false), (-20, true), (-0.1, true), (0, false)] {
            XCTAssertEqual(recorder.quarantine.contains(at(seconds)), isGone, "\(seconds)")
        }

        for second in stride(from: 5.0, through: 30, by: 5) {
            clock.now = at(second)
            radio.meet(sender)
        }
        session.turnOff()
        radio.meet(sender)
        XCTAssertTrue(receiver.isPaused)
        XCTAssertEqual(receiver.nextDeadline, at(35))
        clock.now = at(35)
        receiver.tick()
        XCTAssertEqual(recorder.steps, ["hold", "drop", "end"])
        XCTAssertFalse(receiver.isPaused)
        XCTAssertTrue(recorder.core.admitsAudio)
    }

    func testOnesOwnDevicesLoseNothing() throws {
        let clock = Clock(), store = try makeStore()
        store.saveTurns(turns(speakers: ["You"]))
        let before = store.loadTurns(), recorder = Recorder(store: store, clock: clock)
        let (receiver, session, sender, radio) = meet(recorder, keys: ["older", "shared"], ghostKeys: ["shared"])
        defer { withExtendedLifetime(session) {} }
        receiver.setCapturing(true)
        _ = recorder.core.append([Float](repeating: 0.2, count: 16_000))
        for second in 0..<120 {
            clock.now = at(Double(second))
            radio.meet(sender)
            receiver.tick()
        }
        XCTAssertEqual(recorder.steps, ["hold", "release"])
        XCTAssertEqual(store.loadTurns(), before)
        XCTAssertNil(store.loadSyncState().deletedTurnIds)
        XCTAssertNotNil(recorder.core.currentUtteranceStart)
        // Playing its frame back opens nothing here, and is a stranger's to everybody else.
        let frame = try XCTUnwrap(sender.serve?())
        for _ in 0..<5 { receiver.hear(.read(UUID(), frame)) }
        XCTAssertFalse(receiver.isPaused)
        XCTAssertFalse(YapGhostKeyring(tokens: ["else"]).recognises(try XCTUnwrap(YapGhostFrame(frame))))
    }

    /// Speakers unknown, all taken for the one in Ghost Mode, or for everybody but them.
    func testWhoIsSpeakingMakesNoDifference() throws {
        var results: [[String]] = []
        for speakers in [["Unknown"], ["Ghost"], ["You", "Ghost", "Maya"], ["Maya", "You"]] {
            let clock = Clock(), store = try makeStore()
            store.saveTurns(turns(speakers: speakers))
            let recorder = Recorder(store: store, clock: clock)
            let (receiver, session, sender, radio) = meet(recorder, keys: [], ghostKeys: [])
            defer { withExtendedLifetime(session) {} }
            receiver.setCapturing(true)
            radio.meet(sender)
            results.append(store.loadTurns().map(\.text))
        }
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(Set(results).count, 1)
        XCTAssertEqual(results[0].count, 10)
    }

    func testNobodyWhoIsKnownIsTouched() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ghost-people-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let people = YapPeopleStore(directory: folder)
        try people.change { content in
            content.voices = ["Ghost", "Maya"].map { name in
                YapHeardVoice(
                    conversationID: UUID(), turnIDs: [UUID()], engine: YapVoiceFingerprint.scripted(voice: 0, take: 1).engine,
                    vector: [0.1, 0.2, 0.3], speechSeconds: 9, heardAt: start, taughtTo: name)
            }
        }
        func hashes() throws -> [String: SHA256Digest] {
            var found: [String: SHA256Digest] = [:]
            for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)) {
                if let data = try? Data(contentsOf: file) { found[file.lastPathComponent] = SHA256.hash(data: data) }
            }
            return found
        }
        let before = try hashes()
        XCTAssertFalse(before.isEmpty)
        let clock = Clock(), store = try makeStore()
        store.saveTurns(turns(speakers: ["Ghost", "Maya"]))
        let recorder = Recorder(store: store, clock: clock)
        let (receiver, session, sender, radio) = meet(recorder, keys: [], ghostKeys: [])
        receiver.setCapturing(true)
        radio.meet(sender)
        session.turnOff()
        receiver.setCapturing(false)
        XCTAssertEqual(recorder.steps, ["hold", "drop", "end"])
        XCTAssertEqual(try hashes(), before)
    }

    // MARK: What Holds A Capture

    func testItHoldsAMeetingTooAndLiftsNoPauseButItsOwn() {
        var holds = YapAmbientHolds()
        _ = holds.setMeeting(isActive: true)
        XCTAssertTrue(holds.setGhost(true))
        XCTAssertTrue(holds.set(true, byFlip: false))
        XCTAssertTrue(holds.setGhost(false), "the Pause button")
        XCTAssertFalse(holds.set(false, byFlip: false))
        XCTAssertTrue(holds.setGhost(true))
        XCTAssertTrue(holds.set(false, byFlip: false), "Resume does not lift it")
        // Saved and sent as "paused", like the Pause button.
        XCTAssertEqual(holds.begin(pausedFor: []), [.user])
        XCTAssertEqual(YapRecordingPauseReason.allCases.map(\.rawValue), ["user", "dictation", "interruption", "lidClosed"])
    }

    func testWhatIsBeingSaidIsThrownAwayAndNotHandedOver() {
        for discarding in [false, true] {
            var core = YapAmbientCaptureCore()
            core.begin()
            _ = core.append([Float](repeating: 0.2, count: 16_000 * 2))
            XCTAssertEqual(core.setPaused(true, reason: .user, discarding: discarding) == nil, discarding)
            _ = core.setPaused(false, reason: .user)
            XCTAssertNil(core.flush())
        }
    }

    // MARK: What Leaves The Device

    /// From the oldest that waits, however often somebody syncs in between.
    func testWhatIsLeftOverWaitsForTheOldestOfItAndNoLonger() throws {
        let settle = YapGhostQuarantine.settleTime
        // The longest sentence that a window can still cut into, and within a sync's look back.
        XCTAssertGreaterThanOrEqual(settle, Engine.reach + YapUtteranceSegmenterConfig().maxUtterance)
        XCTAssertLessThan(settle, 60)
        let turns = [30.0, 0, 20].map { YapTranscriptTurn(speaker: "You", text: "a", timestamp: at($0)) }
        XCTAssertNil(YapGhostQuarantine.wait(for: [], settleTime: settle, at: at(0)))
        for second in stride(from: 0.0, to: settle - 1, by: 5) {
            let wait = try XCTUnwrap(YapGhostQuarantine.wait(for: turns, settleTime: settle, at: at(second)))
            XCTAssertEqual(second + wait, settle, accuracy: 0.2)
        }
        XCTAssertEqual(YapGhostQuarantine.wait(for: turns, settleTime: settle, at: at(500)), 1)
        XCTAssertEqual(YapGhostQuarantine.wait(for: turns, settleTime: settle, at: at(-5_000)), settle + 1)
    }

    func testTheLastMomentsAreNotSentYet() {
        let snapshot = YapSyncSnapshot(turns: turns(speakers: ["You"]))
        func sent(settledBefore: Date, changedAfter: Date? = nil) -> Int {
            YapSyncMerger.makePayload(
                deviceId: "a", deviceName: "b", since: 0, snapshot: snapshot, changedAfter: changedAfter,
                settledBefore: settledBefore).ambientTurns.count
        }
        XCTAssertGreaterThanOrEqual(Engine.reach, 25)
        // Phone-to-Mac sync no longer uploads iPhone ambient turns at all, and `unsettled` still
        // identifies only local turns inside the Ghost Mode settle window.
        XCTAssertEqual(sent(settledBefore: .distantFuture), 0)
        XCTAssertEqual(sent(settledBefore: at(-Engine.reach)), 0)
        XCTAssertEqual(YapSyncMerger.unsettled(snapshot.turns, settledBefore: .distantFuture).count, 0)
        XCTAssertEqual(YapSyncMerger.unsettled(snapshot.turns, settledBefore: at(-Engine.reach)).map(\.text), ["Line 9", "Line 10"])
        // The next sync starts sixty seconds before this one, so nothing is left behind.
        XCTAssertLessThan(Engine.reach, 60)
        XCTAssertEqual(sent(settledBefore: at(31), changedAfter: at(-60)), 0)
    }

    func testAMeetingsAudioWaitsAndIsCutToTheSample() {
        var delay = YapMeetingAudioDelay(seconds: 30, sampleRate: 10)
        for second in 1...40 { delay.append(.init(samples: [Float](repeating: Float(second), count: 10), endingAt: at(Double(second)))) }
        XCTAssertEqual(delay.due(at: at(40)).map(\.endingAt), (1...10).map { at(Double($0)) })
        XCTAssertEqual(delay.duration, 30)
        delay.cut(from: at(20.5))
        XCTAssertEqual(delay.duration, 10.5, accuracy: 0.11)
        let rest = delay.takeAll()
        XCTAssertEqual(rest.last?.samples, [Float](repeating: 21, count: 5))
        XCTAssertEqual(rest.last?.endingAt, at(20.5))
        XCTAssertTrue(delay.isEmpty)
        XCTAssertGreaterThanOrEqual(YapMeetingAudioDelay().seconds, 25)
        // Nobody is listened for: written as it comes, whatever the clock says.
        delay.seconds = 0
        delay.append(.init(samples: [1], endingAt: at(500)))
        XCTAssertEqual(delay.due(at: at(0)).count, 1)
        XCTAssertTrue(delay.isEmpty)
    }

    func testATimelineIsCutWithItsAudio() {
        var timeline = YapMeetingAudioTimeline()
        timeline.append(seconds: 10, endingAt: at(10))
        timeline.append(seconds: 10, endingAt: at(40))
        var same = timeline
        XCTAssertEqual(same.cut(from: at(60)), 20)
        XCTAssertEqual(same, timeline)
        XCTAssertEqual(timeline.cut(from: at(33)), 13, accuracy: 0.001)
        XCTAssertEqual(timeline.segments.count, 2)
        XCTAssertEqual(timeline.cut(from: at(20)), 10, accuracy: 0.001)
        XCTAssertEqual(timeline.cut(from: at(0)), 0)
        XCTAssertTrue(timeline.isEmpty)
    }

    func testTheControlShowsWhatIsSaved() throws {
        let store = try makeStore()
        XCTAssertFalse(store.isControlActive(YapControlKind.ghost))
        store.saveGhostState(YapGhostState(active: true, expiresAt: at(60)))
        XCTAssertTrue(store.isControlActive(YapControlKind.ghost, now: at(0)))
        XCTAssertFalse(store.isControlActive(YapControlKind.ghost, now: at(61)))
    }
}
