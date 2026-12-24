import XCTest
@testable import YapCore

/// Lane C of Silent & Fast Typing, as far as it needs no sensor: what the keyboard and Yap say to each
/// other, when a lift is a Murmur, what a tap on the back is, and what letters and eyes make of a
/// lip-read line. The readings are made up. No iPhone was held for them.
final class YapSilentSensorsTests: XCTestCase {
    private func gate(
        _ on: [YapSilentFeature], sensitive: Bool = false, locked: Bool = false, fullAccess: Bool = true
    ) -> YapSilentGate {
        var config = YapSilentTypingConfig()
        for feature in on { config[keyPath: YapSilentTypingConfig.keyPath(of: feature)] = true }
        return YapSilentGate(config: config, isSensitiveField: sensitive, isPrivacyLocked: locked, hasFullAccess: fullAccess)
    }

    private func candidate(_ text: String, _ confidence: Double, distance: Double = 0.2) -> YapLipCandidate {
        YapLipCandidate(text: text, confidence: confidence, distance: distance, engine: .visionVisual, matchedPersonalTemplate: false)
    }

    // MARK: - Between the keyboard and Yap

    func testNothingIsAskedForByDefaultInAPrivateFieldOrWithoutFullAccess() {
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([])), [])
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([.murmur, .backbeat])), [.murmur, .backbeat])
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([.murmur, .backbeat], sensitive: true)), [])
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([.murmur, .backbeat], fullAccess: false)), [])
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([.murmur, .backbeat], locked: true)), [], "no sensor under the lock")
        XCTAssertEqual(YapSensorLease.wants(allowedBy: gate([.backbeat], locked: true)), [])
        XCTAssertEqual(YapSensorLease.wants(allowedBy: .closed), [])
    }

    func testALeaseRunsOutByItself() throws {
        let now = 800_000.04
        let lease = YapSensorLease(field: .max, wants: [.murmur], until: now + YapSensorLease.duration)
        let read = try XCTUnwrap(YapSensorLease(lease.rawValue, now: now))
        XCTAssertEqual(read.field, .max)
        XCTAssertEqual(read.wants, .murmur)
        XCTAssertEqual(read.until, lease.until, accuracy: 0.06)
        XCTAssertNil(YapSensorLease(lease.rawValue, now: now + 5.1))
        XCTAssertNil(YapSensorLease(lease.rawValue, now: now - 60), "nobody asks for that long")
        XCTAssertNil(YapSensorLease(0, now: now))
        XCTAssertNil(YapSensorLease(YapSensorLease(field: 1, wants: [], until: now + 1).rawValue, now: now))
        XCTAssertLessThan(YapSensorLease.renewal * 2, YapSensorLease.duration, "one that was missed does no harm")
        for value in [TimeInterval.nan, .infinity, -1] {
            XCTAssertNil(YapSensorLease(YapSensorSignal(tag: 1, flags: 1, until: value).rawValue, now: now))
        }
        let signal = YapMurmurSignal(field: 7, phase: .listening, until: now + 5)
        XCTAssertEqual(YapMurmurSignal(signal.rawValue, now: now).phase, .listening)
        XCTAssertEqual(YapMurmurSignal(signal.rawValue, now: now + 6).phase, .none, "a Yap that was ended leaves no key dead")
        XCTAssertEqual(YapMurmurSignal(signal.rawValue, now: now).field, 7)
    }

    @MainActor
    func testANumberGetsAcross() {
        let name = "com.yap-dictate.tests.\(UUID().uuidString)"
        let said = YapSensorChannel(name: name), heard = YapSensorChannel(name: name)
        let arrived = expectation(description: "it arrives")
        let tap = 812_345.678_9
        heard.observe { value in
            XCTAssertEqual(TimeInterval(bitPattern: value), tap)
            arrived.fulfill()
        }
        said.post(tap.bitPattern)
        wait(for: [arrived], timeout: 5)
        XCTAssertEqual(heard.value, tap.bitPattern)
    }

    // MARK: - The words on their way

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func store(in folder: URL) throws -> YapSharedStore {
        let suite = "yap.tests.sensors.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), enableDarwinNotifications: false)
    }

    private func files(in folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    func testTheWordsOfAMurmurAreReadOnceAndOnlyForTheirField() throws {
        let folder = try folder(), handoff = YapMurmurHandoff(directory: folder), now = Date()
        XCTAssertEqual(YapMurmurHandoff.lifetime, 5)

        XCTAssertTrue(handoff.leave("on my way", for: 3, now: now) { true })
        XCTAssertEqual(try files(in: folder).count, 1)
        XCTAssertEqual(handoff.take(for: 3, isPrivacyLocked: false, now: now), "on my way")
        XCTAssertEqual(try files(in: folder), [], "gone as it is read")
        XCTAssertNil(handoff.take(for: 3, isPrivacyLocked: false, now: now))
        for (field, isLocked, later) in [(UInt32(4), false, 0.0), (3, true, 0), (3, false, 5.5), (3, false, -30)] {
            XCTAssertTrue(handoff.leave("on my way", for: 3, now: now) { true })
            XCTAssertNil(handoff.take(for: field, isPrivacyLocked: isLocked, now: now.addingTimeInterval(later)))
            XCTAssertEqual(try files(in: folder), [], "and it is gone")
        }
        try Data("{".utf8).write(to: folder.appendingPathComponent("yap.shared.murmurWords.v1.json"))
        XCTAssertNil(handoff.take(for: 3, isPrivacyLocked: false))
        XCTAssertEqual(try files(in: folder), [], "nor does one stay that cannot be read")
    }

    func testNoWordsAreLeftUnderTheLock() throws {
        let folder = try folder(), handoff = YapMurmurHandoff(directory: folder)
        XCTAssertTrue(handoff.leave("on my way", for: 3) { true })
        XCTAssertFalse(handoff.leave("something else", for: 3) { false })
        XCTAssertEqual(try files(in: folder), [], "nor what was there")
        // It goes on while they are written.
        var asked = 0
        XCTAssertFalse(handoff.leave("on my way", for: 3) {
            asked += 1
            return asked == 1
        })
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(try files(in: folder), [])

        // By what is saved, and not by what anybody remembers.
        let store = try store(in: folder.appendingPathComponent("store"))
        let saved = YapMurmurHandoff(directory: store.containerURL)
        func leave() -> Bool { saved.leave("on my way", for: 3, isPrivacyLockConfirmedOff: store.isPrivacyLockConfirmedOff) }
        XCTAssertFalse(leave(), "nobody knows")
        var settings = YapSettings()
        settings.privacyLockEnabled = false
        store.saveSettings(settings, explicitUnlock: true)
        XCTAssertTrue(leave())
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        XCTAssertFalse(leave())
        XCTAssertFalse(try files(in: store.containerURL).contains { $0.contains("murmur") })
    }

    // MARK: - What Yap listens for

    private func circumstances(
        _ on: [YapSilentFeature] = [.murmur, .backbeat], lockOff: Bool = true, up: Bool = true, voice: Bool = false
    ) -> YapSensorHost.Circumstances {
        YapSensorHost.Circumstances(config: gate(on).config, isPrivacyLockConfirmedOff: lockOff, isKeyboardUp: up, hasVoiceSession: voice)
    }

    private func lease(_ field: UInt32, _ wants: YapSensorLease.Wants = [.backbeat, .murmur], at now: TimeInterval) -> UInt64 {
        YapSensorLease(field: field, wants: wants, until: now + YapSensorLease.duration).rawValue
    }

    func testNoSensorIsReadUnderTheLock() {
        var host = YapSensorHost(isInFront: true)
        host.asked(lease(1, at: 10), at: 10)
        XCTAssertEqual(host.listening(at: 10) { circumstances() }, .init(hearsTaps: true, murmur: .raise))
        XCTAssertEqual(host.listening(at: 10) { circumstances(lockOff: false) }, .nothing, "Backbeat no more than Murmur")
        host.locked()
        XCTAssertEqual(host.listening(at: 10) { circumstances() }, .nothing)
        XCTAssertNil(host.lease)
        // One that still asks gets nothing either, with Voice Bridge on and behind another app.
        for isInFront in [true, false] {
            var host = YapSensorHost(isInFront: isInFront)
            host.asked(lease(1, at: 10), at: 10)
            XCTAssertEqual(host.listening(at: 10) { circumstances(lockOff: false, voice: true) }, .nothing)
        }
        for sensor in [YapSilentFeature.murmur, .backbeat, .lipTaps, .glance] {
            XCTAssertTrue(gate([sensor]).config.runs(sensor, isPrivacyLockConfirmedOff: true), sensor.rawValue)
            XCTAssertFalse(gate([sensor]).config.runs(sensor, isPrivacyLockConfirmedOff: false), sensor.rawValue)
            XCTAssertFalse(gate([]).config.runs(sensor, isPrivacyLockConfirmedOff: true), sensor.rawValue)
        }
        XCTAssertFalse(gate([.pocket]).config.runs(.pocket, isPrivacyLockConfirmedOff: true), "no sensor")
    }

    func testNothingRunsAfterYapWentToTheBackground() {
        for voice in [false, true] {
            var host = YapSensorHost(isInFront: true)
            host.asked(lease(1, at: 10), at: 10)
            XCTAssertNotEqual(host.listening(at: 10) { circumstances(voice: voice) }, .nothing)
            host.moved(toFront: false)
            XCTAssertNil(host.lease)
            XCTAssertEqual(host.listening(at: 10.1) { circumstances(voice: voice) }, .nothing)
            // The keyboard that was up in Yap asks once more.
            host.asked(lease(1, at: 11), at: 11)
            XCTAssertEqual(host.listening(at: 11) { circumstances(voice: voice) }, .nothing)
            // Another, in another app.
            host.asked(lease(2, at: 12), at: 12)
            XCTAssertEqual(
                host.listening(at: 12) { circumstances(voice: voice) }, voice ? .init(hearsTaps: true, murmur: .flip) : .nothing)
            XCTAssertEqual(host.lease == nil, !voice, "it is not kept for later")
            host.asked(lease(1, at: 12), at: 12)
            XCTAssertEqual(host.lease?.field, voice ? 2 : nil, "the one that is gone does not end it")
        }
        var host = YapSensorHost(isInFront: false)
        host.asked(lease(2, at: 10), at: 10)
        XCTAssertNotEqual(host.listening(at: 10) { circumstances(voice: true) }, .nothing)
        XCTAssertEqual(host.listening(at: 11) { circumstances(voice: false) }, .nothing, "Voice Bridge ended")
        XCTAssertEqual(host.listening(at: 11) { circumstances(voice: true) }, .nothing, "and nobody asked since")
        // Back in front, and in the same field of Yap as before.
        host.asked(lease(2, at: 12), at: 12)
        host.moved(toFront: true)
        XCTAssertEqual(host.listening(at: 12) { circumstances() }, .nothing)
        host.asked(lease(1, at: 13), at: 13)
        XCTAssertEqual(host.listening(at: 13) { circumstances() }, .init(hearsTaps: true, murmur: .raise))
    }

    func testOnlyWhatIsAskedForAndSwitchedOnIsRead() {
        var host = YapSensorHost(isInFront: true)
        XCTAssertEqual(host.listening(at: 1) {
            XCTFail("nobody asks, and no file is read")
            return circumstances()
        }, .nothing)
        host.asked(lease(1, .backbeat, at: 10), at: 10)
        XCTAssertEqual(host.listening(at: 10) { circumstances() }, .init(hearsTaps: true))
        XCTAssertEqual(host.listening(at: 10) { circumstances([.murmur]) }, .nothing)
        XCTAssertEqual(host.listening(at: 10) { circumstances(up: false) }, .nothing)
        XCTAssertEqual(host.listening(at: 15.1) { circumstances() }, .nothing)
        XCTAssertNil(host.lease)
        host.asked(lease(1, at: 20), at: 20)
        host.asked(0, at: 21)
        XCTAssertNil(host.lease)
    }

    /// A new install has saved nothing: no sensor yet, but nobody locked anything either.
    func testWhatIsSavedOfTheLock() throws {
        let store = try store(in: folder())
        XCTAssertTrue(store.hasNeverSavedSettings)
        XCTAssertFalse(store.isPrivacyLockOnOrUnknown)
        XCTAssertNotNil(store.stageLipReadText("On my way", requestID: nil))
        var settings = YapSettings()
        for isOn in [true, false] {
            settings.privacyLockEnabled = isOn
            store.saveSettings(settings, explicitUnlock: !isOn)
            XCTAssertFalse(store.hasNeverSavedSettings)
            XCTAssertEqual(store.isPrivacyLockOnOrUnknown, isOn)
        }
        try Data("{".utf8).write(to: store.containerURL.appendingPathComponent("yap.shared.settings.v1.json"))
        XCTAssertTrue(store.isPrivacyLockOnOrUnknown, "there is no telling")
    }

    func testALipReadLineIsNotStagedUnderTheLock() throws {
        let store = try store(in: folder())
        var settings = YapSettings()
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        XCTAssertNil(store.stageLipReadText("On my way", requestID: UUID()))
        XCTAssertNil(store.loadPendingKeyboardRequest())
        XCTAssertNil(store.loadKeyboardSession().finalText)
        settings.privacyLockEnabled = false
        store.saveSettings(settings, explicitUnlock: true)
        XCTAssertNotNil(store.stageLipReadText("On my way", requestID: nil))
    }

    // MARK: - Murmur

    private let circumstances = YapMurmurCircumstances(
        isSwitchedOn: true, isPrivacyLockConfirmedOff: true, isMicrophoneAllowed: true, canStartMicrophone: true,
        isOnCall: false, isAudioPlaying: false, isDictating: false, isRecordingMeeting: false, isEarForListening: false)

    func testOneThingInTheWayIsEnough() {
        XCTAssertTrue(circumstances.allowMurmur)
        for path in [
            \YapMurmurCircumstances.isSwitchedOn, \.isPrivacyLockConfirmedOff, \.isMicrophoneAllowed, \.canStartMicrophone,
            \.isOnCall, \.isAudioPlaying, \.isDictating, \.isRecordingMeeting, \.isEarForListening
        ] {
            var other = circumstances
            other[keyPath: path].toggle()
            var session = YapMurmurSession()
            XCTAssertFalse(session.raise(field: 1, isSure: true, profile: .whisper, at: 0, in: other), "\(path)")
            XCTAssertEqual(session.phase, .idle)
        }
    }

    func testRaisedItListensAndLoweredTheWordsAreForItsField() {
        var session = YapMurmurSession()
        XCTAssertNil(session.lower(at: 0))
        XCTAssertTrue(session.raise(field: 9, isSure: true, profile: .whisper, at: 10, in: circumstances))
        XCTAssertFalse(session.raise(field: 8, isSure: true, profile: .whisper, at: 11, in: circumstances), "one at a time")
        XCTAssertEqual(session.lower(at: 14), .finish)
        XCTAssertNil(session.lower(at: 14.1))
        XCTAssertEqual(session.phase, .reading)
        XCTAssertEqual(session.wordsArrived(isEmpty: false), 9)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.wordsArrived(isEmpty: false))
    }

    func testNothingIsKeptOfOneThatWasEnded() {
        var session = YapMurmurSession()
        XCTAssertNil(session.end())
        XCTAssertTrue(session.raise(field: 1, isSure: true, profile: .whisper, at: 0, in: circumstances))
        XCTAssertEqual(session.end(), .discard, "the lock, another app or another field")
        XCTAssertNil(session.wordsArrived(isEmpty: false))
        // While it is read, too.
        XCTAssertTrue(session.raise(field: 1, isSure: true, profile: .whisper, at: 5, in: circumstances))
        session.recordingEnded(at: 6)
        XCTAssertNil(session.end(), "the microphone is off already")
        XCTAssertNil(session.wordsArrived(isEmpty: false))
        XCTAssertTrue(session.raise(field: 2, isSure: true, profile: .whisper, at: 8, in: circumstances))
        XCTAssertNil(session.wordsArrived(isEmpty: true))
        XCTAssertTrue(session.raise(field: 2, isSure: true, profile: .whisper, at: 20, in: circumstances))
        session.recordingEnded(at: 21)
        XCTAssertNil(session.tick(at: 52, hasHeardSpeech: true))
        XCTAssertEqual(session.phase, .idle, "words that never come are not waited for")
    }

    func testSilenceEndsItAndAWhisperDoesNot() {
        func ends(_ profile: YapMurmurProfile, isSure: Bool = true, whisper: Double? = nil, speech: Bool = false) -> Double? {
            var session = YapMurmurSession()
            XCTAssertTrue(session.raise(field: 1, isSure: isSure, profile: profile, at: 0, in: circumstances))
            for step in 0..<1_300 {
                let now = Double(step) * 0.1
                let isWhispering = (1..<2.5).contains(now)
                session.level(isWhispering ? whisper ?? 0.05 : 0.05, at: now)
                if session.tick(at: now, hasHeardSpeech: speech) == .finish { return now }
            }
            return nil
        }
        XCTAssertEqual(try XCTUnwrap(ends(.whisper)), 8, accuracy: 0.11)
        XCTAssertEqual(try XCTUnwrap(ends(.whisper, isSure: false)), 5, accuracy: 0.11)
        XCTAssertEqual(try XCTUnwrap(ends(.inhale)), 14, accuracy: 0.11)
        XCTAssertEqual(try XCTUnwrap(ends(.whisper, whisper: 0.12)), 120, accuracy: 0.11)
        XCTAssertEqual(try XCTUnwrap(ends(.whisper, whisper: 0.07)), 8, accuracy: 0.11)
        XCTAssertEqual(try XCTUnwrap(ends(.inhale, whisper: 0.07)), 120, accuracy: 0.11, "a breath in is quieter")
        XCTAssertEqual(try XCTUnwrap(ends(.whisper, speech: true)), 120, accuracy: 0.11)
        var config = YapSilentTypingConfig()
        config.murmurInhale = true
        XCTAssertEqual(YapMurmurProfile.chosen(in: config), .whisper, "a finer point of Murmur, which is off")
        config.murmur = true
        XCTAssertEqual(YapMurmurProfile.chosen(in: config), .inhale)
    }

    /// Core Motion's gravity, in g: held to read, along a cheek, upright to read, on a table.
    private let reading = (x: 0.05, y: -0.6, z: -0.78), cheek = (x: 0.75, y: -0.6, z: -0.1)
    private let upright = (x: 0.03, y: -0.99, z: -0.05), table = (x: 0.0, y: 0.0, z: -1.0)

    private func play(
        _ parts: [((x: Double, y: Double, z: Double), Double, near: Bool)], proximity: Bool, step: Double = 0.06
    ) -> [(YapMurmurPose.Event, Double)] {
        var pose = YapMurmurPose(), now = 100.0, events: [(YapMurmurPose.Event, Double)] = []
        for (gravity, seconds, isNear) in parts {
            let end = now + seconds
            while now < end {
                if let event = pose.reading(
                    x: gravity.x, y: gravity.y, z: gravity.z, usesProximity: proximity, isNear: proximity ? isNear : false, uptime: now
                ) { events.append((event, now)) }
                now += step
            }
        }
        return events
    }

    func testTheEarByGravityAlone() {
        let lifted = play([(reading, 2, false), (cheek, 4, false), (reading, 2, false)], proximity: false, step: 0.2)
        XCTAssertEqual(lifted.map(\.0), [.raised, .lowered])
        XCTAssertEqual(lifted[0].1, 102.5, accuracy: 0.3)
        XCTAssertEqual(lifted[1].1, 106.5, accuracy: 0.3)
        XCTAssertTrue(play([(reading, 2, false), (upright, 5, false)], proximity: false, step: 0.2).isEmpty, "held up to read")
        XCTAssertTrue(play([(table, 5, false), (reading, 5, false)], proximity: false, step: 0.2).isEmpty)
        XCTAssertTrue(play([(cheek, 5, false)], proximity: false, step: 0.2).isEmpty, "it was not looked at before")
        XCTAssertTrue(play([(reading, 2, false), (cheek, 0.3, false), (reading, 2, false)], proximity: false, step: 0.2).isEmpty)
    }

    func testWithTheSensorItTakesAnEar() {
        let lifted = play([(reading, 2, false), (cheek, 2, true), (reading, 2, false)], proximity: true)
        XCTAssertEqual(lifted.map(\.0), [.raised, .lowered])
        XCTAssertTrue(play([(reading, 2, false), (cheek, 3, false)], proximity: true).isEmpty, "nothing is near")
        XCTAssertTrue(play([(reading, 2, true), (table, 3, true)], proximity: true).isEmpty)
    }

    func testAPoseThatIsNoLongerReadIsOver() {
        var pose = YapMurmurPose(), now = 0.0
        func read(_ gravity: (x: Double, y: Double, z: Double), proximity: Bool = false) -> YapMurmurPose.Event? {
            pose.reading(x: gravity.x, y: gravity.y, z: gravity.z, usesProximity: proximity, isNear: false, uptime: now)
        }
        func raise() {
            for step in 0..<20 {
                now += 0.2
                _ = read(step < 8 ? reading : cheek)
            }
            XCTAssertTrue(pose.isRaised)
        }
        raise()
        now += 3
        XCTAssertEqual(read(cheek), .lowered)
        raise()
        now += 0.2
        XCTAssertEqual(read(cheek, proximity: true), .lowered, "Yap came to the front")
        XCTAssertNil(pose.reading(x: .nan, y: 0, z: 0, usesProximity: true, isNear: nil, uptime: now))
    }

    // MARK: - Backbeat

    /// A tap as the accelerometer has it: a jolt that rings out in a few hundredths of a second.
    private func push(at now: Double, taps: [(at: Double, strength: Double, sideways: Double)]) -> (x: Double, y: Double, z: Double) {
        var z = 0.004 * sin(now * 40), x = 0.004 * cos(now * 31)
        for tap in taps where now >= tap.at {
            let age = now - tap.at
            z += tap.strength * exp(-age / 0.012) * cos(age * 260)
            x += abs(tap.strength) * tap.sideways * exp(-age / 0.012)
        }
        return (x, 0, z)
    }

    private func detect(
        _ taps: [(at: Double, strength: Double, sideways: Double)], tuning: YapBackbeatDetector.Tuning,
        seconds: Double = 4, rate: Double = 100, moving: (Double) -> Double = { _ in 0 }
    ) -> [YapBackbeatTap] {
        var detector = YapBackbeatDetector(tuning: tuning)
        return (0..<Int(seconds * rate)).compactMap { step in
            let now = Double(step) / rate, push = push(at: now, taps: taps)
            return detector.ingest(x: push.x, y: push.y, z: push.z + moving(now), at: 500 + now)
        }
    }

    private let usual = YapBackbeatDetector.Tuning(sensitivity: 0.5, grip: nil)

    func testATapOnTheBackIsOneTap() throws {
        let found = detect([(1, 0.5, 0.2), (1.3, -0.6, 0.2), (2.5, 0.5, 0.1)], tuning: usual)
        XCTAssertEqual(found.count, 3)
        for (tap, at) in zip(found, [1, 1.3, 2.5]) { XCTAssertEqual(tap.at, 500 + at, accuracy: 0.02) }
        XCTAssertEqual(found.map(\.polarity), [1, -1, 1])
    }

    func testWhatIsNoTap() {
        XCTAssertTrue(detect([(1, 0.08, 0)], tuning: usual).isEmpty, "too soft")
        XCTAssertTrue(detect([(1, 0.5, 2)], tuning: usual).isEmpty, "a knock on the edge")
        XCTAssertTrue(detect([], tuning: usual, moving: { 0.8 * sin($0 * 2 * .pi * 3) }).isEmpty, "a shake")
        XCTAssertTrue(detect([], tuning: usual, moving: { $0 > 1 ? 0.6 : 0 }).isEmpty, "a lift")
        XCTAssertTrue(detect([], tuning: usual, moving: { 0.5 * pow(abs(sin($0 * .pi * 2)), 6) }).isEmpty, "steps")
    }

    func testTheRefractoryTime() {
        XCTAssertEqual(YapBackbeatDetector.refractory, 0.12)
        XCTAssertEqual(detect([(1, 0.5, 0.1), (1.08, 0.5, 0.1)], tuning: usual).count, 1)
        XCTAssertEqual(detect([(1, 0.5, 0.1), (1.2, 0.5, 0.1)], tuning: usual).count, 2)
    }

    func testSensitivityAndGrip() {
        let soft = [(at: 1.0, strength: 0.16, sideways: 0.1)]
        XCTAssertTrue(detect(soft, tuning: .init(sensitivity: 0, grip: nil)).isEmpty)
        XCTAssertEqual(detect(soft, tuning: .init(sensitivity: 1, grip: nil)).count, 1)
        let grip = YapBackbeatGrip(strength: 0.4, polarity: 1, sideways: 0.8)
        let tuning = YapBackbeatDetector.Tuning(sensitivity: 0.5, grip: grip)
        XCTAssertEqual(detect([(1, 0.4, 0.2)], tuning: tuning).count, 1)
        XCTAssertTrue(detect([(1, -0.4, 0.2)], tuning: tuning).isEmpty, "from the front")
        XCTAssertGreaterThan(
            YapBackbeatDetector.Tuning(sensitivity: 0, grip: grip).strength, YapBackbeatDetector.Tuning(sensitivity: 1, grip: grip).strength)
        let odd = YapBackbeatDetector.Tuning(sensitivity: .nan, grip: YapBackbeatGrip(strength: .nan, polarity: .nan, sideways: .infinity))
        XCTAssertTrue(odd.strength.isFinite && odd.sideways.isFinite)
        XCTAssertNil(odd.polarity)
    }

    func testReadingsThatAreMissingOrWrongAreNoTap() {
        var detector = YapBackbeatDetector(tuning: usual)
        for step in 0..<50 { XCTAssertNil(detector.ingest(x: 0, y: 0, z: 0, at: Double(step) * 0.01)) }
        XCTAssertNil(detector.ingest(x: 0, y: 0, z: 0.6, at: 5), "nobody knows what was before it")
        XCTAssertNil(detector.ingest(x: .nan, y: 0, z: 0.6, at: 5.01))
        XCTAssertNil(detector.ingest(x: 0, y: 0, z: 0.6, at: 1), "the clock started over")
    }

    func testTenTapsTeachTheGrip() throws {
        var calibrator = YapBackbeatCalibrator()
        let taps = (0..<10).map { index -> (at: Double, strength: Double, sideways: Double) in
            let harder = Double(index % 3) * 0.05
            return (at: 0.5 + Double(index) * 0.6, strength: 0.32 + harder, sideways: 0.3)
        }
        for tap in detect(taps, tuning: .learning, seconds: 7) { calibrator.take(tap) }
        let grip = try XCTUnwrap(calibrator.grip)
        XCTAssertEqual(grip.strength, 0.37, accuracy: 0.07)
        XCTAssertEqual(grip.polarity, 1)
        XCTAssertEqual(calibrator.progress, 1)
        XCTAssertEqual(try JSONDecoder().decode(YapBackbeatGrip.self, from: JSONEncoder().encode(grip)), grip)
        // Each of those taps is one with what was learned from them.
        XCTAssertEqual(detect(taps, tuning: .init(sensitivity: 0.5, grip: grip), seconds: 7).count, 10)
        calibrator.restart()
        XCTAssertEqual(calibrator, YapBackbeatCalibrator())
    }

    func testTapsThatHaveNothingInCommonTeachNothing() {
        var calibrator = YapBackbeatCalibrator()
        for index in 0..<10 {
            XCTAssertNil(calibrator.grip)
            calibrator.take(YapBackbeatTap(at: Double(index), strength: [0.1, 0.9, 4][index % 3], polarity: 1, sideways: 0.1))
        }
        XCTAssertNil(calibrator.grip)
        XCTAssertTrue(calibrator.hasFailed)
        XCTAssertEqual(calibrator.taps.count, 0, "and it starts over")
        // Both ways is no way.
        for index in 0..<10 {
            calibrator.take(YapBackbeatTap(at: Double(index), strength: 0.4, polarity: index % 2 == 0 ? 1 : -1, sideways: 0.1))
        }
        XCTAssertNotNil(calibrator.grip)
        XCTAssertNil(calibrator.grip?.polarity)
    }

    func testAFingerOnAKeyIsNoTap() throws {
        for offset in [-0.05, -0.02, 0, 0.03, 0.05] {
            var veto = YapBackbeatVeto()
            if offset <= 0 { veto.touched(at: 10 + offset) }
            let due = veto.tapped(at: 10, now: 10.04)
            if offset > 0 { veto.touched(at: 10 + offset) }
            XCTAssertEqual(due == nil, offset <= 0, "\(offset)")
            XCTAssertEqual(veto.due(at: 10.2), 0, "\(offset)")
        }
        for offset in [-0.06, 0.06] {
            var veto = YapBackbeatVeto()
            if offset < 0 { veto.touched(at: 10 + offset) }
            XCTAssertEqual(try XCTUnwrap(veto.tapped(at: 10, now: 10.04)), 10.05, accuracy: 1e-9)
            if offset > 0 { veto.touched(at: 10 + offset) }
            XCTAssertEqual(veto.due(at: 10.04), 0, "a finger may still land")
            XCTAssertEqual(veto.due(at: 10.061), 1, "\(offset)")
            XCTAssertEqual(veto.due(at: 10.2), 0, "once")
        }
        var veto = YapBackbeatVeto()
        XCTAssertNil(veto.tapped(at: 10, now: 11), "it took too long to get here")
        XCTAssertNil(veto.tapped(at: .nan, now: 11))
        XCTAssertNotNil(veto.tapped(at: 20, now: 20.05))
        XCTAssertNil(veto.tapped(at: 20.1, now: 20.15))
        XCTAssertNotNil(veto.tapped(at: 20.3, now: 20.35))
        XCTAssertEqual(veto.due(at: 20.4), 2)
    }

    func testTheKeyboardHasTheBackOfTheIPhoneFirst() {
        XCTAssertEqual(YapBackTapOwner.owner(isBackbeatListening: true, isKnockWanted: true), .backbeat)
        XCTAssertEqual(YapBackTapOwner.owner(isBackbeatListening: false, isKnockWanted: true), .knockToKeep)
        XCTAssertEqual(YapBackTapOwner.owner(isBackbeatListening: false, isKnockWanted: false), .nobody)
    }

    // MARK: - Lip Sync Taps

    func testLettersPickTheLine() {
        let read = [candidate("Call me later", 0.4), candidate("On my way", 0.3), candidate("Give me five minutes", 0.1)]
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "").map(\.text), read.map(\.text))
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "omw").map(\.text), ["On my way"])
        XCTAssertGreaterThan(YapLipSyncTaps.constrain(read, to: "omw")[0].confidence, 0.9)
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "GMFM").first?.text, "Give me five minutes")
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "gmgm").first?.text, "Give me five minutes", "one slip")
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "gm").first?.text, "Give me five minutes", "not all of it yet")
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "xqzx").map(\.text), read.map(\.text), "a line nobody knows")
        XCTAssertEqual(YapLipSyncTaps.constrain(read, to: "", limit: 1).count, 1)
        XCTAssertTrue(YapLipSyncTaps.constrain([], to: "omw").isEmpty)
    }

    func testLettersHelpWhereTheLipsAreNotEnough() {
        // The same line from a mouth that is not the usual one, read with and without its letters.
        let decoder = YapLipDecoder(engine: .visionVisual, phrases: YapLipPhraseBank.builtIn)
        var alone = 0, tapped = 0
        let phrases = Array(YapLipPhraseBank.builtIn.prefix(8))
        for (index, phrase) in phrases.enumerated() {
            let mouth = YapLipSynthesizer(
                engine: .visionVisual, face: .init(seed: UInt64(index + 3), strangeness: 0.9), speed: 0.9, noise: 0.06, framesPerSecond: 30)
            let all = decoder.decode(mouth.frames(saying: phrase, startingAt: 0, seed: UInt64(index)), limit: .max)
            if all.first?.text == phrase { alone += 1 }
            let initials = String(YapLipSyncTaps.initials(of: phrase))
            if YapLipSyncTaps.constrain(all, to: initials).first?.text == phrase { tapped += 1 }
        }
        XCTAssertGreaterThanOrEqual(tapped, alone)
        XCTAssertGreaterThanOrEqual(tapped, phrases.count - 1, "\(alone) without")
    }

    func testTheLettersOfALine() {
        var taps = YapLipSyncTaps()
        for letter in "O1é m" { taps.tap(letter, at: 1) }
        XCTAssertEqual(taps.initials, "om")
        taps.delete()
        XCTAssertEqual(taps.initials, "o")
        taps.tap("g", at: 9.5)
        taps.lineBegan(at: 10)
        XCTAssertEqual(taps.initials, "g", "tapped just before the mouth moved")
        for _ in 0..<40 { taps.tap("a", at: 10) }
        XCTAssertEqual(taps.initials.count, YapLipSyncTaps.maximumLetters)
        XCTAssertFalse("\(taps)".contains("aaa"))
        taps.clear()
        XCTAssertTrue(taps.isEmpty)
    }

    // MARK: - Glance Repair

    func testNoMoreThanFiveWordsToARow() {
        XCTAssertEqual(YapGlanceLayout.rows(of: 0), [])
        XCTAssertEqual(YapGlanceLayout.rows(of: 5), [0..<5])
        XCTAssertEqual(YapGlanceLayout.rows(of: 6), [0..<3, 3..<6])
        for count in 1...30 {
            let rows = YapGlanceLayout.rows(of: count)
            XCTAssertTrue(rows.allSatisfy { (1...5).contains($0.count) })
            XCTAssertEqual(rows.flatMap(Array.init), Array(0..<count))
        }
    }

    private let chips = (0..<3).map { CGRect(x: CGFloat($0) * 100, y: 0, width: 92, height: 64) }

    func testAWordIsMeantAfterAQuarterSecond() {
        XCTAssertEqual(YapGlanceDwell.dwell, 0.25)
        var dwell = YapGlanceDwell()
        let second = CGPoint(x: 140, y: 30)
        XCTAssertNil(dwell.look(at: second, frames: chips, now: 1))
        XCTAssertNil(dwell.look(at: second, frames: chips, now: 1.12))
        XCTAssertNil(dwell.look(at: second, frames: chips, now: 1.24))
        XCTAssertEqual(dwell.look(at: second, frames: chips, now: 1.25), 1)
        // Just past its edge is still on it, and passing over another is not resting on it.
        XCTAssertEqual(dwell.look(at: CGPoint(x: 198, y: 30), frames: chips, now: 1.4), 1)
        XCTAssertEqual(dwell.look(at: CGPoint(x: 260, y: 30), frames: chips, now: 1.5), 1)
        // Down at the finger that taps.
        XCTAssertEqual(dwell.look(at: CGPoint(x: 140, y: 600), frames: chips, now: 1.6), 1)
        XCTAssertEqual(dwell.look(at: nil, frames: chips, now: 3), 1)
        XCTAssertNil(dwell.look(at: nil, frames: chips, now: 8), "and not for ever")
        // Eyes that were not seen in between did not rest there.
        _ = dwell.look(at: second, frames: chips, now: 10)
        XCTAssertNil(dwell.look(at: second, frames: chips, now: 10.5))
        XCTAssertNil(dwell.look(at: CGPoint(x: CGFloat.nan, y: 0), frames: chips, now: 10.6))
        // A shorter sentence has no such word.
        for step in 0..<4 { dwell.look(at: CGPoint(x: 240, y: 30), frames: chips, now: 11 + Double(step) * 0.1) }
        XCTAssertEqual(dwell.word, 2)
        XCTAssertNil(dwell.look(at: nil, frames: Array(chips.prefix(1)), now: 11.4))
    }

    func testFromAFaceToThePointItLooksAt() throws {
        let projection = YapGlanceProjection(pointsPerMeter: 6_000, camera: CGPoint(x: 200, y: 24))
        // Thirty centimetres off, looking straight at the camera.
        var point = try XCTUnwrap(projection.point(.init(eyes: [0, 0, 0.3], target: [0, 0, 0.1])))
        XCTAssertEqual(point.x, 200, accuracy: 0.01)
        XCTAssertEqual(point.y, 24, accuracy: 0.01)
        // Five centimetres down the screen and one to the right.
        point = try XCTUnwrap(projection.point(.init(eyes: [0.02, 0, 0.3], target: [0.035, 0.005, 0.15])))
        XCTAssertEqual(point.x, 260, accuracy: 0.01)
        XCTAssertEqual(point.y, 324, accuracy: 0.01)
        XCTAssertNil(projection.point(.init(eyes: [0, 0, 0.3], target: [0, 0, 0.5])), "looking away")
        XCTAssertNil(projection.point(.init(eyes: [0, 0, 0.02], target: [0, 0, 0])))
        XCTAssertNil(projection.point(.init(eyes: [0, 0, 0.3], target: [3, 0, 0.2])))
    }

    func testItSteadiesFollowsAndLearns() {
        var smoother = YapGlanceSmoother()
        var spread: CGFloat = 0
        for step in 0..<60 {
            let point = smoother.add(CGPoint(x: 100 + (step % 2 == 0 ? 30 : -30), y: 50), at: Double(step) / 60)
            if step > 20 { spread = max(spread, abs(point.x - 100)) }
        }
        XCTAssertLessThan(spread, 12)
        XCTAssertEqual(smoother.add(CGPoint(x: 330, y: 50), at: 1.01).x, 330, "a jump is followed at once")
        for step in 0..<6 { smoother.learn(meant: CGPoint(x: 280, y: 90), at: 1.02 + Double(step) * 0.01) }
        let point = smoother.add(CGPoint(x: 330, y: 50), at: 1.1)
        XCTAssertEqual(point.x, 280, accuracy: 2)
        XCTAssertEqual(point.y, 90, accuracy: 2)
        smoother.learn(meant: CGPoint(x: 9_000, y: 90), at: 1.12)
        XCTAssertLessThanOrEqual(abs(smoother.bias.dx), YapGlanceSmoother.largestBias)
        let before = smoother
        smoother.learn(meant: .zero, at: 9)
        XCTAssertEqual(smoother, before, "the eyes were not seen")
    }

    func testChangingAWord() throws {
        let homophenes = YapLipHomophenes(vocabulary: ["mat", "pat", "bat", "cat", "Pat"])
        XCTAssertEqual(homophenes.alike("Bat", limit: 5), ["mat", "pat"])
        XCTAssertEqual(homophenes.alike("42", limit: 5), [])
        let first = candidate("Bring the bat, please", 0.35), other = candidate("Bring the mail please", 0.3)
        var sentence = YapGlanceSentence(first, others: [first, other, candidate("On my way", 0.2)], homophenes: homophenes)
        XCTAssertEqual(sentence.text, first.text)
        XCTAssertEqual(sentence.words.map(\.canChange), [false, false, true, false])
        XCTAssertTrue(sentence.isDoubtful(2))
        XCTAssertFalse(sentence.isDoubtful(0), "both lines have it")

        // The doubts are the Lens's own, and say that they were heard.
        XCTAssertEqual(sentence.ledger.candidates.map(\.word), ["bat"])
        XCTAssertEqual(sentence.ledger.candidates.first?.reason, .heard)
        XCTAssertEqual(sentence.ledger.candidates.first?.alternates, ["mail", "mat", "pat"])

        XCTAssertTrue(sentence.cycle(2))
        XCTAssertEqual(sentence.text, "Bring the mail, please", "the comma stays")
        XCTAssertTrue(sentence.ledger.candidates.isEmpty)
        XCTAssertFalse(sentence.isDoubtful(2))
        for _ in 0..<3 { sentence.cycle(2) }
        XCTAssertEqual(sentence.text, first.text, "round and back")
        XCTAssertFalse(sentence.cycle(0))
        XCTAssertFalse(sentence.cycle(9))
        XCTAssertFalse("\(sentence)".contains("bat"))

        let capital = YapGlanceSentence(candidate("Pat", 0.2), others: [], homophenes: homophenes)
        XCTAssertEqual(capital.words[0].choices, ["Pat", "Mat", "Bat"])
    }

    func testCommonWordsHaveOthersThatLookLikeThem() {
        let english = YapLipHomophenes.english()
        XCTAssertFalse(["mad", "pay", "time", "met"].contains { english.alike($0, limit: 4).isEmpty })
    }

    // MARK: - The app

    private var ios: URL {
        (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The sensors are Yap's. The keyboard is told, and links nothing for them.
    func testTheSensorsStayInTheApp() throws {
        for file in ["Shared/Keyboard/YapBackbeatSensor.swift", "Shared/Keyboard/YapSensorLane.swift"] {
            let imports = try source(file).split(separator: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertTrue(imports.allSatisfy { ["import Foundation", "import UIKit", "import YapCore"].contains($0) }, file)
        }
        let folder = "YapCore/Sources/YapCore/Keyboard/SilentTyping/Sensors"
        for file in try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent(folder).path) {
            let imports = try source("\(folder)/\(file)").split(separator: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertTrue(imports.allSatisfy { ["import Foundation", "import CoreGraphics", "import notify"].contains($0) }, file)
        }
    }

    /// The body of a function, by the line it starts with.
    private func body(_ start: String, in source: String) throws -> String {
        let from = try XCTUnwrap(source.range(of: "\n    \(start)"), start)
        let to = try XCTUnwrap(source.range(of: "\n    }\n", range: from.upperBound..<source.endIndex))
        return String(source[from.lowerBound..<to.upperBound])
    }

    /// `YapSensorHost` says when; that Yap does so, in the same turn, is read here.
    func testYapStopsAllOfItInTheBackgroundUnderTheLockAndAsItStarts() throws {
        let service = try source("Yap/Services/YapMurmurService.swift")
        let stop = try body("private func stopEverything()", in: service)
        for call in ["end()", "watch(nil)", "YapBackbeatListener.shared.stop()"] { XCTAssertTrue(stop.contains(call), call) }
        let moved = try body("private func moved(toFront", in: service)
        XCTAssertTrue(moved.contains("guard isInFront else { return stopEverything() }"))
        XCTAssertFalse(moved.contains("settle()"), "nothing starts as the app in front changes")
        XCTAssertTrue(try body("private func end()", in: service).contains("handoff?.remove()"))
        let attach = try body("func attach(to model", in: service)
        XCTAssertTrue(attach.contains("self.model = model\n        // What a Yap that was ended left on its way to the keyboard.\n        handoff?.remove()"))
        XCTAssertTrue(attach.contains("self.host.locked()\n            self.stopEverything()"))
        XCTAssertTrue(service.contains("model.store.isPrivacyLockConfirmedOff()"))

        // Motion for Backbeat is started in one place, which asks for the lock itself. So does the page.
        let knock = try source("Yap/Services/YapKnockToKeep.swift")
        let listener = String(knock[try XCTUnwrap(knock.range(of: "final class YapBackbeatListener")).lowerBound...])
        XCTAssertEqual(listener.components(separatedBy: "startDeviceMotionUpdates(").count, 2)
        let settle = try body("private func settle()", in: listener)
        XCTAssertTrue(settle.contains("startDeviceMotionUpdates(") && settle.contains("isLockConfirmedOff() ? wanted : nil"))
        XCTAssertTrue(listener.contains("var isLockConfirmedOff: @MainActor () -> Bool = { false }"))
        let page = try source("Yap/Views/YapBackbeatCalibrationView.swift")
        XCTAssertTrue(page.contains("calibrator.grip == nil && !isLocked }"))
        XCTAssertTrue(page.contains("!model.store.isPrivacyLockConfirmedOff()"))
    }

    func testTheKeyboardLeavesNoWordsBehind() throws {
        let lane = try source("Shared/Keyboard/YapSensorLane.swift")
        XCTAssertTrue(try body("private func leaveMurmur()", in: lane).contains("handoff?.remove()"))
        XCTAssertTrue(try body("private func stopAsking()", in: lane).contains("leaveMurmur()"))
        XCTAssertTrue(try body("func forget()", in: lane).contains("stopAsking()"))
    }

    func testLipReadingStopsUnderTheLock() throws {
        let service = try source("Yap/Services/YapLipReadingService.swift")
        XCTAssertTrue(service.contains("if isLocked { self?.lock() }"), "in the turn it goes on in")
        let lock = try body("private func lock()", in: service)
        for call in ["stop()", "candidates = []", "taps.clear()", "decoders = nil"] { XCTAssertTrue(lock.contains(call), call) }
        for start in ["func start()", "private func run(", "private func decode("] {
            XCTAssertTrue(try body(start, in: service).contains("guard !isPrivacyLocked else { return lock() }"), start)
        }
        XCTAssertTrue(try body("private func decode(", in: service).contains("guard !self.isPrivacyLocked else { return self.lock() }"))
        let insert = try body("func insert(", in: service)
        let asked = try XCTUnwrap(insert.range(of: "guard !isPrivacyLocked else { return lock() }"))
        for write in ["UIPasteboard.general.string =", "stageLipReadText("] {
            XCTAssertLessThan(asked.upperBound, try XCTUnwrap(insert.range(of: write)).lowerBound, write)
        }
        XCTAssertTrue(service.contains("var takesTaps: Bool { runs(.lipTaps) }"))
        XCTAssertTrue(service.contains("var repairsByGlance: Bool { runs(.glance) }"))
        XCTAssertTrue(try body("private func runs(", in: service).contains("app.store.isPrivacyLockConfirmedOff()"))
    }

    /// Counts what a camera is told, on whichever queue.
    private final class Camera: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var told: [String] { lock.withLock { calls } }
        func tell(_ call: String) { lock.withLock { calls.append(call) } }
    }

    func testACameraStoppedWhileItsStartWaitsNeverStarts() {
        let queue = DispatchQueue(label: "yap.tests.lip-camera"), camera = Camera()
        let capture = YapLipCaptureSwitch(queue: queue)
        func start(_ name: String) {
            capture.start { camera.tell("prepare \(name)"); return true } run: { camera.tell("run \(name)") }
        }
        queue.suspend()
        start("a")
        XCTAssertFalse(capture.isLive, "not before it runs")
        capture.stop { camera.tell("halt") }
        queue.resume()
        queue.sync {}
        XCTAssertEqual(camera.told, ["halt"], "not even made ready")
        XCTAssertFalse(capture.isLive)

        // Of two starts with a stop between them, only the last one counts.
        queue.suspend()
        start("b")
        capture.stop { camera.tell("halt") }
        start("c")
        queue.resume()
        queue.sync {}
        XCTAssertEqual(camera.told, ["halt", "halt", "prepare c", "run c"])
        XCTAssertTrue(capture.isLive)
    }

    func testACameraStoppedWhileItIsMadeReadyNeverStarts() {
        let queue = DispatchQueue(label: "yap.tests.lip-camera"), camera = Camera()
        let capture = YapLipCaptureSwitch(queue: queue)
        let isPreparing = DispatchSemaphore(value: 0), mayGoOn = DispatchSemaphore(value: 0)
        capture.start {
            isPreparing.signal()
            mayGoOn.wait()
            return true
        } run: { camera.tell("run") }
        isPreparing.wait()
        capture.stop { camera.tell("halt") }
        mayGoOn.signal()
        queue.sync {}
        XCTAssertEqual(camera.told, ["halt"])
        XCTAssertFalse(capture.isLive)

        capture.start { false } run: { camera.tell("run") }
        queue.sync {}
        XCTAssertEqual(camera.told, ["halt"], "it could not be made ready")
        XCTAssertFalse(capture.isLive)
    }

    func testPicturesAreTurnedAwayAsSoonAsTheCameraIsStopped() {
        let queue = DispatchQueue(label: "yap.tests.lip-camera"), camera = Camera()
        let capture = YapLipCaptureSwitch(queue: queue)
        func picture() { if capture.isLive { camera.tell("picture") } }
        picture()
        capture.start { camera.tell("run") }
        queue.sync {}
        picture()
        XCTAssertEqual(camera.told, ["run", "picture"])
        // The camera itself is still running: its queue has not come to the stop.
        queue.suspend()
        capture.stop { camera.tell("halt") }
        picture()
        XCTAssertEqual(camera.told, ["run", "picture"])
        queue.resume()
        queue.sync {}
        picture()
        XCTAssertEqual(camera.told, ["run", "picture", "halt"])
    }

    /// As ARKit's pictures go: let in, measured, handed over and shown, with a stop at each point.
    func testNothingMadeOfAPictureGoesOutOnceTheCameraIsStopped() {
        let queue = DispatchQueue(label: "yap.tests.lip-camera"), camera = Camera()
        let capture = YapLipCaptureSwitch(queue: queue)
        func picture(measuring: () -> Void = {}, handedOver: () -> Void = {}) {
            guard let token = capture.token else { return }
            measuring()
            guard capture.isLive(token) else { return }
            camera.tell("observation")
            handedOver()
            if capture.isLive(token) { camera.tell("preview") }
        }
        func stop() { capture.stop { camera.tell("clear") } }

        picture()
        XCTAssertEqual(camera.told, [], "not started")
        capture.startAtOnce()
        XCTAssertTrue(capture.isLive)
        picture()
        XCTAssertEqual(camera.told, ["observation", "preview"])

        // Stopped while it is measured: neither goes out, though the queue has not come to the stop.
        queue.suspend()
        picture(measuring: stop)
        XCTAssertEqual(camera.told, ["observation", "preview"])
        // Started again in that moment: still a picture from before the stop.
        capture.startAtOnce()
        picture(measuring: { stop(); capture.startAtOnce() })
        XCTAssertEqual(camera.told, ["observation", "preview"])
        // Stopped between the two: it is not shown.
        picture(handedOver: stop)
        XCTAssertEqual(camera.told, ["observation", "preview", "observation"])
        XCTAssertNil(capture.token)
        queue.resume()
        queue.sync {}
        XCTAssertEqual(camera.told.suffix(3), ["clear", "clear", "clear"], "what was on screen goes last")
    }

    /// Both cameras ask before they do anything with a picture, and again with what was read in it.
    func testTheCamerasGoByTheSwitch() throws {
        let engines = try source("Yap/Services/YapLipCaptureEngines.swift")
        let arkit = try XCTUnwrap(engines.range(of: "final class YapLipTrueDepthSource")).lowerBound
        let camera = String(engines[try XCTUnwrap(engines.range(of: "final class YapLipCameraSource")).lowerBound..<arkit])
        XCTAssertTrue(try body("func start()", in: camera).contains("capture.start {"))
        XCTAssertTrue(try body("func stop()", in: camera).contains("{\n        capture.stop {"))
        for call in ["session.startRunning()", "session.stopRunning()"] {
            XCTAssertEqual(camera.components(separatedBy: call).count, 2, call)
        }
        XCTAssertFalse(camera.contains(" queue.async"), "nothing goes past the switch")
        let picture = try body("func captureOutput(_ output: AVCaptureOutput, didOutput", in: camera)
        XCTAssertTrue(picture.contains("{\n        guard capture.isLive, "))
        XCTAssertTrue(picture.contains("if capture.isLive { events.observed(observation) }"))

        let depth = String(engines[arkit...])
        XCTAssertTrue(try body("func start()", in: depth).contains("capture.startAtOnce()\n        session.run("))
        XCTAssertTrue(try body("func stop()", in: depth).contains("capture.stop { [feed] in feed.clear() }\n        session.pause()"))
        let frame = try body("func session(_ session: ARSession, didUpdate", in: depth)
        XCTAssertTrue(frame.contains("{\n        guard let token = capture.token else { return }"))
        // Each way out asks right before it, by the token the picture came in with.
        XCTAssertTrue(frame.contains("guard capture.isLive(token) else { return }\n        events.observed(observation)"))
        XCTAssertTrue(frame.contains("if capture.isLive(token) { events.observed(observation) }"))
        XCTAssertTrue(frame.contains("if showsNext, capture.isLive(token) { feed.show(buffer) }"))
        XCTAssertEqual(frame.components(separatedBy: "events.observed(").count, 3, "no other way out")
        XCTAssertEqual(depth.components(separatedBy: "feed.show(").count, 2, "no other way out")
    }

    /// The settings may be gone from an iPhone that was locked: no switch says that the lock is off.
    func testASensorSwitchNeverSavesTheLock() throws {
        let page = try source("Yap/Views/YapSilentTypingSettingsView.swift")
        XCTAssertEqual(page.components(separatedBy: "saveSettings(").count, 2)
        XCTAssertTrue(try body("private func confirmLockIsOff()", in: page).contains(
            "if model.store.hasNeverSavedSettings, !model.settings.privacyLockEnabled { model.saveSettings() }"))
        XCTAssertEqual(page.components(separatedBy: "confirmLockIsOff()").count, 3, "the button, and nothing else")
        XCTAssertTrue(page.contains("Button(\"Use Sensors\") { confirmLockIsOff() }"))
    }

    /// Both copies lost, and only the record of an earlier lock left: no sensor runs.
    func testNoSensorRunsWhereALockedInstallLostItsSettings() throws {
        let folder = try folder(), suite = "yap.tests.sensors.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        var settings = YapSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(store.saveSettings(settings))
        for file in try files(in: folder) where file.contains("settings") && !file.hasSuffix(".lock") {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
        defaults.removePersistentDomain(forName: suite)
        XCTAssertTrue(try files(in: folder).contains { $0.hasSuffix(".lock") })
        XCTAssertTrue(store.hasNeverSavedSettings)
        XCTAssertFalse(store.isPrivacyLockConfirmedOff())
        for sensor in [YapSilentFeature.murmur, .lipTaps, .glance, .backbeat] {
            XCTAssertFalse(gate([sensor]).config.runs(sensor, isPrivacyLockConfirmedOff: store.isPrivacyLockConfirmedOff()))
        }
    }

    func testAMurmurIsKeptNowhere() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let start = try XCTUnwrap(bridge.range(of: "    private func deliverDictation("))
        let murmur = try XCTUnwrap(bridge.range(of: "if let onMurmur = context.onMurmur {", range: start.upperBound..<bridge.endIndex))
        let history = try XCTUnwrap(bridge.range(of: "store.appendDictation(item)", range: start.upperBound..<bridge.endIndex))
        XCTAssertLessThan(murmur.lowerBound, history.lowerBound)
        XCTAssertTrue(bridge.contains("usesPairedMac: !isForNote && onMurmur == nil,"))
        let service = try source("Yap/Services/YapMurmurService.swift")
        for call in ["UIPasteboard", "setActive(", "setCategory(", "isProximityMonitoringEnabled"] {
            XCTAssertFalse(service.contains(call), call)
        }
    }
}
