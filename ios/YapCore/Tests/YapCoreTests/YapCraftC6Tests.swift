import XCTest
@testable import YapCore

/// Craft C6: the screen stays on while a recording is being read and goes dark face-down,
/// and the camera comes back by itself.
///
/// What is decided is in YapCore and tested for what it does. The app's side of it is not
/// part of this package, and its wiring is checked by reading the source.
final class YapCraftC6Tests: XCTestCase {
    // MARK: - Screen

    private func decide(
        recording: Bool = true, charging: Bool = false, z: Double? = nil, steady: Bool = false,
        camera: Bool = false, filming: Bool? = nil, activity: YapAppActivity = .active
    ) -> YapScreenAwakeDecision {
        YapScreenAwakePolicy.decide(
            isRecordingMeetingOrVideo: recording, isCharging: charging, gravityZ: z,
            isTiltedSteady: steady, isCameraActive: camera, isFilming: filming, appActivity: activity
        )
    }

    private let awake = YapScreenAwakeDecision(keepAwake: true, enableProximityDimming: false)
    private let dark = YapScreenAwakeDecision(keepAwake: false, enableProximityDimming: true)

    func testAMeetingKeepsTheScreenOnWhenChargingOrProppedUp() {
        XCTAssertEqual(decide(charging: true), awake)
        XCTAssertEqual(decide(charging: true, z: -1), awake, "on its back, on power")
        XCTAssertEqual(decide(z: -0.5, steady: true), awake)
        XCTAssertEqual(decide(z: 0.3, steady: true), awake)
        // In a hand, flat on the table, or in an unknown position, iOS locks it as always.
        XCTAssertEqual(decide(z: -0.5, steady: false), .released)
        XCTAssertEqual(decide(z: -0.99, steady: true), .released)
        XCTAssertEqual(decide(z: nil, steady: true), .released)
        // The edges.
        XCTAssertEqual(decide(z: -0.85, steady: true), .released)
        XCTAssertEqual(decide(z: 0.85, steady: true), .released)
        XCTAssertEqual(decide(z: 0.849, steady: true), awake)
    }

    func testFaceDownGoesDarkAlsoOnPower() {
        XCTAssertEqual(decide(z: 0.99), dark)
        XCTAssertEqual(decide(charging: true, z: 0.99, steady: true), dark)
        XCTAssertEqual(decide(z: 0.90), .released, "past it, not at it")
        XCTAssertEqual(decide(z: 0.901), dark)
        XCTAssertEqual(decide(z: -0.99), .released, "on its back is not face-down")
    }

    func testTheViewfinderNeverGoesDark() {
        for z in [nil, -1, 0, 0.95, 1] as [Double?] {
            XCTAssertEqual(decide(z: z, camera: true), awake, "filming")
            XCTAssertEqual(decide(z: z, camera: true, filming: true), awake)
            XCTAssertFalse(decide(z: z, camera: true, filming: false).enableProximityDimming)
            XCTAssertFalse(decide(charging: true, z: z, camera: true, filming: false).enableProximityDimming)
        }
        // Left open in a meeting, it is no reason of its own to stay on.
        XCTAssertEqual(decide(z: 0.95, camera: true, filming: false), .released)
        XCTAssertEqual(decide(charging: true, camera: true, filming: false), awake)
    }

    func testStoppedOrInTheBackgroundEverythingIsLetGoOf() {
        for charging in [false, true] {
            for camera in [false, true] {
                for steady in [false, true] {
                    for z in [nil, -1, 0, 0.95, .nan] as [Double?] {
                        XCTAssertEqual(
                            decide(recording: false, charging: charging, z: z, steady: steady, camera: camera), .released)
                        for activity in [YapAppActivity.inactive, .background] {
                            XCTAssertEqual(
                                decide(charging: charging, z: z, steady: steady, camera: camera, filming: camera, activity: activity),
                                .released)
                        }
                    }
                }
            }
        }
    }

