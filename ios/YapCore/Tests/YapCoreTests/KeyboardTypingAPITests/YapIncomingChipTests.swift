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

    private func copied(_ patterns: Set<YapClipboardPattern>, isConcealed: Bool = false) -> YapIncomingChipEngine {
        var engine = YapIncomingChipEngine()
        XCTAssertTrue(engine.clipboardIsAt(7, now: start))
        engine.clipboardHolds(patterns, isConcealed: isConcealed, changeCount: 7)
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
        next.clipboardHolds([.webURL], isConcealed: false, changeCount: 7)
        XCTAssertNil(next.chip(in: prose, now: start), "an answer about the copy before")
        next.clipboardHolds([.number], isConcealed: false, changeCount: 8)
        XCTAssertEqual(next.chip(in: prose, now: start)?.title, "Paste number")
    }

    func testPasswordsAndTheKeyboardsOwnCopiesAreNotOffered() {
        var engine = copied([.webURL], isConcealed: true)
        XCTAssertNil(engine.chip(in: prose, now: start))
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
        func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>, Bool) -> Void) { detections += 1; answer(patterns, false) }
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
        XCTAssertEqual(typed, ["Gate B12, seat 4", nil])
        XCTAssertNil(second.chip)
        XCTAssertNil(store.loadIncomingChipPayload())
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
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false)))
        XCTAssertNil(store.loadIncomingChipPayload())
    }
}
