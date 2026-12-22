import CoreAudio
import Foundation
import XCTest
@testable import yap_helper

final class CallAudioGuardTests: XCTestCase {
    private typealias User = CallAudioGuard.MicrophoneUser

    private let yap = User(pid: 100, bundleID: "com.yap-dictate.app")
    private let zoom = User(pid: 200, bundleID: "us.zoom.xos")

    private func allows(_ output: CallAudioGuard.OutputRoute, _ users: [CallAudioGuard.MicrophoneUser]?) -> Bool {
        CallAudioGuard.allowsSound(
            output: output, microphoneUsers: users, ownPID: 100, ownBundleIDs: ["com.yap-dictate.app"])
    }

    // MARK: The rule

    func testSpeakersDuringACallStaySilent() {
        XCTAssertFalse(allows(.builtInSpeakers, [zoom]))
        // Yap has the microphone as well, for the take the click is about.
        XCTAssertFalse(allows(.builtInSpeakers, [yap, zoom]))
    }

    func testHeadphonesDuringACallStillClick() {
        XCTAssertTrue(allows(.wiredHeadphones, [yap, zoom]))
        XCTAssertTrue(allows(.external, [yap, zoom]))
    }

    func testSpeakersClickWhenOnlyYapListens() {
        XCTAssertTrue(allows(.builtInSpeakers, [yap]))
        XCTAssertTrue(allows(.builtInSpeakers, []))
        // Known by its process alone, as when it runs outside its app bundle.
        XCTAssertTrue(allows(.builtInSpeakers, [User(pid: 100, bundleID: "")]))
        // And by its bundle alone: another process of Yap's.
        XCTAssertTrue(allows(.builtInSpeakers, [User(pid: 101, bundleID: "com.yap-dictate.app")]))
    }

    func testSoundsPlayWhenMacOSCannotSay() {
        XCTAssertTrue(allows(.builtInSpeakers, nil))
        XCTAssertTrue(allows(.unknown, [zoom]))
    }

    func testProcessesAreOnlyListedForTheSpeakers() {
        var asked = 0
        func users() -> [CallAudioGuard.MicrophoneUser]? {
            asked += 1
            return [zoom]
        }
        for output in [CallAudioGuard.OutputRoute.wiredHeadphones, .external, .unknown] {
            XCTAssertTrue(CallAudioGuard.allowsSound(output: output, microphoneUsers: users()))
        }
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(CallAudioGuard.allowsSound(output: .builtInSpeakers, microphoneUsers: users()))
        XCTAssertEqual(asked, 1)
    }

    // MARK: Who is on a call

    func testAppsPeopleCallWithCount() {
        for bundleID in [
            "us.zoom.xos", "com.microsoft.teams2", "com.tinyspeck.slackmacgap", "com.google.Chrome.helper",
            "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.WebKit.GPU",
        ] {
            XCTAssertFalse(allows(.builtInSpeakers, [User(pid: 300, bundleID: bundleID)]), bundleID)
        }
    }

    func testServicesThatAlwaysListenDoNotSilenceYap() {
        for bundleID in ["com.apple.CoreSpeech", "com.apple.Siri", "com.apple.accessibility.heard", "systemsoundserverd", ""] {
            XCTAssertTrue(allows(.builtInSpeakers, [User(pid: 300, bundleID: bundleID)]), bundleID)
        }
        // One of them listening does not hide a call next to it.
        XCTAssertFalse(allows(.builtInSpeakers, [User(pid: 300, bundleID: "com.apple.CoreSpeech"), zoom]))
    }

    // MARK: Where the sound comes out