    /// Control Center, a call or the app switcher over a recording: Yap is on screen still,
    /// and not active.
    func testInactiveLetsGoOfTheScreenAndStopsMotionUntilActiveAgain() throws {
        func reads(_ activity: YapAppActivity, recording: Bool = true, filming: Bool = false) -> Bool {
            YapScreenAwakePolicy.readsMotion(isRecording: recording, isFilming: filming, appActivity: activity)
        }
        for (activity, isActive) in [(YapAppActivity.active, true), (.inactive, false), (.active, true), (.background, false)] {
            XCTAssertEqual(decide(charging: true, activity: activity), isActive ? awake : .released)
            XCTAssertEqual(decide(z: -0.5, steady: true, activity: activity), isActive ? awake : .released)
            XCTAssertEqual(decide(camera: true, filming: true, activity: activity), isActive ? awake : .released)
            XCTAssertEqual(decide(z: 0.99, activity: activity), isActive ? dark : .released)
            XCTAssertEqual(reads(activity), isActive)
            XCTAssertFalse(reads(activity, filming: true))
            XCTAssertFalse(reads(activity, recording: false))
        }

        // The app follows it, at once and on the notification itself.
        let coordinator = try code("Yap/Services/YapScreenAwakeCoordinator.swift")
        for (name, activity) in [
            ("willResignActive", "inactive"), ("didBecomeActive", "active"),
            ("didEnterBackground", "background"), ("willEnterForeground", "inactive")
        ] {
            XCTAssertTrue(coordinator.contains("observe(UIApplication.\(name)Notification) { $0.activity = .\(activity) }"), name)
        }
        let observe = try block(in: coordinator, from: "private func observe(")
        XCTAssertTrue(observe.contains("self.refresh()"))
        XCTAssertFalse(observe.contains("Task"))
        let refresh = try block(in: coordinator, from: "private func refresh() {")
        XCTAssertTrue(refresh.contains("readMotion(YapScreenAwakePolicy.readsMotion("))
        XCTAssertTrue(refresh.contains("appActivity: activity"))
        XCTAssertTrue(try block(in: coordinator, from: "private func readMotion(").contains("motion.stopDeviceMotionUpdates()"))

        let teardown = try block(in: coordinator, from: "deinit {")
        for step in ["NotificationCenter.default.removeObserver", "motion.stopDeviceMotionUpdates()", "setScreen(.released)"] {
            XCTAssertTrue(teardown.contains(step), step)
        }
    }

    func testAReadingThatIsNotGravityCountsAsNone() {
        for z in [Double.nan, .infinity, -.infinity, 40, -40] {
            XCTAssertEqual(decide(z: z, steady: true), .released)
            XCTAssertEqual(decide(charging: true, z: z, steady: true), awake)
        }
        XCTAssertEqual(decide(z: 1.02), dark, "the sensor's own error")
    }

    func testAStandIsSteadyAndAHandIsNot() {
        var tilt = YapSteadyTilt()
        for index in 1...YapSteadyTilt.readingsNeeded {
            XCTAssertFalse(tilt.isSteady)
            // A table that is knocked a little.
            tilt.add(x: 0, y: -0.8 + (index.isMultiple(of: 2) ? 0.005 : 0), z: -0.6)
        }
        XCTAssertTrue(tilt.isSteady)
        // Picked up.
        tilt.add(x: 0.3, y: -0.8, z: -0.5)
        XCTAssertFalse(tilt.isSteady)

        // Turning slowly is not steady: it is measured from where it began.
        var turning = YapSteadyTilt()
        for index in 0..<40 {
            let angle = Double(index) * 1.0 * .pi / 180
            turning.add(x: 0, y: -cos(angle), z: -sin(angle))
            XCTAssertFalse(turning.isSteady)
        }

        var broken = YapSteadyTilt()
        for _ in 0..<5 { broken.add(x: 0, y: -1, z: 0) }
        broken.add(x: .nan, y: 0, z: 0)
        broken.add(x: 0, y: -1, z: 0)
        XCTAssertFalse(broken.isSteady)
        broken.add(x: 0, y: 0, z: 0)
        for _ in 0..<6 { broken.add(x: 0, y: -1, z: 0) }
        XCTAssertTrue(broken.isSteady)
        broken.reset()
        XCTAssertFalse(broken.isSteady)
    }

