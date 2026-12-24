import XCTest
@testable import YapCore

/// Ghost Mode over Bluetooth, but for Bluetooth itself: `YapGhostRadio` on a radio made of code. The
/// Mac runs the same tests on its own copy (`GhostRadioTests.swift`).
@MainActor
final class YapGhostRadioTests: XCTestCase {
    /// Does as it is told, and writes down what that was.
    private final class Hardware: YapGhostRadioHardware {
        var permission: YapGhostRadioPermission
        var onEvent: ((YapGhostRadioEvent) -> Void)?
        var onRequest: ((UUID, Int) -> Data?)?
        var steps: [String] = []
        var reading: [UUID] = []
        var kept: Set<UUID>?
        /// The system had gone on announcing for a Yap that was no longer running.
        var isStillOnTheAir = false

        init(_ permission: YapGhostRadioPermission = .granted) { self.permission = permission }

        func powerUp() { steps.append("powerUp") }
        func publish() {
            steps.append("publish")
            if isStillOnTheAir { say(.published(true)) }
        }
        func unpublish() { steps.append("unpublish") }
        func scan() { steps.append("scan") }
        func stopScanning() { steps.append("stopScanning") }
        func read(_ beacon: UUID) { reading.append(beacon) }
        func cancel(_ beacon: UUID) { reading.removeAll { $0 == beacon } }
        func keep(only beacons: Set<UUID>) { kept = beacons }

        func say(_ event: YapGhostRadioEvent) { onEvent?(event) }
        /// What was done since this was last asked.
        func since() -> [String] {
            defer { steps = [] }
            return steps
        }
        func answer(_ beacon: UUID, _ data: Data?) {
            reading.removeAll { $0 == beacon }
            say(.frame(beacon, data))
        }
        func lose(_ beacon: UUID) {
            reading.removeAll { $0 == beacon }
            say(.lost(beacon))
        }
    }