    func testOutputRoutes() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        let speakers: UInt32 = 0x6973_706B  // 'ispk'
        let headphones: UInt32 = 0x6864_706E  // 'hdpn'
        XCTAssertEqual(CallAudioGuard.route(transport: builtIn, dataSource: speakers, name: "MacBook Pro Speakers"), .builtInSpeakers)
        XCTAssertEqual(CallAudioGuard.route(transport: builtIn, dataSource: nil, name: "Mac Studio Speakers"), .builtInSpeakers)
        XCTAssertEqual(CallAudioGuard.route(transport: builtIn, dataSource: headphones, name: "Built-in Output"), .wiredHeadphones)
        XCTAssertEqual(CallAudioGuard.route(transport: builtIn, dataSource: nil, name: "External Headphones"), .wiredHeadphones)
        for transport in [
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeVirtual,
        ] {
            XCTAssertEqual(CallAudioGuard.route(transport: transport, dataSource: nil, name: "AirPods"), .external)
        }
        XCTAssertEqual(CallAudioGuard.route(transport: nil, dataSource: nil, name: ""), .unknown)
        XCTAssertEqual(CallAudioGuard.route(transport: kAudioDeviceTransportTypeUnknown, dataSource: nil, name: ""), .unknown)
    }

    // MARK: Wiring

    func testReadingCoreAudioIsSafeOnThisMac() {
        // What it answers depends on the Mac; that it answers does not.
        _ = CallAudioGuard.currentOutputRoute()
        _ = CallAudioGuard.currentMicrophoneUsers()
        CallAudioGuard.startWatching()
        _ = CallAudioGuard.allowsSoundNow()
    }

    // MARK: Never waiting for the answer

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func increment() where Value == Int { lock.withLock { stored += 1 } }
    }

    func testASoundNeverWaitsForCoreAudio() {
        let queue = DispatchQueue(label: "test.call-audio-guard")
        let asking = DispatchSemaphore(value: 0)
        let mayAnswer = DispatchSemaphore(value: 0)
        let askedOnMain = Box(false)
        let monitor = CallAudioMonitor(queue: queue, timeToLive: .seconds(3600)) {
            if Thread.isMainThread { askedOnMain.value = true }
            asking.signal()
            // CoreAudio, stuck. Were it asked by the sound, this test would fail here.
            XCTAssertEqual(mayAnswer.wait(timeout: .now() + 60), .success)
            return false
        }
        XCTAssertTrue(monitor.allowsSound, "plays until there is an answer")
        XCTAssertEqual(asking.wait(timeout: .now() + 60), .success)
        // It is being asked right now, and has not answered.
        XCTAssertTrue(monitor.allowsSound)
        // Once for the question under way, once for the one that was asked meanwhile.
        mayAnswer.signal()
        mayAnswer.signal()
        queue.sync {}
        queue.sync {}
        XCTAssertFalse(monitor.allowsSound)
        XCTAssertFalse(askedOnMain.value)
    }

    func testAnAnswerIsLookedUpAgainOnceItIsOld() {
        let queue = DispatchQueue(label: "test.call-audio-guard")
        let time = Box(ContinuousClock.now)
        let onACall = Box(false)
        let asked = Box(0)
        let monitor = CallAudioMonitor(queue: queue, timeToLive: .seconds(2), now: { time.value }) {
            asked.value += 1
            return !onACall.value
        }
        monitor.refresh()
        queue.sync {}
        for _ in 0..<100 { XCTAssertTrue(monitor.allowsSound) }
        queue.sync {}
        XCTAssertEqual(asked.value, 1, "a fresh answer is only read")

        onACall.value = true
        time.value += .seconds(3)
        XCTAssertTrue(monitor.allowsSound, "the old answer, at once")
        queue.sync {}
        XCTAssertFalse(monitor.allowsSound)
        XCTAssertEqual(asked.value, 2)

        // A change that is told does not wait for the answer to get old.
        onACall.value = false
        monitor.refresh()
        queue.sync {}
        XCTAssertTrue(monitor.allowsSound)
        XCTAssertEqual(asked.value, 3)
    }

    func testChangesThatComeTogetherAreLookedAtOnce() {
        let queue = DispatchQueue(label: "test.call-audio-guard")
        let asked = Box(0)
        let monitor = CallAudioMonitor(queue: queue) {
            asked.value += 1
            return true
        }
        queue.suspend()
        for _ in 0..<50 { monitor.refresh() }
        queue.resume()
        queue.sync {}
        XCTAssertEqual(asked.value, 1)
    }

    // MARK: Listening, and no longer listening

    /// Changes the list of audio devices, with a device only this process can see, and
    /// comes back once `witness` has heard of it: whoever else listens has been told too.
    private func changeDevices(heardBy witness: Box<Int>) throws {
        func waitForNews(after count: Int) {
            let deadline = Date().addingTimeInterval(60)
            while witness.value <= count, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertGreaterThan(witness.value, count, "the change was never told")
            Thread.sleep(forTimeInterval: 0.3)
        }
        let uid = "yap-test-\(UUID().uuidString)"
        let device = [
            kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceNameKey: uid, kAudioAggregateDeviceIsPrivateKey: 1,
        ] as [String: Any]
        var id = AudioObjectID(kAudioObjectUnknown)
        var count = witness.value
        guard AudioHardwareCreateAggregateDevice(device as CFDictionary, &id) == noErr else {
            throw XCTSkip("This Mac cannot make an audio device to test with.")
        }
        waitForNews(after: count)
        count = witness.value
        XCTAssertEqual(AudioHardwareDestroyAggregateDevice(id), noErr)
        waitForNews(after: count)
    }

    func testListenersThatWereTakenOffAreNeverCalledAgain() throws {
        let devices = CallAudioListeners.Property(
            object: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDevices)
        let heard = Box(0)
        let witnessed = Box(0)
        let witness = CallAudioListeners { witnessed.increment() }
        witness.follow([devices])
        defer { witness.follow([]) }

        var listeners: CallAudioListeners? = CallAudioListeners { heard.increment() }
        for _ in 0..<10 {
            listeners?.follow([devices])
            listeners?.follow([])
        }
        try changeDevices(heardBy: witnessed)
        XCTAssertEqual(heard.value, 0, "a listener that was taken off is still called")

        // After all that it can still listen, and is told as often as one that never stopped.
        listeners?.follow([devices])
        let before = witnessed.value
        try changeDevices(heardBy: witnessed)
        let told = witnessed.value - before
        let deadline = Date().addingTimeInterval(60)
        while heard.value < told, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(heard.value, told, "told more than once of one change, or not at all")

        // And going away takes it off as well.
        let last = heard.value
        listeners = nil
        try changeDevices(heardBy: witnessed)
        XCTAssertEqual(heard.value, last)
    }

    private static let devices = CallAudioListeners.Property(
        object: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDevices)

    func testChangesAreToldOnTheQueueThatWasAskedFor() throws {
        let queue = DispatchQueue(label: "test.call-audio-listeners")
        let key = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: key, value: true)
        let witnessed = Box(0)
        let elsewhere = Box(0)
        let listeners = CallAudioListeners(queue: queue) {
            if DispatchQueue.getSpecific(key: key) != true { elsewhere.increment() }
            witnessed.increment()
        }
        queue.sync { listeners.follow([Self.devices]) }
        try changeDevices(heardBy: witnessed)
        queue.sync { listeners.follow([]) }
        XCTAssertEqual(elsewhere.value, 0)
    }

    /// A change that is waiting its turn when the listener is stopped is not told any more, and
    /// one that is let go of meanwhile is not touched.
    func testAChangeOnItsWayIsDroppedOnceNobodyListens() throws {
        let witnessed = Box(0)
        let witness = CallAudioListeners { witnessed.increment() }
        witness.follow([Self.devices])
        defer { witness.follow([]) }

        for letGo in [false, true] {
            let queue = DispatchQueue(label: "test.call-audio-listeners")
            let heard = Box(0)
            var listeners: CallAudioListeners? = CallAudioListeners(queue: queue) { heard.increment() }
            weak var gone = listeners
            listeners?.follow([Self.devices])
            queue.suspend()
            try changeDevices(heardBy: witnessed)
            if letGo { listeners = nil } else { listeners?.follow([]) }
            XCTAssertEqual(gone == nil, letGo, "what is waiting on the queue keeps it alive")
            queue.resume()
            queue.sync {}
            XCTAssertEqual(heard.value, 0)
            _ = listeners
        }
    }

    func testListeningCanBeStartedStoppedAndLetGoOfFromManyThreads() throws {
        let witnessed = Box(0)
        let witness = CallAudioListeners { witnessed.increment() }
        witness.follow([Self.devices])
        defer { witness.follow([]) }
        let queue = DispatchQueue(label: "test.call-audio-listeners")
        let isDone = Box(false)
        let group = DispatchGroup()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: group) {
                while !isDone.value {
                    let listeners = CallAudioListeners(queue: queue) {}
                    listeners.follow([Self.devices])
                    if Bool.random() { listeners.follow([]) }
                }
            }
        }
        defer {
            isDone.value = true
            group.wait()
        }
        for _ in 0..<3 { try changeDevices(heardBy: witnessed) }
    }

    // MARK: Who listens

    func testTheRouterFollowsABluetoothInputOnlyWhileItIsTheDefault() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let always: Set<CallAudioListeners.Property> = [
            .init(object: system, selector: kAudioHardwarePropertyDefaultInputDevice), Self.devices,
        ]
        XCTAssertEqual(AmbientAudioRouter.watchedProperties(bluetoothInput: nil), always)
        XCTAssertEqual(AmbientAudioRouter.watchedProperties(bluetoothInput: AudioDeviceID(kAudioObjectUnknown)), always)
        XCTAssertEqual(
            AmbientAudioRouter.watchedProperties(bluetoothInput: 77),
            always.union([.init(object: 77, selector: kAudioDevicePropertyDeviceIsRunningSomewhere)]))
    }

    func testTheRouterStartsStopsAndGoesAway() {
        let routed = expectation(description: "a route is told on starting")
        routed.assertForOverFulfill = false
        var router: AmbientAudioRouter? = AmbientAudioRouter()
        weak var gone = router
        router?.onRouteChange = { _ in routed.fulfill() }
        for _ in 0..<5 {
            router?.startMonitoring()
            router?.startMonitoring()
            router?.stopMonitoring()
        }
        router?.startMonitoring()
        wait(for: [routed], timeout: 30)
        // Without being stopped first.
        router = nil
        let deadline = Date().addingTimeInterval(30)
        while gone != nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNil(gone, "its listeners keep it alive")
    }

    func testARecorderIsLetGoOfWithItsListener() {
        weak var gone: Recorder?
        autoreleasepool {
            let recorder = Recorder(learnsVoice: false)
            gone = recorder
        }
        XCTAssertNil(gone)
    }

    /// CoreAudio cannot take off a listener that Swift made a block of.
    func testNothingListensToCoreAudioWithABlock() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var count = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            count += 1
            let code = try String(contentsOf: file, encoding: .utf8)
            for name in ["AudioObjectAddPropertyListenerBlock", "AudioObjectRemovePropertyListenerBlock", "AudioObjectPropertyListenerBlock"] {
                XCTAssertFalse(code.contains(name), "\(file.lastPathComponent): \(name)")
            }
        }
        XCTAssertGreaterThan(count, 100)
    }

    func testStringsFromCoreAudioAreReleased() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        let code = try String(contentsOf: sources.appendingPathComponent("CallAudioGuard.swift"), encoding: .utf8)
        XCTAssertTrue(code.contains("var value: Unmanaged<CFString>?"))
        XCTAssertTrue(code.contains("value.takeRetainedValue() as String"))
        XCTAssertFalse(code.contains("var value: CFString?"))
    }

    func testEverySoundYapPlaysByItselfAsksFirst() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        let app = try String(contentsOf: sources.appendingPathComponent("App.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("guard config.sounds, CallAudioGuard.allowsSoundNow() else { return }\n        SoundPlayer.shared.play("))
        XCTAssertTrue(app.contains("        CallAudioGuard.startWatching()\n"), "the first sound has no answer yet")
        XCTAssertEqual(app.components(separatedBy: "SoundPlayer.shared.play(").count - 1, 1, "a sound that goes round the guard")
    }
}
