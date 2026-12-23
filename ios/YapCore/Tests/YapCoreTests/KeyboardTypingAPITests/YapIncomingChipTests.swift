import XCTest
@testable import YapCore

/// The one chip at the start of the bar: what is offered, where it never is, and that the
/// clipboard is only read when it is asked for.
@MainActor
final class YapIncomingChipTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let prose = YapIncomingChipContext(isPrivacyLocked: false, field: YapTextFieldTraits())

    private func context(
        _ kind: YapKeyboardKind = .default, contentType: String? = nil, isSecure: Bool = false, isLocked: Bool? = false
    ) -> YapIncomingChipContext {
        YapIncomingChipContext(
            isPrivacyLocked: isLocked,
            field: YapTextFieldTraits(
                keyboardKind: kind, isSecureTextEntry: isSecure,
                isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(contentType)
            ),
            contentType: contentType
        )
    }

    private func copied(_ patterns: Set<YapClipboardPattern>) -> YapIncomingChipEngine {
        var engine = YapIncomingChipEngine()
        XCTAssertTrue(engine.clipboardIsAt(7, now: start))
        engine.clipboardHolds(patterns, changeCount: 7)
        return engine
    }

    // MARK: - The clipboard

    func testWhatIsCopiedIsOfferedWhereItBelongs() {
        let cases: [(Set<YapClipboardPattern>, YapIncomingChipContext, String?)] = [
            ([.webURL], context(), "Paste link"),
            ([.webURL, .number], context(), "Paste link"),
            ([.phoneNumber, .number], context(), "Paste number"),
            ([.number], context(), "Paste number"),
            ([.number], context(.numberPad), "Paste code"),
            ([.number], context(contentType: "one-time-code"), "Paste code"),
            ([.webURL], context(contentType: "one-time-code"), nil),
            ([.phoneNumber], context(.phonePad), "Paste number"),
            ([.webURL], context(.url), "Paste link"),
            ([.number], context(.url), nil),
            ([.webURL], context(.emailAddress), nil),
            ([], context(), nil)
        ]
        for (patterns, field, title) in cases {
            var engine = copied(patterns)
            XCTAssertEqual(engine.chip(in: field, now: start)?.title, title, "\(patterns)")
        }
    }

    func testNothingIsOfferedInAPrivateFieldOrUnderPrivacyLock() {
        let closed = [
            context(isSecure: true), context(contentType: "password"), context(contentType: "new-password"),
            context(contentType: "cc-number"), context(contentType: "username"), context(isLocked: true),
            context(isLocked: nil), context(contentType: "one-time-code", isSecure: true),
            YapIncomingChipContext(isPrivacyLocked: false, field: nil)
        ]
        for field in closed {
            var engine = copied([.webURL, .phoneNumber, .number])
            engine.receive(YapIncomingChipPayload(text: "Hello there", origin: .scanText, createdAt: start), isPrivacyLocked: false, now: start)
            XCTAssertNil(engine.chip(in: field, now: start), "\(field)")
        }
        // The lock takes the text for good. The wrong field only keeps it waiting.
        var engine = YapIncomingChipEngine()
        let payload = YapIncomingChipPayload(text: "Hello there", origin: .scanText, createdAt: start)
        engine.receive(payload, isPrivacyLocked: false, now: start)
        XCTAssertNil(engine.chip(in: context(isSecure: true), now: start))
        XCTAssertNotNil(engine.chip(in: prose, now: start))
        XCTAssertNil(engine.chip(in: context(isLocked: true), now: start))
        XCTAssertNil(engine.chip(in: prose, now: start))
        XCTAssertFalse(engine.receive(payload, isPrivacyLocked: true, now: start))
    }

    func testACopyIsOfferedOnceForAWhileAndNeverAfterItWasAnswered() throws {
        var engine = copied([.webURL])
        XCTAssertFalse(engine.clipboardIsAt(7, now: start), "it is known already")
        XCTAssertNotNil(engine.chip(in: prose, now: start.addingTimeInterval(YapIncomingChipEngine.clipboardLifetime - 1)))
        XCTAssertNil(engine.chip(in: prose, now: start.addingTimeInterval(YapIncomingChipEngine.clipboardLifetime)))

        let chip = try XCTUnwrap(engine.chip(in: prose, now: start))
        engine.finish(chip)
        XCTAssertNil(engine.chip(in: prose, now: start))
        // The next keyboard starts from what this one kept.
        var next = YapIncomingChipEngine(clipboard: engine.clipboard)
        XCTAssertFalse(next.clipboardIsAt(7, now: start), "iOS is not even asked what it is")
        // Something else was copied.
        XCTAssertTrue(next.clipboardIsAt(8, now: start))
        XCTAssertNil(next.chip(in: prose, now: start), "until iOS has said what")
        next.clipboardHolds([.webURL], changeCount: 7)
        XCTAssertNil(next.chip(in: prose, now: start), "an answer about the copy before")
        next.clipboardHolds([.number], changeCount: 8)
        XCTAssertEqual(next.chip(in: prose, now: start)?.title, "Paste number")
    }

    func testTheKeyboardsOwnCopiesAreNotOffered() {
        var engine = copied([.webURL])
        engine.noteOwnCopy(changeCount: 9, now: start)
        XCTAssertFalse(engine.clipboardIsAt(9, now: start))
        XCTAssertNil(engine.chip(in: prose, now: start))
    }

    func testOnlyWhatTheChipSaidIsPasted() {
        XCTAssertEqual(YapClipboardOffer.link.text(in: " https://yap.app/a?b=1\n"), "https://yap.app/a?b=1")
        XCTAssertEqual(YapClipboardOffer.link.text(in: "Look: https://yap.app/a today"), "https://yap.app/a")
        XCTAssertNil(YapClipboardOffer.link.text(in: "no link in here"))
        XCTAssertEqual(YapClipboardOffer.number.text(in: "+1 (415) 555-0132"), "+1 (415) 555-0132")
        XCTAssertEqual(YapClipboardOffer.code.text(in: "482 913"), "482913")
        XCTAssertEqual(YapClipboardOffer.code.text(in: "Your code is 482913. Do not share it."), "482913")
        XCTAssertEqual(YapClipboardOffer.code.text(in: "482913"), "482913")
        XCTAssertNil(YapClipboardOffer.code.text(in: "  "))
    }

    // MARK: - From Yap

    func testEachOriginLastsAsLongAsItSays() {
        for (origin, lifetime) in [(YapIncomingChipOrigin.snapPaste, 90.0), (.scanText, 300), (.sendToKeyboard, 300)] {
            var engine = YapIncomingChipEngine()
            XCTAssertTrue(engine.receive(
                YapIncomingChipPayload(text: "Gate B12", origin: origin, createdAt: start), isPrivacyLocked: false, now: start
            ))
            XCTAssertEqual(engine.chip(in: prose, now: start.addingTimeInterval(lifetime - 1))?.title, "Gate B12")
            XCTAssertEqual(engine.nextExpiry(after: start), start.addingTimeInterval(lifetime))
            XCTAssertNil(engine.chip(in: prose, now: start.addingTimeInterval(lifetime)), "\(origin)")
        }
        XCTAssertTrue(YapIncomingChipOrigin.scanText.isFromPicture && YapIncomingChipOrigin.snapPaste.isFromPicture)
        XCTAssertFalse(YapIncomingChipOrigin.sendToKeyboard.isFromPicture)
    }

    func testTextThatMayNotBeShownIsOnlyCounted() {
        let payload = YapIncomingChipPayload(text: "Write to ana@example.com", origin: .scanText, createdAt: start)
        XCTAssertEqual(YapIncomingChip(payload: payload).title, "Scanned Text · 24 characters")
        XCTAssertFalse("\(payload)".contains("ana"))
    }

    func testWhatIsNoTextIsRefused() {
        for text in ["", " \n", "a\u{0}b", String(repeating: "a", count: YapIncomingChipPayload.maximumBytes + 1)] {
            XCTAssertFalse(YapIncomingChipPayload(text: text, origin: .scanText).isUsable)
        }
        // One word belongs in a field for an address, and a paragraph does not.
        var engine = YapIncomingChipEngine()
        engine.receive(YapIncomingChipPayload(text: "yap.app", origin: .scanText, createdAt: start), isPrivacyLocked: false, now: start)
        XCTAssertNotNil(engine.chip(in: context(.url), now: start))
        engine.receive(
            YapIncomingChipPayload(text: "Two words", origin: .scanText, createdAt: start.addingTimeInterval(1)),
            isPrivacyLocked: false, now: start
        )
        XCTAssertNil(engine.chip(in: context(.url), now: start))
    }

    // MARK: - One chip

    func testTheNewestWinsAndThereAreNeverTwo() throws {
        var engine = copied([.webURL])
        engine.receive(
            YapIncomingChipPayload(text: "Gate B12", origin: .snapPaste, createdAt: start.addingTimeInterval(5)),
            isPrivacyLocked: false, now: start.addingTimeInterval(5)
        )
        let later = start.addingTimeInterval(6)
        XCTAssertEqual(engine.chip(in: prose, now: later)?.title, "Gate B12")

        var macs = YapContinueFromMacChipEngine()
        let mac = YapContinueFromMacContext(
            isPrivacyLocked: false, isVaultLocked: false, field: YapTextFieldTraits(), pairedMacIDs: ["mac"]
        )
        macs.receive(
            YapMacDraft(id: UUID(), text: "From the Mac", updatedAt: later, category: .other, sourceDeviceID: "mac"), in: mac, now: later
        )
        let draft = try XCTUnwrap(macs.chip(in: mac, now: later)).id
        let chips = [macs.chip(in: mac, now: later).map(YapIncomingChip.init(mac:)), engine.chip(in: prose, now: later)]
        XCTAssertEqual(YapIncomingChip.newest(chips)?.id, "mac:\(draft)")
        XCTAssertEqual(YapIncomingChip.newest([chips[1], nil])?.title, "Gate B12")
        XCTAssertNil(YapIncomingChip.newest([nil, nil]))

        // Whichever is answered, what waited behind it goes too.
        engine.finishAll()
        XCTAssertNil(engine.chip(in: prose, now: later))
    }

    // MARK: - The model

    private final class Clipboard: YapIncomingClipboard {
        var changeCount = 1
        var patterns: Set<YapClipboardPattern> = [.webURL]
        var text: String? = "https://yap.app"
        private(set) var detections = 0
        private(set) var reads = 0
        func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>) -> Void) { detections += 1; answer(patterns) }
        func read(_ answer: @escaping @MainActor (String?) -> Void) { reads += 1; answer(text) }
    }

    private func makeStore(locked: Bool = false) throws -> YapSharedStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-incoming-\(UUID().uuidString)")
        let suite = "yap.tests.incoming.\(UUID().uuidString)"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), enableDarwinNotifications: false
        )
        var settings = YapSettings()
        settings.privacyLockEnabled = locked
        XCTAssertTrue(store.saveSettings(settings))
        return store
    }

    private func wait(_ message: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(4)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), message)
    }

    func testTheClipboardIsReadForATapAndForNothingElse() throws {
        let clipboard = Clipboard()
        var saved: YapIncomingClipboardRecord?
        let model = YapIncomingChipModel(store: try makeStore(), clipboard: clipboard, save: { saved = $0 })
        model.setField(YapTextFieldTraits(), contentType: nil)
        model.refresh()
        XCTAssertEqual(clipboard.detections, 0, "locked, and without Full Access")
        model.setPrivacyLocked(false)
        model.refresh()
        XCTAssertEqual(clipboard.detections, 0, "without Full Access")
        model.hasFullAccess = true
        for _ in 0..<5 { model.refresh() }
        XCTAssertEqual(clipboard.detections, 1)
        XCTAssertEqual(clipboard.reads, 0, "opening the keyboard reads nothing")
        let chip = try XCTUnwrap(model.chip)
        XCTAssertEqual(chip.title, "Paste link")

        var typed: String?
        model.take(chip) { typed = $0 }
        XCTAssertEqual(clipboard.reads, 1)
        XCTAssertEqual(typed, "https://yap.app")
        XCTAssertNil(model.chip)
        XCTAssertEqual(saved?.isHandled, true)
        model.take(chip) { typed = $0 }
        XCTAssertNil(typed, "once")
        XCTAssertEqual(clipboard.reads, 1)
    }

    func testAnotherCopyTakesThePlaceOfTheFirstAndTheCrossEndsIt() throws {
        let clipboard = Clipboard()
        let model = YapIncomingChipModel(store: nil, clipboard: clipboard)
        model.hasFullAccess = true
        model.setPrivacyLocked(false)
        model.setField(YapTextFieldTraits(), contentType: nil)
        XCTAssertEqual(model.chip?.title, "Paste link")
        clipboard.changeCount = 2
        clipboard.patterns = []
        model.refreshClipboard()
        XCTAssertNil(model.chip, "what was offered is not there any more")
        clipboard.changeCount = 3
        clipboard.patterns = [.number]
        model.refreshClipboard()
        XCTAssertEqual(model.chip?.title, "Paste number")
        model.dismiss()
        XCTAssertNil(model.chip)
        model.refreshClipboard()
        XCTAssertNil(model.chip)
        XCTAssertEqual(clipboard.reads, 0)
    }

    func testTypingOnTucksTheChipAwayAndASecretFieldHidesIt() {
        let clipboard = Clipboard()
        let model = YapIncomingChipModel(store: nil, clipboard: clipboard)
        model.hasFullAccess = true
        model.setPrivacyLocked(false)
        model.setField(YapTextFieldTraits(), contentType: nil)
        model.stepBack()
        XCTAssertTrue(model.isTucked)
        XCTAssertNotNil(model.chip)
        let detections = clipboard.detections
        clipboard.changeCount = 2
        model.setField(YapTextFieldTraits(isSecureTextEntry: true), contentType: "password")
        XCTAssertNil(model.chip)
        XCTAssertFalse(model.isTucked)
        model.refreshClipboard()
        XCTAssertEqual(clipboard.detections, detections, "in a password field iOS is not asked either")
        model.setField(YapTextFieldTraits(), contentType: nil)
        XCTAssertNotNil(model.chip)
        model.setPrivacyLocked(true)
        XCTAssertNil(model.chip)
    }

    func testTextFromYapIsTakenOnceOutOfTheAppGroup() throws {
        let store = try makeStore()
        let payload = YapIncomingChipPayload(text: "Gate B12, seat 4", origin: .scanText)
        XCTAssertTrue(try store.offerToKeyboard(payload))
        func keyboard() -> YapIncomingChipModel {
            let model = YapIncomingChipModel(store: store)
            model.hasFullAccess = true
            model.setPrivacyLocked(false)
            model.setField(YapTextFieldTraits(), contentType: nil)
            model.refresh()
            return model
        }
        let first = keyboard(), second = keyboard()
        wait("both show it") { first.chip != nil && second.chip != nil }
        XCTAssertEqual(first.chip?.isFromPicture, true)
        var typed: [String?] = []
        first.take(try XCTUnwrap(first.chip)) { typed.append($0) }
        second.take(try XCTUnwrap(second.chip)) { typed.append($0) }
        wait("both are answered") { typed.count == 2 }
        XCTAssertEqual(typed.compactMap { $0 }, ["Gate B12, seat 4"], "one of them types it")
        XCTAssertNil(second.chip)
        XCTAssertNil(store.loadIncomingChipPayload())
    }

    /// Another process may hold the file's lock for seconds. The main thread waits for nobody, and
    /// what comes back late is not typed somewhere else.
    func testTakingTextFromYapWaitsForNoLockAndIsNotTypedInTheNextField() throws {
        final class Clock: @unchecked Sendable { var ahead: TimeInterval = 0 }
        let changes = [
            "nothing", "another field", "the lock", "a password", "gone", "a code", "a code it had not told of",
            "an address", "there and back", "too late"
        ]
        for change in changes {
            let clock = Clock()
            let store = try makeStore()
            XCTAssertTrue(try store.offerToKeyboard(YapIncomingChipPayload(text: "Gate B12", origin: .snapPaste)))
            let held = DispatchSemaphore(value: 0), queue = DispatchQueue(label: "yap.tests.incoming")
            let model = YapIncomingChipModel(store: store, worker: { job in
                queue.async {
                    XCTAssertFalse(Thread.isMainThread)
                    job()
                }
            }, clock: { Date().addingTimeInterval(clock.ahead) })
            model.hasFullAccess = true
            model.setPrivacyLocked(false)
            model.setField(YapTextFieldTraits(), contentType: nil)
            model.refresh()
            wait("it is offered") { model.chip != nil }
            let chip = try XCTUnwrap(model.chip)

            queue.async { held.wait() }
            var answers: [String?] = []
            model.take(chip) { answers.append($0) }
            XCTAssertEqual(answers.count, 0, "it came back before the file was read")
            XCTAssertNil(model.chip, "the chip goes at once")
            switch change {
            case "another field": model.fieldDidChange()
            case "the lock": model.setPrivacyLocked(true)
            case "a password": model.setField(YapTextFieldTraits(isSecureTextEntry: true), contentType: "password")
            case "gone": model.end()
            // A code may be pasted there, and nothing else.
            case "a code": model.setField(YapTextFieldTraits(), contentType: "one-time-code")
            case "a code it had not told of":
                model.lookAgain = { [weak model] in model?.setField(YapTextFieldTraits(), contentType: "one-time-code") }
            case "an address": model.setField(YapTextFieldTraits(keyboardKind: .emailAddress), contentType: nil)
            case "there and back":
                model.setField(YapTextFieldTraits(), contentType: "one-time-code")
                model.setField(YapTextFieldTraits(), contentType: nil)
            case "too late": clock.ahead = 91
            default: break
            }
            held.signal()
            wait("it is answered") { !answers.isEmpty }
            XCTAssertEqual(answers, [change == "nothing" ? "Gate B12" : nil], change)
        }
    }

    /// iOS may ask the user before it hands the clipboard over, and the field changes meanwhile.
    func testWhatWasCopiedIsNotTypedInAFieldThatHasChangedSince() throws {
        final class Slow: YapIncomingClipboard {
            var changeCount = 1
            var waiting: (@MainActor (String?) -> Void)?
            func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>) -> Void) { answer([.webURL]) }
            func read(_ answer: @escaping @MainActor (String?) -> Void) { waiting = answer }
        }
        for change in ["nothing", "a code", "a code it had not told of", "refused"] {
            let clipboard = Slow(), model = YapIncomingChipModel(store: try makeStore(), clipboard: clipboard)
            model.hasFullAccess = true
            model.setPrivacyLocked(false)
            model.setField(YapTextFieldTraits(), contentType: nil)
            var answers: [String?] = []
            model.take(try XCTUnwrap(model.chip)) { answers.append($0) }
            if change == "a code" { model.setField(YapTextFieldTraits(), contentType: "one-time-code") }
            if change == "a code it had not told of" {
                model.lookAgain = { [weak model] in model?.setField(YapTextFieldTraits(), contentType: "one-time-code") }
            }
            clipboard.waiting?(change == "refused" ? nil : "https://yap.app")
            XCTAssertEqual(answers, [change == "nothing" ? "https://yap.app" : nil], change)
        }
    }

    /// The text is Yap's and not the field's: it is still offered when the cursor moves on while
    /// the file is being read.
    func testWhatYapLeftIsNotLostToAChangeOfFieldWhileItIsRead() throws {
        let store = try makeStore()
        XCTAssertTrue(try store.offerToKeyboard(YapIncomingChipPayload(text: "Gate B12", origin: .scanText)))
        let model = YapIncomingChipModel(store: store)
        model.hasFullAccess = true
        model.setField(YapTextFieldTraits(), contentType: nil)
        model.setPrivacyLocked(false)
        model.fieldDidChange()
        model.setField(YapTextFieldTraits(isSecureTextEntry: true), contentType: "password")
        model.setField(YapTextFieldTraits(), contentType: nil)
        wait("it is offered") { model.chip != nil }
    }

    /// The keyboard is back, and has not read yet how Privacy Lock stands. It may have gone on.
    func testNothingIsLookedForAsLongAsNobodyKnowsOfTheLock() throws {
        let store = try makeStore()
        XCTAssertTrue(try store.offerToKeyboard(YapIncomingChipPayload(text: "Gate B12", origin: .sendToKeyboard)))
        let clipboard = Clipboard()
        clipboard.patterns = []
        // Everything on the disk at once: what is not there after a call was not asked for.
        let model = YapIncomingChipModel(store: store, clipboard: clipboard, worker: { $0() })
        model.hasFullAccess = true
        model.setField(YapTextFieldTraits(), contentType: nil)
        model.setPrivacyLocked(false)
        wait("it is offered") { model.chip?.title == "Gate B12" }
        let detections = clipboard.detections

        model.end()
        model.setPrivacyLocked(true, isKnown: false)
        clipboard.changeCount = 2
        clipboard.patterns = [.webURL]
        model.setField(YapTextFieldTraits(), contentType: nil)
        model.refresh()
        model.refreshClipboard()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(model.chip)
        XCTAssertEqual(clipboard.detections, detections, "iOS is not asked what was copied")
        XCTAssertNotNil(store.loadIncomingChipPayload(), "what Yap left is not lost for it")

        // It is off: both are looked for, without another word.
        model.setPrivacyLocked(false)
        XCTAssertEqual(clipboard.detections, detections + 1)
        wait("it is offered again") { model.chip != nil }

        // The next time it is on, and what Yap left goes with it.
        model.setPrivacyLocked(true, isKnown: false)
        XCTAssertNil(model.chip)
        XCTAssertNotNil(store.loadIncomingChipPayload())
        model.setPrivacyLocked(true)
        XCTAssertNil(store.loadIncomingChipPayload())
        model.refresh()
        XCTAssertNil(model.chip)
        XCTAssertEqual(clipboard.detections, detections + 1)
    }

    /// `ios/Shared/Keyboard` is not in this package: what it asks the clipboard is read off its
    /// source.
    func testNothingButTheKindAndTheCountIsAskedBeforeATap() throws {
        let ios = URL(fileURLWithPath: #filePath).pathComponents.dropLast(5).joined(separator: "/").dropFirst()
        let source = try String(contentsOfFile: "\(ios)/Shared/Keyboard/YapIncomingChipViews.swift", encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "final class YapSystemIncomingClipboard"))
        let read = try XCTUnwrap(source.range(of: "func read(", range: start.upperBound..<source.endIndex))
        let before = source[start.lowerBound..<read.lowerBound]
        XCTAssertTrue(before.contains("detectPatterns(for:"))
        for word in ["types", "YapKeyboardPasteboard", ".string", ".items", ".url", "itemProviders", "detectValues", "data("] {
            XCTAssertFalse(before.contains(word), word)
        }
        // After it, what a password manager marked is refused before anything is read.
        let end = try XCTUnwrap(source.range(of: "// MARK: - The Chip", range: read.upperBound..<source.endIndex))
        let after = source[read.lowerBound..<end.lowerBound]
        XCTAssertTrue(after.contains(
            "YapClipboardSafety.text(ofTypes: YapKeyboardPasteboard.types(on: pasteboard)) { pasteboard.string }"
        ))
        XCTAssertEqual(after.components(separatedBy: ".string").count, 2, "there is no other way to it")
    }

    func testTheAppGroupKeepsNothingThatIsOldOrLocked() throws {
        let store = try makeStore()
        let old = YapIncomingChipPayload(text: "Old", origin: .snapPaste, createdAt: Date().addingTimeInterval(-91))
        XCTAssertFalse(try store.offerToKeyboard(old))
        let payload = YapIncomingChipPayload(text: "New", origin: .snapPaste)
        XCTAssertTrue(try store.offerToKeyboard(payload))
        XCTAssertNil(store.loadIncomingChipPayload(now: Date().addingTimeInterval(91)))
        XCTAssertNil(store.loadIncomingChipPayload(), "it was deleted, not only passed over")

        XCTAssertTrue(try store.offerToKeyboard(payload))
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertNil(store.claimIncomingChipPayload(id: payload.id))
        XCTAssertNil(store.loadIncomingChipPayload())
        XCTAssertFalse(try store.offerToKeyboard(payload))
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertNil(store.loadIncomingChipPayload())
    }
}
