import CoreGraphics
import ImageIO
import XCTest
@testable import YapCore

/// What Yap's widgets are built on: the snapshot each one shows, what Privacy Lock takes
/// out of it, the buttons that work without opening Yap, the covers copied where the
/// widget extension can read them, and when a widget is drawn again.
///
/// The widgets themselves are compiled into the widget extension, where no test target
/// reaches. What they are handed is decided in YapCore and tested here as it is. What the
/// extension's shared files say and import is read from the source: the words exported
/// with a build may not name a product or feature of the platform's maker (ITMS-90626),
/// and the extension may not link a framework it has no memory for.
final class YapWidgetFoundationTests: XCTestCase {
    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000) // Friday 2027-01-15 08:00:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func makeStore() -> (store: YapSharedStore, defaults: UserDefaults, cleanUp: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapWidgetFoundationTests-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.yap.tests.widgets.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, defaults, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func setPrivacyLock(_ isOn: Bool, in store: YapSharedStore) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = isOn
        store.saveSettings(settings, explicitUnlock: !isOn)
    }

    private func words(_ count: Int) -> String {
        Array(repeating: "word", count: count).joined(separator: " ")
    }

    private func artworkID(_ number: Int) -> String {
        String(repeating: "0", count: 32 - String(number, radix: 16).count) + String(number, radix: 16)
    }

    /// Everything a snapshot holds, written out: what a leak would show up in.
    private func contents<T>(of value: T) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    private func turns() -> [YapTranscriptTurn] {
        [
            YapTranscriptTurn(
                speaker: "Sam", text: "Earlier we talked about the offsite agenda in some detail.",
                timestamp: now.addingTimeInterval(-14 * 60)
            ),
            YapTranscriptTurn(
                speaker: "Sam", text: "Let's review the Parakeet latency numbers next week.",
                timestamp: now.addingTimeInterval(-8 * 60)
            ),
            YapTranscriptTurn(
                speaker: "Maya", text: "I will follow up with design tomorrow about the icons.",
                timestamp: now.addingTimeInterval(-200), soundTags: [.actionItem]
            ),
            YapTranscriptTurn(
                speaker: "Sam", text: "Can you confirm the budget for the launch party?",
                timestamp: now.addingTimeInterval(-120), soundTags: [.question]
            ),
            YapTranscriptTurn(
                speaker: "Maya", text: "We decided to ship the keyboard update on Friday.",
                timestamp: now.addingTimeInterval(-60), source: .meeting, soundTags: [.decision]
            ),
        ]
    }

    private func whiteboard(
        id: UUID = UUID(),
        secondsAgo: TimeInterval = 30,
        kind: YapVisualMomentKind = .whiteboard,
        text: String? = "Launch plan\nShip Friday\nQA sign-off",
        caption: String? = nil,
        useAsDayCover: Bool = false,
        receipt: YapMediaReceipt? = nil,
        synced: Bool = false
    ) -> YapVisualMoment {
        YapVisualMoment(
            id: id,
            capturedAt: now.addingTimeInterval(-secondsAgo),
            kind: kind,
            caption: caption,
            ocrText: text,
            useAsDayCover: useAsDayCover,
            syncedToMacAt: synced ? now : nil,
            macReceipt: receipt,
            calendar: utc
        )
    }

    private func computer(
        _ name: String,
        primary: Bool = false,
        computeEnabled: Bool = true,
        speech: String? = "Parakeet TDT v3",
        polish: String? = "Gemma 4 E2B (MLX)"
    ) -> YapPairedMac {
        YapPairedMac(
            macName: name,
            pairedAt: now.addingTimeInterval(primary ? -2_000 : -1_000),
            lastSyncedAt: now.addingTimeInterval(-240),
            capabilities: YapMacComputeCapabilities(enabled: true, macName: name, asrModel: speech, llmModel: polish),
            isPrimarySync: primary,
            computeEnabled: computeEnabled
        )
    }

    private func noise(width: Int, height: Int) -> CGImage {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[index] = UInt8(truncatingIfNeeded: state >> 33)
            pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 41)
            pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 49)
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    // MARK: - Kinds, Links And Formats

    func testThereAreSevenWidgetKindsEachItsOwn() {
        XCTAssertEqual(YapWidgetKind.allKinds.count, 7)
        XCTAssertEqual(Set(YapWidgetKind.allKinds).count, 7)
        for kind in YapWidgetKind.allKinds {
            XCTAssertTrue(kind.hasPrefix("com.yap-dictate.ios.widget."), kind)
        }
        XCTAssertEqual(YapWidgetKind.launchpad, "com.yap-dictate.ios.widget.launchpad")
        XCTAssertEqual(YapWidgetKind.catchUp, "com.yap-dictate.ios.widget.catchup")
        XCTAssertEqual(YapWidgetKind.vibes, "com.yap-dictate.ios.widget.vibes")
        XCTAssertEqual(YapWidgetKind.dictation, "com.yap-dictate.ios.widget.dictation")
        XCTAssertEqual(YapWidgetKind.stats, "com.yap-dictate.ios.widget.stats")
        XCTAssertEqual(YapWidgetKind.visuals, "com.yap-dictate.ios.widget.visuals")
        XCTAssertEqual(YapWidgetKind.compute, "com.yap-dictate.ios.widget.compute")
        // No widget shares a kind with a control.
        let controls = [YapControlKind.dictate, YapControlKind.meeting, YapControlKind.camera]
        XCTAssertTrue(Set(controls).isDisjoint(with: YapWidgetKind.allKinds))
    }

    func testLinksOpenYapWhereTheWidgetPoints() {
        XCTAssertEqual(YapWidgetLink.liveSession.absoluteString, "yap://live-session")
        XCTAssertEqual(YapWidgetLink.quickDictate.absoluteString, "yap://quick-dictate")
        XCTAssertEqual(YapWidgetLink.camera.absoluteString, "yap://camera")
        XCTAssertEqual(YapWidgetLink.keyboard.absoluteString, "yap://keyboard")
        XCTAssertEqual(YapWidgetLink.markMoment.absoluteString, "yap://mark-moment")
        XCTAssertEqual(YapWidgetLink.compute.absoluteString, "yap://compute")
        XCTAssertEqual(YapWidgetLink.ambient.absoluteString, "yap://ambient")
        XCTAssertEqual(YapWidgetLink.catchUp(window: .fiveMinutes).absoluteString, "yap://catchup?window=5")
        XCTAssertEqual(YapWidgetLink.catchUp(window: .fifteenMinutes).absoluteString, "yap://catchup?window=15")
        XCTAssertEqual(YapWidgetLink.vibes(day: "2027-01-15").absoluteString, "yap://vibes?day=2027-01-15")
        XCTAssertEqual(YapWidgetLink.vibes(focus: .persona).absoluteString, "yap://vibes?focus=persona")
        XCTAssertEqual(YapWidgetLink.vibes(focus: .trends).absoluteString, "yap://vibes?focus=trends")
        // Anything that is not a day is not put into a link.
        XCTAssertEqual(YapWidgetLink.vibes(day: nil).absoluteString, "yap://vibes")
        XCTAssertEqual(YapWidgetLink.vibes(day: "2027-1-15&x=1").absoluteString, "yap://vibes")
        XCTAssertEqual(YapWidgetLink.history(id: nil).absoluteString, "yap://history")

        let id = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD")!
        XCTAssertEqual(YapWidgetLink.history(id: id).absoluteString, "yap://history?id=\(id.uuidString)")
        XCTAssertEqual(
            YapWidgetLink.visualNote(id: id).absoluteString, "yap://ambient?section=visuals&id=\(id.uuidString)"
        )
        XCTAssertEqual(YapWidgetLink.visualNote(id: nil).absoluteString, "yap://ambient?section=visuals")
    }

    func testNumbersAndTimesAreWrittenShort() {
        XCTAssertEqual(YapWidgetFormat.ago(now.addingTimeInterval(-20), now: now), "now")
        XCTAssertEqual(YapWidgetFormat.ago(now.addingTimeInterval(-4 * 60), now: now), "4m ago")
        XCTAssertEqual(YapWidgetFormat.ago(now.addingTimeInterval(-3 * 3_600), now: now), "3h ago")
        XCTAssertEqual(YapWidgetFormat.ago(now.addingTimeInterval(-2 * 86_400), now: now), "2d ago")
        XCTAssertEqual(YapWidgetFormat.ago(now.addingTimeInterval(60), now: now), "now")

        XCTAssertEqual(YapWidgetFormat.grouped(0), "0")
        XCTAssertEqual(YapWidgetFormat.grouped(940), "940")
        XCTAssertEqual(YapWidgetFormat.grouped(1_420), "1,420")
        XCTAssertEqual(YapWidgetFormat.grouped(1_234_567), "1,234,567")

        XCTAssertEqual(YapWidgetFormat.compact(940), "940")
        XCTAssertEqual(YapWidgetFormat.compact(1_000), "1k")
        XCTAssertEqual(YapWidgetFormat.compact(1_420), "1.4k")
        XCTAssertEqual(YapWidgetFormat.compact(12_800), "12k")
        XCTAssertEqual(YapWidgetFormat.compact(1_250_000), "1.2M")

        XCTAssertEqual(YapWidgetFormat.minutes(0.8), "48s")
        XCTAssertEqual(YapWidgetFormat.minutes(11.2), "11m")
        XCTAssertEqual(YapWidgetFormat.minutes(65), "1h 5m")
        XCTAssertEqual(YapWidgetFormat.minutes(120), "2h")

        XCTAssertEqual(YapWidgetFormat.count(1, "word"), "1 word")
        XCTAssertEqual(YapWidgetFormat.count(1_420, "word"), "1,420 words")

        XCTAssertEqual(YapWidgetFormat.clipped("  two\n lines  ", limit: 40), "two lines")
        let long = YapWidgetFormat.clipped(words(100), limit: 60)
        XCTAssertLessThanOrEqual(long.count, 60)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertFalse(long.contains("\n"))
    }

    // MARK: - Privacy Lock

    func testFlippingPrivacyLockReloadsEveryWidget() {
        let on = YapPrivacyLock.effects(wasEnabled: false, isEnabled: true)
        XCTAssertTrue(on.refreshesWidgets)
        let off = YapPrivacyLock.effects(wasEnabled: true, isEnabled: false)
        XCTAssertTrue(off.refreshesWidgets)
        XCTAssertFalse(YapPrivacyLock.effects(wasEnabled: true, isEnabled: true).refreshesWidgets)
        XCTAssertFalse(YapPrivacyLockEffects.none.refreshesWidgets)
    }

    func testTheStoreSaysWhetherPrivacyLockIsOn() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        setPrivacyLock(true, in: store)
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        setPrivacyLock(false, in: store)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
    }

    func testSettingsThatCannotBeReadCountAsLocked() throws {
        let key = "yap.shared.settings.v1"
        let garbage = Data("{ not json".utf8)
        /// The store after its two copies were made what is asked. `nil`: that copy is gone.
        func lockedWith(file: Data?, defaults copy: Any?, savedLock: Bool = false) throws -> Bool {
            let (store, defaults, cleanUp) = makeStore()
            defer { cleanUp() }
            setPrivacyLock(savedLock, in: store)
            let url = store.containerURL.appendingPathComponent("\(key).json")
            if let file { try file.write(to: url) } else { try FileManager.default.removeItem(at: url) }
            defaults.set(copy, forKey: key)
            XCTAssertEqual(store.loadSettings().privacyLockEnabled, store.loadPrivacyLockEnabled())
            return store.loadPrivacyLockEnabled()
        }
        XCTAssertTrue(try lockedWith(file: garbage, defaults: garbage))
        XCTAssertTrue(try lockedWith(file: garbage, defaults: nil))
        XCTAssertTrue(try lockedWith(file: nil, defaults: garbage))
        XCTAssertTrue(try lockedWith(file: garbage, defaults: "not even data"))
        XCTAssertTrue(try lockedWith(file: Data(), defaults: nil), "a file with nothing in it is not a new install")
        for isOn in [false, true] {
            var settings = YapSettings()
            settings.privacyLockEnabled = isOn
            let good = try JSONEncoder.yapStoreDates.encode(settings)
            // The copy in the defaults may be older than the lock: it does not speak for a
            // file that cannot be read.
            XCTAssertTrue(try lockedWith(file: garbage, defaults: good))
            // With no file, or a good one, what is saved is what counts.
            XCTAssertEqual(try lockedWith(file: nil, defaults: good), isOn)
            XCTAssertEqual(try lockedWith(file: good, defaults: garbage), isOn)
        }
        // A new install has neither, and is not locked.
        XCTAssertFalse(try lockedWith(file: nil, defaults: nil))
    }

    func testSettingsThatCannotBeReadAreUnlockedByTurningTheLockOff() throws {
        let (store, defaults, cleanUp) = makeStore()
        defer { cleanUp() }
        let url = store.containerURL.appendingPathComponent("yap.shared.settings.v1.json")
        try Data("x".utf8).write(to: url)
        defaults.set(Data("x".utf8), forKey: "yap.shared.settings.v1")
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        // A file that is there and cannot be opened is no different: here, a folder.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defaults.removeObject(forKey: "yap.shared.settings.v1")
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        try FileManager.default.removeItem(at: url)
        try Data("x".utf8).write(to: url)
        setPrivacyLock(false, in: store)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
    }

    // MARK: - What Was Pressed On A Widget

    func testInteractionStateIsKeptInItsOwnFileAndNowhereElse() throws {
        let (store, defaults, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(store.loadWidgetInteractionState(), YapWidgetInteractionState())

        let state = YapWidgetInteractionState(
            catchUpWindowOverride: .fifteenMinutes,
            statsWindowOverride: .month,
            copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.catchUpKey, copiedAt: now)
        )
        XCTAssertTrue(store.saveWidgetInteractionState(state))
        XCTAssertEqual(store.loadWidgetInteractionState(), state)

        XCTAssertEqual(YapWidgetInteractionState.storageKey, "yap.shared.widgetInteraction.v1")
        let file = store.containerURL.appendingPathComponent("yap.shared.widgetInteraction.v1.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(defaults.object(forKey: YapWidgetInteractionState.storageKey))

        // A file that cannot be read is a widget nobody has pressed.
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(store.loadWidgetInteractionState(), YapWidgetInteractionState())
    }

    func testAValueANewerBuildWroteCostsOnlyThatValue() throws {
        let json = #"{"catchUpWindowOverride": 45, "statsWindowOverride": "week", "somethingNew": true}"#
        let state = try JSONDecoder().decode(YapWidgetInteractionState.self, from: Data(json.utf8))
        XCTAssertNil(state.catchUpWindowOverride)
        XCTAssertEqual(state.statsWindowOverride, .week)
        XCTAssertNil(state.copyFeedback)
    }

    func testTheCopiedCheckmarkLastsThreeAndAHalfSeconds() throws {
        XCTAssertEqual(YapWidgetCopyFeedback.lifetime, 3.5)
        let pressed = now.addingTimeInterval(0.4)
        let feedback = YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.catchUpKey, copiedAt: pressed)
        XCTAssertTrue(feedback.isActive(now: pressed))
        XCTAssertTrue(feedback.isActive(now: pressed.addingTimeInterval(3.4)))
        XCTAssertFalse(feedback.isActive(now: pressed.addingTimeInterval(3.5)))
        XCTAssertFalse(feedback.isActive(now: pressed.addingTimeInterval(60)))
        // A press from the future is a clock that was changed.
        XCTAssertFalse(feedback.isActive(now: pressed.addingTimeInterval(-5)))
        XCTAssertEqual(feedback.expiresAt, pressed.addingTimeInterval(3.5))

        XCTAssertTrue(feedback.isActive(for: YapWidgetCopyFeedback.catchUpKey, now: pressed))
        XCTAssertFalse(feedback.isActive(for: YapWidgetCopyFeedback.dictationKey(UUID()), now: pressed))

        // The fraction of a second survives being written down.
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        store.noteWidgetCopy(targetKey: feedback.targetKey, now: pressed)
        let read = try XCTUnwrap(store.loadWidgetInteractionState().copyFeedback)
        XCTAssertEqual(read.copiedAt.timeIntervalSince1970, pressed.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(store.loadWidgetInteractionState().activeCopyFeedback(now: pressed), read)
        XCTAssertNil(store.loadWidgetInteractionState().activeCopyFeedback(now: pressed.addingTimeInterval(4)))
    }

    func testThePillsSetTheWindowAndStepTheRange() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(store.selectWidgetCatchUpWindow(minutes: 5), .fiveMinutes)
        XCTAssertEqual(store.loadWidgetInteractionState().catchUpWindowOverride, .fiveMinutes)
        // Seven minutes is not a window: nothing changes.
        XCTAssertNil(store.selectWidgetCatchUpWindow(minutes: 7))
        XCTAssertEqual(store.loadWidgetInteractionState().catchUpWindowOverride, .fiveMinutes)

        XCTAssertEqual(store.cycleWidgetStatsWindow(), .week)
        XCTAssertEqual(store.cycleWidgetStatsWindow(), .month)
        XCTAssertEqual(store.cycleWidgetStatsWindow(), .today)
        XCTAssertEqual(store.loadWidgetInteractionState().statsWindowOverride, .today)
        // One button does not undo another.
        XCTAssertEqual(store.loadWidgetInteractionState().catchUpWindowOverride, .fiveMinutes)

        XCTAssertEqual(YapWidgetStatsWindow.today.shortLabel, "Today")
        XCTAssertEqual(YapWidgetStatsWindow.week.shortLabel, "7D")
        XCTAssertEqual(YapWidgetStatsWindow.month.shortLabel, "30D")
        XCTAssertEqual(YapWidgetStatsWindow.allCases.map(\.days), [1, 7, 30])
    }

    // MARK: - What Is Running

    func testWhatIsRunningIsOneThingAtATime() {
        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertNil(Builder.activeMode(isDictating: false, isMeetingOn: false, isAmbientOn: false, isBridgeWarm: false))
        XCTAssertEqual(
            Builder.activeMode(isDictating: true, isMeetingOn: true, isAmbientOn: true, isBridgeWarm: true), .dictating
        )
        XCTAssertEqual(
            Builder.activeMode(isDictating: false, isMeetingOn: true, isAmbientOn: true, isBridgeWarm: true), .meeting
        )
        XCTAssertEqual(
            Builder.activeMode(isDictating: false, isMeetingOn: false, isAmbientOn: true, isBridgeWarm: true), .ambient
        )
        XCTAssertEqual(
            Builder.activeMode(isDictating: false, isMeetingOn: false, isAmbientOn: false, isBridgeWarm: true),
            .voiceBridge
        )
    }

    func testTheStoreSaysWhatIsRunning() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertNil(store.activeSessionMode(now: now))

        store.writeBridgeHeartbeat(now: now, warmUntil: now.addingTimeInterval(120))
        XCTAssertEqual(store.activeSessionMode(now: now), .voiceBridge)
        // A heartbeat that stopped is a bridge that is gone.
        XCTAssertNil(store.activeSessionMode(now: now.addingTimeInterval(30)))

        store.setMeetingActive(true, now: now)
        XCTAssertEqual(store.activeSessionMode(now: now), .meeting)
        store.setDictationActive(true, now: now)
        XCTAssertEqual(store.activeSessionMode(now: now), .dictating)
        store.setDictationActive(false, now: now)
        store.setMeetingActive(false, now: now)
        XCTAssertEqual(store.activeSessionMode(now: now), .voiceBridge)
    }

    func testAmbientListeningIsReadThroughItsControlsKind() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(YapSharedStore.ambientControlKind, "com.yap-dictate.ios.control.ambient")
        // What the store says about that kind is what the widgets go by, so a build that
        // does not keep the flag shows Ambient Listening as off and never as on by mistake.
        XCTAssertEqual(
            store.isAmbientListeningActiveForWidgets(now: now),
            store.isControlActive(YapSharedStore.ambientControlKind, now: now)
        )
        let changed = store.setControlActive(YapSharedStore.ambientControlKind, true, now: now)
        XCTAssertEqual(store.isAmbientListeningActiveForWidgets(now: now), changed)
        XCTAssertEqual(store.activeSessionMode(now: now), changed ? .ambient : nil)
    }

    // MARK: - Yap Launchpad

    func testLaunchpadShowsWhatIsRunningAndWhereVoiceGoes() {
        let studio = computer("Studio", primary: true)
        let idle = YapWidgetSnapshotBuilder.launchpad(
            isDictating: false, isMeetingOn: false, isAmbientOn: false, bridgeStatus: nil,
            computers: [studio], computePreference: YapComputePreference(), privacyLockEnabled: false, now: now
        )
        XCTAssertNil(idle.activeMode)
        XCTAssertFalse(idle.isCapturing)
        XCTAssertFalse(idle.canMarkMoment)
        XCTAssertEqual(idle.computerLabel, "Studio")
        XCTAssertEqual(idle.routeLabel, "Auto")
        XCTAssertEqual(idle.computeLine, "Studio · Auto")
        // Idle, nothing changes until Yap says so.
        XCTAssertEqual(idle.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: nil))

        let meeting = YapWidgetSnapshotBuilder.launchpad(
            isDictating: false, isMeetingOn: true, isAmbientOn: true, bridgeStatus: nil,
            computers: [], computePreference: YapComputePreference(), privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(meeting.activeMode, .meeting)
        XCTAssertTrue(meeting.isCapturing)
        XCTAssertTrue(meeting.canMarkMoment)
        XCTAssertNil(meeting.computerLabel)
        XCTAssertEqual(meeting.computeLine, "On-Device")

        let onDevice = YapWidgetSnapshotBuilder.launchpad(
            isDictating: true, isMeetingOn: false, isAmbientOn: false, bridgeStatus: nil,
            computers: [studio], computePreference: YapComputePreference(mode: .thisDeviceOnly),
            privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(onDevice.activeMode, .dictating)
        XCTAssertFalse(onDevice.canMarkMoment)
        XCTAssertEqual(onDevice.routeLabel, "On-Device")
    }

    func testLaunchpadKnowsWhenTheVoiceBridgeCools() {
        let warmUntil = now.addingTimeInterval(180)
        let warm = YapWidgetSnapshotBuilder.launchpad(
            isDictating: false, isMeetingOn: false, isAmbientOn: false,
            bridgeStatus: YapBridgeStatus(heartbeatAt: now, warmUntil: warmUntil),
            computers: [], computePreference: YapComputePreference(), privacyLockEnabled: false, now: now
        )
        XCTAssertTrue(warm.isBridgeWarm)
        XCTAssertEqual(warm.activeMode, .voiceBridge)
        XCTAssertEqual(warm.bridgeWarmUntil, warmUntil)
        XCTAssertEqual(warm.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: warmUntil))

        let stale = YapWidgetSnapshotBuilder.launchpad(
            isDictating: false, isMeetingOn: false, isAmbientOn: false,
            bridgeStatus: YapBridgeStatus(heartbeatAt: now.addingTimeInterval(-60), warmUntil: warmUntil),
            computers: [], computePreference: YapComputePreference(), privacyLockEnabled: false, now: now
        )
        XCTAssertFalse(stale.isBridgeWarm)
        XCTAssertNil(stale.bridgeWarmUntil)
        XCTAssertNil(stale.refreshPlan(now: now).reloadAfter)
    }

    func testLaunchpadNamesNoComputerWithPrivacyLockOn() {
        let locked = YapWidgetSnapshotBuilder.launchpad(
            isDictating: false, isMeetingOn: false, isAmbientOn: true, bridgeStatus: nil,
            computers: [computer("Mayank's Workstation", primary: true)],
            computePreference: YapComputePreference(), privacyLockEnabled: true, now: now
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.computerLabel, "Paired computer")
        XCTAssertEqual(locked.computeLine, "Paired computer · Auto")
        // Still a launchpad: what is running is not what the lock hides.
        XCTAssertEqual(locked.activeMode, .ambient)
        XCTAssertFalse(contents(of: locked).contains("Workstation"))
    }

    // MARK: - Quick Catch-Up

    func testCatchUpFollowsItsPillsUntilItIsPinned() {
        let pressed = YapWidgetInteractionState(catchUpWindowOverride: .fiveMinutes)
        let interactive = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), defaultWindow: .tenMinutes, interaction: pressed, privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(interactive.window, .fiveMinutes)
        XCTAssertTrue(interactive.isWindowInteractive)
        XCTAssertEqual(interactive.turnCount, 3)

        let untouched = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), defaultWindow: .tenMinutes, privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(untouched.window, .tenMinutes)
        XCTAssertEqual(untouched.turnCount, 4)

        let pinned = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .fifteenMinutes, defaultWindow: .tenMinutes, interaction: pressed,
            privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(pinned.window, .fifteenMinutes)
        XCTAssertFalse(pinned.isWindowInteractive)
        XCTAssertEqual(pinned.turnCount, 5)
    }

    func testCatchUpShowsAtMostFourBulletsWithTheirCounts() {
        let snapshot = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), visualMoments: [whiteboard()], configuredWindow: .fifteenMinutes,
            isLiveListening: true, privacyLockEnabled: false, now: now
        )
        XCTAssertFalse(snapshot.isPrivacyLocked)
        XCTAssertFalse(snapshot.isEmpty)
        XCTAssertTrue(snapshot.canCopy)
        XCTAssertTrue(snapshot.canMarkMoment)
        XCTAssertLessThanOrEqual(snapshot.bullets.count, YapCatchUpWidgetSnapshot.bulletLimit)
        // So few words are worth two quotes, and the photo has its own.
        XCTAssertEqual(snapshot.bullets.count, 3)
        XCTAssertEqual(snapshot.turnCount, 5)
        XCTAssertEqual(snapshot.speakerCount, 2)
        XCTAssertEqual(snapshot.visualNoteCount, 1)
        XCTAssertTrue(snapshot.headline.hasPrefix("Meeting · 5 turns across 2 speakers"), snapshot.headline)
        XCTAssertTrue(snapshot.headline.hasSuffix("1 whiteboard"), snapshot.headline)
        XCTAssertTrue(snapshot.timeSpan.hasPrefix("Last 15m"), snapshot.timeSpan)
        XCTAssertTrue(snapshot.bullets.contains("Decision (Maya): We decided to ship the keyboard update on Friday."))
        XCTAssertTrue(snapshot.bullets.contains { $0.hasPrefix("Whiteboard: Launch plan") })
    }

    func testCatchUpLeavesThePhotosOutWhenToldTo() {
        let without = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), visualMoments: [whiteboard()], configuredWindow: .fifteenMinutes,
            includeVisualNotes: false, privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(without.visualNoteCount, 0)
        XCTAssertFalse(without.bullets.contains { $0.hasPrefix("Whiteboard") })
        XCTAssertFalse(without.headline.contains("whiteboard"))

        // A photo alone is something to catch up on.
        let photoOnly = YapWidgetSnapshotBuilder.catchUp(
            turns: [], visualMoments: [whiteboard()], configuredWindow: .fiveMinutes,
            privacyLockEnabled: false, now: now
        )
        XCTAssertFalse(photoOnly.isEmpty)
        XCTAssertEqual(photoOnly.visualNoteCount, 1)
        XCTAssertEqual(photoOnly.turnCount, 0)
    }

    func testCatchUpTakesTheSpeakersNamesOffWhenToldTo() {
        // Enough said for more than two quotes.
        let story = YapTranscriptTurn(
            speaker: "Maya",
            text: "So I was telling them about the trip, and how we walked along the river for hours and hours without seeing anybody at all, only a few ducks and "
                + "an old man with a red bicycle who waved at us from the other side, and then it began to rain and we ran back to the car as fast as our legs would carry us.",
            timestamp: now.addingTimeInterval(-9.5 * 60)
        )
        let snapshot = YapWidgetSnapshotBuilder.catchUp(
            turns: [story] + turns(), visualMoments: [whiteboard()], configuredWindow: .tenMinutes,
            showSpeakers: false, privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(snapshot.speakerCount, 0)
        XCTAssertTrue(snapshot.bullets.contains("Decision: We decided to ship the keyboard update on Friday."))
        XCTAssertTrue(snapshot.bullets.contains("Open Q: Can you confirm the budget for the launch party?"))
        for bullet in snapshot.bullets {
            XCTAssertFalse(bullet.contains("Maya"), bullet)
            XCTAssertFalse(bullet.contains("Sam"), bullet)
        }
        // What a photo is stays said: "Whiteboard" is not somebody speaking.
        XCTAssertTrue(snapshot.bullets.contains { $0.hasPrefix("Whiteboard: ") })

        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertEqual(Builder.strippingSpeaker(from: "Sam: Hello there", speakers: ["Sam"]), "Hello there")
        XCTAssertEqual(Builder.strippingSpeaker(from: "Action (Sam Lee): Call", speakers: ["Sam", "Sam Lee"]), "Action: Call")
        XCTAssertEqual(Builder.strippingSpeaker(from: "Whiteboard: Plan", speakers: ["Sam"]), "Whiteboard: Plan")
        XCTAssertEqual(Builder.strippingSpeaker(from: "Samantha: Hi", speakers: ["Sam"]), "Samantha: Hi")
    }

    func testABulletSaysWhatItIsAbout() {
        let decision = YapWidgetBulletTag.parse("Decision (Maya): Ship Friday")
        XCTAssertEqual(decision.tag, .decision)
        XCTAssertEqual(decision.body, "Maya: Ship Friday")
        let stripped = YapWidgetBulletTag.parse("Open Q: Who owns QA?")
        XCTAssertEqual(stripped.tag, .openQuestion)
        XCTAssertEqual(stripped.body, "Who owns QA?")
        XCTAssertEqual(YapWidgetBulletTag.parse("Action (Sam): Call").tag, .action)
        XCTAssertEqual(YapWidgetBulletTag.parse("Whiteboard: Launch plan").tag, .whiteboard)
        XCTAssertEqual(YapWidgetBulletTag.parse("Slide: Q3 numbers").tag, .slide)
        let plain = YapWidgetBulletTag.parse("Maya: Decision time is near")
        XCTAssertNil(plain.tag)
        XCTAssertEqual(plain.body, "Maya: Decision time is near")
        for tag in YapWidgetBulletTag.allCases {
            XCTAssertFalse(tag.symbolName.isEmpty)
        }
    }

    func testCatchUpIsEmptyOfEverythingWithPrivacyLockOn() {
        let locked = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), visualMoments: [whiteboard(caption: "The secret roadmap")],
            configuredWindow: .fifteenMinutes,
            interaction: YapWidgetInteractionState(
                copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.catchUpKey, copiedAt: now)
            ),
            isLiveListening: true, privacyLockEnabled: true, now: now
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.bullets, [])
        XCTAssertEqual(locked.turnCount, 0)
        XCTAssertEqual(locked.speakerCount, 0)
        XCTAssertEqual(locked.visualNoteCount, 0)
        XCTAssertEqual(locked.headline, "Locked in Yap")
        XCTAssertEqual(locked.timeSpan, "")
        XCTAssertNil(locked.oldestEventExpiresAt)
        XCTAssertFalse(locked.canCopy)
        XCTAssertFalse(locked.isCopiedFeedbackActive)
        XCTAssertNil(locked.copyFeedbackExpiresAt)
        XCTAssertFalse(locked.isEmpty)

        let text = contents(of: locked)
        for word in ["ship", "budget", "Maya", "Sam", "Launch plan", "roadmap", "Parakeet"] {
            XCTAssertFalse(text.contains(word), word)
        }
    }

    func testTheStoreIsNotEvenReadForCatchUpWithPrivacyLockOn() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveTurns(turns())
        XCTAssertTrue(store.addVisualMoment(whiteboard(), jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        store.setMeetingActive(true, now: now)

        let open = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: now)
        XCTAssertEqual(open.turnCount, 5)
        XCTAssertEqual(open.visualNoteCount, 1)
        XCTAssertTrue(open.isLiveListening)
        XCTAssertNotNil(store.widgetCatchUpCopyText(minutes: 15, now: now))

        setPrivacyLock(true, in: store)
        let locked = YapWidgetSnapshotBuilder.catchUp(store: store, configuredWindow: .fifteenMinutes, now: now)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.bullets, [])
        XCTAssertEqual(locked.turnCount, 0)
        XCTAssertEqual(locked.visualNoteCount, 0)
        XCTAssertNil(store.widgetCatchUpCopyText(minutes: 15, now: now))
        XCTAssertFalse(contents(of: locked).contains("ship"))
    }

    func testCatchUpKnowsWhenItsOldestTurnLeavesTheWindow() {
        let snapshot = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .fiveMinutes, privacyLockEnabled: false, now: now
        )
        // The oldest of the three in the last five minutes was said 200 seconds ago.
        let expires = now.addingTimeInterval(-200 + 5 * 60 + 1)
        XCTAssertEqual(snapshot.oldestEventExpiresAt, expires)
        XCTAssertEqual(snapshot.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: expires))

        let before = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .fiveMinutes, privacyLockEnabled: false,
            now: expires.addingTimeInterval(-2)
        )
        XCTAssertEqual(before.turnCount, 3)
        let after = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .fiveMinutes, privacyLockEnabled: false, now: expires
        )
        XCTAssertEqual(after.turnCount, 2)

        // A photo counts as well, and with nothing left there is nothing to wait for.
        let photo = YapWidgetSnapshotBuilder.catchUp(
            turns: [], visualMoments: [whiteboard(secondsAgo: 100)], configuredWindow: .fiveMinutes,
            privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(photo.oldestEventExpiresAt, now.addingTimeInterval(-100 + 5 * 60 + 1))

        let quiet = YapWidgetSnapshotBuilder.catchUp(
            turns: [], configuredWindow: .fiveMinutes, privacyLockEnabled: false, now: now
        )
        XCTAssertTrue(quiet.isEmpty)
        XCTAssertFalse(quiet.canCopy)
        XCTAssertNil(quiet.oldestEventExpiresAt)
        XCTAssertEqual(quiet.headline, "Quiet last 5 min")
        XCTAssertEqual(
            quiet.refreshPlan(now: now),
            YapWidgetRefreshPlan(entryDates: [now], reloadAfter: now.addingTimeInterval(30 * 60))
        )
    }

    func testCatchUpShowsItsCheckmarkAndThenTakesItAway() {
        let copiedAt = now.addingTimeInterval(-1)
        let pressed = YapWidgetInteractionState(
            copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.catchUpKey, copiedAt: copiedAt)
        )
        let snapshot = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .tenMinutes, interaction: pressed, privacyLockEnabled: false, now: now
        )
        XCTAssertTrue(snapshot.isCopiedFeedbackActive)
        let gone = copiedAt.addingTimeInterval(3.5)
        XCTAssertEqual(snapshot.copyFeedbackExpiresAt, gone)
        XCTAssertEqual(snapshot.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now, gone], reloadAfter: gone))

        let later = YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .tenMinutes, interaction: pressed, privacyLockEnabled: false, now: gone
        )
        XCTAssertFalse(later.isCopiedFeedbackActive)
        XCTAssertNil(later.copyFeedbackExpiresAt)

        // Another widget's Copy button is not this one's.
        let other = YapWidgetInteractionState(
            copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.dictationKey(UUID()), copiedAt: copiedAt)
        )
        XCTAssertFalse(YapWidgetSnapshotBuilder.catchUp(
            turns: turns(), configuredWindow: .tenMinutes, interaction: other, privacyLockEnabled: false, now: now
        ).isCopiedFeedbackActive)

        // With nothing in the window there was nothing to copy.
        XCTAssertFalse(YapWidgetSnapshotBuilder.catchUp(
            turns: [], configuredWindow: .tenMinutes, interaction: pressed, privacyLockEnabled: false, now: now
        ).isCopiedFeedbackActive)
    }

    func testCopyingCatchUpGivesNothingWhenLockedOrQuiet() throws {
        typealias Builder = YapWidgetSnapshotBuilder
        let text = try XCTUnwrap(Builder.catchUpShareableText(
            turns: turns(), window: .tenMinutes, privacyLockEnabled: false, now: now
        ))
        XCTAssertTrue(text.hasPrefix("Yap Catch-Up (Last 10m)"), text)
        XCTAssertTrue(text.contains("ship the keyboard update"))
        XCTAssertNil(Builder.catchUpShareableText(turns: turns(), window: .tenMinutes, privacyLockEnabled: true, now: now))
        XCTAssertNil(Builder.catchUpShareableText(turns: [], window: .tenMinutes, privacyLockEnabled: false, now: now))

        // The button's own window is used, and failing that the pill, then the setting.
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveTurns(turns())
        store.selectWidgetCatchUpWindow(minutes: 5)
        let five = try XCTUnwrap(store.widgetCatchUpCopyText(now: now))
        XCTAssertTrue(five.hasPrefix("Yap Catch-Up (Last 5m)"), five)
        let fifteen = try XCTUnwrap(store.widgetCatchUpCopyText(minutes: 15, now: now))
        XCTAssertTrue(fifteen.hasPrefix("Yap Catch-Up (Last 15m)"), fifteen)
    }

    // MARK: - Today's Vibe

    private let dayArtwork = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let olderArtwork = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let personaArtwork = "cccccccccccccccccccccccccccccccc"

    private func macVibes() -> YapVibesSnapshot {
        let calm = YapVibesMoodShare(mood: "neutral", label: "Calm", count: 8, fraction: 0.8)
        let upbeat = YapVibesMoodShare(mood: "happy", label: "Upbeat", count: 2, fraction: 0.2)
        let sounds = ["Laughter", "Rain", "Typing", "Birds"].map {
            YapVibesSoundTag(label: $0, category: "ambient", count: 3)
        }
        let archetype = YapVibesArchetype(title: "Steady Strategist", summary: "Grounded, calm delivery.")
        func day(_ date: String, _ title: String, artwork: String?) -> YapVibesDay {
            YapVibesDay(
                date: date, title: title, caption: "You argued about the secret roadmap.",
                dominantMood: "neutral", dominantMoodLabel: "Calm", chillScore: 84,
                moods: [calm, upbeat], topSounds: sounds, speakingMinutes: 11, listeningMinutes: 28,
                turnCount: 40, dictationCount: 18, wordCount: 1_420, archetype: archetype,
                artworkId: artwork, artworkEtag: "v1"
            )
        }
        var week = YapVibesWindowSummary(days: 7)
        week.activeDays = 4
        week.chillScore = 80
        week.chillChange = 4
        week.dominantMood = "neutral"
        week.moods = [calm, upbeat]
        week.topSounds = sounds
        week.turnCount = 120
        week.wordCount = 5_000
        week.archetype = archetype
        return YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now),
            macName: "Mayank's Workstation",
            timeZone: "UTC",
            persona: YapVibesPersona(
                title: "The Night Editor", summary: "You do your best thinking out loud after dark.",
                caption: "Mostly about the secret roadmap.", artworkId: personaArtwork
            ),
            days: [
                day("2027-01-15", "Launch Day", artwork: dayArtwork),
                day("2027-01-14", "Quiet Thursday", artwork: olderArtwork),
                day("2027-01-13", "Midweek", artwork: nil),
                day("2027-01-10", "Sunday", artwork: nil),
            ],
            trends: YapVibesTrends(
                last7Days: week,
                daily: (0..<10).map { YapVibesDailyPoint(date: "2027-01-\(String(format: "%02d", 6 + $0))", chillScore: 70 + $0) }
            )
        )
    }

    private func mirrored(_ id: String) -> URL {
        URL(fileURLWithPath: "/widget-artwork/\(id).jpg")
    }

    func testTodaysVibeShowsTheLatestDayAndItsCover() {
        let snapshot = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc,
            mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertFalse(snapshot.isEmpty)
        XCTAssertFalse(snapshot.isPrivacyLocked)
        XCTAssertFalse(snapshot.showsLockedPlaceholder)
        XCTAssertEqual(snapshot.featuredTitle, "Launch Day")
        XCTAssertEqual(snapshot.featuredSubtitle, "You argued about the secret roadmap.")
        XCTAssertEqual(snapshot.dayLabel, "Today")
        XCTAssertEqual(snapshot.dayKey, "2027-01-15")
        XCTAssertEqual(snapshot.chillScore, 84)
        XCTAssertEqual(snapshot.chillChange7D, 4)
        XCTAssertEqual(snapshot.dominantMood, .neutral)
        XCTAssertEqual(snapshot.moodShares.map(\.mood), ["neutral", "happy"])
        XCTAssertEqual(snapshot.topSounds.map(\.label), ["Laughter", "Rain", "Typing"])
        XCTAssertEqual(snapshot.dailyChillPoints.count, 7)
        XCTAssertEqual(snapshot.dailyChillPoints.last?.date, "2027-01-15")
        XCTAssertEqual(snapshot.artworkFileURL, mirrored(dayArtwork))

        XCTAssertEqual(snapshot.recentDays.count, 3)
        XCTAssertEqual(snapshot.recentDays.map(\.label), ["Today", "Yesterday", "Jan 13"])
        XCTAssertEqual(snapshot.recentDays.map(\.title), ["Launch Day", "Quiet Thursday", "Midweek"])
        XCTAssertEqual(snapshot.recentDays.map(\.artworkFileURL), [mirrored(dayArtwork), mirrored(olderArtwork), nil])
        XCTAssertEqual(snapshot.recentDays.first?.chillScore, 84)
        XCTAssertEqual(snapshot.recentDays.first?.mood, .neutral)

        // Midnight is when "Today" stops being today.
        let midnight = Date(timeIntervalSince1970: 1_800_000_000 + 16 * 3_600)
        XCTAssertEqual(YapWidgetSnapshotBuilder.startOfTomorrow(after: now, calendar: utc), midnight)
        XCTAssertEqual(
            snapshot.refreshPlan(now: now, calendar: utc),
            YapWidgetRefreshPlan(entryDates: [now], reloadAfter: midnight)
        )
    }

    func testTodaysVibeNeverShowsACaptionWithPrivacyLockOn() {
        let locked = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], privacyLockEnabled: true, now: now, calendar: utc,
            mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertTrue(locked.isAmbientLocked)
        XCTAssertFalse(locked.isEmpty)
        // How the day felt stays; what was said about it does not, and the day goes by
        // its date and not by what the computer called it.
        XCTAssertEqual(locked.featuredTitle, "Friday, Jan 15")
        XCTAssertEqual(locked.featuredSubtitle, "Steady Strategist")
        XCTAssertEqual(locked.chillScore, 84)
        XCTAssertFalse(contents(of: locked).contains("roadmap"))
        XCTAssertFalse(contents(of: locked).contains("Launch Day"))
        // No cover either, private or not.
        XCTAssertNil(locked.artworkFileURL)
        XCTAssertEqual(locked.recentDays.map(\.artworkFileURL), [nil, nil, nil])

        let persona = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], style: .persona, privacyLockEnabled: true,
            now: now, calendar: utc
        )
        // The persona's name is written by a model: locked, it goes by its archetype.
        XCTAssertEqual(persona.featuredTitle, "Steady Strategist")
        XCTAssertNil(persona.featuredSubtitle)
        XCTAssertFalse(contents(of: persona).contains("Night Editor"))
        XCTAssertFalse(contents(of: persona).contains("roadmap"))
        XCTAssertFalse(contents(of: persona).contains("after dark"))
    }

    func testACoverPrivacyLockHidesIsNeverHandedToTodaysVibe() {
        var asked: [String] = []
        let locked = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [],
            privateCoverArtworkIDs: [dayArtwork],
            privateCoverDays: [YapPrivateCoverDay(
                dateKey: "2027-01-14", earliest: now.addingTimeInterval(-86_400), latest: now.addingTimeInterval(-86_400)
            )],
            privacyLockEnabled: true, now: now, calendar: utc,
            mirroredArtworkURL: { asked.append($0); return self.mirrored($0) }
        )
        // The cover made from a private photo, and the cover of a day one was sent for.
        XCTAssertNil(locked.artworkFileURL)
        XCTAssertEqual(locked.recentDays.map(\.artworkFileURL), [nil, nil, nil])
        XCTAssertEqual(asked, [])
        // The day keeps its colors.
        XCTAssertEqual(locked.palette, YapLocalVibesBuilder.palette(for: .neutral, seed: "2027-01-15"))

        // With the lock off such a cover is still not one the widgets have a copy of.
        asked = []
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], privateCoverArtworkIDs: [dayArtwork],
            privacyLockEnabled: false, now: now, calendar: utc,
            mirroredArtworkURL: { asked.append($0); return self.mirrored($0) }
        )
        XCTAssertNil(open.artworkFileURL)
        XCTAssertFalse(asked.contains(dayArtwork))
        XCTAssertEqual(open.recentDays.map(\.artworkFileURL), [nil, mirrored(olderArtwork), nil])
    }

    func testAPhotoChosenAsCoverIsTodaysVibeUnlessTheLockHidesIt() {
        let board = whiteboard(secondsAgo: 600, useAsDayCover: true)
        func local(_ filename: String) -> URL { URL(fileURLWithPath: "/visual-moments/\(filename)") }

        var asked: [String] = []
        let open = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: false, now: now, calendar: utc,
            localCoverURL: { asked.append($0); return local($0) },
            mirroredArtworkURL: { self.mirrored($0) }
        )
        // The photo on this device comes before the computer's copy of anything.
        XCTAssertEqual(open.artworkFileURL, local(board.imageFilename))
        XCTAssertEqual(asked.first, board.imageFilename)

        // A whiteboard has writing on it: locked, neither it nor the computer's cover shows.
        asked = []
        var mirrorAsked: [String] = []
        let locked = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], visualMoments: [board],
            privacyLockEnabled: true, now: now, calendar: utc,
            localCoverURL: { asked.append($0); return local($0) },
            mirroredArtworkURL: { mirrorAsked.append($0); return self.mirrored($0) }
        )
        XCTAssertNil(locked.artworkFileURL)
        XCTAssertEqual(asked, [])
        XCTAssertEqual(mirrorAsked, [])

        // A picture taken to be a cover has nothing to hide, and is the cover with the
        // lock off. Locked, Today's Vibe has no cover at all: not this one either.
        let picture = whiteboard(secondsAgo: 600, kind: .dayCover, text: nil, useAsDayCover: true)
        XCTAssertFalse(picture.isHiddenByPrivacyLock)
        let cover = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], visualMoments: [picture],
            privacyLockEnabled: false, now: now, calendar: utc, localCoverURL: { local($0) }
        )
        XCTAssertEqual(cover.artworkFileURL, local(picture.imageFilename))
        asked = []
        let lockedCover = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], visualMoments: [picture],
            privacyLockEnabled: true, now: now, calendar: utc,
            localCoverURL: { asked.append($0); return local($0) },
            mirroredArtworkURL: { asked.append($0); return self.mirrored($0) }
        )
        XCTAssertNil(lockedCover.artworkFileURL)
        XCTAssertEqual(lockedCover.recentDays.map(\.artworkFileURL), [nil, nil, nil])
        XCTAssertEqual(asked, [])
    }

    func testTodaysVibeCanBeSetToShowNoCoverThePersonaOrTheWeek() {
        let plain = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], showArtwork: false, privacyLockEnabled: false,
            now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertNil(plain.artworkFileURL)
        XCTAssertEqual(plain.recentDays.map(\.artworkFileURL), [nil, nil, nil])

        let persona = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], style: .persona, privacyLockEnabled: false,
            now: now, calendar: utc, mirroredArtworkURL: { self.mirrored($0) }
        )
        XCTAssertEqual(persona.featuredTitle, "The Night Editor")
        XCTAssertEqual(persona.featuredSubtitle, "Mostly about the secret roadmap.")
        XCTAssertEqual(persona.dayLabel, "Voice Persona")
        XCTAssertNil(persona.dayKey)
        XCTAssertEqual(persona.artworkFileURL, mirrored(personaArtwork))
        XCTAssertEqual(persona.chillScore, 80)

        let week = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], style: .weeklyMoods, privacyLockEnabled: false,
            now: now, calendar: utc
        )
        XCTAssertEqual(week.featuredTitle, "Steady Strategist")
        XCTAssertEqual(week.dayLabel, "Last 7 Days")
        XCTAssertEqual(week.chillScore, 80)
        XCTAssertEqual(week.dominantMood, .neutral)
        XCTAssertNil(week.artworkFileURL)

        let gallery = YapWidgetSnapshotBuilder.vibes(
            mac: macVibes(), turns: [], dictations: [], style: .recentGallery, privacyLockEnabled: false,
            now: now, calendar: utc
        )
        XCTAssertEqual(gallery.featuredTitle, "Launch Day")
        XCTAssertEqual(gallery.recentDays.count, YapVibesWidgetSnapshot.recentDayLimit)
    }

    func testTodaysVibeWithNothingInItIsEmptyAndLockedWhenTheLockIsOn() {
        for style in YapWidgetVibesStyle.allCases {
            let empty = YapWidgetSnapshotBuilder.vibes(
                mac: nil, turns: [], dictations: [], style: style, privacyLockEnabled: false, now: now, calendar: utc
            )
            XCTAssertTrue(empty.isEmpty, style.rawValue)
            XCTAssertFalse(empty.showsLockedPlaceholder, style.rawValue)
            XCTAssertEqual(empty.featuredTitle, "", style.rawValue)
            XCTAssertNil(empty.artworkFileURL, style.rawValue)

            let locked = YapWidgetSnapshotBuilder.vibes(
                mac: nil, turns: [], dictations: [], style: style, privacyLockEnabled: true, now: now, calendar: utc
            )
            XCTAssertTrue(locked.showsLockedPlaceholder, style.rawValue)
        }

        // A day that only this device knows about is a day all the same.
        let dictated = YapDictationItem(rawText: words(40), formattedText: words(40), createdAt: now.addingTimeInterval(-600))
        let own = YapWidgetSnapshotBuilder.vibes(
            mac: nil, turns: [], dictations: [dictated], privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertFalse(own.isEmpty)
        XCTAssertEqual(own.dayLabel, "Today")
        XCTAssertEqual(own.dayKey, "2027-01-15")
    }

    func testTheStoreHandsTodaysVibeOnlyCoversThatAreOnDisk() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveVibesSnapshot(macVibes())

        let missing = YapWidgetSnapshotBuilder.vibes(store: store, now: now, calendar: utc)
        XCTAssertEqual(missing.featuredTitle, "Launch Day")
        XCTAssertNil(missing.artworkFileURL)

        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 7, count: 64), id: dayArtwork))
        let present = YapWidgetSnapshotBuilder.vibes(store: store, now: now, calendar: utc)
        XCTAssertEqual(present.artworkFileURL, store.widgetArtworkURL(id: dayArtwork))

        // With the lock on, a cover with nothing private about it that is on disk is
        // not handed over either, for the day or for a tile.
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 9, count: 64), id: olderArtwork))
        XCTAssertEqual(store.privateCoverArtworkIDs(), [])
        let gallery = YapWidgetSnapshotBuilder.vibes(store: store, style: .recentGallery, now: now, calendar: utc)
        XCTAssertEqual(
            gallery.recentDays.map(\.artworkFileURL),
            [store.widgetArtworkURL(id: dayArtwork), store.widgetArtworkURL(id: olderArtwork), nil]
        )
        setPrivacyLock(true, in: store)
        for style in YapWidgetVibesStyle.allCases {
            let sealed = YapWidgetSnapshotBuilder.vibes(store: store, style: style, now: now, calendar: utc)
            XCTAssertTrue(sealed.isPrivacyLocked, style.rawValue)
            XCTAssertFalse(sealed.isEmpty, style.rawValue)
            XCTAssertNil(sealed.artworkFileURL, style.rawValue)
            XCTAssertEqual(sealed.recentDays.map(\.artworkFileURL), [nil, nil, nil], style.rawValue)
            XCTAssertFalse(contents(of: sealed).contains("widget-artwork"), style.rawValue)
            XCTAssertFalse(contents(of: sealed).contains(".jpg"), style.rawValue)
        }
        setPrivacyLock(false, in: store)

        // The cover was made from a whiteboard: it goes from the widgets, lock on or off.
        let receipt = YapMediaReceipt(artworkId: dayArtwork, dayCoverUpdated: true)
        let board = whiteboard(secondsAgo: 600, useAsDayCover: true, receipt: receipt, synced: true)
        XCTAssertTrue(store.addVisualMoment(board, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])

        setPrivacyLock(true, in: store)
        let locked = YapWidgetSnapshotBuilder.vibes(store: store, now: now, calendar: utc)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertNil(locked.artworkFileURL)
        XCTAssertFalse(contents(of: locked).contains("roadmap"))

        setPrivacyLock(false, in: store)
        let open = YapWidgetSnapshotBuilder.vibes(store: store, now: now, calendar: utc)
        // Unlocked, the photo itself is the cover: it is on this device already.
        XCTAssertEqual(open.artworkFileURL, store.visualMomentImageURL(for: board))
    }

    // MARK: - Recent Dictations

    private var madeHistory: [YapDictationItem]?

    /// Six dictations an hour apart, newest first. The same six every time it is asked for.
    private func history() -> [YapDictationItem] {
        if let madeHistory { return madeHistory }
        let sources: [YapDictationSource] = [.app, .keyboard, .mac, .actionButton, .app, .mac]
        let made = sources.enumerated().map { index, source in
            YapDictationItem(
                rawText: "raw \(index)",
                formattedText: index == 0 ? words(120) : "Dictation number \(index) about the secret roadmap.",
                createdAt: now.addingTimeInterval(TimeInterval(-index * 3_600 - 60)),
                source: source
            )
        }
        madeHistory = made
        return made
    }

    func testRecentDictationsShowsTheNewestFourClipped() throws {
        let snapshot = YapWidgetSnapshotBuilder.dictations(
            history: history().reversed(), privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertFalse(snapshot.isPrivacyLocked)
        XCTAssertFalse(snapshot.isEmpty)
        XCTAssertEqual(snapshot.items.count, YapDictationWidgetSnapshot.itemLimit)
        XCTAssertEqual(snapshot.items.map(\.id), history().prefix(4).map(\.id))
        XCTAssertEqual(snapshot.latest?.id, history()[0].id)

        let first = try XCTUnwrap(snapshot.items.first)
        XCTAssertEqual(first.wordCount, 120)
        XCTAssertLessThanOrEqual(first.preview.count, YapWidgetDictationRow.previewLimit)
        XCTAssertTrue(first.preview.hasSuffix("…"))
        XCTAssertEqual(snapshot.items[1].preview, "Dictation number 1 about the secret roadmap.")
        XCTAssertFalse(first.isCopied)
        XCTAssertNil(snapshot.copyFeedbackExpiresAt)

        // Six dictations, an hour apart, the first at 07:59: all today.
        XCTAssertEqual(snapshot.todayCount, 6)
        let lateAtNight = YapWidgetSnapshotBuilder.dictations(
            history: history(), privacyLockEnabled: false, now: now.addingTimeInterval(86_400), calendar: utc
        )
        XCTAssertEqual(lateAtNight.todayCount, 0)

        XCTAssertEqual(
            snapshot.refreshPlan(now: now),
            YapWidgetRefreshPlan(entryDates: [now], reloadAfter: now.addingTimeInterval(3_600))
        )
    }

    func testRecentDictationsFiltersByWhereTheyWereMade() {
        func ids(_ filter: YapWidgetDictationSourceFilter) -> [UUID] {
            YapWidgetSnapshotBuilder.dictations(
                history: history(), filter: filter, privacyLockEnabled: false, now: now, calendar: utc, limit: 10
            ).items.map(\.id)
        }
        let all = history()
        XCTAssertEqual(ids(.all), all.map(\.id))
        XCTAssertEqual(ids(.computer), [all[2].id, all[5].id])
        XCTAssertEqual(ids(.keyboard), [all[1].id])
        XCTAssertEqual(ids(.thisDevice), [all[0].id, all[1].id, all[3].id, all[4].id])
        XCTAssertEqual(
            YapWidgetSnapshotBuilder.dictations(
                history: all, filter: .computer, privacyLockEnabled: false, now: now, calendar: utc
            ).todayCount,
            2
        )

        // No row is drawn with a symbol or a label that names a product.
        let rows = YapWidgetSnapshotBuilder.dictations(
            history: all, privacyLockEnabled: false, now: now, calendar: utc, limit: 10
        ).items
        XCTAssertEqual(rows.map(\.sourceSymbol), ["mic", "keyboard", "desktopcomputer", "mic.badge.plus", "mic", "desktopcomputer"])
        XCTAssertEqual(rows.map(\.sourceLabel), ["Yap", "Keyboard", "Computer", "Quick Dictate", "Yap", "Computer"])
    }

    func testRecentDictationsMarksTheRowThatWasCopied() {
        let copied = history()[1].id
        let copiedAt = now.addingTimeInterval(-2)
        let pressed = YapWidgetInteractionState(
            copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.dictationKey(copied), copiedAt: copiedAt)
        )
        let snapshot = YapWidgetSnapshotBuilder.dictations(
            history: history(), interaction: pressed, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(snapshot.items.map(\.isCopied), [false, true, false, false])
        let gone = copiedAt.addingTimeInterval(3.5)
        XCTAssertEqual(snapshot.copyFeedbackExpiresAt, gone)
        XCTAssertEqual(snapshot.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now, gone], reloadAfter: gone))

        let later = YapWidgetSnapshotBuilder.dictations(
            history: history(), interaction: pressed, privacyLockEnabled: false, now: gone, calendar: utc
        )
        XCTAssertEqual(later.items.map(\.isCopied), [false, false, false, false])
        XCTAssertNil(later.copyFeedbackExpiresAt)

        // A row that is not on the widget does not keep the widget waiting.
        let filtered = YapWidgetSnapshotBuilder.dictations(
            history: history(), filter: .computer, interaction: pressed, privacyLockEnabled: false,
            now: now, calendar: utc
        )
        XCTAssertNil(filtered.copyFeedbackExpiresAt)
    }

    func testRecentDictationsHoldsNoWordsWhenPreviewsAreOffOrPrivacyLockIsOn() {
        let hidden = YapWidgetSnapshotBuilder.dictations(
            history: history(), showPreview: false, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(hidden.items.map(\.preview), ["", "", "", ""])
        XCTAssertEqual(hidden.items.first?.wordCount, 120)
        XCTAssertFalse(contents(of: hidden).contains("roadmap"))

        let locked = YapWidgetSnapshotBuilder.dictations(
            history: history(),
            interaction: YapWidgetInteractionState(
                copyFeedback: YapWidgetCopyFeedback(targetKey: YapWidgetCopyFeedback.dictationKey(history()[0].id), copiedAt: now)
            ),
            privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.items, [])
        XCTAssertEqual(locked.todayCount, 0)
        XCTAssertNil(locked.copyFeedbackExpiresAt)
        XCTAssertNil(locked.latest)
        XCTAssertFalse(locked.isEmpty)
        XCTAssertFalse(contents(of: locked).contains("roadmap"))
    }

    func testCopyingADictationGivesNothingWithPrivacyLockOn() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        // Whole seconds: the store writes dates as ISO 8601.
        let item = YapDictationItem(
            rawText: "send the roadmap", formattedText: "  Send the roadmap.  ", createdAt: now.addingTimeInterval(-60)
        )
        store.saveHistory([item])

        XCTAssertEqual(store.widgetDictationCopyText(id: item.id), "Send the roadmap.")
        XCTAssertNil(store.widgetDictationCopyText(id: UUID()))
        XCTAssertEqual(YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc).items.count, 1)

        setPrivacyLock(true, in: store)
        XCTAssertNil(store.widgetDictationCopyText(id: item.id))
        let locked = YapWidgetSnapshotBuilder.dictations(store: store, now: now, calendar: utc)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.items, [])

        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertNil(Builder.dictationCopyText(history: [item], id: item.id, privacyLockEnabled: true))
        let rawOnly = YapDictationItem(rawText: "only raw", formattedText: "  ")
        XCTAssertEqual(Builder.dictationCopyText(history: [rawOnly], id: rawOnly.id, privacyLockEnabled: false), "only raw")
    }

    // MARK: - Voice Rhythm

    private func dictation(_ wordCount: Int, daysAgo: Int) -> YapDictationItem {
        YapDictationItem(
            rawText: words(wordCount), formattedText: words(wordCount),
            createdAt: now.addingTimeInterval(TimeInterval(-daysAgo * 86_400) - 600)
        )
    }

    func testAStreakIsCountedBackFromTodayOrFromYesterday() {
        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertEqual(Builder.activeStreak([]), 0)
        XCTAssertEqual(Builder.activeStreak([true]), 1)
        XCTAssertEqual(Builder.activeStreak([true, true, true]), 3)
        // Nothing yet today: yesterday's streak still stands.
        XCTAssertEqual(Builder.activeStreak([true, true, false]), 2)
        XCTAssertEqual(Builder.activeStreak([false, true, false]), 1)
        // A missed day ends it.
        XCTAssertEqual(Builder.activeStreak([true, true, false, true]), 1)
        XCTAssertEqual(Builder.activeStreak([true, false, false]), 0)
        XCTAssertEqual(Builder.activeStreak([false, false]), 0)
        XCTAssertEqual(Builder.activeStreak([false]), 0)
    }

    func testTheWordGoalIsMeasuredAgainstTodayAndNeverOverOne() {
        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertEqual(Builder.goalProgress(words: 0, goal: 1_000), 0)
        XCTAssertEqual(Builder.goalProgress(words: 250, goal: 1_000), 0.25)
        XCTAssertEqual(Builder.goalProgress(words: 1_420, goal: 1_000), 1)
        XCTAssertEqual(Builder.goalProgress(words: 500, goal: 0), 0)
        XCTAssertEqual(Builder.goalProgress(words: 500, goal: -5), 0)
    }

    func testVoiceRhythmCountsWordsDaysAndAStreak() throws {
        // Today, yesterday and the day before; a gap; then one more.
        let dictations = [dictation(300, daysAgo: 0), dictation(100, daysAgo: 1), dictation(50, daysAgo: 2),
                          dictation(60, daysAgo: 2), dictation(900, daysAgo: 4)]
        let today = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: dictations, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(today.range, .today)
        XCTAssertTrue(today.isRangeInteractive)
        XCTAssertEqual(today.wordCount, 300)
        XCTAssertEqual(today.dictationCount, 1)
        XCTAssertEqual(today.todayWordCount, 300)
        XCTAssertEqual(today.speakingMinutes, 2, accuracy: 0.01)
        XCTAssertEqual(today.activeStreakDays, 3)
        XCTAssertEqual(today.dailyGoalWords, 1_000)
        XCTAssertEqual(today.goalProgress, 0.3, accuracy: 0.0001)
        XCTAssertEqual(today.goalPercent, 30)

        XCTAssertEqual(today.last7DayBars.count, 7)
        XCTAssertEqual(today.last7DayBars.map(\.value), [0, 0, 900, 0, 110, 100, 300])
        XCTAssertEqual(today.last7DayBars.map(\.dayLetter), ["S", "S", "M", "T", "W", "T", "F"])
        XCTAssertEqual(today.last7DayBars.map(\.isToday), [false, false, false, false, false, false, true])
        XCTAssertEqual(today.last7DayBars.last?.date, "2027-01-15")
        XCTAssertEqual(today.last7DayBars[2].normalizedHeight, 1)
        XCTAssertEqual(try XCTUnwrap(today.last7DayBars.last).normalizedHeight, 300.0 / 900.0, accuracy: 0.0001)

        XCTAssertEqual(today.last30DayActivity.count, 30)
        XCTAssertEqual(today.last30DayActivity.filter { $0 > 0 }.count, 4)
        XCTAssertEqual(today.last30DayActivity[25], 1)
        XCTAssertEqual(today.last30DayActivity[29], 300.0 / 900.0, accuracy: 0.0001)
        XCTAssertEqual(today.last30DayActivity[26], 0)
        for value in today.last30DayActivity {
            XCTAssertTrue((0...1).contains(value))
        }

        let week = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: dictations, configuredRange: .week,
            interaction: YapWidgetInteractionState(statsWindowOverride: .month),
            dailyGoalWords: 500, privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(week.range, .week)
        XCTAssertFalse(week.isRangeInteractive)
        XCTAssertEqual(week.wordCount, 1_410)
        XCTAssertEqual(week.dictationCount, 5)
        // The goal is today's, whatever range is shown.
        XCTAssertEqual(week.todayWordCount, 300)
        XCTAssertEqual(week.goalProgress, 0.6, accuracy: 0.0001)
        XCTAssertEqual(week.dailyGoalWords, 500)

        let pressed = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: dictations,
            interaction: YapWidgetInteractionState(statsWindowOverride: .month),
            privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(pressed.range, .month)
        XCTAssertTrue(pressed.isRangeInteractive)
        XCTAssertEqual(pressed.wordCount, 1_410)

        let midnight = Date(timeIntervalSince1970: 1_800_000_000 + 16 * 3_600)
        XCTAssertEqual(today.refreshPlan(now: now, calendar: utc), YapWidgetRefreshPlan(entryDates: [now], reloadAfter: midnight))
    }

    func testAStreakSurvivesAMorningWithNothingInIt() {
        let quietToday = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: [dictation(100, daysAgo: 1), dictation(80, daysAgo: 2)],
            privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(quietToday.wordCount, 0)
        XCTAssertEqual(quietToday.goalProgress, 0)
        XCTAssertEqual(quietToday.activeStreakDays, 2)
        XCTAssertEqual(quietToday.last7DayBars.last?.value, 0)

        let nothing = YapWidgetSnapshotBuilder.stats(
            mac: nil, turns: [], dictations: [], privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(nothing.activeStreakDays, 0)
        XCTAssertEqual(nothing.last30DayActivity, Array(repeating: 0, count: 30))
        XCTAssertEqual(nothing.last7DayBars.map(\.normalizedHeight), Array(repeating: 0, count: 7))
    }

    func testVoiceRhythmCountsTheComputersDaysWithoutCountingTwice() {
        // The computer has today and yesterday. What was dictated here before its snapshot
        // is already in its numbers; what was dictated after it is added.
        var mac = macVibes()
        mac.generatedAt = YapVibesDates.iso(now.addingTimeInterval(-300))
        let before = dictation(500, daysAgo: 0) // 10 minutes ago: counted by the computer.
        let after = YapDictationItem(rawText: words(80), formattedText: words(80), createdAt: now.addingTimeInterval(-60))
        let snapshot = YapWidgetSnapshotBuilder.stats(
            mac: mac, turns: [], dictations: [before, after], privacyLockEnabled: false, now: now, calendar: utc
        )
        XCTAssertEqual(snapshot.wordCount, 1_420 + 80)
        XCTAssertEqual(snapshot.dictationCount, 18 + 1)
        XCTAssertEqual(snapshot.chillScore, 84)
        XCTAssertEqual(snapshot.listeningMinutes, 28)
        XCTAssertEqual(snapshot.goalProgress, 1)
        XCTAssertEqual(snapshot.goalPercent, 150)
        // Jan 15, 14 and 13 have something in them; the 12th does not.
        XCTAssertEqual(snapshot.activeStreakDays, 3)
        XCTAssertEqual(snapshot.topSounds.map(\.label), ["Laughter", "Rain", "Typing"])
    }

    func testVoiceRhythmCountsNothingWithPrivacyLockOn() {
        let locked = YapWidgetSnapshotBuilder.stats(
            mac: macVibes(), turns: turns(), dictations: [dictation(300, daysAgo: 0), dictation(100, daysAgo: 1)],
            interaction: YapWidgetInteractionState(statsWindowOverride: .week),
            dailyGoalWords: 2_500, privacyLockEnabled: true, now: now, calendar: utc
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.range, .week)
        XCTAssertEqual(locked.wordCount, 0)
        XCTAssertEqual(locked.dictationCount, 0)
        XCTAssertEqual(locked.speakingMinutes, 0)
        XCTAssertEqual(locked.listeningMinutes, 0)
        XCTAssertEqual(locked.todayWordCount, 0)
        XCTAssertEqual(locked.activeStreakDays, 0)
        XCTAssertNil(locked.chillScore)
        XCTAssertEqual(locked.goalProgress, 0)
        XCTAssertEqual(locked.last7DayBars, [])
        XCTAssertEqual(locked.last30DayActivity, [])
        XCTAssertEqual(locked.topSounds, [])
        // The goal is the widget's own setting, not something that was said.
        XCTAssertEqual(locked.dailyGoalWords, 2_500)

        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        store.saveHistory([dictation(300, daysAgo: 0)])
        XCTAssertEqual(YapWidgetSnapshotBuilder.stats(store: store, now: now, calendar: utc).wordCount, 300)
        setPrivacyLock(true, in: store)
        let fromStore = YapWidgetSnapshotBuilder.stats(store: store, now: now, calendar: utc)
        XCTAssertTrue(fromStore.isPrivacyLocked)
        XCTAssertEqual(fromStore.wordCount, 0)
        XCTAssertEqual(fromStore.activeStreakDays, 0)
    }

    // MARK: - Visual Notes

    private func photos() -> [YapVisualMoment] {
        [
            whiteboard(secondsAgo: 4_000, kind: .slide, text: "Q3 numbers\nRevenue up", synced: true),
            whiteboard(secondsAgo: 3_000, kind: .ambientPhoto, text: nil, caption: "The view from the office"),
            whiteboard(secondsAgo: 2_000, kind: .whiteboard, text: nil, caption: "Roadmap sketch from the secret offsite"),
            whiteboard(secondsAgo: 1_000, kind: .slide, text: "• Agenda\n1. Budget\n2. Hiring\n3. Launch"),
            whiteboard(secondsAgo: 100, kind: .whiteboard, text: String(repeating: "Long line of secret text ", count: 20)),
        ]
    }

    func testVisualNotesShowsTheNewestThreeWithWhatWasReadInThem() throws {
        let all = photos()
        let snapshot = YapWidgetSnapshotBuilder.visualNotes(
            moments: all, privacyLockEnabled: false,
            imageURL: { URL(fileURLWithPath: "/visual-moments/\($0.imageFilename)") }
        )
        XCTAssertFalse(snapshot.isPrivacyLocked)
        XCTAssertFalse(snapshot.isEmpty)
        // Whiteboards and slides, newest first; the photo of the view is not one.
        XCTAssertEqual(snapshot.moments.map(\.id), [all[4].id, all[3].id, all[2].id])
        XCTAssertEqual(snapshot.totalCount, 4)
        XCTAssertEqual(snapshot.latest?.id, all[4].id)
        XCTAssertEqual(snapshot.moments.map(\.kind), [.whiteboard, .slide, .whiteboard])
        XCTAssertEqual(snapshot.moments.first?.imageURL?.lastPathComponent, all[4].imageFilename)

        let long = try XCTUnwrap(snapshot.moments[0].ocrPreview)
        XCTAssertLessThanOrEqual(long.count, YapVisualNotesWidgetSnapshot.previewLimit)
        XCTAssertTrue(long.hasSuffix("…"))
        // Two lines, with their bullets and numbers taken off.
        XCTAssertEqual(snapshot.moments[1].ocrPreview, "Agenda · Budget")
        // Nothing was read in it: what was said about it stands in.
        XCTAssertEqual(snapshot.moments[2].ocrPreview, "Roadmap sketch from the secret offsite")
        XCTAssertEqual(snapshot.moments.map(\.isSynced), [false, false, false])

        XCTAssertEqual(
            snapshot.refreshPlan(now: now),
            YapWidgetRefreshPlan(entryDates: [now], reloadAfter: now.addingTimeInterval(2 * 3_600))
        )
    }

    func testVisualNotesFiltersByKindAndCanLeaveTheTextOut() {
        let all = photos()
        func ids(_ filter: YapWidgetVisualKindFilter) -> [UUID] {
            YapWidgetSnapshotBuilder.visualNotes(moments: all, filter: filter, privacyLockEnabled: false, limit: 10)
                .moments.map(\.id)
        }
        XCTAssertEqual(ids(.all), all.reversed().map(\.id))
        XCTAssertEqual(ids(.whiteboards), [all[4].id, all[2].id])
        XCTAssertEqual(ids(.slides), [all[3].id, all[0].id])
        XCTAssertEqual(ids(.whiteboardsAndSlides), [all[4].id, all[3].id, all[2].id, all[0].id])

        let slides = YapWidgetSnapshotBuilder.visualNotes(moments: all, filter: .slides, privacyLockEnabled: false)
        XCTAssertEqual(slides.totalCount, 2)
        XCTAssertEqual(slides.moments.map(\.isSynced), [false, true])

        let noText = YapWidgetSnapshotBuilder.visualNotes(
            moments: all, filter: .all, showRecognizedText: false, privacyLockEnabled: false
        )
        XCTAssertEqual(noText.moments.map(\.ocrPreview), [nil, nil, nil])
        XCTAssertFalse(contents(of: noText).contains("secret"))

        let none = YapWidgetSnapshotBuilder.visualNotes(moments: [], privacyLockEnabled: false)
        XCTAssertTrue(none.isEmpty)
        XCTAssertNil(none.latest)
    }

    func testVisualNotesHoldsNoPhotoAndNoTextWithPrivacyLockOn() {
        var asked = 0
        let locked = YapWidgetSnapshotBuilder.visualNotes(
            moments: photos(), filter: .all, privacyLockEnabled: true,
            imageURL: { _ in asked += 1; return URL(fileURLWithPath: "/never") }
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.moments, [])
        XCTAssertEqual(locked.totalCount, 0)
        XCTAssertFalse(locked.isEmpty)
        // Not one photo's file was even asked for.
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(contents(of: locked).contains("secret"))

        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        let board = whiteboard()
        XCTAssertTrue(store.addVisualMoment(board, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        let open = YapWidgetSnapshotBuilder.visualNotes(store: store)
        XCTAssertEqual(open.moments.map(\.id), [board.id])
        XCTAssertEqual(open.moments.first?.imageURL, store.visualMomentImageURL(for: board))
        XCTAssertEqual(open.moments.first?.ocrPreview, "Launch plan · Ship Friday")

        setPrivacyLock(true, in: store)
        let fromStore = YapWidgetSnapshotBuilder.visualNotes(store: store)
        XCTAssertTrue(fromStore.isPrivacyLocked)
        XCTAssertEqual(fromStore.moments, [])
        XCTAssertEqual(fromStore.totalCount, 0)
    }

    // MARK: - Compute & Sync

    func testComputeAndSyncShowsThePairedComputersAndTheRoute() {
        let studio = computer("Mayank's Workstation", primary: true)
        let laptop = computer("Travel Laptop", speech: "Parakeet TDT v3", polish: nil)
        let third = computer("Third One")
        let synced = now.addingTimeInterval(-240)

        let snapshot = YapWidgetSnapshotBuilder.compute(
            computers: [laptop, studio, third], lastSyncedAt: synced, computePreference: YapComputePreference(),
            speechEngine: .parakeetLocal, modelTier: .smart, bridgeStatus: nil, privacyLockEnabled: false, now: now
        )
        XCTAssertTrue(snapshot.isPaired)
        XCTAssertEqual(snapshot.pairedCount, 3)
        XCTAssertEqual(snapshot.primaryComputerName, "Mayank's Workstation")
        XCTAssertEqual(snapshot.lastSyncedAt, synced)
        XCTAssertTrue(snapshot.isRecentlySynced(now: now))
        XCTAssertFalse(snapshot.isRecentlySynced(now: now.addingTimeInterval(3_600)))
        XCTAssertEqual(snapshot.computeMode, .automatic)
        XCTAssertTrue(snapshot.usesComputer)
        XCTAssertEqual(snapshot.routeLabel, "Auto")
        XCTAssertEqual(snapshot.routeTitle, "Automatic")
        XCTAssertTrue(snapshot.canToggleComputeRoute)
        XCTAssertEqual(snapshot.deviceTierName, "Smart")
        // The primary first, and no more than two.
        XCTAssertEqual(snapshot.computers.map(\.name), ["Mayank's Workstation", "Travel Laptop"])
        XCTAssertEqual(snapshot.computers.map(\.isPrimary), [true, false])
        XCTAssertEqual(snapshot.computers.map(\.modelSummary), ["Parakeet TDT v3 · Gemma 4 E2B", "Parakeet TDT v3"])
        // Voice goes to the computer first in line, which was paired first.
        XCTAssertEqual(snapshot.activeModelSummary, "Parakeet TDT v3 · Gemma 4 E2B")

        let onDevice = YapWidgetSnapshotBuilder.compute(
            computers: [studio], computePreference: YapComputePreference(mode: .thisDeviceOnly),
            speechEngine: .parakeetLocal, modelTier: .smart, bridgeStatus: nil, privacyLockEnabled: false, now: now
        )
        XCTAssertFalse(onDevice.usesComputer)
        XCTAssertEqual(onDevice.routeLabel, "On-Device")
        XCTAssertEqual(onDevice.routeTitle, "This Device Only")
        XCTAssertEqual(onDevice.activeModelSummary, "Parakeet ANE")
        XCTAssertTrue(onDevice.canToggleComputeRoute)
        // The computer's own time, when the sync as a whole has none.
        XCTAssertEqual(onDevice.lastSyncedAt, studio.lastSyncedAt)

        let chosen = YapWidgetSnapshotBuilder.compute(
            computers: [studio, laptop], computePreference: YapComputePreference(mode: .specificMac(laptop.id)),
            speechEngine: .parakeetLocal, modelTier: .smart, bridgeStatus: nil, privacyLockEnabled: false, now: now
        )
        XCTAssertEqual(chosen.routeLabel, "Travel Laptop")
        XCTAssertEqual(chosen.activeModelSummary, "Parakeet TDT v3")

        let unpaired = YapWidgetSnapshotBuilder.compute(
            computers: [], lastSyncedAt: synced, computePreference: YapComputePreference(),
            speechEngine: .appleOnDevice, modelTier: .core, bridgeStatus: nil, privacyLockEnabled: false, now: now
        )
        XCTAssertFalse(unpaired.isPaired)
        XCTAssertEqual(unpaired.pairedCount, 0)
        XCTAssertNil(unpaired.primaryComputerName)
        XCTAssertNil(unpaired.lastSyncedAt)
        XCTAssertFalse(unpaired.usesComputer)
        XCTAssertFalse(unpaired.canToggleComputeRoute)
        XCTAssertEqual(unpaired.routeLabel, "On-Device")
        XCTAssertEqual(unpaired.activeModelSummary, "On-device speech")
        XCTAssertEqual(unpaired.deviceTierName, "Core")
        XCTAssertEqual(unpaired.computers, [])
    }

    func testComputeAndSyncNamesNoComputerAndNoModelWithPrivacyLockOn() {
        let studio = computer("Mayank's Workstation", primary: true)
        let laptop = computer("Travel Laptop")
        let locked = YapWidgetSnapshotBuilder.compute(
            computers: [studio, laptop], lastSyncedAt: now, computePreference: YapComputePreference(mode: .specificMac(laptop.id)),
            speechEngine: .parakeetLocal, modelTier: .smart, bridgeStatus: nil, privacyLockEnabled: true, now: now
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.primaryComputerName, "2 computers")
        XCTAssertEqual(locked.computers.map(\.name), ["Computer 1", "Computer 2"])
        XCTAssertEqual(locked.computers.map(\.modelSummary), ["Protected", "Protected"])
        XCTAssertEqual(locked.activeModelSummary, "Protected")
        XCTAssertEqual(locked.routeLabel, "Paired computer")
        // The route can still be switched.
        XCTAssertTrue(locked.canToggleComputeRoute)
        XCTAssertEqual(locked.pairedCount, 2)
        let text = contents(of: locked)
        for word in ["Workstation", "Laptop", "Gemma", "Parakeet"] {
            XCTAssertFalse(text.contains(word), word)
        }

        let one = YapWidgetSnapshotBuilder.compute(
            computers: [studio], computePreference: YapComputePreference(mode: .thisDeviceOnly),
            speechEngine: .parakeetLocal, modelTier: .smart, bridgeStatus: nil, privacyLockEnabled: true, now: now
        )
        XCTAssertEqual(one.primaryComputerName, "Paired computer")
        XCTAssertEqual(one.computers.map(\.name), ["Paired computer"])
        XCTAssertEqual(one.activeModelSummary, "Local engine")
        XCTAssertFalse(contents(of: one).contains("Parakeet"))
    }

    func testComputeAndSyncKnowsWhenTheVoiceBridgeCools() {
        let warmUntil = now.addingTimeInterval(90)
        let warm = YapWidgetSnapshotBuilder.compute(
            computers: [], computePreference: YapComputePreference(), speechEngine: .parakeetLocal, modelTier: .smart,
            bridgeStatus: YapBridgeStatus(heartbeatAt: now, warmUntil: warmUntil), privacyLockEnabled: false, now: now
        )
        XCTAssertTrue(warm.isBridgeWarm)
        XCTAssertEqual(warm.bridgeWarmUntil, warmUntil)
        // Two entries: "Warm" now, "Standby" when it cools, with nothing running in between.
        XCTAssertEqual(
            warm.refreshPlan(now: now), YapWidgetRefreshPlan(entryDates: [now, warmUntil], reloadAfter: warmUntil)
        )

        let cooled = YapWidgetSnapshotBuilder.compute(
            computers: [], computePreference: YapComputePreference(), speechEngine: .parakeetLocal, modelTier: .smart,
            bridgeStatus: YapBridgeStatus(heartbeatAt: now, warmUntil: warmUntil), privacyLockEnabled: false,
            now: warmUntil
        )
        XCTAssertFalse(cooled.isBridgeWarm)
        XCTAssertNil(cooled.bridgeWarmUntil)
        XCTAssertEqual(
            cooled.refreshPlan(now: warmUntil),
            YapWidgetRefreshPlan(entryDates: [warmUntil], reloadAfter: warmUntil.addingTimeInterval(30 * 60))
        )
    }

    func testTheRouteButtonSwitchesBetweenAutomaticAndThisDeviceOnly() {
        typealias Builder = YapWidgetSnapshotBuilder
        XCTAssertEqual(Builder.toggledComputeMode(.automatic), .thisDeviceOnly)
        XCTAssertEqual(Builder.toggledComputeMode(.thisDeviceOnly), .automatic)
        XCTAssertEqual(Builder.toggledComputeMode(.specificMac(UUID())), .thisDeviceOnly)

        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        // With nothing paired there is nothing to switch, and nothing is written.
        XCTAssertNil(store.toggleWidgetComputeRoute())
        XCTAssertEqual(store.loadComputePreference().mode, .automatic)

        var sync = store.loadSyncState()
        sync.upsertPairedMac(computer("Mayank's Workstation"), makePrimary: true, now: now)
        store.saveSyncState(sync)
        var preference = YapComputePreference(mode: .thisDeviceOnly, macComputeOfferPending: true)
        store.saveComputePreference(preference)

        XCTAssertEqual(store.toggleWidgetComputeRoute(), .automatic)
        preference = store.loadComputePreference()
        XCTAssertEqual(preference.mode, .automatic)
        // Pressing the button is an answer to the offer.
        XCTAssertFalse(preference.macComputeOfferPending)
        XCTAssertEqual(store.toggleWidgetComputeRoute(), .thisDeviceOnly)
        XCTAssertEqual(store.loadComputePreference().mode, .thisDeviceOnly)
    }

    func testAComputerReadFromTheStoreIsUsedThoughItsTokenIsNotThere() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        var sync = store.loadSyncState()
        var paired = computer("Mayank's Workstation")
        paired.token = "kept-in-the-keychain"
        sync.upsertPairedMac(paired, makePrimary: true, now: now)
        sync.lastSyncedAt = now.addingTimeInterval(-120).timeIntervalSince1970
        store.saveSyncState(sync)

        // The token never goes into the shared store, so the widget extension never has it.
        let read = try XCTUnwrap(store.loadPairedMacs().first)
        XCTAssertEqual(read.token, "")

        let snapshot = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertTrue(snapshot.isPaired)
        XCTAssertTrue(snapshot.usesComputer)
        XCTAssertEqual(snapshot.routeLabel, "Auto")
        XCTAssertEqual(snapshot.primaryComputerName, "Mayank's Workstation")
        XCTAssertEqual(snapshot.lastSyncedAt, now.addingTimeInterval(-120))
        XCTAssertEqual(YapWidgetSnapshotBuilder.launchpad(store: store, now: now).computeLine, "Mayank's Workstation · Auto")

        // A computer switched off for compute is not where voice goes.
        var off = sync
        off.pairedMacs?[0].computeEnabled = false
        store.saveSyncState(off)
        let disabled = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertFalse(disabled.usesComputer)
        XCTAssertEqual(disabled.activeModelSummary, "Parakeet ANE")

        setPrivacyLock(true, in: store)
        let locked = YapWidgetSnapshotBuilder.compute(store: store, now: now)
        XCTAssertEqual(locked.primaryComputerName, "Paired computer")
        XCTAssertFalse(contents(of: locked).contains("Workstation"))
        XCTAssertFalse(contents(of: YapWidgetSnapshotBuilder.launchpad(store: store, now: now)).contains("Workstation"))
    }

    // MARK: - Covers For The Widgets

    func testOnlyAnArtworkIDBecomesAFileForTheWidgets() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertEqual(store.widgetArtworkDirectory.lastPathComponent, "widget-artwork")
        XCTAssertEqual(store.widgetArtworkDirectory.deletingLastPathComponent().path, store.containerURL.path)
        XCTAssertEqual(store.widgetArtworkURL(id: dayArtwork)?.lastPathComponent, "\(dayArtwork).jpg")
        for bad in ["", "abc", "../../etc/passwd", dayArtwork.uppercased(), dayArtwork + "0", "g" + dayArtwork.dropFirst()] {
            XCTAssertNil(store.widgetArtworkURL(id: bad), bad)
            XCTAssertFalse(store.saveWidgetArtwork(jpegData: Data([1, 2, 3]), id: bad, privateIDs: []), bad)
        }
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: Data(), id: dayArtwork, privateIDs: []))
        XCTAssertFalse(store.hasWidgetArtwork(id: dayArtwork))
        XCTAssertEqual(store.widgetArtworkIDs(), [])

        XCTAssertEqual(YapWidgetArtwork.maxImages, 16)
        XCTAssertEqual(YapWidgetArtwork.maxBytes, 2 * 1024 * 1024)
        XCTAssertEqual(YapWidgetArtwork.maxPixels, 360)
        XCTAssertEqual(YapWidgetArtwork.jpegQuality, 0.78)
    }

    func testTheWidgetsKeepSixteenCoversAndLoseTheOnesUsedLongestAgo() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        let long = Date(timeIntervalSince1970: 1_000_000_000)
        for number in 0..<20 {
            let id = artworkID(number)
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: UInt8(number), count: 100), id: id, privateIDs: []))
            // Each one used a minute after the one before, all of it long ago.
            let url = try XCTUnwrap(store.widgetArtworkURL(id: id))
            try FileManager.default.setAttributes(
                [.modificationDate: long.addingTimeInterval(TimeInterval(number * 60))], ofItemAtPath: url.path
            )
        }
        XCTAssertEqual(store.widgetArtworkIDs().count, 16)
        XCTAssertEqual(Set(store.widgetArtworkIDs()), Set((4..<20).map(artworkID)))
        XCTAssertEqual(store.widgetArtworkIDs().first, artworkID(19))

        // One looked at again is the last to go.
        store.touchWidgetArtwork(id: artworkID(4))
        XCTAssertEqual(store.widgetArtworkIDs().first, artworkID(4))
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 1, count: 100), id: artworkID(20), privateIDs: []))
        XCTAssertEqual(store.widgetArtworkIDs().count, 16)
        XCTAssertTrue(store.hasWidgetArtwork(id: artworkID(4)))
        XCTAssertFalse(store.hasWidgetArtwork(id: artworkID(5)))
        XCTAssertTrue(store.hasWidgetArtwork(id: artworkID(20)))

        // Nothing but covers belongs in the directory.
        let stray = store.widgetArtworkDirectory.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: stray)
        store.pruneWidgetArtwork(privateIDs: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertEqual(store.widgetArtworkIDs().count, 16)
    }

    func testTheWidgetsCoversStayUnderTwoMegabytes() throws {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        let long = Date(timeIntervalSince1970: 1_000_000_000)
        for number in 0..<5 {
            let id = artworkID(number)
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 9, count: 600 * 1024), id: id, privateIDs: []))
            let url = try XCTUnwrap(store.widgetArtworkURL(id: id))
            try FileManager.default.setAttributes(
                [.modificationDate: long.addingTimeInterval(TimeInterval(number * 60))], ofItemAtPath: url.path
            )
        }
        // Three of 600 KB fit in 2 MB; a fourth does not.
        XCTAssertEqual(store.widgetArtworkIDs(), [artworkID(4), artworkID(3), artworkID(2)])
        // Nothing larger than the whole allowance is taken at all.
        let huge = Data(repeating: 1, count: YapWidgetArtwork.maxBytes + 1)
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: huge, id: artworkID(9), privateIDs: []))
        XCTAssertFalse(store.hasWidgetArtwork(id: artworkID(9)))
    }

    func testACoverMadeFromAPrivatePhotoIsNeverCopiedForTheWidgets() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        let jpeg = Data(repeating: 5, count: 200)
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: jpeg, id: dayArtwork))
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: jpeg, id: olderArtwork))

        // A whiteboard was sent to the computer and became that day's cover.
        let receipt = YapMediaReceipt(artworkId: dayArtwork, dayCoverUpdated: true)
        let board = whiteboard(useAsDayCover: true, receipt: receipt, synced: true)
        XCTAssertTrue(store.addVisualMoment(board, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])

        // The copy made before is removed, with Privacy Lock off as much as on.
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        XCTAssertEqual(store.purgePrivateWidgetArtwork(), 1)
        XCTAssertFalse(store.hasWidgetArtwork(id: dayArtwork))
        XCTAssertTrue(store.hasWidgetArtwork(id: olderArtwork))
        XCTAssertEqual(store.purgePrivateWidgetArtwork(), 0)

        // And it is not copied again.
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: jpeg, id: dayArtwork))
        XCTAssertFalse(store.hasWidgetArtwork(id: dayArtwork))

        // The photo is deleted; the computer's cover of it is still private.
        store.deleteVisualMoment(id: board.id)
        XCTAssertEqual(store.privateCoverArtworkIDs(), [dayArtwork])
        XCTAssertFalse(store.saveWidgetArtwork(jpegData: jpeg, id: dayArtwork))

        // Saving any other cover clears out one that became private in the meantime.
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: jpeg, id: personaArtwork, privateIDs: [olderArtwork]))
        XCTAssertFalse(store.hasWidgetArtwork(id: olderArtwork))
        XCTAssertEqual(store.widgetArtworkIDs(), [personaArtwork])
    }

    func testUnpairingTakesTheWidgetsCoversAway() {
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 5, count: 200), id: dayArtwork, privateIDs: []))
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 6, count: 200), id: olderArtwork, privateIDs: []))
        store.removeWidgetArtwork(id: olderArtwork)
        XCTAssertEqual(store.widgetArtworkIDs(), [dayArtwork])

        store.clearWidgetArtwork()
        XCTAssertEqual(store.widgetArtworkIDs(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.widgetArtworkDirectory.path))
        // And it can be filled again afterwards.
        XCTAssertTrue(store.saveWidgetArtwork(jpegData: Data(repeating: 5, count: 200), id: dayArtwork, privateIDs: []))
    }

    func testACoverIsMadeSmallBeforeItIsCopiedForTheWidgets() throws {
        let cover = try XCTUnwrap(YapVisualImageProcessor.jpegData(noise(width: 1_024, height: 768), quality: 0.9))
        let small = try XCTUnwrap(YapWidgetArtwork.thumbnailJPEG(from: cover))
        let decoded = try XCTUnwrap(YapVisualImageProcessor.decode(small, maxPixel: 4_096))
        XCTAssertEqual(max(decoded.width, decoded.height), 360)
        XCTAssertEqual(decoded.height, 270)
        XCTAssertLessThan(small.count, cover.count)
        XCTAssertLessThan(small.count, YapWidgetArtwork.maxBytes / YapWidgetArtwork.maxImages)
        // A JPEG.
        XCTAssertEqual(Array(small.prefix(2)), [0xFF, 0xD8])

        // A cover that is already small is not made larger.
        let tiny = try XCTUnwrap(YapVisualImageProcessor.jpegData(noise(width: 120, height: 90), quality: 0.9))
        let kept = try XCTUnwrap(YapVisualImageProcessor.decode(try XCTUnwrap(YapWidgetArtwork.thumbnailJPEG(from: tiny)), maxPixel: 4_096))
        XCTAssertEqual(kept.width, 120)

        XCTAssertNil(YapWidgetArtwork.thumbnailJPEG(from: Data("not an image".utf8)))
        XCTAssertNil(YapWidgetArtwork.thumbnailJPEG(from: Data()))
    }

    // MARK: - Reloading

    func testEveryChangeNamesTheWidgetsItTouches() {
        typealias Kind = YapWidgetKind
        XCTAssertEqual(YapWidgetReloadEvent.privacyLockChanged.kinds, Kind.allKinds)
        XCTAssertEqual(YapWidgetReloadEvent.unpaired.kinds, Kind.allKinds)
        XCTAssertEqual(YapWidgetReloadEvent.dictationsChanged.kinds, [Kind.dictation, Kind.stats, Kind.vibes])
        XCTAssertEqual(YapWidgetReloadEvent.sessionChanged.kinds, [Kind.launchpad, Kind.catchUp, Kind.stats, Kind.vibes])
        XCTAssertEqual(YapWidgetReloadEvent.turnPersisted.kinds, [Kind.catchUp])
        XCTAssertEqual(YapWidgetReloadEvent.bookmarksChanged.kinds, [Kind.launchpad, Kind.catchUp])
        XCTAssertEqual(YapWidgetReloadEvent.visualMomentsChanged.kinds, [Kind.visuals, Kind.catchUp, Kind.vibes])
        XCTAssertEqual(YapWidgetReloadEvent.vibesChanged.kinds, [Kind.vibes, Kind.stats])
        XCTAssertEqual(YapWidgetReloadEvent.computeChanged.kinds, [Kind.compute, Kind.launchpad])

        XCTAssertEqual(YapWidgetReloadEvent.privacyLockChanged.timing, .everythingNow)
        XCTAssertEqual(YapWidgetReloadEvent.unpaired.timing, .everythingNow)
        XCTAssertEqual(YapWidgetReloadEvent.sessionChanged.timing, .now)
        XCTAssertEqual(YapWidgetReloadEvent.dictationsChanged.timing, .coalesced(1.5))
        XCTAssertEqual(YapWidgetReloadEvent.bookmarksChanged.timing, .coalesced(1.5))
        XCTAssertEqual(YapWidgetReloadEvent.visualMomentsChanged.timing, .coalesced(1.5))
        XCTAssertEqual(YapWidgetReloadEvent.computeChanged.timing, .coalesced(1.5))
        XCTAssertEqual(YapWidgetReloadEvent.vibesChanged.timing, .coalesced(2.0))
        XCTAssertEqual(YapWidgetReloadEvent.turnPersisted.timing, .atMost(every: 15))
        for event in YapWidgetReloadEvent.allCases {
            XCTAssertTrue(Set(event.kinds).isSubset(of: Set(YapWidgetKind.allKinds)), event.rawValue)
            XCTAssertEqual(Set(event.kinds).count, event.kinds.count, event.rawValue)
        }
    }

    func testABurstOfChangesIsOneReload() {
        var coalescer = YapWidgetReloadCoalescer()
        // Forty dictations arrive in a sync, a tenth of a second apart.
        for index in 0..<40 {
            let outcome = coalescer.note(.dictationsChanged, now: now.addingTimeInterval(Double(index) * 0.025))
            XCTAssertEqual(outcome.kinds, [])
            XCTAssertFalse(outcome.reloadsEverything)
            XCTAssertEqual(outcome.nextDue, now.addingTimeInterval(1.5))
        }
        XCTAssertEqual(coalescer.pendingKinds, [YapWidgetKind.vibes, YapWidgetKind.dictation, YapWidgetKind.stats])
        XCTAssertEqual(coalescer.collectDue(now: now.addingTimeInterval(1.4)), [])
        XCTAssertEqual(
            coalescer.collectDue(now: now.addingTimeInterval(1.5)),
            [YapWidgetKind.vibes, YapWidgetKind.dictation, YapWidgetKind.stats]
        )
        XCTAssertNil(coalescer.nextDue)
        XCTAssertEqual(coalescer.collectDue(now: now.addingTimeInterval(10)), [])

        // A change that waits longer does not push back one that is already waiting.
        _ = coalescer.note(.dictationsChanged, now: now.addingTimeInterval(20))
        let vibes = coalescer.note(.vibesChanged, now: now.addingTimeInterval(20.5))
        XCTAssertEqual(vibes.nextDue, now.addingTimeInterval(21.5))
        XCTAssertEqual(
            coalescer.collectDue(now: now.addingTimeInterval(21.5)),
            [YapWidgetKind.vibes, YapWidgetKind.dictation, YapWidgetKind.stats]
        )
        XCTAssertNil(coalescer.nextDue)
    }

    func testASessionStartingOrStoppingIsShownAtOnce() {
        var coalescer = YapWidgetReloadCoalescer()
        _ = coalescer.note(.bookmarksChanged, now: now)
        _ = coalescer.note(.computeChanged, now: now)
        let outcome = coalescer.note(.sessionChanged, now: now.addingTimeInterval(0.2))
        XCTAssertEqual(outcome.kinds, YapWidgetReloadEvent.sessionChanged.kinds)
        XCTAssertFalse(outcome.reloadsEverything)
        // What was just reloaded is not reloaded again; Compute & Sync is still waiting.
        XCTAssertEqual(coalescer.pendingKinds, [YapWidgetKind.compute])
        XCTAssertEqual(outcome.nextDue, now.addingTimeInterval(1.5))
    }

    func testPrivacyLockReloadsEverythingNowAndLeavesNothingWaiting() {
        var coalescer = YapWidgetReloadCoalescer()
        _ = coalescer.note(.dictationsChanged, now: now)
        _ = coalescer.note(.visualMomentsChanged, now: now)
        _ = coalescer.note(.vibesChanged, now: now)
        XCTAssertFalse(coalescer.pendingKinds.isEmpty)

        let outcome = coalescer.note(.privacyLockChanged, now: now.addingTimeInterval(0.1))
        XCTAssertTrue(outcome.reloadsEverything)
        XCTAssertEqual(outcome.kinds, YapWidgetKind.allKinds)
        XCTAssertNil(outcome.nextDue)
        // Nothing drawn from before the change is left to be reloaded "soon".
        XCTAssertEqual(coalescer.pendingKinds, [])
        XCTAssertEqual(coalescer.collectDue(now: now.addingTimeInterval(60)), [])

        let unpaired = coalescer.note(.unpaired, now: now.addingTimeInterval(1))
        XCTAssertTrue(unpaired.reloadsEverything)
    }

    func testTurnsReloadCatchUpAtMostEveryFifteenSeconds() {
        var coalescer = YapWidgetReloadCoalescer()
        XCTAssertEqual(coalescer.note(.turnPersisted, now: now).kinds, [YapWidgetKind.catchUp])
        // Somebody is talking: a turn every two seconds.
        for second in stride(from: 2.0, to: 15.0, by: 2.0) {
            let outcome = coalescer.note(.turnPersisted, now: now.addingTimeInterval(second))
            XCTAssertEqual(outcome.kinds, [], "\(second)")
            XCTAssertEqual(outcome.nextDue, now.addingTimeInterval(15), "\(second)")
        }
        XCTAssertEqual(coalescer.collectDue(now: now.addingTimeInterval(14)), [])
        XCTAssertEqual(coalescer.collectDue(now: now.addingTimeInterval(15)), [YapWidgetKind.catchUp])
        XCTAssertEqual(coalescer.note(.turnPersisted, now: now.addingTimeInterval(16)).kinds, [])
        XCTAssertEqual(coalescer.nextDue, now.addingTimeInterval(30))
        // After a quiet spell the next turn shows at once.
        _ = coalescer.collectDue(now: now.addingTimeInterval(30))
        XCTAssertEqual(coalescer.note(.turnPersisted, now: now.addingTimeInterval(120)).kinds, [YapWidgetKind.catchUp])
        // The clock went back: a reload stamped in the future does not hold anything up.
        XCTAssertEqual(coalescer.note(.turnPersisted, now: now.addingTimeInterval(-3_600)).kinds, [YapWidgetKind.catchUp])
    }

    func testEverythingWaitingCanBeReloadedBeforeYapIsSuspended() {
        var coalescer = YapWidgetReloadCoalescer()
        _ = coalescer.note(.vibesChanged, now: now)
        _ = coalescer.note(.computeChanged, now: now)
        XCTAssertEqual(
            coalescer.collectAll(now: now.addingTimeInterval(0.1)),
            [YapWidgetKind.launchpad, YapWidgetKind.vibes, YapWidgetKind.stats, YapWidgetKind.compute]
        )
        XCTAssertEqual(coalescer.pendingKinds, [])
        XCTAssertNil(coalescer.nextDue)
        XCTAssertEqual(coalescer.collectAll(now: now.addingTimeInterval(0.2)), [])
    }

    // MARK: - What The Extension's Files Say And Import

    /// ios/YapCore/Tests/YapCoreTests/<this file> → ios
    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments: they explain, among other things, which words may
    /// not be used, and are not exported with a build.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    /// What is between double quotes: titles, descriptions, labels, symbol names.
    private func stringLiterals(in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }

    /// Products and features of the platform's maker. App Store Connect turns a build down
    /// when an intent, a parameter, an option or a widget's name or description has one.
    private static let forbiddenWords = [
        "Apple", "iPhone", "iPad", "Mac", "MacBook", "iMac", "Siri", "Dynamic Island", "Lock Screen",
        "Home Screen", "Control Center", "Action Button", "StandBy", "Watch", "AirPods", "iOS", "macOS",
        "watchOS", "visionOS", "Spotlight", "Shortcuts", "Safari", "iCloud",
    ]

    /// The forbidden words in `text`, as whole words in any case: "Mac", not "machine".
    private func forbiddenWords(in text: String) -> [String] {
        Self.forbiddenWords.filter { word in
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private func imports(of source: String) -> Set<String> {
        Set(source.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("import ") || $0.hasPrefix("@preconcurrency import ") || $0.hasPrefix("@testable import ") }
            .compactMap { $0.components(separatedBy: " ").last })
    }

    /// Every Swift file in `ios/YapLiveActivity/Widgets/`, whoever added it.
    private func widgetFiles() throws -> [String] {
        let directory = ios.appendingPathComponent("YapLiveActivity/Widgets", isDirectory: true)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
    }

    private static let foundationFiles = [
        "YapWidgetImageLoader.swift", "YapWidgetIntents.swift", "YapWidgetSharedViews.swift",
    ]

    func testTheForbiddenWordCheckFindsWholeWordsOnly() {
        XCTAssertEqual(Self.forbiddenWords.count, 23)
        XCTAssertEqual(forbiddenWords(in: "Pastes it on your Mac."), ["Mac"])
        XCTAssertEqual(forbiddenWords(in: "On the lock screen and the home screen"), ["Lock Screen", "Home Screen"])
        XCTAssertEqual(forbiddenWords(in: "Ask siri on your iphone, ipad or watch"), ["iPhone", "iPad", "Siri", "Watch"])
        XCTAssertEqual(forbiddenWords(in: "Standby, in Shortcuts or Spotlight"), ["StandBy", "Spotlight", "Shortcuts"])
        XCTAssertEqual(forbiddenWords(in: "checkmark.icloud"), ["iCloud"])
        // Not names: a machine, a stopwatch, a lock, a screen, a shortcut, and this device.
        XCTAssertEqual(forbiddenWords(in: "A machine with a stopwatch, a lock, a screen and a shortcut on this device"), [])
        XCTAssertEqual(forbiddenWords(in: "Privacy Lock is active · Paired computer · On-Device"), [])
        XCTAssertEqual(
            stringLiterals(in: #"Label(isOn ? "Listening" : "Ambient", systemImage: "waveform.circle")"#),
            ["Listening", "Ambient", "waveform.circle"]
        )
    }

    func testNoPlatformTrademarksInWidgetMetadata() throws {
        let files = try widgetFiles()
        for name in Self.foundationFiles {
            XCTAssertTrue(files.contains(name), "\(name) is missing")
        }
        for name in files {
            let literals = stringLiterals(in: code(try source("YapLiveActivity/Widgets/\(name)")))
            for literal in literals {
                XCTAssertEqual(forbiddenWords(in: literal), [], "\(name): \"\(literal)\"")
            }
        }
        // The words the widgets take from YapCore instead of writing themselves.
        let shared = [
            YapWidgetPrivacy.lockedTitle, YapWidgetPrivacy.computerLabel, YapWidgetPrivacy.protectedModels,
            YapWidgetPrivacy.localEngine, YapWidgetPrivacy.computersLabel(count: 2),
            YapComputeWidgetSnapshot.automaticLabel, YapComputeWidgetSnapshot.onDeviceLabel,
            YapComputeWidgetSnapshot.automaticTitle, YapComputeWidgetSnapshot.onDeviceTitle,
        ] + YapWidgetStatsWindow.allCases.flatMap { [$0.shortLabel, $0.displayTitle] }
            + YapWidgetBulletTag.allCases.map(\.label)
        for text in shared {
            XCTAssertEqual(forbiddenWords(in: text), [], text)
        }
    }

    func testTheWidgetFilesImportNothingHeavy() throws {
        let allowed: Set<String> = [
            "YapCore", "WidgetKit", "AppIntents", "SwiftUI", "UIKit", "ImageIO", "CoreGraphics", "Foundation",
        ]
        for name in try widgetFiles() {
            let imported = imports(of: try source("YapLiveActivity/Widgets/\(name)"))
            XCTAssertFalse(imported.isEmpty, name)
            XCTAssertTrue(imported.isSubset(of: allowed), "\(name) imports \(imported.subtracting(allowed).sorted())")
        }
    }

    func testEveryWidgetButtonIntentStaysOutOfSightAndNeverOpensYap() throws {
        let intents = code(try source("YapLiveActivity/Widgets/YapWidgetIntents.swift"))
        let names = [
            "YapWidgetSelectCatchUpWindowIntent", "YapWidgetCopyCatchUpIntent", "YapWidgetCopyDictationIntent",
            "YapWidgetSelectStatsWindowIntent", "YapWidgetCycleComputeModeIntent",
        ]
        XCTAssertEqual(intents.components(separatedBy: ": AppIntent {").count - 1, names.count)
        for name in names {
            let intent = block(in: intents, from: "struct \(name): AppIntent {")
            XCTAssertTrue(intent.contains("static let isDiscoverable: Bool = false"), name)
            XCTAssertTrue(intent.contains("static let openAppWhenRun: Bool = false"), name)
            XCTAssertTrue(intent.contains("static let title: LocalizedStringResource = "), name)
            XCTAssertTrue(intent.contains("static let description = IntentDescription("), name)
            XCTAssertTrue(intent.contains("WidgetCenter.shared.reloadTimelines(ofKind: YapWidgetKind."), name)
        }
    }

    func testTheCopyButtonsAskAboutPrivacyLockBeforeTheyTouchTheClipboard() throws {
        let intents = code(try source("YapLiveActivity/Widgets/YapWidgetIntents.swift"))
        for name in ["YapWidgetCopyCatchUpIntent", "YapWidgetCopyDictationIntent"] {
            let intent = block(in: intents, from: "struct \(name): AppIntent {")
            let guardRange = try XCTUnwrap(
                intent.range(of: "guard !store.loadPrivacyLockEnabled() else { return .result() }"), name
            )
            let copyRange = try XCTUnwrap(intent.range(of: "YapWidgetClipboard.copy(text)"), name)
            let noteRange = try XCTUnwrap(intent.range(of: "store.noteWidgetCopy(targetKey:"), name)
            XCTAssertLessThan(guardRange.lowerBound, copyRange.lowerBound, name)
            // The checkmark is only shown for text that reached the clipboard.
            XCTAssertLessThan(copyRange.lowerBound, noteRange.lowerBound, name)
            // The clipboard is reached nowhere else in the intent.
            XCTAssertFalse(intent.contains("UIPasteboard"), name)
        }
        // The one place that writes to the clipboard never reads it back.
        let clipboard = block(in: intents, from: "enum YapWidgetClipboard {")
        XCTAssertEqual(clipboard.components(separatedBy: "UIPasteboard.general").count - 1, 1)
        XCTAssertTrue(clipboard.contains("board.string = text"))
        XCTAssertFalse(clipboard.contains("= board.string"))
        XCTAssertEqual(intents.components(separatedBy: "UIPasteboard").count - 1, 1)
    }

    func testPicturesAreOnlyEverReadAsSmallThumbnails() throws {
        let loader = code(try source("YapLiveActivity/Widgets/YapWidgetImageLoader.swift"))
        XCTAssertTrue(loader.contains("CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)"))
        XCTAssertTrue(loader.contains("[kCGImageSourceShouldCache: false] as CFDictionary"))
        XCTAssertTrue(loader.contains("kCGImageSourceShouldCache: false,"))
        XCTAssertTrue(loader.contains("kCGImageSourceThumbnailMaxPixelSize: clamped(maxPixelSize)"))
        XCTAssertTrue(loader.contains("static let maxPixels = 360"))
        XCTAssertTrue(loader.contains("static let hero = 360"))
        XCTAssertTrue(loader.contains("static let grid = 240"))
        XCTAssertTrue(loader.contains("static let accessory = 120"))
        XCTAssertTrue(loader.contains("static let maxThumbnailsPerEntry = 3"))
        XCTAssertTrue(loader.contains("min(maxPixels, max(1, maxPixelSize))"))
        // Nothing decodes a file whole.
        for whole in ["UIImage(contentsOfFile", "UIImage(data", "Data(contentsOf", "CGImageSourceCreateImageAtIndex"] {
            XCTAssertFalse(loader.contains(whole), whole)
        }
        for name in try widgetFiles() where name != "YapWidgetImageLoader.swift" {
            let file = code(try source("YapLiveActivity/Widgets/\(name)"))
            for whole in ["UIImage(contentsOfFile", "UIImage(data", "CGImageSourceCreate"] {
                XCTAssertFalse(file.contains(whole), "\(name): \(whole)")
            }
        }
    }

    func testTheSharedViewsGuardWhatOnlyNewerSystemsHave() throws {
        let views = code(try source("YapLiveActivity/Widgets/YapWidgetSharedViews.swift"))
        let accented = block(in: views, from: "func yapAccentedRendering(keepsColor: Bool) -> some View {")
        XCTAssertTrue(accented.contains("if #available(iOS 18.0, *) {"))
        XCTAssertTrue(accented.contains("self.widgetAccentedRenderingMode(keepsColor ? .fullColor : .desaturated)"))
        let gradient = block(in: views, from: "struct YapWidgetPaletteGradient: View {")
        XCTAssertTrue(gradient.contains("if #available(iOS 18.0, *) {"))
        XCTAssertTrue(gradient.contains("MeshGradient("))
        XCTAssertTrue(gradient.contains("LinearGradient("))
        // Each of the two is used behind its check and nowhere else.
        XCTAssertEqual(views.components(separatedBy: "MeshGradient(").count - 1, 1)
        XCTAssertEqual(views.components(separatedBy: "widgetAccentedRenderingMode").count - 1, 1)
        XCTAssertEqual(views.components(separatedBy: "#available(").count - 1, 2)

        XCTAssertTrue(views.contains("static let accent = Color(red: 1.0, green: 0.420, blue: 0.173)"))
        XCTAssertTrue(views.contains("containerBackground(.fill.tertiary, for: .widget)"))
        XCTAssertTrue(views.contains("containerBackground(for: .widget) { Color.clear }"))
        let locked = block(in: views, from: "struct YapWidgetLockedView: View {")
        XCTAssertTrue(locked.contains("YapWidgetPrivacy.lockedTitle"))
        XCTAssertTrue(locked.contains("\"lock.fill\""))
        XCTAssertTrue(locked.contains("AccessoryWidgetBackground()"))
    }

    /// Build 9 on a clear and a tinted Home Screen: the cover of Today's Vibe was a square
    /// of solid white. In those appearances the system keeps how opaque a thing is and
    /// nothing else, so an opaque gradient is a white block, and it was drawn under every
    /// cover, which itself was shown as its brightness in opacity.
    func testNothingOpaqueIsUnderAPictureWhereThereIsOneColorToDrawIn() throws {
        let views = code(try source("YapLiveActivity/Widgets/YapWidgetSharedViews.swift"))
        let artwork = block(in: views, from: "struct YapWidgetArtworkView: View {")
        XCTAssertTrue(artwork.contains("@Environment(\\.widgetRenderingMode) private var renderingMode"))
        XCTAssertTrue(artwork.contains("let isFullColor = renderingMode == .fullColor"))

        // A picture or the gradient, never both: the gradient is in the branch for no picture.
        let picture = try XCTUnwrap(artwork.range(
            of: "if let image = YapWidgetImageLoader.thumbnail(at: fileURL, maxPixelSize: maxPixelSize) {"
        ))
        let drawn = block(
            in: artwork, from: "if let image = YapWidgetImageLoader.thumbnail(at: fileURL, maxPixelSize: maxPixelSize) {"
        )
        XCTAssertTrue(drawn.contains("Image(uiImage: image)"))
        XCTAssertFalse(drawn.contains("YapWidgetPaletteGradient"))
        XCTAssertFalse(drawn.contains("Rectangle()"))
        XCTAssertFalse(drawn.contains(".background"))
        XCTAssertEqual(artwork.components(separatedBy: "YapWidgetPaletteGradient(").count - 1, 1)
        let gradient = try XCTUnwrap(artwork.range(of: "YapWidgetPaletteGradient(palette: palette)"))
        XCTAssertLessThan(picture.lowerBound, gradient.lowerBound)
        // And only in full color.
        XCTAssertTrue(artwork.contains("if isFullColor {\n                    YapWidgetPaletteGradient(palette: palette)\n                }"))

        // What is under a picture with one color to draw in is nearly clear, and is not
        // there at all in full color.
        let tile = try XCTUnwrap(artwork.range(of: "Rectangle().fill(Color.primary.opacity(0.14))"))
        XCTAssertLessThan(tile.lowerBound, picture.lowerBound)
        XCTAssertTrue(artwork.contains("if !isFullColor {\n                Rectangle().fill(Color.primary.opacity(0.14))\n            }"))
        XCTAssertEqual(artwork.components(separatedBy: "Rectangle()").count - 1, 1)
        // The glyph of a tile without a picture is not white on a tile that is nearly clear.
        XCTAssertTrue(artwork.contains(".foregroundStyle(isFullColor ? Color.white.opacity(0.85) : Color.primary)"))

        // A picture is told how to be drawn there. One that is not is a white block too.
        XCTAssertTrue(drawn.contains(".yapAccentedRendering(keepsColor: keepsColorInAccentedMode)"))
        XCTAssertTrue(artwork.contains("var keepsColorInAccentedMode = false"))
        XCTAssertEqual(views.components(separatedBy: "Image(uiImage").count - 1, 1)
    }

    func testAGradientIsOnlyEverDrawnInFullColor() throws {
        // Wherever a widget draws the gradient, the check that decides it asks for full color.
        var uses = 0
        for name in try widgetFiles() {
            let file = code(try source("YapLiveActivity/Widgets/\(name)"))
            var rest = file[...]
            while let use = rest.range(of: "YapWidgetPaletteGradient(palette:") {
                uses += 1
                let before = file[..<use.lowerBound].components(separatedBy: "\n").dropLast()
                let check = try XCTUnwrap(before.last { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return trimmed.hasPrefix("if ") || trimmed.hasPrefix("} else if ")
                }, name)
                XCTAssertTrue(
                    check.contains("renderingMode == .fullColor") || check.contains("if isFullColor {"),
                    "\(name): \(check.trimmingCharacters(in: .whitespaces))"
                )
                rest = file[use.upperBound...]
            }
            // Nothing else in a widget is a gradient of colors without asking.
            if name != "YapWidgetSharedViews.swift" {
                XCTAssertFalse(file.contains("MeshGradient("), name)
            }
        }
        XCTAssertEqual(uses, 3)
    }

    private func encoded(_ image: CGImage, as type: String) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Dark with a glow in the middle and see-through corners, as a painted cover is.
    private func painted(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0.07, green: 0.03, blue: 0.14, alpha: 1))
        context.fillEllipse(in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.6, green: 0.3, blue: 0.9, alpha: 1))
        context.fillEllipse(in: CGRect(x: width / 3, y: height / 3, width: width / 3, height: height / 3))
        return try XCTUnwrap(context.makeImage())
    }

    /// Red, green and blue at one place in a picture, each 0 to 255.
    private func color(of image: CGImage, x: Int, y: Int) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.interpolationQuality = .none
        // The picture is drawn so that the place asked for lands on the one pixel there is.
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel.prefix(3).map(Int.init)
    }

    func testACoverInEitherFormatTheComputerSendsIsCopiedForTheWidgets() throws {
        // The computer sends a cover as a PNG or a JPEG (`GET /v1/artwork/<id>`).
        let cover = try painted(width: 1_024, height: 1_024)
        for type in ["public.png", "public.jpeg"] {
            let sent = try encoded(cover, as: type)
            let small = try XCTUnwrap(YapWidgetArtwork.thumbnailJPEG(from: sent), type)
            XCTAssertEqual(Array(small.prefix(3)), [0xFF, 0xD8, 0xFF], type)
            let decoded = try XCTUnwrap(YapVisualImageProcessor.decode(small, maxPixel: 4_096), type)
            XCTAssertEqual(decoded.width, 360, type)
            XCTAssertEqual(decoded.height, 360, type)
            // What the widgets get has no see-through part: nothing shows through a cover.
            XCTAssertTrue([.none, .noneSkipLast, .noneSkipFirst].contains(decoded.alphaInfo), type)
            XCTAssertLessThan(small.count, YapWidgetArtwork.maxBytes / YapWidgetArtwork.maxImages, type)

            // And it is a file the widget extension's own reader opens.
            let (store, _, cleanUp) = makeStore()
            defer { cleanUp() }
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: small, id: dayArtwork, privateIDs: []), type)
            let url = try XCTUnwrap(store.widgetArtworkURL(id: dayArtwork))
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), type)
            XCTAssertEqual(CGImageSourceGetCount(source), 1, type)
        }
    }

    /// iOS empties Caches when space is short. A cover Yap still holds decoded goes on
    /// being shown there, with no file left to make the widgets' copy from: the copy is
    /// made from the decoded cover.
    func testACoverStillInMemoryIsCopiedForTheWidgetsOnceItsFileIsGone() throws {
        for (width, height) in [(1_024, 1_024), (1_024, 640), (200, 200)] {
            let size = "\(width)x\(height)"
            let sent = try encoded(try painted(width: width, height: height), as: "public.png")
            // What the cache holds in memory: decoded once, 1,024 at most on a side.
            let inMemory = try XCTUnwrap(YapVisualImageProcessor.decode(sent, maxPixel: 1_024), size)

            // The file is gone. All there is to go by is the decoded cover, as a PNG.
            let (store, _, cleanUp) = makeStore()
            defer { cleanUp() }
            XCTAssertFalse(store.hasWidgetArtwork(id: dayArtwork), size)
            let lossless = try encoded(inMemory, as: "public.png")
            XCTAssertLessThanOrEqual(lossless.count, YapArtwork.maxBytes, size)
            let copy = try XCTUnwrap(YapWidgetArtwork.thumbnailJPEG(from: lossless), size)
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: copy, id: dayArtwork, privateIDs: []), size)

            // The widget extension is handed that file, and it is a JPEG it can read.
            let url = try XCTUnwrap(store.widgetArtworkURL(id: dayArtwork))
            XCTAssertTrue(url.path.hasPrefix(store.widgetArtworkDirectory.path), size)
            let written = try Data(contentsOf: url)
            XCTAssertEqual(Array(written.prefix(3)), [0xFF, 0xD8, 0xFF], size)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), size)
            XCTAssertEqual(CGImageSourceGetCount(source), 1, size)
            XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg", size)
            let drawn = try XCTUnwrap(YapVisualImageProcessor.decode(written, maxPixel: 4_096), size)

            // The same copy the file would have given: as large, as light, the same picture.
            let fromFile = try XCTUnwrap(YapWidgetArtwork.thumbnailJPEG(from: sent), size)
            let expected = try XCTUnwrap(YapVisualImageProcessor.decode(fromFile, maxPixel: 4_096), size)
            XCTAssertEqual(drawn.width, expected.width, size)
            XCTAssertEqual(drawn.height, expected.height, size)
            XCTAssertEqual(max(drawn.width, drawn.height), min(YapWidgetArtwork.maxPixels, max(width, height)), size)
            XCTAssertTrue([.none, .noneSkipLast, .noneSkipFirst].contains(drawn.alphaInfo), size)
            XCTAssertLessThan(written.count, YapWidgetArtwork.maxBytes / YapWidgetArtwork.maxImages, size)
            XCTAssertLessThan(abs(written.count - fromFile.count), max(256, fromFile.count / 10), size)
            let places = [
                (drawn.width / 2, drawn.height / 2), (drawn.width / 6, drawn.height / 2),
                (drawn.width / 2, drawn.height / 6), (1, 1), (drawn.width - 2, drawn.height - 2),
            ]
            for (x, y) in places {
                let got = try color(of: drawn, x: x, y: y)
                let wanted = try color(of: expected, x: x, y: y)
                for channel in 0..<3 {
                    XCTAssertLessThanOrEqual(abs(got[channel] - wanted[channel]), 6, "\(size) at \(x),\(y): \(got) for \(wanted)")
                }
            }
            // The glow in the middle is the cover's own purple, not a blank.
            let middle = try color(of: drawn, x: drawn.width / 2, y: drawn.height / 2)
            XCTAssertGreaterThan(middle[2], middle[0], size)
            XCTAssertGreaterThan(middle[0], middle[1], size)
            XCTAssertGreaterThan(middle[2], 180, size)
        }
    }

    /// Looking through a month of Vibes reads more covers than the widgets keep, the
    /// newest day's first, so that one was the first to make room.
    func testTheCoversTheWidgetsDrawOutlastAMonthOfOthers() throws {
        let long = Date(timeIntervalSince1970: 1_000_000_000)
        func age(_ store: YapSharedStore, _ id: String, minutes: Int) throws {
            let url = try XCTUnwrap(store.widgetArtworkURL(id: id))
            try FileManager.default.setAttributes(
                [.modificationDate: long.addingTimeInterval(TimeInterval(minutes * 60))], ofItemAtPath: url.path
            )
        }
        let jpeg = Data(repeating: 7, count: 100)

        // As it was: today's cover is copied first and is the one used longest ago.
        let (before, _, cleanUpBefore) = makeStore()
        defer { cleanUpBefore() }
        XCTAssertTrue(before.saveWidgetArtwork(jpegData: jpeg, id: dayArtwork, privateIDs: []))
        try age(before, dayArtwork, minutes: 0)
        for number in 1...20 {
            XCTAssertTrue(before.saveWidgetArtwork(jpegData: jpeg, id: artworkID(number), privateIDs: []))
            try age(before, artworkID(number), minutes: number)
        }
        XCTAssertFalse(before.hasWidgetArtwork(id: dayArtwork))

        // As it is: what the widgets draw is marked as used before each copy is written.
        let (store, _, cleanUp) = makeStore()
        defer { cleanUp() }
        let drawn = [personaArtwork, dayArtwork, olderArtwork]
        for (index, id) in drawn.enumerated() {
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: jpeg, id: id, privateIDs: []))
            try age(store, id, minutes: index)
        }
        for number in 1...30 {
            for id in drawn where store.hasWidgetArtwork(id: id) {
                store.touchWidgetArtwork(id: id)
            }
            XCTAssertTrue(store.saveWidgetArtwork(jpegData: jpeg, id: artworkID(number), privateIDs: []))
            try age(store, artworkID(number), minutes: 10 + number)
        }
        XCTAssertEqual(store.widgetArtworkIDs().count, YapWidgetArtwork.maxImages)
        for id in drawn {
            XCTAssertTrue(store.hasWidgetArtwork(id: id), id)
        }
        // The widget is handed the file of today's cover, and it is there.
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(store.widgetArtworkURL(id: dayArtwork)).path))
    }

    func testTheArtworkCacheCopiesCoversForTheWidgetsAndClearsThem() throws {
        let cache = code(try source("Yap/Services/YapArtworkCache.swift"))
        // A cover that was downloaded is copied; one that was read has its copy seen to.
        let download = block(in: cache, from: "private func download(_ reference: YapArtworkReference, fetch: Fetcher) async -> (UIImage?, Outcome) {")
        XCTAssertTrue(download.contains("if !mirrorForWidgets(data, id: id) { removeWidgetCopy(id) }"))
        XCTAssertTrue(block(in: cache, from: "private func loadFromDisk(_ id: String) -> UIImage? {")
            .contains("refreshWidgetCopy(of: id, data: data)"))
        // Read from memory as much as from its file: a cover that stayed decoded had its
        // copy neither marked as used nor made again once it was gone.
        let cached = block(in: cache, from: "func cachedImage(for reference: YapArtworkReference) -> UIImage? {")
        let inMemory = block(in: cached, from: "if let image = memory.image(reference) {")
        let seenTo = try XCTUnwrap(inMemory.range(of: "refreshWidgetCopy(of: id, decoded: image)"))
        let handedBack = try XCTUnwrap(inMemory.range(of: "return image"))
        XCTAssertLessThan(seenTo.lowerBound, handedBack.lowerBound)
        XCTAssertTrue(cached.contains("return loadFromDisk(id)"))
        // Every way a cover is handed out goes through one of the two.
        XCTAssertEqual(cache.components(separatedBy: "memory.image(reference)").count - 1, 2)
        XCTAssertTrue(block(in: cache, from: "nonisolated func memoryImage(for reference: YapArtworkReference) -> UIImage? {").contains("memory.image(reference)"))
        XCTAssertTrue(download.contains("if let image = cachedImage(for: reference) {\n                return (image, .notModified)"))
        XCTAssertTrue(cache.contains("if policy == .ifStale, isCurrent(reference), let image = cachedImage(for: reference) {"))

        // Before a copy is written, the ones the widgets draw are marked as used, so they
        // are never the ones that make room for it.
        let kept = block(in: cache, from: "private func keepCopiesTheWidgetsDraw(in widgetStore: YapSharedStore) {")
        XCTAssertTrue(kept.contains("widgetStore.loadVibesSnapshot()"))
        XCTAssertTrue(kept.contains("vibes.persona?.artworkId"))
        XCTAssertTrue(kept.contains("vibes.days.prefix(YapVibesWidgetSnapshot.recentDayLimit).map(\\.artworkId)"))
        XCTAssertTrue(kept.contains("where widgetStore.hasWidgetArtwork(id: id) {\n            widgetStore.touchWidgetArtwork(id: id)"))
        XCTAssertEqual(YapVibesWidgetSnapshot.recentDayLimit, 3)

        // Never a cover made from a photo Privacy Lock hides.
        let mirror = block(in: cache, from: "private func mirrorForWidgets(_ data: Data, id: String) -> Bool {")
        let privateCheck = try XCTUnwrap(mirror.range(of: "guard !privateIDs.contains(id) else {"))
        let save = try XCTUnwrap(mirror.range(of: "widgetStore.saveWidgetArtwork(jpegData: jpeg, id: id, privateIDs: privateIDs)"))
        XCTAssertLessThan(privateCheck.lowerBound, save.lowerBound)
        XCTAssertTrue(mirror.contains("let privateIDs = widgetStore.privateCoverArtworkIDs()"))
        XCTAssertTrue(mirror.contains("YapWidgetArtwork.thumbnailJPEG(from: data)"))
        let keeps = try XCTUnwrap(mirror.range(of: "keepCopiesTheWidgetsDraw(in: widgetStore)"))
        XCTAssertLessThan(privateCheck.lowerBound, keeps.lowerBound)
        XCTAssertLessThan(keeps.lowerBound, save.lowerBound)
        let refresh = block(in: cache, from: "private func refreshWidgetCopy(of id: String, data: Data? = nil, decoded: UIImage? = nil) {")
        XCTAssertTrue(refresh.contains("if privateIDs.contains(id) {"))
        let notPrivate = try XCTUnwrap(refresh.range(of: "guard !privateIDs.contains(id) else { return }"))

        // The copy is made from the file when there is one a copy can be made from, and
        // from the decoded cover when there is not: iOS empties Caches, memory outlasts it.
        let fromFile = try XCTUnwrap(refresh.range(
            of: "if let data = data ?? (try? Data(contentsOf: imageURL(id), options: .mappedIfSafe)),\n"
                + "           mirrorForWidgets(data, id: id) {\n            return\n        }"
        ))
        let fromMemory = try XCTUnwrap(refresh.range(
            of: "guard let decoded, let lossless = decoded.pngData() else { return }\n"
                + "        mirrorForWidgets(lossless, id: id)"
        ))
        XCTAssertLessThan(notPrivate.lowerBound, fromFile.lowerBound)
        XCTAssertLessThan(fromFile.upperBound, fromMemory.lowerBound)
        // Both go through the one function that writes a copy, which says whether it did:
        // the same size and JPEG, the private check, and room kept for what is drawn.
        XCTAssertTrue(cache.contains("@discardableResult\n    private func mirrorForWidgets(_ data: Data, id: String) -> Bool {"))
        XCTAssertTrue(mirror.contains("guard let jpeg = YapWidgetArtwork.thumbnailJPEG(from: data) else { return false }"))
        XCTAssertTrue(mirror.hasSuffix("announceWidgetArtworkChange()\n        return true\n    }"))
        XCTAssertEqual(cache.components(separatedBy: "saveWidgetArtwork(").count - 1, 1)
        // The cache is an actor, so none of this is on the main thread.
        XCTAssertTrue(cache.contains("\nactor YapArtworkCache {"))
        XCTAssertFalse(cache.contains("@MainActor"))

        // Unpairing takes the copies with the covers.
        let removeAll = block(in: cache, from: "func removeAll() {\n        generation += 1")
        XCTAssertTrue(removeAll.contains("widgetStore.clearWidgetArtwork()"))
        XCTAssertTrue(block(in: cache, from: "private func removeFiles(_ id: String) {").contains("removeWidgetCopy(id)"))
        XCTAssertTrue(block(in: cache, from: "private func removeWidgetCopy(_ id: String) {")
            .contains("widgetStore.removeWidgetArtwork(id: id)"))
        XCTAssertTrue(block(in: cache, from: "func purgePrivateWidgetArtwork() {")
            .contains("widgetStore.purgePrivateWidgetArtwork()"))
        // The cache in Caches copies into the App Group; a cache elsewhere copies nowhere.
        XCTAssertTrue(cache.contains("self.widgetStore = widgetStore ?? (directory == nil ? YapSharedStore.shared : nil)"))
    }

    func testTheReloaderReloadsEverythingAtOnceForPrivacyLock() throws {
        let reloader = code(try source("Yap/Services/YapWidgetReloader.swift"))
        XCTAssertTrue(reloader.contains("WidgetCenter.shared.reloadTimelines(ofKind: $0)"))
        XCTAssertTrue(reloader.contains("WidgetCenter.shared.reloadAllTimelines()"))

        // What happened goes through the coalescer, and "everything" is carried out in
        // the same call: no timer stands between Privacy Lock and the reload.
        let note = block(in: reloader, from: "func note(_ event: YapWidgetReloadEvent) {")
        let decided = try XCTUnwrap(note.range(of: "coalescer.note(event, now: now())"))
        let everything = try XCTUnwrap(note.range(of: "reloadEverything()"))
        let scheduled = try XCTUnwrap(note.range(of: "schedule(outcome.nextDue)"))
        XCTAssertLessThan(decided.lowerBound, everything.lowerBound)
        XCTAssertLessThan(everything.lowerBound, scheduled.lowerBound)
        XCTAssertFalse(note.contains("Task"))
        XCTAssertFalse(note.contains("await"))

        let lock = block(in: reloader, from: "func privacyLockChanged() {")
        XCTAssertTrue(lock.hasPrefix("func privacyLockChanged() {\n        note(.privacyLockChanged)"))
        XCTAssertTrue(lock.contains("purgePrivateWidgetArtwork()"))
        let apply = block(in: reloader, from: "func apply(_ effects: YapPrivacyLockEffects) {")
        XCTAssertTrue(apply.contains("guard effects.refreshesWidgets else { return }"))
        XCTAssertTrue(apply.contains("privacyLockChanged()"))
        XCTAssertTrue(block(in: reloader, from: "func unpaired() {").contains("note(.unpaired)"))
        // What is still waiting is not lost when Yap is suspended.
        XCTAssertTrue(reloader.contains("observe(UIApplication.didEnterBackgroundNotification) { $0.flush() }"))
        XCTAssertTrue(block(in: reloader, from: "func flush() {").contains("coalescer.collectAll(now: now())"))
        XCTAssertTrue(reloader.contains("observe(YapArtworkCache.widgetArtworkDidChange) { $0.note(.vibesChanged) }"))
    }
}

private extension JSONEncoder {
    /// Dates as `YapSharedStore` writes them.
    static var yapStoreDates: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