    // MARK: - Heat

    private func rate(_ base: Double, _ pressure: YapCameraPressure, from current: Double, clip: Bool = false) -> Double {
        YapCameraResiliencePolicy.frameRate(base: base, pressure: pressure, current: current, isRecording: clip)
    }

    func testTheFrameRateStepsDownWithTheHeat() {
        XCTAssertEqual(YapCameraPressure.allCases.map { rate(60, $0, from: 60) }, [60, 60, 24, 24, 24])
        XCTAssertEqual(YapCameraPressure.allCases.map { rate(30, $0, from: 30) }, [30, 30, 24, 24, 24])
        // Never up from what the camera does by itself.
        XCTAssertEqual(rate(15, .serious, from: 15), 15)
        // Cooler again: back up, but not in the middle of a clip.
        XCTAssertEqual(rate(60, .nominal, from: 24), 60)
        XCTAssertEqual(rate(60, .nominal, from: 24, clip: true), 24)
        XCTAssertEqual(rate(60, .fair, from: 24, clip: true), 24)
        XCTAssertEqual(rate(60, .serious, from: 30, clip: true), 24)
        XCTAssertLessThan(YapCameraPressure.fair, .serious)
    }

    func testAFrameRateIsOneTheCameraCanBeSetTo() {
        let supported = YapCameraResiliencePolicy.supportedFrameRate
        XCTAssertEqual(supported(24, [2...30], []), 24)
        XCTAssertEqual(supported(24, [30...60], []), 30)
        XCTAssertEqual(supported(60, [1...30], []), 30)
        XCTAssertEqual(supported(30, [1...24, 48...60], []), 24)
        // A fractional limit is kept inside of, and the answer has an exact duration.
        XCTAssertEqual(supported(30, [2...29.97], []), 29)
        // Center Stage and Portrait have limits of their own.
        XCTAssertEqual(supported(24, [2...60], [30...30]), 30)
        XCTAssertNil(supported(24, [2...24], [30...60]))
        XCTAssertNil(supported(24, [], []))
        XCTAssertNil(supported(.nan, [2...30], []))
        XCTAssertNil(supported(0, [2...30], []))
    }

    // MARK: - Failing and Coming Back

    func testAFailingCameraIsTriedAFewTimesAndThenLeft() throws {
        var budget = YapCameraRetryBudget()
        var now = 100.0
        var delays: [TimeInterval] = []
        while let attempt = budget.next(now: now, mediaServicesWereReset: false) {
            delays.append(attempt.delay)
            // Each fails the moment it is made.
            now += attempt.delay + 0.1
            XCTAssertLessThan(delays.count, 20, "it never gives up")
            if delays.count >= 20 { return }
        }
        XCTAssertEqual(delays, YapCameraRetryBudget.delays)
        XCTAssertEqual(delays, delays.sorted())
        XCTAssertNil(budget.next(now: now + 1, mediaServicesWereReset: true), "a reset gets no more tries than another")
        // A failure long after is a new one.
        XCTAssertEqual(budget.next(now: now + 60, mediaServicesWereReset: false)?.delay, delays.first)
        XCTAssertGreaterThan(YapCameraRetryBudget.stableAfter, try XCTUnwrap(delays.max()))
        budget.reset()
        XCTAssertEqual(budget, YapCameraRetryBudget())
    }

    func testTheCameraIsPutBackInWhenStartingItIsNotEnough() {
        var transient = YapCameraRetryBudget()
        XCTAssertEqual(transient.next(now: 0, mediaServicesWereReset: false)?.rebuilds, false)
        XCTAssertEqual(transient.next(now: 1, mediaServicesWereReset: false)?.rebuilds, true)
        var reset = YapCameraRetryBudget()
        XCTAssertEqual(reset.next(now: 0, mediaServicesWereReset: true)?.rebuilds, true)
    }

