import Carbon.HIToolbox
import XCTest

@testable import yap_helper

final class DictationSendLatencyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var container: URL!
    private var folder: URL { container.appendingPathComponent("send-times", isDirectory: true) }

    override func setUpWithError() throws {
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-send-latency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: container)
    }

    private var store: DictationSendLatencyStore { DictationSendLatencyStore(directoryURL: folder) }

    private func sample(
        total: Double = 5, review: Double = 1, edited: Bool = false, recordedAt: Date? = nil
    ) throws -> DictationSendSample {
        try XCTUnwrap(DictationSendSample(
            recordedAt: recordedAt ?? now, startedAt: 10, deliveredAt: 10 + total - review, sentAt: 10 + total,
            wordCount: 3, editedBeforeSend: edited, sendSignal: .returnKey))
    }

    // MARK: The Tracker

    private let slack = "com.tinyspeck.slackmacgap"

    /// A dictation from 100 to 104: two words, eleven characters.
    private func delivered(awaitsAutoSend: Bool = false) -> DictationSendSessionTracker {
        let date = now
        var tracker = DictationSendSessionTracker(wallClock: { date })
        tracker.dictationStarted(at: 100)
        tracker.dictationDelivered(at: 104, wordCount: 2, insertedCharCount: 11, awaitsAutoSend: awaitsAutoSend)
        return tracker
    }

    private func press(
        _ tracker: inout DictationSendSessionTracker, _ keyCode: Int, _ flags: CGEventFlags = [], at time: Double = 106,
        isRepeat: Bool = false, isSynthetic: Bool = false, in bundleID: String? = nil
    ) -> DictationSendSample? {
        tracker.keyPressed(
            DictationSendKeyPress(keyCode: keyCode, flags: flags, isRepeat: isRepeat, isSynthetic: isSynthetic),
            at: time, bundleID: bundleID ?? slack)
    }

    func testReturnMeasuresFromStartToSend() throws {
        for key in [kVK_Return, kVK_ANSI_KeypadEnter] {
            var tracker = delivered()
            let sent = try XCTUnwrap(press(&tracker, key, at: 106.5))
            XCTAssertEqual(sent.startToDeliveredSeconds, 4)
            XCTAssertEqual(sent.deliveredToSendSeconds, 2.5)
            XCTAssertEqual(sent.startToSendSeconds, 6.5)
            XCTAssertEqual(sent.wordCount, 2)
            XCTAssertFalse(sent.editedBeforeSend)
            XCTAssertEqual(sent.sendSignal, .returnKey)
            XCTAssertEqual(sent.platform, "macos")
            XCTAssertNil(press(&tracker, key, at: 107), "Return again is not another send")
        }
    }

    func testShiftReturnIsANewLineAndCommandReturnSends() throws {
        var tracker = delivered()
        for flags in [.maskShift, .maskAlternate, .maskControl, [.maskShift, .maskCommand]] as [CGEventFlags] {
            XCTAssertNil(press(&tracker, kVK_Return, flags))
        }
        XCTAssertTrue(tracker.isAwaitingSend)
        let sent = try XCTUnwrap(press(&tracker, kVK_Return, .maskCommand, at: 107))
        XCTAssertEqual(sent.sendSignal, .cmdReturn)
        XCTAssertEqual(sent.startToSendSeconds, 7)
        XCTAssertTrue(sent.editedBeforeSend)
    }

    func testReturnInADocumentIsANewLine() throws {
        var tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Return, in: "com.apple.Notes"))
        XCTAssertNotNil(press(&tracker, kVK_Return, .maskCommand, in: "com.apple.Notes"))
    }

    func testAHeldReturnIsNotASend() {
        var tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Return, isRepeat: true))
        XCTAssertTrue(tracker.isAwaitingSend)
    }

    func testTypingAndDeletingAreEditsAndMovingIsNot() throws {
        for key in [kVK_ANSI_Q, kVK_Space, kVK_Delete, kVK_ForwardDelete] {
            var tracker = delivered()
            XCTAssertNil(press(&tracker, key))
            XCTAssertTrue(try XCTUnwrap(press(&tracker, kVK_Return)).editedBeforeSend, "\(key)")
        }
        var tracker = delivered()
        for key in [kVK_LeftArrow, kVK_End, kVK_Escape, kVK_Tab] { XCTAssertNil(press(&tracker, key)) }
        XCTAssertNil(press(&tracker, kVK_ANSI_C, .maskCommand))
        XCTAssertNil(press(&tracker, kVK_ANSI_4, [.maskCommand, .maskShift]))
        XCTAssertFalse(try XCTUnwrap(press(&tracker, kVK_Return)).editedBeforeSend)
    }

    func testADraftTakenOutAgainWasNotSent() {
        var tracker = delivered()
        for _ in 0..<10 { XCTAssertNil(press(&tracker, kVK_Delete)) }
        XCTAssertTrue(tracker.isAwaitingSend)
        XCTAssertNil(press(&tracker, kVK_Delete))
        XCTAssertFalse(tracker.isAwaitingSend)

        tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Delete, .maskAlternate))
        XCTAssertNil(press(&tracker, kVK_Delete, .maskAlternate))
        XCTAssertFalse(tracker.isAwaitingSend)

        tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Delete, .maskCommand))
        XCTAssertFalse(tracker.isAwaitingSend)

        let replacements: [(Int, CGEventFlags)] = [
            (kVK_Delete, CGEventFlags()), (kVK_ANSI_X, .maskCommand), (kVK_ANSI_Q, CGEventFlags()),
        ]
        for (key, flags) in replacements {
            tracker = delivered()
            XCTAssertNil(press(&tracker, kVK_ANSI_A, .maskCommand))
            XCTAssertNil(press(&tracker, key, flags))
            XCTAssertFalse(tracker.isAwaitingSend, "Select All, then \(key)")
        }
    }

    func testShortcutsThatLeaveTheDraftDropIt() {
        let shortcuts: [(Int, CGEventFlags)] = [
            (kVK_ANSI_K, .maskCommand), (kVK_ANSI_F, .maskCommand), (kVK_ANSI_Grave, .maskCommand),
            (kVK_Space, .maskCommand), (kVK_ANSI_1, .maskCommand), (kVK_ANSI_C, .maskControl),
        ]
        for (key, flags) in shortcuts {
            var tracker = delivered()
            XCTAssertNil(press(&tracker, key, flags))
            XCTAssertNil(press(&tracker, kVK_Return), "\(key)")
        }
    }

    func testYapsOwnReturnIsAnAutoSend() throws {
        var tracker = delivered(awaitsAutoSend: true)
        XCTAssertNil(press(&tracker, kVK_ANSI_V, .maskCommand, at: 104.01, isSynthetic: true), "The paste")
        let sent = try XCTUnwrap(press(&tracker, kVK_Return, at: 104.2, isSynthetic: true))
        XCTAssertEqual(sent.sendSignal, .voiceAutoSend)
        XCTAssertEqual(sent.startToSendSeconds, 4.2, accuracy: 1e-9)
        XCTAssertFalse(sent.editedBeforeSend)

        tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Return, isSynthetic: true), "Not asked for")
        XCTAssertTrue(tracker.isAwaitingSend)
    }

    func testADraftIsKeptForNinetySeconds() {
        var tracker = delivered()
        XCTAssertNotNil(press(&tracker, kVK_Return, at: 194))
        tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_Return, at: 194.01))
        XCTAssertFalse(tracker.isAwaitingSend)
    }

    func testPrivacyAtAnyPointRecordsNothing() {
        var tracker = DictationSendSessionTracker()
        tracker.isPrivacyLocked = true
        tracker.dictationStarted(at: 1)
        tracker.isPrivacyLocked = false
        tracker.dictationDelivered(at: 2, wordCount: 1, insertedCharCount: 4)
        XCTAssertFalse(tracker.isAwaitingSend)

        tracker.dictationStarted(at: 4)
        tracker.isPrivacyLocked = true
        tracker.dictationDelivered(at: 5, wordCount: 1, insertedCharCount: 4)
        XCTAssertFalse(tracker.isAwaitingSend)

        tracker = delivered()
        tracker.isPrivacyLocked = true
        XCTAssertNil(press(&tracker, kVK_Return))
        tracker.isPrivacyLocked = false
        XCTAssertNil(press(&tracker, kVK_Return))
    }

    func testAClockThatCannotBeRightDropsTheDraft() {
        for bad in [103, -1, .nan, .infinity, -.infinity] as [Double] {
            var tracker = delivered()
            XCTAssertNil(press(&tracker, kVK_Return, at: bad), "\(bad)")
            XCTAssertFalse(tracker.isAwaitingSend, "\(bad)")

            tracker.dictationStarted(at: 104)
            tracker.dictationDelivered(at: bad, wordCount: 1, insertedCharCount: 4)
            XCTAssertFalse(tracker.isAwaitingSend, "\(bad)")
        }
        var tracker = delivered()
        XCTAssertNil(press(&tracker, kVK_ANSI_Q, at: 110))
        XCTAssertNil(press(&tracker, kVK_Return, at: 109))
    }

    // MARK: In The App

    private final class World {
        var time = 100.0
        var front: pid_t? = 7
        var isPrivate = false
        var isConfirmedUnlocked = true
        var isSecureInputOn = false
        /// The apps in which a password field has the keyboard.
        var secureFields: Set<pid_t> = []
        var fieldChecks: [pid_t] = []
        var answersAtStart = true
        var saved: [DictationSendSample] = []
    }

    private func timer(_ world: World) -> DictationSendTimer {
        DictationSendTimer(
            now: { world.time }, frontmostPID: { world.front }, isPrivate: { world.isPrivate },
            isConfirmedUnlocked: { world.isConfirmedUnlocked },
            isSecureInputOn: { world.isSecureInputOn },
            isSecureField: {
                world.fieldChecks.append($0)
                return world.secureFields.contains($0)
            },
            checkAtStart: { check, done in if world.answersAtStart { done(check()) } },
            watchesClicks: false, save: { world.saved.append($0) })
    }

    private func dictate(
        _ timer: DictationSendTimer, _ world: World, landing: DictationSendTimer.Landing = .landed,
        action: PostPasteAction? = nil
    ) {
        world.time = 100
        timer.started(at: 100)
        world.time = 103
        timer.delivered("on my way", landing: landing, pid: 7, bundleID: slack, action: action)
        world.time = 105
    }

    private let returnKey = DictationSendKeyPress(keyCode: kVK_Return)

    func testASentDictationIsSaved() throws {
        let world = World()
        let timer = timer(world)
        dictate(timer, world)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved.map(\.startToSendSeconds), [5])
        XCTAssertEqual(world.saved.first?.wordCount, 3)
    }

    func testAnotherAppInFrontDropsTheDraft() {
        let world = World()
        let timer = timer(world)
        dictate(timer, world)
        timer.appActivated(pid: 7)
        world.front = 8
        timer.keyPressed(returnKey)
        world.front = 7
        timer.keyPressed(returnKey)

        dictate(timer, world)
        timer.appActivated(pid: 8)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved, [])
    }

    func testACancelledOrPrivateDictationIsNotSaved() {
        let world = World()
        let timer = timer(world)
        dictate(timer, world)
        timer.cancel()
        timer.keyPressed(returnKey)

        dictate(timer, world)
        world.isPrivate = true
        timer.keyPressed(returnKey)

        dictate(timer, world)
        world.isPrivate = false
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved, [])
    }

    /// Goes through a dictation with `change` made before one of its steps, and undone after it.
    private func isSaved(_ change: (World, Bool) -> Void, at step: Int, landing: DictationSendTimer.Landing = .landed) -> Bool {
        let world = World()
        let timer = timer(world)
        let steps: [() -> Void] = [
            { timer.started(at: 100) },
            {
                world.time = 103
                timer.delivered("on my way", landing: landing, pid: 7, bundleID: self.slack)
            },
            {
                world.time = 105
                timer.keyPressed(self.returnKey)
            },
            { timer.deliveryResolved(landed: true) },
        ]
        for (index, run) in steps.enumerated() {
            if index == step { change(world, true) }
            run()
            if index == step { change(world, false) }
        }
        return !world.saved.isEmpty
    }

    func testNothingIsTimedInAPasswordFieldOrUnderSecureInput() {
        let secureInput = { (world: World, on: Bool) in world.isSecureInputOn = on }
        let secureField = { (world: World, on: Bool) in world.secureFields = on ? [7] : [] }
        let privacy = { (world: World, on: Bool) in world.isPrivate = on }
        for (name, change) in [("secure input", secureInput), ("password field", secureField), ("privacy", privacy)] {
            for step in 0..<3 {
                XCTAssertFalse(isSaved(change, at: step), "\(name), step \(step)")
            }
        }
        // Sent before the paste was known to have landed, and saved only then.
        XCTAssertFalse(isSaved(secureInput, at: 3, landing: .unconfirmed))
        XCTAssertTrue(isSaved({ _, _ in }, at: 0))
        XCTAssertTrue(isSaved({ _, _ in }, at: 0, landing: .unconfirmed))
        // A password field in some other app is no matter.
        XCTAssertTrue(isSaved({ world, on in world.secureFields = on ? [8] : [] }, at: 1))
    }

    func testNothingIsTimedUnlessTheSettingsFileSaysItMayBe() {
        let unknown = { (world: World, on: Bool) in world.isConfirmedUnlocked = !on }
        XCTAssertFalse(isSaved(unknown, at: 0), "At the start")
        XCTAssertFalse(isSaved(unknown, at: 1), "When the text lands")
    }

    func testAFieldThatIsNotKnownInTimeIsNotTimed() {
        let world = World()
        world.answersAtStart = false
        let timer = timer(world)
        dictate(timer, world)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved, [])
    }

    func testOnlyTheKeyThatSendsWaitsForTheFieldToBeChecked() {
        let world = World()
        let timer = timer(world)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.fieldChecks, [])
        dictate(timer, world)
        XCTAssertEqual(world.fieldChecks, [7, 7], "At the start and where the text landed")
        for _ in 0..<5 { timer.keyPressed(DictationSendKeyPress(keyCode: kVK_ANSI_Q)) }
        XCTAssertEqual(world.fieldChecks.count, 2)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.fieldChecks.count, 3)
        XCTAssertEqual(world.saved.count, 1)
    }

    func testWhatCountsAsAPasswordField() {
        func isSecure(role: (AXError, String?), subrole: (AXError, String?)) -> Bool {
            DictationSendSecureField.isSecure { $0 == kAXRoleAttribute ? role : subrole }
        }
        let password = "AXSecureTextField"
        XCTAssertTrue(isSecure(role: (.success, "AXTextField"), subrole: (.success, password)))
        XCTAssertTrue(isSecure(role: (.success, password), subrole: (.noValue, nil)))
        XCTAssertFalse(isSecure(role: (.success, "AXTextArea"), subrole: (.noValue, nil)))
        XCTAssertFalse(isSecure(role: (.success, "AXTextField"), subrole: (.attributeUnsupported, nil)))
        // An app that does not answer may be hiding one.
        XCTAssertTrue(isSecure(role: (.success, "AXTextField"), subrole: (.cannotComplete, nil)))
        XCTAssertTrue(isSecure(role: (.cannotComplete, nil), subrole: (.noValue, nil)))
        XCTAssertFalse(DictationSendSecureField.saysThereIsNone(.apiDisabled))
    }

    func testOnlyTextThatWentInIsTimed() {
        let world = World()
        let timer = timer(world)
        dictate(timer, world, landing: .notInserted)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved, [])

        // Sent before the paste was known to have landed.
        dictate(timer, world, landing: .unconfirmed)
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved, [])
        timer.deliveryResolved(landed: true)
        XCTAssertEqual(world.saved.count, 1)

        dictate(timer, world, landing: .unconfirmed)
        timer.keyPressed(returnKey)
        timer.deliveryResolved(landed: false)
        XCTAssertEqual(world.saved.count, 1)
    }

    func testVoiceCommandsAfterTheText() {
        let world = World()
        let timer = timer(world)
        dictate(timer, world, action: .pressReturn)
        timer.keyPressed(DictationSendKeyPress(keyCode: kVK_Return, isSynthetic: true))
        XCTAssertEqual(world.saved.map(\.sendSignal), [.voiceAutoSend])

        dictate(timer, world, action: PostPasteAction(action: .clearField))
        timer.keyPressed(returnKey)
        XCTAssertEqual(world.saved.count, 1)
    }

    func testTheEventTapReportsKeysThatGoOn() throws {
        let monitor = HotkeyMonitor(specs: [try HotkeySpec.parse("f18")])
        var seen: [DictationSendKeyPress] = []
        monitor.onKeyPassedThrough = { seen.append($0) }
        func send(_ code: Int, synthetic: Bool = false, flags: CGEventFlags = []) throws {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true))
            event.flags = flags
            if synthetic { event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag) }
            _ = monitor.handle(type: .keyDown, event: event)
        }
        try send(kVK_F18)
        XCTAssertEqual(seen, [], "The hotkey itself goes no further")
        try send(kVK_Return, flags: .maskCommand)
        try send(kVK_Return, synthetic: true)
        XCTAssertEqual(seen.map(\.keyCode), [kVK_Return, kVK_Return])
        XCTAssertEqual(seen.map(\.isSynthetic), [false, true])
        XCTAssertTrue(seen[0].flags.contains(.maskCommand))
    }

    // MARK: Figures

    func testAverageMedianAndP90() throws {
        let samples = try (1...10).map { try sample(total: Double($0) + 1, review: 1, edited: $0 > 7) }
        let stats = DictationSendLatencyStats(samples: samples.reversed())
        XCTAssertEqual(stats.sampleCount, 10)
        XCTAssertEqual(try XCTUnwrap(stats.averageStartToSendSeconds), 6.5, accuracy: 1e-9)
        XCTAssertEqual(stats.medianStartToSendSeconds, 6.5)
        XCTAssertEqual(stats.p90StartToSendSeconds, 10)
        XCTAssertEqual(try XCTUnwrap(stats.averageDeliverySeconds), 5.5, accuracy: 1e-9)
        XCTAssertEqual(stats.averageReviewToSendSeconds, 1)
        XCTAssertEqual(try XCTUnwrap(stats.uneditedSendRate), 0.7, accuracy: 1e-9)

        let one = DictationSendLatencyStats(samples: [samples[0]])
        XCTAssertEqual(one.medianStartToSendSeconds, 2)
        XCTAssertEqual(one.p90StartToSendSeconds, 2)
        XCTAssertNil(DictationSendLatencyStats(samples: []).averageStartToSendSeconds)
    }

    func testWindows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let samples = try [0.0, 2, 20, 60].map { try sample(recordedAt: now.addingTimeInterval(-$0 * 86_400)) }
        let summary = DictationSendLatencySummary(samples: samples, now: now, calendar: calendar)
        XCTAssertEqual(summary.today.sampleCount, 1)
        XCTAssertEqual(summary.last7Days.sampleCount, 2)
        XCTAssertEqual(summary.last30Days.sampleCount, 3)
        XCTAssertEqual(summary.sampleCount, 4)
        XCTAssertEqual(summary.averageStartToSendSeconds, 5)
    }

    // MARK: The Settings File

    /// Whether a send is recorded with this as Yap's settings file, `nil` for none.
    private func isRecorded(config: Data?, line: UInt = #line) throws -> Bool {
        let place = container.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent("config.json")
        try config?.write(to: url)
        return try isRecorded(configAt: url, line: line)
    }

    private func isRecorded(configAt url: URL, line: UInt = #line) throws -> Bool {
        let store = DictationSendLatencyStore(
            directoryURL: url.deletingLastPathComponent().appendingPathComponent("send-times", isDirectory: true))
        let recent = try sample(recordedAt: Date())
        let summary = try DictationSendLatencyStore.record(recent, config: url, in: store)
        XCTAssertEqual(store.load().map(\.id), summary == nil ? [] : [recent.id], line: line)
        XCTAssertEqual(
            FileManager.default.fileExists(atPath: store.directoryURL.path), summary != nil,
            "Nothing is written, not even a folder", line: line)
        XCTAssertEqual(Config.reasonNotToTimeSends(from: url) == nil, summary != nil, line: line)
        return summary != nil
    }

    /// The file as Yap writes it, with `change` made to its JSON.
    private func config(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        let url = container.appendingPathComponent("\(UUID().uuidString).json")
        Config().save(to: url)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private let vault = "ambientEncryptWithSecureEnclave"

    func testASendIsRecordedWhenTheSettingsFileSaysNothingIsLocked() throws {
        XCTAssertTrue(try isRecorded(config: config()))
    }

    func testNoSendIsRecordedWhenTheSettingsFileSaysNotTo() throws {
        XCTAssertFalse(try isRecorded(config: config { $0[self.vault] = true }))
        XCTAssertFalse(try isRecorded(config: config { $0["history"] = false }))
    }

    func testNoSendIsRecordedWhenTheSettingsFileIsDamaged() throws {
        let good = try config()
        let damaged: [(String, Data)] = [
            ("empty", Data()),
            ("cut short", good.dropLast(20)),
            ("not an object", Data("[]".utf8)),
            ("nothing in it", Data("{}".utf8)),
            ("does not mention the vault", try config { $0[self.vault] = nil }),
            ("the vault is null", try config { $0[self.vault] = NSNull() }),
            ("the vault is text", try config { $0[self.vault] = "true" }),
            ("the vault is a number", try config { $0[self.vault] = 1 }),
            ("does not mention history", try config { $0["history"] = nil }),
            ("history is text", try config { $0["history"] = "false" }),
        ]
        for (name, data) in damaged {
            XCTAssertFalse(try isRecorded(config: data), name)
        }
    }

    /// Yap keeps Privacy Mute in the running app and writes none of these. A file that has one
    /// all the same is believed, unless it says in so many words that nothing is muted.
    func testNoSendIsRecordedWhenTheSettingsFileHasAPrivacyMute() throws {
        func file(_ mute: String) -> Data {
            Data("{\"history\":true,\"ambientEncryptWithSecureEnclave\":false\(mute)}".utf8)
        }
        for mute in [
            #","privacyMuted":true"#, #","privacyMuted":"yes""#, #","privacyMuted":"false""#,
            #","privacyMuted":0"#, #","privacyMuted":1"#, #","privacyMuted":null"#,
            #","privacyMuted":[]"#, #","privacyMuted":{}"#,
            #","privacyMuteUntil":4102444800"#, #","privacyMuteUntil":"2100-01-01T00:00:00Z""#,
            #","privacyMuted":false,"ambientPrivacyMuteUntil":4102444800"#,
        ] {
            XCTAssertFalse(try isRecorded(config: file(mute)), mute)
        }
        for mute in ["", #","privacyMuted":false"#, #","privacyMuted":false,"privacyMuteUntil":null"#] {
            XCTAssertTrue(try isRecorded(config: file(mute)), mute)
        }
        // Yap's own file, which has many more settings in it.
        XCTAssertFalse(try isRecorded(config: config { $0["privacyMuted"] = true }))
    }

    /// `JSONDecoder` takes the first of the two and `yap`, in JavaScript, the last. A file that
    /// says both does not say that nothing is locked.
    func testNoSendIsRecordedWhenTheSettingsFileSaysTheSameThingTwice() throws {
        let start = #"{"history":true,"ambientEncryptWithSecureEnclave":false"#
        for json in [
            start + #","privacyMuted":false,"privacyMuted":true}"#,
            start + #","privacyMuted":true,"privacyMuted":false}"#,
            start + #","privacyMuted":false,"\u0070rivacyMuted":true}"#,
            start + #","privacyMuteUntil":null,"privacyMuteUntil":1}"#,
            start + #","ambientPrivacyMuteUntil":null,"ambientPrivacyMuteUntil":1}"#,
            #"{"history":true,"history":false,"ambientEncryptWithSecureEnclave":false}"#,
            start + #","history":false}"#,
            start + #","ambientEncryptWithSecureEnclave":true}"#,
            start + #","\u0061mbientEncryptWithSecureEnclave":true}"#,
            start + #","other":{"x":1,"x":2}}"#,
            start + "} {}",
        ] {
            XCTAssertFalse(try isRecorded(config: Data(json.utf8)), json)
        }
        // The same name in two places is not the same key.
        for json in [
            start + #","a":{"x":1},"b":{"x":2}}"#,
            start + #","a":{"privacyMuted":true,"history":false},"b":"\"history\":false"}"#,
        ] {
            XCTAssertTrue(try isRecorded(config: Data(json.utf8)), json)
        }
        // Yap's own file, which has many more settings in it.
        let own = try config()
        XCTAssertTrue(try isRecorded(config: own))
        XCTAssertFalse(try isRecorded(config: own.dropLast() + Data(#","history":false}"#.utf8)))
    }

    /// The files are read with `JSONDecoder`, which takes the first of two equal keys.
    func testJSONWithTwoReadingsIsTold() {
        let one = [
            "{}", "[]", "0", " \t\r\n{ \"a\" : 1 } \n", #"{"a":{"x":1},"b":{"x":2}}"#, #"{"a":{"a":{"a":1}}}"#,
            #"{"x":1,"a":[{"x":1},{"x":2}]}"#, #"{"a":"a","b":"a"}"#, #"["a","a"]"#, #"{"a":1,"A":2,"":3}"#,
            #"{"a":"\"a\":1,\"a\":2}","b":"\\"}"#, #"{"a\"":1,"a":2,"a\\":3,"a\\\"":4}"#,
            #"{"a":[-0,0.5,-1.25e+10,1E-2,10],"b":[true,false,null]}"#,
            #"{"\b\f\n\r\t\/":"\u00e9\uD83D\ude00é😀"}"#, #"{"\\u0061":1,"a":2}"#, #"{"a\u0000":1,"a":2}"#,
        ]
        for json in one {
            XCTAssertTrue(StrictJSON.hasOneReading(Data(json.utf8)), json)
        }
        let twoOrNone = [
            #"{"a":1,"a":1}"#, #"{"a":1,"b":2,"a":3}"#, #"{"b":{"a":1,"a":2}}"#, #"[{"a":1,"a":2}]"#,
            #"{"a":{"x":1},"b":2,"a":{"y":1}}"#, #"{"":1,"":2}"#,
            #"{"a":1,"\u0061":2}"#, #"{"\u0061":1,"a":2}"#, #"{"\u004a":1,"\u004A":2}"#,
            #"{"a\"":1,"a\u0022":2}"#, #"{"a\\":1,"a\u005C":2}"#, #"{"/":1,"\/":2}"#, #"{"\n":1,"\u000a":2}"#,
            #"{"é":1,"\u00E9":2}"#, #"{"😀":1,"\uD83D\uDE00":2}"#,
            // The same letter to a Swift `String`, and so to the decoders.
            #"{"\u00E9":1,"e\u0301":2}"#,
            "", " ", "{", "}", "[", "{} {}", "{}x", "{},", #"{"a":1"#, #"{"a":1,}"#, "[1,]", "[,1]", "[1 2]",
            #"{"a"}"#, #"{"a":}"#, #"{"a" 1}"#, "{a:1}", "{1:1}", "{'a':1}", #"{"a":1 "b":2}"#, "[1}", "{}//",
            "tru", "True", "NaN", "Infinity", "-", "+1", "01", "1.", ".5", "1e", "1e+", "0x1", "--1",
            #"""#, #""a"#, #""\"#, #""\x""#, #""\u12""#, #""\u12G4""#, #""\u+123""#, "\"\n\"", "\"\0\"", "{}\0",
            #""\uD83D""#, #""\uDE00""#, #""\uD83DA""#, #""\uD83Dx""#, #""\uDE00\uD83D""#, "\u{FEFF}{}",
        ]
        for json in twoOrNone {
            XCTAssertFalse(StrictJSON.hasOneReading(Data(json.utf8)), json)
        }
        XCTAssertFalse(StrictJSON.hasOneReading(Data([0x22, 0xFF, 0x22])), "Not UTF-8")
        XCTAssertFalse(StrictJSON.hasOneReading(#"{"a":1}"#.data(using: .utf16)!), "Not UTF-8 either")
    }

    func testSettingsMayNestAHundredDeepAndNoDeeper() {
        // `count` containers in all, the last of them `innermost`.
        func nested(_ count: Int, _ open: String, _ innermost: String, _ close: String) -> Data {
            Data((String(repeating: open, count: count - 1) + innermost
                + String(repeating: close, count: count - 1)).utf8)
        }
        for (open, innermost, close) in [
            ("[", "[]", "]"), ("[", "[1]", "]"), ("[", "{}", "]"), ("[", #"{"a":1}"#, "]"),
            (#"{"a":"#, "{}", "}"), (#"{"a":"#, #"{"a":1}"#, "}"), (#"{"a":"#, "[]", "}"), (#"{"a":"#, "[1]", "}"),
        ] {
            let shape = open + innermost + close
            XCTAssertTrue(StrictJSON.hasOneReading(nested(100, open, innermost, close)), shape)
            XCTAssertFalse(StrictJSON.hasOneReading(nested(101, open, innermost, close)), shape)
            XCTAssertFalse(StrictJSON.hasOneReading(nested(100_000, open, innermost, close)), "\(shape): refused, not a crash")
        }
    }

    func testNoSendIsRecordedWhenThereIsNoSettingsFile() throws {
        XCTAssertFalse(try isRecorded(config: nil))
    }

    func testNoSendIsRecordedWhenTheSettingsFileCannotBeRead() throws {
        let place = container.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent("config.json")
        try config().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertFalse(try isRecorded(configAt: url))
    }

    /// `yap off` and the like write one switch over a file they cannot read. What is there then
    /// is in order, and has forgotten that Ambient was locked.
    func testNoSendIsRecordedAfterOneSwitchReplacedADamagedFile() throws {
        let place = container.appendingPathComponent("replaced", isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent("config.json")
        try config { $0[self.vault] = true }.dropLast(20).write(to: url)
        Config.persist("paused", false, to: url)
        XCTAssertFalse(Config.load(from: url).ambientEncryptWithSecureEnclave)
        XCTAssertFalse(try isRecorded(configAt: url))
    }

    // MARK: The Store

    func testSamplesComeBackAsTheyWere() throws {
        XCTAssertEqual(store.load(now: now), [])
        let first = try sample(total: 4.123456789)
        try store.append(first, now: now)
        XCTAssertEqual(try store.append(first, now: now).sampleCount, 1, "The same sample twice is one")
        XCTAssertEqual(store.load(now: now), [first])
    }

    func testOnlyNumbersAreWritten() throws {
        try store.append(try sample(), now: now)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "samples"])
        let entry = try XCTUnwrap((json["samples"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(entry.keys), [
            "id", "recordedAt", "startToDeliveredSeconds", "deliveredToSendSeconds", "startToSendSeconds",
            "wordCount", "editedBeforeSend", "sendSignal", "platform"
        ])
        let strings = entry.filter { $0.value is String }
        XCTAssertEqual(Set(strings.keys), ["id", "sendSignal", "platform"])
        let mode = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testOldAndExcessSamplesGo() throws {
        let old = try sample(recordedAt: now.addingTimeInterval(-91 * 86_400))
        try store.append(old, now: now)
        XCTAssertEqual(store.load(now: now), [])

        let full = try (0..<DictationSendLatencyStore.maximumSamples).map {
            try sample(total: 5.123456789012345, review: 1.234567890123456, recordedAt: now.addingTimeInterval(Double($0 - 3_000)))
        }
        let list = String(decoding: try JSONEncoder().encode(full), as: UTF8.self)
        let file = Data("{\"version\":1,\"samples\":\(list)}".utf8)
        XCTAssertLessThan(file.count, DictationSendLatencyStore.maximumFileBytes * 3 / 4)
        try file.write(to: store.fileURL)
        let newest = try sample()
        XCTAssertEqual(try store.append(newest, now: now).sampleCount, DictationSendLatencyStore.maximumSamples)
        let kept = store.load(now: now)
        XCTAssertEqual(kept.last, newest)
        XCTAssertEqual(kept.first, full[1], "The oldest made way")
    }

    func testDamagedAndOversizedFilesAreNotRead() throws {
        try store.append(try sample(), now: now)
        try Data("{\"version\":1,\"samp".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load(now: now), [])
        XCTAssertEqual(try store.append(try sample(), now: now).sampleCount, 1)

        var valid = try Data(contentsOf: store.fileURL)
        valid.append(Data(repeating: 0x20, count: DictationSendLatencyStore.maximumFileBytes))
        try valid.write(to: store.fileURL)
        XCTAssertEqual(store.load(now: now), [])
    }

    func testOneBadEntryDoesNotTakeTheOthers() throws {
        let good = try sample()
        let entry = String(decoding: try JSONEncoder().encode(good), as: UTF8.self)
        let entries = [
            entry,
            entry.replacingOccurrences(of: "returnKey", with: "telepathy"),
            entry.replacingOccurrences(of: "\"wordCount\":3", with: "\"wordCount\":-3"),
            entry.replacingOccurrences(of: "\"startToSendSeconds\":5", with: "\"startToSendSeconds\":-5")
        ]
        XCTAssertEqual(Set(entries).count, 4)
        try store.append(good, now: now)
        try Data("{\"version\":1,\"samples\":[\(entries.joined(separator: ","))]}".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load(now: now), [good])
    }

    func testResetClearsAndKeepsOutWhatWasStillOnItsWay() throws {
        try store.append(try sample(), now: now)
        try store.reset(now: now)
        XCTAssertEqual(store.load(now: now), [])
        let late = try sample(recordedAt: now.addingTimeInterval(-1))
        XCTAssertEqual(try store.append(late, now: now.addingTimeInterval(1)).sampleCount, 0)
        let after = try sample(recordedAt: now.addingTimeInterval(1))
        XCTAssertEqual(try store.append(after, now: now.addingTimeInterval(1)).sampleCount, 1)
    }

    func testLinksAreRefused() throws {
        let manager = FileManager.default
        let elsewhere = container.appendingPathComponent("elsewhere", isDirectory: true)
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let target = elsewhere.appendingPathComponent("target")
        let original = Data("not Yap's".utf8)
        try original.write(to: target)

        // The folder.
        try manager.createSymbolicLink(at: store.directoryURL, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try store.append(try sample(), now: now)) {
            XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: elsewhere.path), ["target"])
        try manager.removeItem(at: store.directoryURL)

        // The file, then the lock.
        for name in [DictationSendLatencyStore.fileName, DictationSendLatencyStore.lockName] {
            try manager.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
            let link = store.directoryURL.appendingPathComponent(name)
            try manager.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertThrowsError(try store.append(try sample(), now: now), name) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation)
            }
            XCTAssertEqual(store.load(now: now), [])
            XCTAssertEqual(try Data(contentsOf: target), original)
            try manager.removeItem(at: store.directoryURL)
        }
    }

    func testAnotherProcessWithTheLockIsWaitedForButNotForever() throws {
        try store.append(try sample(), now: now)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        let lock = store.directoryURL.appendingPathComponent(DictationSendLatencyStore.lockName)
        // Says so once it has the lock, and holds it until its input closes.
        holder.arguments = ["-k", lock.path, "/bin/sh", "-c", "echo held; cat"]
        let input = Pipe()
        let output = Pipe()
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 5), Data("held\n".utf8))

        let impatient = DictationSendLatencyStore(directoryURL: folder, lockTimeout: 0.05)
        XCTAssertThrowsError(try impatient.append(try sample(), now: now)) {
            XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .busy)
        }
        XCTAssertEqual(impatient.load(now: now).count, 1, "Reading needs no lock")

        try input.fileHandleForWriting.close()
        holder.waitUntilExit()
        XCTAssertEqual(try impatient.append(try sample(), now: now).sampleCount, 2)
    }

    func testLinksOnTheWayToTheFolderAreRefused() throws {
        let manager = FileManager.default
        let elsewhere = container.appendingPathComponent("elsewhere", isDirectory: true)
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let nowhere = container.appendingPathComponent("nowhere", isDirectory: true)
        let link = container.appendingPathComponent("link", isDirectory: true)

        for (target, name) in [(elsewhere, "live"), (nowhere, "dangling")] {
            try manager.createSymbolicLink(at: link, withDestinationURL: target)
            // Right above the folder, and further up with a folder between them still to be made.
            for parent in [link, link.appendingPathComponent("a/b", isDirectory: true)] {
                let store = DictationSendLatencyStore(directoryURL: parent.appendingPathComponent("send-times", isDirectory: true), lockTimeout: 2)
                XCTAssertThrowsError(try store.append(try sample(), now: now), name) {
                    XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, name)
                }
                XCTAssertThrowsError(try store.reset(now: now), name)
                XCTAssertEqual(store.load(now: now), [])
            }
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: elsewhere.path), [], name)
            XCTAssertFalse(manager.fileExists(atPath: nowhere.path), name)
            try manager.removeItem(at: link)
        }

        // What was there before the link still is not read through it.
        let real = elsewhere
        let there = { (parent: URL) in DictationSendLatencyStore(directoryURL: parent.appendingPathComponent("send-times", isDirectory: true), lockTimeout: 2) }
        try there(real).append(try sample(), now: now)
        try manager.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertEqual(there(real).load(now: now).count, 1)
        XCTAssertEqual(there(link).load(now: now), [])
    }

    func testAPathThatGoesBackUpIsRefused() throws {
        let manager = FileManager.default
        let there = { (path: String) in
            DictationSendLatencyStore(directoryURL: URL(fileURLWithPath: path, isDirectory: true), lockTimeout: 2)
        }
        let inside = container.appendingPathComponent("inside", isDirectory: true)
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        // Samples that a path going back up would reach.
        let real = container.appendingPathComponent("real", isDirectory: true)
        try there(real.path).append(try sample(), now: now)
        let file = there(real.path).fileURL
        let original = try Data(contentsOf: file)
        let before = try manager.subpathsOfDirectory(atPath: container.path).sorted()

        let name = container.lastPathComponent
        // Typed: Swift 6.2 gives up on it otherwise.
        let paths: [String] = [
            inside.path + "/../real", inside.path + "/../new", inside.path + "/missing/../../new",
            inside.path + "/..", container.path + "/../\(name)/real",
            "/tmp/../tmp/\(name)", "/var/../var/tmp/\(name)"
        ]
        for path in paths {
            let store = there(path)
            XCTAssertTrue(store.directoryURL.path.contains("/.."), "Still there to be refused: \(path)")
            XCTAssertThrowsError(try store.append(try sample(), now: now), path) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertThrowsError(try store.reset(now: now), path) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertEqual(store.load(now: now), [], path)
        }
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: container.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: file), original)
        for root in ["/tmp", "/var/tmp"] {
            XCTAssertFalse(manager.fileExists(atPath: "\(root)/\(name)"))
        }

        // Only a component that is exactly that. Dots in a name are a name.
        XCTAssertEqual(try there(container.path + "/..a/b..").append(try sample(), now: now).sampleCount, 1)
    }

    /// Swift takes `/` and the accent after it for one character. The system does not.
    func testAnAccentAfterASlashDoesNotHideTheWayBackUp() throws {
        let manager = FileManager.default
        let there = { (path: String) in
            DictationSendLatencyStore(directoryURL: URL(fileURLWithPath: path, isDirectory: true), lockTimeout: 2)
        }
        let inside = container.appendingPathComponent("sandbox/sub", isDirectory: true)
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        // What the path leads to, with samples in it. No "..", so this name is only a name.
        let real = there(container.path + "/sandbox/\u{301}escape")
        try real.append(try sample(), now: now)
        XCTAssertEqual(real.load(now: now).count, 1)
        let original = try Data(contentsOf: real.fileURL)
        let before = try manager.subpathsOfDirectory(atPath: container.path).sorted()

        for path in [
            inside.path + "/../\u{301}escape", inside.path + "/../\u{301}new",
            inside.path + "/missing/../../\u{301}new"
        ] {
            let store = there(path)
            XCTAssertTrue(Array(store.directoryURL.path.utf8).split(separator: 0x2F).contains([0x2E, 0x2E]), path)
            XCTAssertThrowsError(try store.append(try sample(), now: now), path) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertThrowsError(try store.reset(now: now), path) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertEqual(store.load(now: now), [], path)
        }
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: container.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: real.fileURL), original)
    }

    func testAPathIsSplitWhereTheSystemSplitsIt() throws {
        let components = DictationSendLatencyStore.components
        for path in ["/a/../\u{301}b", "/a/..", "/..", "/../\u{301}a", "/a\0b/c", "/a/..\0/b", "/a\0", "\0", "", "a/b",
                     "/a%00b", "/%FF", "/a%2F..%2Fb", "/a%2fb", "/%2e%2E/a", "/a%", "/a%4", "/a%GG", "/%+1"] {
            XCTAssertThrowsError(try components(path), path.debugDescription) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, path.debugDescription)
            }
        }
        func names(_ path: String) throws -> [[UInt8]] { try components(path).map { Array($0.utf8) } }
        func bytes(_ names: String...) -> [[UInt8]] { names.map { Array($0.utf8) } }
        XCTAssertEqual(try names("/"), [])
        XCTAssertEqual(try names("//a/\u{301}b/..c/"), bytes("a", "\u{301}b", "..c"))
        XCTAssertEqual(try names("/var/\u{301}a"), bytes("private", "var", "\u{301}a"))
        XCTAssertEqual(try names("/%2500/%252e%252e/%C3%A9"), bytes("%00", "%2e%2e", "\u{e9}"))
        XCTAssertEqual(try names("/tmp"), bytes("private", "tmp"))
        XCTAssertEqual(try names("/variable/tmp"), bytes("variable", "tmp"))
        XCTAssertEqual(try names("/var\u{301}/a"), bytes("var\u{301}", "a"))
    }

    /// What a URL holds and what its `path` says are not always the same.
    func testAURLThatHidesWhereItLeadsIsRefused() throws {
        let manager = FileManager.default
        let there = { (url: URL) in DictationSendLatencyStore(directoryURL: url, lockTimeout: 2) }
        func url(_ text: String, relativeTo base: URL? = nil) throws -> URL {
            try XCTUnwrap(URL(string: text, relativeTo: base), text)
        }
        let sandbox = container.appendingPathComponent("sandbox", isDirectory: true)
        try manager.createDirectory(at: sandbox, withIntermediateDirectories: true)
        // Samples that a way out of the sandbox would reach.
        let real = there(container.appendingPathComponent("escape", isDirectory: true))
        try real.append(try sample(), now: now)
        let original = try Data(contentsOf: real.fileURL)
        let before = try manager.subpathsOfDirectory(atPath: container.path).sorted()

        let root = "file://" + container.path
        let hidden = [
            URL(fileURLWithPath: "/tmp/\0foo"), URL(fileURLWithPath: container.path + "/\0foo"),
            URL(fileURLWithPath: container.path + "/escape\0/foo", isDirectory: true),
            try url("file:///tmp/%00foo"), try url(root + "/%00foo"), try url(root + "/escape%00"),
            try url("file:///tmp/%FFfoo"), try url(root + "/%FFfoo"), try url(root + "/%C3/foo"),
            try url(root + "/%C0%AE%C0%AE/foo"), try url(root + "/%ED%A0%80"),
            try url(root + "/sandbox%2F..%2Fescape"), try url(root + "/sandbox/..%2Fescape"),
            try url(root + "/sandbox/%2e%2E%2fescape"), try url(root + "/sandbox%2Finside"),
            try url(root + "/sandbox/%2e%2E/escape"), try url(root + "/sandbox/.%2E/escape"),
            // Gone from the path by the time the base is added, or gone with the base.
            try url("../escape", relativeTo: url(root + "/sandbox/")),
            URL(fileURLWithPath: "../escape", isDirectory: true, relativeTo: sandbox),
            try url("escape", relativeTo: url(root + "/sandbox/../")),
            try url("escape", relativeTo: url(root + "/sandbox/%2E%2E/")),
            try url("foo", relativeTo: url(root + "/%00/")), try url("foo", relativeTo: url(root + "/%FF/")),
            try url("%00foo", relativeTo: url(root + "/")),
            try url("https://example.com" + container.path + "/escape")
        ]
        for url in hidden {
            let store = there(url), name = "\(url)"
            XCTAssertThrowsError(try store.append(try sample(), now: now), name) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, name)
            }
            XCTAssertThrowsError(try store.reset(now: now), name) {
                XCTAssertEqual($0 as? DictationSendLatencyStore.StoreError, .unsafeLocation, name)
            }
            XCTAssertEqual(store.load(now: now), [], name)
        }
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: container.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: real.fileURL), original)

        // Unusual, and exactly what they say: the folder made has that name.
        for (good, name) in [
            (try url(root + "/%2500foo"), "%00foo"), (try url(root + "/%252e%252e"), "%2e%2e"),
            (try url(root + "/a%252Fb"), "a%2Fb"), (URL(fileURLWithPath: container.path + "/100%FF"), "100%FF"),
            (try url(root + "/caf%C3%A9%20%231"), "caf\u{e9} #1"), (try url("ok", relativeTo: url(root + "/")), "ok")
        ] {
            let store = there(good)
            XCTAssertEqual(try store.append(try sample(), now: now).sampleCount, 1, name)
            XCTAssertEqual(store.load(now: now).count, 1, name)
            XCTAssertTrue(manager.fileExists(atPath: container.path + "/" + name), name)
            XCTAssertNoThrow(try store.reset(now: now), name)
            XCTAssertEqual(store.load(now: now), [], name)
        }
    }

    func testMissingFoldersAreMadeForThisUserOnly() throws {
        let parent = container.appendingPathComponent("a/b", isDirectory: true)
        let deep = DictationSendLatencyStore(directoryURL: parent.appendingPathComponent("send-times", isDirectory: true), lockTimeout: 2)
        XCTAssertEqual(deep.load(now: now), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path), "Reading makes nothing")
        try deep.append(try sample(), now: now)
        XCTAssertEqual(deep.load(now: now).count, 1)
        for folder in [parent, deep.directoryURL] {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o700)
        }
    }

    func testWhatACutShortWriteLeftBehindGoesWithTheNextOne() throws {
        try store.append(try sample(), now: now)
        for name in [".tmp", ".\(UUID().uuidString).tmp"] {
            try Data("{}".utf8).write(to: store.directoryURL.appendingPathComponent(DictationSendLatencyStore.fileName + name))
        }
        try store.reset(now: now)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: store.directoryURL.path)),
            [DictationSendLatencyStore.fileName, DictationSendLatencyStore.lockName])
    }

    /// The writers of one process take turns before they get to the lock file, so this opens it
    /// without them, as several processes would.
    func testOpeningTheLockAtTheSameTimeNeverFails() throws {
        for round in 0..<100 {
            let url = container.appendingPathComponent("round-\(round)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(directory, 0)
            defer { close(directory) }
            let results = NSMutableArray()
            let guarded = NSLock()
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let inode: Any
                do {
                    let lock = try DictationSendLatencyStore.openLock(in: directory)
                    var info = stat()
                    fstat(lock, &info)
                    close(lock)
                    inode = NSNumber(value: info.st_ino)
                } catch { inode = "\(error)" }
                guarded.lock()
                results.add(inode)
                guarded.unlock()
            }
            XCTAssertEqual(results.count, 8)
            XCTAssertEqual(NSSet(array: results as! [Any]).count, 1, "One file for all of them: \(results)")
            XCTAssertTrue(results.firstObject is NSNumber, "\(results)")
        }
    }

    func testWritersAtTheSameTimeLoseNothing() throws {
        let samples = try (0..<40).map { _ in try sample() }
        let patient = DictationSendLatencyStore(directoryURL: folder, lockTimeout: 60)
        let date = now
        DispatchQueue.concurrentPerform(iterations: samples.count) { index in
            do {
                try patient.append(samples[index], now: date)
            } catch {
                XCTFail("\(error)")
            }
        }
        XCTAssertEqual(Set(store.load(now: now).map(\.id)), Set(samples.map(\.id)))
    }
}
