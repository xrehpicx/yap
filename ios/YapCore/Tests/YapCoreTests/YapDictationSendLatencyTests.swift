import Foundation
import XCTest
@testable import YapCore

final class YapDictationSendLatencyTests: XCTestCase {
    private static let sendKey = 7
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var container: URL!

    override func setUpWithError() throws {
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-send-latency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: container)
    }

    private var store: YapDictationSendLatencyStore { YapDictationSendLatencyStore(containerURL: container) }

    /// A dictation from 100 to 104, six words long.
    private func delivered(at time: Double = 104, hostShowsText: Bool = true) -> YapDictationSendSessionTracker {
        let date = now
        var tracker = YapDictationSendSessionTracker(wallClock: { date })
        tracker.dictationStarted(at: 100)
        tracker.dictationDelivered(at: time, wordCount: 6, insertedCharCount: 30)
        if hostShowsText {
            XCTAssertNil(tracker.hostDocumentChanged(at: time, beforeLength: 31, afterLength: 0, hadRecentDeleteOrCut: false))
        }
        return tracker
    }

    private func pressReturn(
        _ tracker: inout YapDictationSendSessionTracker, at time: Double,
        shift: Bool = false, command: Bool = false, type: Int = sendKey
    ) -> YapDictationSendSample? {
        tracker.returnOrSendKeyPressed(at: time, isShiftModified: shift, isCommandModified: command, returnKeyType: type)
    }

    private func clear(
        _ tracker: inout YapDictationSendSessionTracker, at time: Double, byHand: Bool = false
    ) -> YapDictationSendSample? {
        tracker.hostDocumentChanged(at: time, beforeLength: 0, afterLength: 0, hadRecentDeleteOrCut: byHand)
    }

    private func sample(
        total: Double = 5, review: Double = 1, edited: Bool = false, recordedAt: Date? = nil
    ) throws -> YapDictationSendSample {
        try XCTUnwrap(YapDictationSendSample(
            recordedAt: recordedAt ?? now, startedAt: 10, deliveredAt: 10 + total - review, sentAt: 10 + total,
            wordCount: 3, editedBeforeSend: edited, sendSignal: .returnKey
        ))
    }

    // MARK: Return

    func testReturnMeasuresFromStartToSend() throws {
        var tracker = delivered()
        let sent = try XCTUnwrap(pressReturn(&tracker, at: 106.5))
        XCTAssertEqual(sent.startToDeliveredSeconds, 4)
        XCTAssertEqual(sent.deliveredToSendSeconds, 2.5)
        XCTAssertEqual(sent.startToSendSeconds, 6.5)
        XCTAssertEqual(sent.wordCount, 6)
        XCTAssertFalse(sent.editedBeforeSend)
        XCTAssertEqual(sent.sendSignal, .returnKey)
        XCTAssertEqual(sent.platform, "ios")
        XCTAssertEqual(sent.recordedAt, now)
        // Return again is not another send.
        XCTAssertNil(pressReturn(&tracker, at: 107))
    }

    func testShiftReturnIsANewLineAndCommandReturnSends() throws {
        var tracker = delivered()
        XCTAssertNil(pressReturn(&tracker, at: 105, shift: true))
        XCTAssertNil(pressReturn(&tracker, at: 105.5, shift: true, command: true))
        XCTAssertTrue(tracker.isAwaitingSend)
        let sent = try XCTUnwrap(pressReturn(&tracker, at: 107, command: true, type: 0))
        XCTAssertEqual(sent.sendSignal, .cmdReturn)
        XCTAssertEqual(sent.startToSendSeconds, 7)
        XCTAssertTrue(sent.editedBeforeSend)
    }

    func testReturnThatOnlyStartsANewLineDoesNotSend() throws {
        // Messages: the Return key makes a new line and the blue button sends.
        for type in [YapReturnKeyType.default, .next, .done] {
            var tracker = delivered()
            XCTAssertNil(pressReturn(&tracker, at: 105, type: type.rawValue), "\(type)")
            XCTAssertNil(tracker.hostDocumentChanged(at: 105.1, beforeLength: 32, afterLength: 0, hadRecentDeleteOrCut: false))
            let sent = try XCTUnwrap(clear(&tracker, at: 108))
            XCTAssertEqual(sent.sendSignal, .hostFieldCleared)
            XCTAssertTrue(sent.editedBeforeSend)
        }
    }

    func testAnAppThatReportsOnlyTheNewEmptyLineIsNotASend() {
        var tracker = delivered()
        XCTAssertNil(pressReturn(&tracker, at: 105, type: 0))
        XCTAssertNil(clear(&tracker, at: 106))
        XCTAssertFalse(tracker.isAwaitingSend)
    }

    // MARK: The App's Own Send Button

    func testAFieldTheAppEmptiedWasSent() throws {
        var tracker = delivered()
        let sent = try XCTUnwrap(clear(&tracker, at: 107))
        XCTAssertEqual(sent.sendSignal, .hostFieldCleared)
        XCTAssertEqual(sent.startToSendSeconds, 7)
        XCTAssertFalse(sent.editedBeforeSend)
    }

    func testAFieldEmptiedByHandWasNotSent() {
        var tracker = delivered()
        tracker.userEdited(at: 106)
        XCTAssertNil(clear(&tracker, at: 107, byHand: true))
        XCTAssertFalse(tracker.isAwaitingSend)
        XCTAssertNil(clear(&tracker, at: 108))

        tracker = delivered()
        tracker.userEdited(at: 106, fieldIsNowEmpty: true)
        XCTAssertNil(pressReturn(&tracker, at: 107))
    }

    func testAnEmptyReportRightAfterDeliveryIsNotBelievedUntilItIsRepeated() throws {
        // The report from before the text went in, then the text.
        var tracker = delivered(hostShowsText: false)
        XCTAssertNil(clear(&tracker, at: 104.05))
        XCTAssertTrue(tracker.needsHostRecheck)
        XCTAssertNil(tracker.hostDocumentChanged(at: 104.1, beforeLength: 31, afterLength: 0, hadRecentDeleteOrCut: false))
        XCTAssertFalse(tracker.needsHostRecheck)
        XCTAssertTrue(tracker.isAwaitingSend)

        // Sent at once: counted from when the field was first empty.
        XCTAssertNil(clear(&tracker, at: 104.2))
        XCTAssertTrue(tracker.needsHostRecheck)
        let sent = try XCTUnwrap(clear(&tracker, at: 104.6))
        XCTAssertEqual(sent.startToSendSeconds, 4.2, accuracy: 1e-9)
    }

    func testAFieldThatNeverShowsItsTextSaysNothingByBeingEmpty() throws {
        var tracker = delivered(hostShowsText: false)
        XCTAssertNil(clear(&tracker, at: 106))
        XCTAssertNil(clear(&tracker, at: 108))
        XCTAssertNotNil(pressReturn(&tracker, at: 109))
    }

    func testTypingTheNextMessageIsNotPartOfTheLast() {
        var tracker = delivered()
        XCTAssertNil(clear(&tracker, at: 104.1))
        tracker.userEdited(at: 104.3)
        XCTAssertFalse(tracker.isAwaitingSend)
    }

    // MARK: Edits And Drafts That Are Dropped

    func testEditsAreRemembered() throws {
        var tracker = delivered()
        tracker.userEdited(at: 105)
        XCTAssertTrue(try XCTUnwrap(pressReturn(&tracker, at: 106)).editedBeforeSend)
    }

    func testAutoSend() throws {
        var tracker = delivered()
        XCTAssertEqual(try XCTUnwrap(tracker.autoSent(at: 104.2)).sendSignal, .voiceAutoSend)
    }

    func testADraftIsKeptForNinetySeconds() {
        var tracker = delivered()
        XCTAssertNotNil(pressReturn(&tracker, at: 194))
        tracker = delivered()
        XCTAssertNil(pressReturn(&tracker, at: 194.01))
        XCTAssertFalse(tracker.isAwaitingSend)
        tracker = delivered()
        XCTAssertNil(clear(&tracker, at: 300))
    }

    func testNothingLongerThanTenMinutesIsCounted() {
        var tracker = delivered(at: 690)
        XCTAssertNil(pressReturn(&tracker, at: 701))
        tracker = delivered(at: 701, hostShowsText: false)
        XCTAssertFalse(tracker.isAwaitingSend)
    }

    func testAnotherFieldACancelOrANewDictationDropsTheDraft() {
        let ways: [(inout YapDictationSendSessionTracker) -> Void] = [
            { $0.fieldOrAppChanged() }, { $0.timeoutExpired() }, { $0.cancelled() },
            { $0.dictationStarted(at: 105) }
        ]
        for drop in ways {
            var tracker = delivered()
            drop(&tracker)
            XCTAssertNil(pressReturn(&tracker, at: 106))
        }
    }

    func testTextWithoutAKnownStartIsNotTimed() {
        var tracker = YapDictationSendSessionTracker()
        tracker.dictationDelivered(at: 5, wordCount: 2, insertedCharCount: 9)
        XCTAssertNil(pressReturn(&tracker, at: 6))
    }

    func testPrivacyLockAtAnyPointRecordsNothing() {
        var tracker = YapDictationSendSessionTracker()
        tracker.isPrivacyLocked = true
        tracker.dictationStarted(at: 1)
        tracker.isPrivacyLocked = false
        tracker.dictationDelivered(at: 2, wordCount: 1, insertedCharCount: 4)
        XCTAssertNil(pressReturn(&tracker, at: 3))

        tracker.dictationStarted(at: 4)
        tracker.isPrivacyLocked = true
        tracker.dictationDelivered(at: 5, wordCount: 1, insertedCharCount: 4)
        XCTAssertNil(pressReturn(&tracker, at: 6))

        tracker = delivered()
        tracker.isPrivacyLocked = true
        XCTAssertNil(pressReturn(&tracker, at: 105))
        // Off again, and what it dropped is still gone.
        tracker.isPrivacyLocked = false
        XCTAssertNil(pressReturn(&tracker, at: 106))
    }

    func testFieldsThatHoldSecretsOrIdentifiersAreSensitive() {
        func isSensitive(_ traits: YapTextFieldTraits?, _ contentType: String? = nil) -> Bool {
            YapDictationSendSessionTracker.isSensitive(traits, contentType: contentType)
        }
        XCTAssertTrue(isSensitive(YapTextFieldTraits(isSecureTextEntry: true)))
        XCTAssertTrue(isSensitive(YapTextFieldTraits(isCodeOrIdentifierField: true)))
        for type in [
            "username", "password", "new-password", "one-time-code", "email", "tel", "cc-number", "name", "postal-code"
        ] {
            XCTAssertTrue(isSensitive(YapTextFieldTraits(), type), type)
        }
        let open: Set<YapKeyboardKind> = [.default, .asciiCapable, .webSearch, .twitter, .numbersAndPunctuation]
        for kind in YapKeyboardKind.allCases {
            XCTAssertEqual(isSensitive(YapTextFieldTraits(keyboardKind: kind)), !open.contains(kind), "\(kind)")
        }
        XCTAssertFalse(isSensitive(YapTextFieldTraits(), ""))
        // A field that did not say what it is may be any of the above.
        XCTAssertTrue(isSensitive(nil))
        XCTAssertTrue(isSensitive(nil, ""))
        // A chat that turns autocorrection off is still a chat.
        XCTAssertFalse(isSensitive(YapTextFieldTraits(autocorrectionEnabled: false)))
    }

    func testNothingIsTimedInASensitiveField() {
        // From the start, even when the text then lands somewhere else.
        var tracker = YapDictationSendSessionTracker()
        tracker.isInSensitiveField = true
        tracker.dictationStarted(at: 1)
        tracker.isInSensitiveField = false
        tracker.dictationDelivered(at: 2, wordCount: 1, insertedCharCount: 4)
        XCTAssertFalse(tracker.isAwaitingSend)

        // Where the text landed.
        tracker.dictationStarted(at: 3)
        tracker.isInSensitiveField = true
        tracker.dictationDelivered(at: 4, wordCount: 1, insertedCharCount: 4)
        XCTAssertFalse(tracker.isAwaitingSend)

        // When it is sent, by Return and by the app.
        tracker = delivered()
        tracker.isInSensitiveField = true
        XCTAssertNil(pressReturn(&tracker, at: 106))
        tracker = delivered()
        tracker.isInSensitiveField = true
        XCTAssertNil(clear(&tracker, at: 106))
        // It takes both to be off.
        tracker.isPrivacyLocked = false
        tracker.dictationStarted(at: 107)
        tracker.dictationDelivered(at: 108, wordCount: 1, insertedCharCount: 4)
        XCTAssertFalse(tracker.isAwaitingSend)
    }

    /// The keyboard itself is not built for these tests, so this reads its source.
    func testTheKeyboardChecksTheFieldBeforeEveryStep() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: ios.appendingPathComponent("YapKeyboard/KeyboardViewController.swift"), encoding: .utf8
        )
        for step in ["dictationStarted(", "dictationDelivered(", "returnOrSendKeyPressed(", "hostDocumentChanged("] {
            let parts = source.components(separatedBy: "sendTracker.\(step)")
            XCTAssertEqual(parts.count, 2, step)
            XCTAssertTrue(parts[0].suffix(200).contains("checkFieldForSend()"), step)
        }
        XCTAssertTrue(source.contains("isInSensitiveField = isSensitiveField?() ?? true"))
        XCTAssertTrue(source.contains("viewModel.isSensitiveField = {"))
        XCTAssertTrue(source.contains("field.hasTraits ? field.traits : nil"))
    }

    func testAClockThatCannotBeRightDropsTheDraft() {
        for bad in [103, -1, .nan, .infinity, -.infinity] as [Double] {
            var tracker = delivered()
            XCTAssertNil(pressReturn(&tracker, at: bad), "\(bad)")
            XCTAssertFalse(tracker.isAwaitingSend, "\(bad)")

            tracker = YapDictationSendSessionTracker()
            tracker.dictationStarted(at: 104)
            tracker.dictationDelivered(at: bad, wordCount: 1, insertedCharCount: 4)
            XCTAssertFalse(tracker.isAwaitingSend, "\(bad)")
        }
        // Backward between two events, though still after the delivery.
        var tracker = delivered()
        tracker.userEdited(at: 110)
        XCTAssertNil(pressReturn(&tracker, at: 109))
    }

    func testTheClockGoesForward() {
        let first = YapDictationSendClock.now()
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThanOrEqual(YapDictationSendClock.now(), first)
    }

    // MARK: Figures

    func testAverageMedianAndP90() throws {
        let samples = try (1...10).map { try sample(total: Double($0) + 1, review: 1, edited: $0 > 7) }
        let stats = YapDictationSendLatencyStats(samples: samples.reversed())
        XCTAssertEqual(stats.sampleCount, 10)
        XCTAssertEqual(try XCTUnwrap(stats.averageStartToSendSeconds), 6.5, accuracy: 1e-9)
        XCTAssertEqual(stats.medianStartToSendSeconds, 6.5)
        XCTAssertEqual(stats.p90StartToSendSeconds, 10)
        XCTAssertEqual(try XCTUnwrap(stats.averageDeliverySeconds), 5.5, accuracy: 1e-9)
        XCTAssertEqual(stats.averageReviewToSendSeconds, 1)
        XCTAssertEqual(try XCTUnwrap(stats.uneditedSendRate), 0.7, accuracy: 1e-9)

        let one = YapDictationSendLatencyStats(samples: [samples[0]])
        XCTAssertEqual(one.medianStartToSendSeconds, 2)
        XCTAssertEqual(one.p90StartToSendSeconds, 2)
        XCTAssertNil(YapDictationSendLatencyStats(samples: []).averageStartToSendSeconds)
    }

    func testWindows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let samples = try [0.0, 2, 20, 60].map { try sample(recordedAt: now.addingTimeInterval(-$0 * 86_400)) }
        let summary = YapDictationSendLatencySummary(samples: samples, now: now, calendar: calendar)
        XCTAssertEqual(summary.today.sampleCount, 1)
        XCTAssertEqual(summary.last7Days.sampleCount, 2)
        XCTAssertEqual(summary.last30Days.sampleCount, 3)
        XCTAssertEqual(summary.sampleCount, 4)
        XCTAssertEqual(summary.averageStartToSendSeconds, 5)
    }

    // MARK: Privacy Lock

    /// Whether a send is recorded with these as the saved settings, `nil` for none.
    private func isRecorded(file: Data?, mirrored: Any?, line: UInt = #line) throws -> Bool {
        let id = UUID().uuidString
        let folder = container.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        try file?.write(to: folder.appendingPathComponent("\(Self.settingsKey).json"))
        if let mirrored { defaults.set(mirrored, forKey: Self.settingsKey) }
        let shared = YapSharedStore(
            customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)

        var recent = try sample(recordedAt: Date())
        if let summary = try YapDictationSendLatencyStore.record(recent, in: shared) {
            XCTAssertEqual(summary.sampleCount, 1, line: line)
            XCTAssertEqual(YapDictationSendLatencyStore(store: shared).load().map(\.id), [recent.id], line: line)
            // And no more once the lock is on.
            shared.saveSettings(YapSettings(privacyLockEnabled: true))
            recent = try sample(recordedAt: Date())
            XCTAssertNil(try YapDictationSendLatencyStore.record(recent, in: shared), line: line)
            XCTAssertEqual(YapDictationSendLatencyStore(store: shared).load().count, 1, line: line)
            return true
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("Metrics").path),
            "Nothing is written, not even a folder", line: line)
        return false
    }

    private static let settingsKey = "yap.shared.settings.v1"

    /// Saved settings, with `change` made to their JSON.
    private func settings(locked: Bool, _ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(YapSettings(privacyLockEnabled: locked))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testASendIsRecordedWhenTheSavedSettingsSayTheLockIsOff() throws {
        let off = try settings(locked: false)
        XCTAssertTrue(try isRecorded(file: off, mirrored: off))
        XCTAssertTrue(try isRecorded(file: off, mirrored: nil))
        // The file was lost, and may have had the lock on.
        XCTAssertFalse(try isRecorded(file: nil, mirrored: off))
    }

    func testNoSendIsRecordedWhileTheLockIsOn() throws {
        let on = try settings(locked: true)
        let off = try settings(locked: false)
        XCTAssertFalse(try isRecorded(file: on, mirrored: on))
        XCTAssertFalse(try isRecorded(file: on, mirrored: nil))
        XCTAssertFalse(try isRecorded(file: nil, mirrored: on))
        // One of the two could not be written when the lock was switched.
        XCTAssertFalse(try isRecorded(file: off, mirrored: on))
        XCTAssertFalse(try isRecorded(file: on, mirrored: off))
    }

    func testNoSendIsRecordedWhenTheSavedSettingsAreDamaged() throws {
        let off = try settings(locked: false)
        let damaged: [(String, Data)] = [
            ("empty", Data()),
            ("cut short", off.dropLast(20)),
            ("not an object", Data("[]".utf8)),
            ("nothing in it", Data("{}".utf8)),
            ("the lock is on, another field is damaged", try settings(locked: true) { $0["macCompanionPort"] = "x" }),
            ("the lock is off, another field is damaged", try settings(locked: false) { $0["macCompanionPort"] = "x" }),
            ("does not mention the lock", try settings(locked: false) { $0["privacyLockEnabled"] = nil }),
            ("the lock is null", try settings(locked: false) { $0["privacyLockEnabled"] = NSNull() }),
            ("the lock is a number", try settings(locked: false) { $0["privacyLockEnabled"] = 0 }),
            ("the lock is text", try settings(locked: false) { $0["privacyLockEnabled"] = "false" }),
        ]
        for (name, data) in damaged {
            XCTAssertFalse(try isRecorded(file: data, mirrored: nil), "File: \(name)")
            XCTAssertFalse(try isRecorded(file: data, mirrored: off), "File, good defaults: \(name)")
            XCTAssertFalse(try isRecorded(file: nil, mirrored: data), "Defaults: \(name)")
        }
        XCTAssertFalse(try isRecorded(file: nil, mirrored: "text"))
    }

    /// `JSONDecoder` takes the first of the two and says nothing. Settings that say both do not
    /// say that the lock is off.
    func testNoSendIsRecordedWhenTheSavedSettingsSayTheSameThingTwice() throws {
        let off = try settings(locked: false)
        func adding(_ json: String) -> Data { off.dropLast() + Data(",\(json)}".utf8) }
        for json in [
            #""privacyLockEnabled":true"#, #""privacyLockEnabled":false"#, #""\u0070rivacyLockEnabled":true"#,
            #""other":{"x":1,"x":2}"#,
        ] {
            XCTAssertFalse(try isRecorded(file: adding(json), mirrored: nil), "File: \(json)")
            XCTAssertFalse(try isRecorded(file: adding(json), mirrored: off), "File, good defaults: \(json)")
            XCTAssertFalse(try isRecorded(file: off, mirrored: adding(json)), "Defaults, good file: \(json)")
            XCTAssertFalse(try isRecorded(file: nil, mirrored: adding(json)), "Defaults: \(json)")
        }
        let onThenOff = try settings(locked: true).dropLast() + Data(#","privacyLockEnabled":false}"#.utf8)
        XCTAssertFalse(try isRecorded(file: onThenOff, mirrored: nil))
        // The same name in two places is not the same key.
        for json in [#""a":{"x":1},"b":{"x":2}"#, #""a":{"privacyLockEnabled":true}"#] {
            XCTAssertTrue(try isRecorded(file: adding(json), mirrored: nil), json)
        }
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
            XCTAssertTrue(YapStrictJSON.hasOneReading(Data(json.utf8)), json)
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
            XCTAssertFalse(YapStrictJSON.hasOneReading(Data(json.utf8)), json)
        }
        XCTAssertFalse(YapStrictJSON.hasOneReading(Data([0x22, 0xFF, 0x22])), "Not UTF-8")
        XCTAssertFalse(YapStrictJSON.hasOneReading(#"{"a":1}"#.data(using: .utf16)!), "Not UTF-8 either")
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
            XCTAssertTrue(YapStrictJSON.hasOneReading(nested(100, open, innermost, close)), shape)
            XCTAssertFalse(YapStrictJSON.hasOneReading(nested(101, open, innermost, close)), shape)
            XCTAssertFalse(YapStrictJSON.hasOneReading(nested(100_000, open, innermost, close)), "\(shape): refused, not a crash")
        }
    }

    func testNoSendIsRecordedWhenThereAreNoSavedSettings() throws {
        XCTAssertFalse(try isRecorded(file: nil, mirrored: nil))
    }

    func testNoSendIsRecordedWhenTheSettingsFileCannotBeRead() throws {
        let off = try settings(locked: false)
        for makeUnreadable in [
            { (url: URL) in try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) },
            { (url: URL) in
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: url.appendingPathExtension("gone"))
            },
            { (url: URL) in
                try off.write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            },
        ] {
            let id = UUID().uuidString
            let folder = container.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
            defer { defaults.removePersistentDomain(forName: id) }
            defaults.set(off, forKey: Self.settingsKey)
            try makeUnreadable(folder.appendingPathComponent("\(Self.settingsKey).json"))
            let shared = YapSharedStore(
                customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
            XCTAssertFalse(shared.isPrivacyLockConfirmedOff())
            XCTAssertNil(try YapDictationSendLatencyStore.record(try sample(recordedAt: Date()), in: shared))
        }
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

        let full = try (0..<YapDictationSendLatencyStore.maximumSamples).map {
            try sample(total: 5.123456789012345, review: 1.234567890123456, recordedAt: now.addingTimeInterval(Double($0 - 3_000)))
        }
        let list = String(decoding: try JSONEncoder().encode(full), as: UTF8.self)
        let file = Data("{\"version\":1,\"samples\":\(list)}".utf8)
        XCTAssertLessThan(file.count, YapDictationSendLatencyStore.maximumFileBytes * 3 / 4)
        try file.write(to: store.fileURL)
        let newest = try sample()
        XCTAssertEqual(try store.append(newest, now: now).sampleCount, YapDictationSendLatencyStore.maximumSamples)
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
        valid.append(Data(repeating: 0x20, count: YapDictationSendLatencyStore.maximumFileBytes))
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
            XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation)
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: elsewhere.path), ["target"])
        try manager.removeItem(at: store.directoryURL)

        // The file, then the lock.
        for name in [YapDictationSendLatencyStore.fileName, YapDictationSendLatencyStore.lockName] {
            try manager.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
            let link = store.directoryURL.appendingPathComponent(name)
            try manager.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertThrowsError(try store.append(try sample(), now: now), name) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation)
            }
            XCTAssertEqual(store.load(now: now), [])
            XCTAssertEqual(try Data(contentsOf: target), original)
            try manager.removeItem(at: store.directoryURL)
        }
    }

    #if os(macOS)
    func testAnotherProcessWithTheLockIsWaitedForButNotForever() throws {
        try store.append(try sample(), now: now)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        let lock = store.directoryURL.appendingPathComponent(YapDictationSendLatencyStore.lockName)
        // Says so once it has the lock, and holds it until its input closes.
        holder.arguments = ["-k", lock.path, "/bin/sh", "-c", "echo held; cat"]
        let input = Pipe()
        let output = Pipe()
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 5), Data("held\n".utf8))

        let impatient = YapDictationSendLatencyStore(containerURL: container, lockTimeout: 0.05)
        XCTAssertThrowsError(try impatient.append(try sample(), now: now)) {
            XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .busy)
        }
        XCTAssertEqual(impatient.load(now: now).count, 1, "Reading needs no lock")

        try input.fileHandleForWriting.close()
        holder.waitUntilExit()
        XCTAssertEqual(try impatient.append(try sample(), now: now).sampleCount, 2)
    }
    #endif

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
                let store = YapDictationSendLatencyStore(containerURL: parent, lockTimeout: 2)
                XCTAssertThrowsError(try store.append(try sample(), now: now), name) {
                    XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, name)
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
        let there = { (parent: URL) in YapDictationSendLatencyStore(containerURL: parent, lockTimeout: 2) }
        try there(real).append(try sample(), now: now)
        try manager.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertEqual(there(real).load(now: now).count, 1)
        XCTAssertEqual(there(link).load(now: now), [])
    }

    func testAPathThatGoesBackUpIsRefused() throws {
        let manager = FileManager.default
        let there = { (path: String) in
            YapDictationSendLatencyStore(containerURL: URL(fileURLWithPath: path, isDirectory: true), lockTimeout: 2)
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
        for path in [
            inside.path + "/../real", inside.path + "/../new", inside.path + "/missing/../../new",
            inside.path + "/..", container.path + "/../\(name)/real",
            "/tmp/../tmp/\(name)", "/var/../var/tmp/\(name)"
        ] {
            let store = there(path)
            XCTAssertTrue(store.directoryURL.path.contains("/.."), "Still there to be refused: \(path)")
            XCTAssertThrowsError(try store.append(try sample(), now: now), path) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertThrowsError(try store.reset(now: now), path) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, path)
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
            YapDictationSendLatencyStore(containerURL: URL(fileURLWithPath: path, isDirectory: true), lockTimeout: 2)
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
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertThrowsError(try store.reset(now: now), path) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, path)
            }
            XCTAssertEqual(store.load(now: now), [], path)
        }
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: container.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: real.fileURL), original)
    }

    func testAPathIsSplitWhereTheSystemSplitsIt() throws {
        let components = YapDictationSendLatencyStore.components
        for path in ["/a/../\u{301}b", "/a/..", "/..", "/../\u{301}a", "/a\0b/c", "/a/..\0/b", "/a\0", "\0", "", "a/b",
                     "/a%00b", "/%FF", "/a%2F..%2Fb", "/a%2fb", "/%2e%2E/a", "/a%", "/a%4", "/a%GG", "/%+1"] {
            XCTAssertThrowsError(try components(path), path.debugDescription) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, path.debugDescription)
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
        let there = { (url: URL) in YapDictationSendLatencyStore(containerURL: url, lockTimeout: 2) }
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
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, name)
            }
            XCTAssertThrowsError(try store.reset(now: now), name) {
                XCTAssertEqual($0 as? YapDictationSendLatencyStore.StoreError, .unsafeLocation, name)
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
        let deep = YapDictationSendLatencyStore(containerURL: parent, lockTimeout: 2)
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
            try Data("{}".utf8).write(to: store.directoryURL.appendingPathComponent(YapDictationSendLatencyStore.fileName + name))
        }
        try store.reset(now: now)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: store.directoryURL.path)),
            [YapDictationSendLatencyStore.fileName, YapDictationSendLatencyStore.lockName])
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
                    let lock = try YapDictationSendLatencyStore.openLock(in: directory)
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
        let patient = YapDictationSendLatencyStore(containerURL: container, lockTimeout: 60)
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