    func testAClipThatWasCutShortIsKeptWhenItsFileIsWhole() {
        XCTAssertTrue(YapCameraResiliencePolicy.keepsClip(hasError: false, finishedSuccessfully: nil))
        XCTAssertTrue(YapCameraResiliencePolicy.keepsClip(hasError: true, finishedSuccessfully: true))
        XCTAssertFalse(YapCameraResiliencePolicy.keepsClip(hasError: true, finishedSuccessfully: false))
        XCTAssertFalse(YapCameraResiliencePolicy.keepsClip(hasError: true, finishedSuccessfully: nil))
    }

    func testAnInterruptionIsSaidCalmly() {
        XCTAssertNil(YapCameraInterruption(reasonCode: 1).statusText, "nobody sees it in the background")
        XCTAssertEqual(YapCameraInterruption(reasonCode: 2), .soundInUse)
        XCTAssertEqual(YapCameraInterruption(reasonCode: 3), .cameraInUse)
        XCTAssertEqual(YapCameraInterruption(reasonCode: 4), .sharedScreen)
        XCTAssertEqual(YapCameraInterruption(reasonCode: 5), .systemPressure)
        for code in [nil, 0, 6, 99] as [Int?] {
            XCTAssertEqual(YapCameraInterruption(reasonCode: code), .other)
        }
        for code in 2...6 {
            let text = YapCameraInterruption(reasonCode: code).statusText ?? ""
            XCTAssertFalse(text.isEmpty)
            XCTAssertLessThanOrEqual(text.count, 30, text)
            for word in ["error", "fail", "!"] {
                XCTAssertFalse(text.lowercased().contains(word), text)
            }
        }
    }

    // MARK: - Wiring

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the line that closes it, by its indentation.
    private func block(in code: String, from opening: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        let lineStart = code[..<start.lowerBound].lastIndex(of: "\n").map(code.index(after:)) ?? code.startIndex
        let indent = code[lineStart...].prefix { $0 == " " }
        let end = try XCTUnwrap(code.range(of: "\n\(indent)}", range: start.upperBound..<code.endIndex), opening)
        return String(code[start.lowerBound..<end.upperBound])
    }