    private final class Clock {
        var seconds: TimeInterval = 1_000
        var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }
    }

    private final class Recording: YapGhostCapture {
        var steps: [String] = []
        func holdWindow() { steps.append("hold") }
        func releaseWindow() { steps.append("release") }
        func dropWindow(from cutoff: Date) { steps.append("drop") }
        func endWindow() { steps.append("end") }
    }

    private let clock = Clock()
    private let near = -50

    private func radio(_ hardware: Hardware, isLocked: @escaping @MainActor () -> Bool = { false }) -> YapGhostRadio {
        let clock = clock
        return YapGhostRadio(hardware: hardware, isLocked: isLocked, now: { clock.seconds })
    }

    /// On, with nothing asked of it yet.
    private func ready(isLocked: @escaping @MainActor () -> Bool = { false }) -> (YapGhostRadio, Hardware) {
        let hardware = Hardware(), radio = radio(hardware, isLocked: isLocked)
        hardware.say(.power(.on))
        _ = hardware.since()
        return (radio, hardware)
    }

    private func pass(_ seconds: Int, _ radio: YapGhostRadio) {
        for _ in 0..<seconds {
            clock.seconds += 1
            radio.tick()
        }
    }

    // MARK: The Frame On The Air

    /// Every reading gets a frame of its own, and one that takes several gets the rest of the same.
    func testAFrameIsMadeForWhoeverReadsIt() throws {
        let (radio, hardware) = ready(), keyring = YapGhostKeyring(tokens: ["mine"])
        let one = UUID(), other = UUID()
        XCTAssertNil(hardware.onRequest?(one, 0), "there is nothing to say")
        radio.announce { keyring.frame(isActive: true).data }

        let first = try XCTUnwrap(hardware.onRequest?(one, 0)), second = try XCTUnwrap(hardware.onRequest?(other, 0))
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(first.dropFirst(2), second.dropFirst(2))
        var read = first.prefix(22)
        for _ in 0..<2 { read += try XCTUnwrap(hardware.onRequest?(one, read.count)).prefix(22) }
        XCTAssertEqual(read, first, "in three goes, with somebody else in between")
        XCTAssertEqual(hardware.onRequest?(one, 50), Data(), "that was all of it")
        for offset in [-1, 51] { XCTAssertNil(hardware.onRequest?(one, offset)) }
        XCTAssertNil(hardware.onRequest?(UUID(), 22), "one that was never begun")
        let frame = try XCTUnwrap(YapGhostFrame(read))
        XCTAssertTrue(frame.isActive)
        XCTAssertTrue(keyring.recognises(frame))

        clock.seconds += 1
        let again = try XCTUnwrap(hardware.onRequest?(one, 0))
        XCTAssertNotEqual(again, first)
        clock.seconds += 6
        XCTAssertNil(hardware.onRequest?(one, 22), "nobody takes that long")
        XCTAssertNotNil(hardware.onRequest?(one, 0))
        radio.announce(nil)
        for offset in [0, 22] { XCTAssertNil(hardware.onRequest?(one, offset)) }
    }

    func testNoFrameIsServedTwiceWhoeverAsks() throws {
        let (radio, hardware) = ready(), keyring = YapGhostKeyring(tokens: ["mine"]), reader = UUID()
        radio.announce { keyring.frame(isActive: true).data }
        var seen = Set<Data>()
        for index in 0..<400 {
            clock.seconds += YapGhostRadio.freshFrameAfter
            let frame = try XCTUnwrap(YapGhostFrame(XCTUnwrap(hardware.onRequest?(index % 2 == 0 ? reader : UUID(), 0))))
            for part in [frame.nonce] + frame.tags { XCTAssertTrue(seen.insert(part).inserted) }
        }
    }

    /// Asked over and over, it does not make a frame each time. Nobody is refused for it: a reading that
    /// was cut off may be tried again at once, and somebody else is not kept waiting.
    func testAskingFasterGetsTheSameFrame() throws {
        let (radio, hardware) = ready(), reader = UUID(), other = UUID()
        var made = 0
        radio.announce {
            made += 1
            return Data(repeating: UInt8(made), count: 50)
        }
        let first = try XCTUnwrap(hardware.onRequest?(reader, 0))
        for _ in 0..<100 { XCTAssertEqual(hardware.onRequest?(reader, 0), first) }
        XCTAssertEqual(made, 1)
        XCTAssertNotEqual(hardware.onRequest?(other, 0), first)
        XCTAssertEqual(made, 2)
        clock.seconds += YapGhostRadio.freshFrameAfter / 2
        XCTAssertEqual(hardware.onRequest?(reader, 0), first, "asking does not put it off")
        clock.seconds += YapGhostRadio.freshFrameAfter / 2
        XCTAssertNotEqual(hardware.onRequest?(reader, 0), first)
        XCTAssertEqual(made, 3)
        XCTAssertLessThan(YapGhostRadio.freshFrameAfter, YapGhostRadio.readAgainAfter)
    }

    // MARK: Bluetooth Coming And Going

    func testWhatCanBeReachedIsWhatBluetoothSays() {
        for (power, reach) in [
            (YapGhostRadioPower.on, YapGhostReach.ready), (.off, .off), (.unauthorized, .denied),
            (.unsupported, .unsupported), (.resetting, .unknown), (.unknown, .unknown),
        ] {
            let hardware = Hardware(), radio = radio(hardware)
            XCTAssertEqual(radio.reach, .unknown)
            hardware.say(.power(power))
            XCTAssertEqual(radio.reach, reach, "\(power)")
            XCTAssertEqual(radio.isAvailable, power == .on)
        }
        for power in YapGhostRadioPower.allCases where power != .unsupported {
            XCTAssertEqual(YapGhostRadio.reach(permission: .refused, power: power, couldNotPublish: false), .denied)
            XCTAssertEqual(YapGhostRadio.reach(permission: .unasked, power: power, couldNotPublish: false), .unknown)
        }
        // The two halves of it do not always say so at once.
        XCTAssertEqual(YapGhostRadioPower.both(.on, .unknown), .unknown)
        XCTAssertEqual(YapGhostRadioPower.both(.off, .on), .off)
        XCTAssertEqual(YapGhostRadioPower.both(.unauthorized, .off), .unauthorized)
        XCTAssertEqual(YapGhostReach.allCases.filter(\.mayNotice), [.unknown, .ready, .off])
    }

    /// Nothing is asked of a radio that is not on, and all that was going goes on once it is again.
    func testItGoesOnWhereItWasWhenBluetoothComesBack() {
        let hardware = Hardware(), radio = radio(hardware)
        radio.announce { Data() }
        radio.listen(true)
        XCTAssertEqual(hardware.since(), ["powerUp"])
        for power in [YapGhostRadioPower.off, .resetting, .unauthorized, .unknown] {
            hardware.say(.power(.on))
            XCTAssertEqual(hardware.since(), ["publish", "scan"], "\(power)")
            hardware.say(.power(.on))
            XCTAssertEqual(hardware.since(), [], "it was on already")
            let beacon = UUID()
            hardware.say(.sighted(beacon, rssi: near))
            XCTAssertEqual(hardware.reading, [beacon])
            hardware.say(.power(power))
            XCTAssertEqual(hardware.reading, [], "it is not waited for")
            XCTAssertEqual(hardware.kept, [])
            pass(30, radio)
            hardware.say(.frame(beacon, Data()))
            hardware.say(.lost(beacon))
            XCTAssertEqual(hardware.since(), [])
        }
        radio.listen(false)
        radio.announce(nil)
        hardware.say(.power(.on))
        XCTAssertEqual(hardware.since(), ["unpublish"], "what the system may have gone on with ends")
    }

    func testItSaysThatItCannotAnnounceAndTriesAgain() {
        let (radio, hardware) = ready()
        var changes = 0
        radio.onAvailabilityChange = { changes += 1 }
        radio.announce { Data() }
        XCTAssertEqual(hardware.since(), ["publish"])
        hardware.say(.published(false))
        XCTAssertEqual(radio.reach, .unknown)
        pass(1, radio)
        XCTAssertEqual(hardware.since(), [], "not every second")
        pass(1, radio)
        XCTAssertEqual(hardware.since(), ["publish"])
        hardware.say(.published(true))
        XCTAssertEqual(radio.reach, .ready)
        XCTAssertEqual(changes, 2)
        pass(1, radio)
        XCTAssertEqual(hardware.since(), [])
        radio.announce(nil)
        XCTAssertEqual(hardware.since(), ["unpublish"])
    }

    /// It waits longer each time, and is not asked again while it has yet to answer.
    func testItWaitsLongerEachTimeItCannotAnnounce() {
        XCTAssertEqual((0...7).map(YapGhostRadio.publishAgain), [0, 2, 4, 8, 15, 15, 15, 15])
        let (radio, hardware) = ready()
        radio.announce { Data() }
        XCTAssertEqual(hardware.since(), ["publish"])
        for wait in [2, 4, 8, 15, 15] {
            hardware.say(.published(false))
            hardware.say(.published(false))
            pass(wait - 1, radio)
            XCTAssertEqual(hardware.since(), [], "\(wait)")
            pass(1, radio)
            XCTAssertEqual(hardware.since(), ["publish"], "\(wait)")
            radio.announce { Data([1]) }
            pass(5, radio)
            XCTAssertEqual(hardware.since(), [], "it has yet to answer")
        }
        // Once it could, it begins with the shortest again.
        hardware.say(.published(true))
        hardware.say(.published(false))
        XCTAssertEqual(radio.reach, .unknown)
        pass(2, radio)
        XCTAssertEqual(hardware.since(), ["publish"])
        // Bluetooth went and came back: there is nothing to wait for.
        hardware.say(.published(false))
        hardware.say(.power(.off))
        hardware.say(.power(.on))
        XCTAssertEqual(hardware.since(), ["publish"])
        radio.announce(nil)
        XCTAssertEqual(hardware.since(), ["unpublish"], "also while it has yet to answer")
        pass(60, radio)
        XCTAssertEqual(hardware.since(), [])
    }

    /// Bluetooth never says whether it could.
    func testAnAnswerThatDoesNotComeIsNotWaitedForForever() {
        let (radio, hardware) = ready(), limit = Int(YapGhostRadio.publishLimit)
        radio.announce { Data() }
        pass(limit - 1, radio)
        XCTAssertEqual(radio.reach, .ready)
        pass(1, radio)
        XCTAssertEqual(radio.reach, .unknown, "nobody is told, and it says so")
        XCTAssertEqual(hardware.since(), ["publish"])
        pass(2, radio)
        XCTAssertEqual(hardware.since(), ["publish"])
        hardware.say(.published(true))
        XCTAssertEqual(radio.reach, .ready)
        pass(60, radio)
        XCTAssertEqual(hardware.since(), [])
    }

    /// iOS started Yap again because somebody reads what it went on announcing. That goes on, and
    /// nothing of it is taken down first. With Ghost Mode off meanwhile, it ends.
    func testWhatTheSystemKeptOnTheAirIsGoneOnWith() {
        for isOn in [true, false] {
            let hardware = Hardware(), radio = radio(hardware), reader = UUID()
            hardware.isStillOnTheAir = true
            if isOn { radio.announce { Data(repeating: 7, count: 50) } }
            _ = hardware.since()
            hardware.say(.power(.on))
            XCTAssertEqual(hardware.since(), [isOn ? "publish" : "unpublish"])
            XCTAssertEqual(radio.reach, .ready)
            XCTAssertEqual(hardware.onRequest?(reader, 0)?.count, isOn ? 50 : nil)
            pass(60, radio)
            XCTAssertEqual(hardware.since(), [], "it is on the air already")
        }
    }

    /// The user is asked when they turn it on or something is recorded, and never by Yap being opened.
    func testNobodyIsAskedWithoutAReason() {
        let hardware = Hardware(.unasked), radio = radio(hardware)
        radio.refresh()
        radio.listen(true)
        radio.prepare(isAsking: false)
        XCTAssertEqual(hardware.since(), [])
        XCTAssertTrue(radio.needsAsking)
        radio.prepare(isAsking: true)
        radio.prepare(isAsking: true)
        XCTAssertEqual(hardware.since(), ["powerUp"])
        hardware.permission = .refused
        hardware.say(.power(.unauthorized))
        XCTAssertEqual(radio.reach, .denied)
        XCTAssertFalse(radio.needsAsking)

        // One who said no before is not asked at all, and may change their mind in Settings.
        let refused = Hardware(.refused), other = self.radio(refused)
        XCTAssertEqual(other.reach, .denied)
        other.prepare(isAsking: true)
        XCTAssertEqual(refused.since(), [])
        refused.permission = .granted
        other.refresh()
        XCTAssertEqual(refused.since(), ["powerUp"])
        refused.say(.power(.on))
        XCTAssertEqual(other.reach, .ready)
    }

    // MARK: Whom To Read

    func testAStrangerIsNoticedAndSoIsThatTheyStop() {
        let (radio, hardware) = ready(), capture = Recording(), beacon = UUID(), clock = clock
        let receiver = YapGhostReceiver(
            transport: radio, keyring: { YapGhostKeyring(tokens: ["mine"]) }, capture: capture, now: { clock.date })
        hardware.say(.sighted(beacon, rssi: near))
        XCTAssertEqual(capture.steps, [], "nothing is being recorded")
        receiver.setCapturing(true)
        XCTAssertEqual(hardware.since(), ["scan"])
        let stranger = YapGhostKeyring(tokens: ["theirs"])
        hardware.say(.sighted(beacon, rssi: near))
        XCTAssertEqual(hardware.reading, [beacon])
        hardware.answer(beacon, stranger.frame(isActive: true).data)
        XCTAssertEqual(capture.steps, ["hold", "drop"])

        // They turn it off. That is said for twelve seconds, and is heard well within them.
        let began = clock.seconds
        while hardware.reading.isEmpty, clock.seconds - began < 60 { pass(1, radio) }
        XCTAssertLessThan(clock.seconds - began, YapGhostSession.endingServe / 2)
        hardware.answer(beacon, stranger.frame(isActive: false).data)
        clock.seconds += YapGhostWindowEngine.endingGrace
        receiver.tick()
        XCTAssertEqual(capture.steps, ["hold", "drop", "end"])
        receiver.setCapturing(false)
        XCTAssertEqual(hardware.since().last, "stopScanning")
    }

    /// The user's own: nothing is lost, and it is not read over and over.
    func testAnOwnDeviceIsReadOnceAndLeftAlone() {
        let (radio, hardware) = ready(), capture = Recording(), beacon = UUID(), clock = clock
        let receiver = YapGhostReceiver(
            transport: radio, keyring: { YapGhostKeyring(tokens: ["mine", "paired"]) }, capture: capture, now: { clock.date })
        receiver.setCapturing(true)
        hardware.say(.sighted(beacon, rssi: near))
        hardware.answer(beacon, YapGhostKeyring(tokens: ["paired"]).frame(isActive: true).data)
        XCTAssertEqual(capture.steps, ["hold", "release"])
        for _ in 0..<60 {
            pass(1, radio)
            hardware.say(.sighted(beacon, rssi: near))
            XCTAssertEqual(hardware.reading, [])
        }
        XCTAssertEqual(capture.steps, ["hold", "release"])
    }

    func testFarAwayIsNotReadAndNoMoreThanFourAtOnce() {
        let (radio, hardware) = ready()
        radio.listen(true)
        for rssi in [YapGhostWindowEngine.enterRSSI - 1, 127] { hardware.say(.sighted(UUID(), rssi: rssi)) }
        XCTAssertEqual(hardware.reading, [])
        let beacons = (0..<200).map { _ in UUID() }
        for beacon in beacons { hardware.say(.sighted(beacon, rssi: near)) }
        XCTAssertEqual(hardware.reading.count, YapGhostRadio.readsAtOnce)
        hardware.answer(beacons[0], nil)
        XCTAssertEqual(hardware.reading.count, YapGhostRadio.readsAtOnce, "the next one's turn")
        pass(1, radio)
        XCTAssertEqual(hardware.kept?.count, YapGhostRadio.beaconLimit)
    }

    func testOneThatDoesNotAnswerIsTriedAgainAndNotForever() {
        let (radio, hardware) = ready(), beacon = UUID()
        radio.listen(true)
        hardware.say(.sighted(beacon, rssi: near))
        for _ in 0..<2 {
            hardware.lose(beacon)
            XCTAssertEqual(hardware.reading, [beacon], "at once")
        }
        hardware.lose(beacon)
        XCTAssertEqual(hardware.reading, [], "and then not for a while")
        pass(Int(YapGhostRadio.readAgainAfter), radio)
        XCTAssertEqual(hardware.reading, [beacon])
        // One that says nothing at all.
        pass(Int(YapGhostRadio.readLimit) - 1, radio)
        XCTAssertEqual(hardware.reading, [beacon])
        pass(60, radio)
        XCTAssertEqual(hardware.reading, [])
        XCTAssertEqual(hardware.kept, [], "gone, and forgotten")
    }

    /// In the background a beacon is only reported once for each scan.
    func testItKeepsAskingWhoIsNear() {
        let (radio, hardware) = ready()
        radio.listen(true)
        XCTAssertEqual(hardware.since(), ["scan"])
        pass(20, radio)
        XCTAssertEqual(hardware.since(), ["scan", "scan"])
        XCTAssertLessThan(YapGhostRadio.scanAgainAfter, YapGhostWindowEngine.sightingGrace)
        radio.listen(false)
        XCTAssertEqual(hardware.since(), ["stopScanning"])
        pass(20, radio)
        XCTAssertEqual(hardware.since(), [])
    }

    // MARK: Privacy Lock

    /// It is read every time either half begins. Neither stops for it: more would be recorded then,
    /// and not less. What was noted of somebody who has gone is not kept.
    func testPrivacyLockIsReadAnewAndStopsNeitherHalf() {
        var isLocked = false, asked = 0
        let (radio, hardware) = ready(isLocked: {
            asked += 1
            return isLocked
        })
        func reads(_ step: () -> Void) -> Bool {
            let before = asked
            step()
            return asked > before
        }
        XCTAssertTrue(reads { radio.listen(true) })
        XCTAssertTrue(reads { radio.announce { YapGhostKeyring(roots: []).frame(isActive: true).data } })
        _ = hardware.since()

        let gone = UUID(), here = UUID(), reader = UUID()
        hardware.say(.sighted(gone, rssi: near))
        hardware.answer(gone, nil)
        clock.seconds += YapGhostWindowEngine.sightingGrace + 1
        hardware.say(.sighted(here, rssi: near))
        for beacon in hardware.reading { hardware.answer(beacon, nil) }
        XCTAssertNotNil(hardware.onRequest?(reader, 0))
        XCTAssertNotNil(hardware.onRequest?(reader, 22))
        radio.refresh()
        XCTAssertEqual(hardware.kept, [gone, here], "still looked for")

        isLocked = true
        XCTAssertTrue(reads { radio.refresh() })
        XCTAssertEqual(hardware.kept, [here])
        XCTAssertNil(hardware.onRequest?(reader, 22), "half a frame that was still to be had")
        XCTAssertNotNil(hardware.onRequest?(reader, 0))
        XCTAssertEqual(hardware.since(), [], "both go on")
        XCTAssertTrue(reads {
            hardware.say(.power(.off))
            hardware.say(.power(.on))
        })
        XCTAssertEqual(hardware.since(), ["publish", "scan"])
    }

    // MARK: Turning It On

    private func session(_ transport: YapGhostTransport, save: @escaping @MainActor (YapGhostState) -> Void = { _ in }) -> YapGhostSession {
        let clock = clock
        return YapGhostSession(stored: nil, transport: transport, keyring: { YapGhostKeyring(roots: []) }, save: save, now: { clock.date })
    }

    func testItIsOnOnceTheUserHasSaidYes() {
        for isAllowed in [true, false] {
            let hardware = Hardware(.unasked), radio = radio(hardware)
            var saved: [YapGhostState] = []
            let ghost = session(radio) { saved.append($0) }
            XCTAssertFalse(ghost.turnOn(for: .twoHours))
            XCTAssertTrue(ghost.isTurningOn)
            XCTAssertFalse(ghost.isOn)
            XCTAssertEqual(hardware.since(), ["powerUp"])
            clock.seconds += 20
            hardware.permission = isAllowed ? .granted : .refused
            hardware.say(.power(isAllowed ? .on : .unauthorized))
            XCTAssertFalse(ghost.isTurningOn)
            XCTAssertEqual(ghost.isOn, isAllowed)
            XCTAssertEqual(ghost.isAnnouncing, isAllowed)
            XCTAssertEqual(saved, isAllowed ? [YapGhostState(active: true, expiresAt: clock.date + 7_200)] : [])
            XCTAssertEqual(hardware.since(), isAllowed ? ["unpublish", "publish"] : [])
        }
    }

    /// Given up on, or answered an hour later: it does not come on by itself.
    func testWhatWasGivenUpOnDoesNotComeOn() {
        for isTurnedOff in [true, false] {
            let hardware = Hardware(.unasked), radio = radio(hardware), ghost = session(radio)
            ghost.turnOn(for: .oneHour)
            XCTAssertEqual(ghost.nextDeadline, clock.date + YapGhostSession.askLimit)
            if isTurnedOff { ghost.turnOff() } else {
                clock.seconds += YapGhostSession.askLimit
                ghost.tick()
            }
            XCTAssertFalse(ghost.isTurningOn)
            XCTAssertNil(ghost.nextDeadline)
            hardware.permission = .granted
            hardware.say(.power(.on))
            XCTAssertFalse(ghost.isOn)
            XCTAssertEqual(hardware.since(), ["powerUp", "unpublish"])
        }
    }

    /// Bluetooth is turned off while Ghost Mode is on: it does not say that it is announcing, may be
    /// turned off, and goes on by itself when Bluetooth is back.
    func testItSaysSoWhileNobodyIsTold() {
        let (radio, hardware) = ready(), ghost = session(radio)
        func status() -> String { YapGhostCopy.status(ghost.state, reach: ghost.reach, at: clock.date) { _ in "3 PM" } }
        ghost.turnOn(for: .oneHour)
        XCTAssertEqual(status(), "Announcing to nearby Yap devices until 3 PM")
        hardware.say(.power(.resetting))
        XCTAssertEqual(status(), "Waiting for Bluetooth")
        hardware.say(.power(.off))
        XCTAssertTrue(ghost.isOn)
        XCTAssertFalse(ghost.isAnnouncing)
        XCTAssertEqual(status(), "On, but nobody nearby is told")
        XCTAssertNotNil(YapGhostCopy.obstacle(ghost.reach))
        XCTAssertTrue(ghost.turnOn(for: .twoHours), "it only ends later")
        _ = hardware.since()
        hardware.say(.power(.on))
        XCTAssertEqual(hardware.since(), ["publish"])
        XCTAssertTrue(ghost.isAnnouncing)
        XCTAssertNil(YapGhostCopy.obstacle(ghost.reach))
        hardware.say(.power(.off))
        ghost.turnOff()
        XCTAssertFalse(ghost.isOn)
        XCTAssertFalse(ghost.turnOn(for: .oneHour))
        XCTAssertFalse(ghost.isTurningOn, "it is known that nobody can be told")
    }

    /// An iPhone that was asleep when the hour was over has no tick until somebody reads its frame.
    func testBeingReadIsEnoughToEndIt() throws {
        let (radio, hardware) = ready(), ghost = session(radio)
        ghost.turnOn(for: .oneHour)
        clock.seconds += 3_600
        XCTAssertEqual(YapGhostFrame(try XCTUnwrap(hardware.onRequest?(UUID(), 0)))?.isActive, false)
        XCTAssertFalse(ghost.state.active)
        XCTAssertEqual(ghost.nextDeadline, clock.date + YapGhostSession.endingServe)
        clock.seconds += YapGhostSession.endingServe
        XCTAssertEqual(YapGhostFrame(try XCTUnwrap(hardware.onRequest?(UUID(), 0)))?.isActive, false)
        XCTAssertEqual(hardware.since(), ["publish", "unpublish"])
        XCTAssertNil(hardware.onRequest?(UUID(), 0))
    }

    func testWhatCouldNotBeReadAtFirstIsGoneOnWith() {
        let (radio, _) = ready(), ghost = session(radio)
        ghost.restore(nil)
        ghost.restore(YapGhostState(active: true, expiresAt: clock.date - 1))
        XCTAssertFalse(ghost.isOn)
        ghost.restore(YapGhostState(active: true, expiresAt: clock.date + 60))
        XCTAssertTrue(ghost.isAnnouncing)
        ghost.restore(YapGhostState(active: true))
        XCTAssertEqual(ghost.state.expiresAt, clock.date + 60, "it is on already")
    }
}