    /// Both switches belong to the whole app: one that is set from two places is one that
    /// gets stuck.
    func testOnlyTheCoordinatorTouchesTheScreen() throws {
        let app = ios.appendingPathComponent("Yap")
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path))
        var setters: [String] = []
        while let file = files.nextObject() as? String {
            guard file.hasSuffix(".swift") else { continue }
            let text = try code("Yap/\(file)")
            if text.contains("isIdleTimerDisabled") || text.contains("isProximityMonitoringEnabled") {
                setters.append(file)
            }
        }
        XCTAssertEqual(setters, ["Services/YapScreenAwakeCoordinator.swift"])

        let coordinator = try code("Yap/Services/YapScreenAwakeCoordinator.swift")
        XCTAssertTrue(coordinator.contains(".onDisappear { YapScreenAwakeCoordinator.shared.release(id) }"))
        for view in ["LiveMeetingView", "YapCameraCaptureView"] {
            XCTAssertTrue(try code("Yap/Views/\(view).swift").contains(".yapScreenAwake(.init("), view)
        }
    }

    /// A meeting played back needs the sensor whatever is being recorded, and takes nothing
    /// else with it.
    func testPlaybackSharesTheProximitySensor() throws {
        for decision in [YapScreenAwakeDecision.released, awake, dark] {
            for isRecording in [false, true] {
                for activity in [YapAppActivity.active, .background] {
                    func isOn(_ isPlaying: Bool) -> Bool {
                        YapScreenAwakePolicy.usesSensor(
                            decision: decision, isPlaybackAsking: isPlaying, isTapeWaiting: false,
                            isRecording: isRecording, appActivity: activity)
                    }
                    XCTAssertTrue(isOn(true))
                    XCTAssertEqual(isOn(false), decision.enableProximityDimming)
                }
            }
        }
        let player = try code("Yap/Services/YapMeetingAudio.swift")
        XCTAssertTrue(player.contains("setEnabled: { YapScreenAwakeCoordinator.shared.watchForEar($0) },"))
        let coordinator = try code("Yap/Services/YapScreenAwakeCoordinator.swift")
        // At once: the player asks whether the iPhone is at the ear right after.
        let watch = try block(in: coordinator, from: "func watchForEar(")
        XCTAssertTrue(watch.contains("isPlaybackAsking = isWatching"))
        XCTAssertTrue(watch.contains("refresh()"))
        XCTAssertTrue(try block(in: coordinator, from: "private func refresh() {").contains("isPlaybackAsking: isPlaybackAsking"))
    }

    func testTheCoordinatorIsInTheAppAlone() throws {
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        // Defined, and in one target's sources.
        XCTAssertEqual(project.components(separatedBy: "/* YapScreenAwakeCoordinator.swift in Sources */").count - 1, 2)
        for (target, phase) in [("Yap", "8682261519D15BD64A9E5D31"), ("YapKeyboard", "1354BA372DBE8B8AD46CFAE6"), ("YapLiveActivity", "4D1A37D2255DBA104C4B312C")] {
            let sources = try block(in: project, from: "\(phase) /* Sources */ = {")
            XCTAssertEqual(sources.contains("YapScreenAwakeCoordinator.swift"), target == "Yap", target)
        }
        for file in ["YapScreenAwakePolicy", "YapCameraResiliencePolicy"] {
            let imports = try code("YapCore/Sources/YapCore/\(file).swift")
                .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], file)
        }
    }

    func testTheCameraHearsWhatHappensToItAndComesBackAsItWas() throws {
        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        for name in ["wasInterruptedNotification", "interruptionEndedNotification", "runtimeErrorNotification"] {
            XCTAssertTrue(camera.contains("AVCaptureSession.\(name), object: session"), name)
        }
        // Every way back asks first whether the viewfinder is still there.
        for function in [
            "@objc private func sessionWasInterrupted(", "@objc private func sessionInterruptionEnded(",
            "@objc private func sessionFailed(", "private func bringBack(", "private func resume(",
            "private func prepareReturn(", "private func restoreSound("
        ] {
            XCTAssertTrue(try block(in: camera, from: function).contains("ifecycle.isCurrent(ticket)"), function)
        }
        let resume = try block(in: camera, from: "private func resume(")
        XCTAssertTrue(try block(in: camera, from: "private func prepareReturn(").contains("configure(position: wantedPosition)"))
        // Closed during a call, the session is told to stop although it is not running: iOS
        // would start it again after the call.
        let stop = try block(in: camera, from: "    func stop() {")
        XCTAssertTrue(stop.contains("session.stopRunning()"))
        XCTAssertFalse(stop.contains("isRunning"))
        let started = try XCTUnwrap(resume.range(of: "session.startRunning()"))
        let zoomed = try XCTUnwrap(resume.range(of: "setZoom(restored, on: device)"))
        XCTAssertLessThan(started.lowerBound, zoomed.lowerBound)
        // Every restart after a failure is counted.
        XCTAssertTrue(try block(in: camera, from: "private func retry(").contains("guard let attempt = retries.next("))
        XCTAssertTrue(camera.contains("device.observe(\\.systemPressureState)"))

        // The chip says why the camera is paused, and nothing about what is stored.
        let chip = try block(in: camera, from: "private var pauseChip: some View {")
        for stored in ["visual", "moment", "YapVisualThumbnail", "last"] {
            XCTAssertFalse(chip.contains(stored), stored)
        }

        // A clip the lock button ended is read again in the foreground before it is given up.
        let service = try code("Yap/Services/YapVisualCaptureService.swift")
        let waits = try XCTUnwrap(service.range(of: "while UIApplication.shared.applicationState != .active {"))
        let removed = try XCTUnwrap(service.range(of: "removeItem(at: clip.url)"))
        XCTAssertLessThan(waits.lowerBound, removed.lowerBound)

        let clips = try code("Yap/Services/YapClipRecorder.swift")
        XCTAssertTrue(clips.contains("YapCameraResiliencePolicy.keepsClip("))
        XCTAssertTrue(clips.contains("userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool"))
    }
}
