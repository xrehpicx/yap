import XCTest
@testable import YapCore

/// "Continue draft from Mac": when there is a chip, what it gives away, and that it works once.
final class YapContinueFromMacChipTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let open = YapContinueFromMacContext(
        isPrivacyLocked: false, isVaultLocked: false, field: YapTextFieldTraits(), pairedMacIDs: ["mac"]
    )
    private let text = "Can you look at the build before lunch and tell me what broke"

    private func after(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    private func draft(
        _ text: String? = nil, id: UUID = UUID(), at date: Date? = nil, category: YapMacDraftCategory = .message, from device: String = "mac"
    ) -> YapMacDraft {
        YapMacDraft(id: id, text: text ?? self.text, updatedAt: date ?? now, category: category, sourceDeviceID: device)
    }

    private func with(_ change: (inout YapContinueFromMacContext) -> Void) -> YapContinueFromMacContext {
        var context = open
        change(&context)
        return context
    }

    private func engine(with draft: YapMacDraft) -> YapContinueFromMacChipEngine {
        var engine = YapContinueFromMacChipEngine()
        XCTAssertNil(engine.receive(draft, in: open, now: now))
        return engine
    }

    func testAChipIsShownAndInsertsOnce() throws {
        let sent = draft()
        var engine = engine(with: sent)
        let chip = try XCTUnwrap(engine.chip(in: open, now: after(1)))
        XCTAssertEqual(chip.characterCount, text.count)
        XCTAssertEqual(chip.snippet, "Can you look at the build…")
        XCTAssertEqual(chip.expiresAt, after(300))
        XCTAssertEqual(engine.insert(chip, in: open, now: after(2)), text)
        XCTAssertNil(engine.insert(chip, in: open, now: after(2)), "A second tap")
        XCTAssertNil(engine.chip(in: open, now: after(3)))
        XCTAssertNil(engine.expiresAt)
        XCTAssertEqual(engine.receive(sent, in: open, now: after(4)), .handled)
    }

    func testDismissedStaysDismissedAfterARelaunch() throws {
        let sent = draft()
        var engine = engine(with: sent)
        engine.dismiss(try XCTUnwrap(engine.chip(in: open, now: now)))
        XCTAssertNil(engine.chip(in: open, now: now))
        let saved = try JSONEncoder().encode(engine.handled)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("build"))
        var next = YapContinueFromMacChipEngine(handled: try JSONDecoder().decode(YapHandledMacDrafts.self, from: saved))
        XCTAssertEqual(next.receive(sent, in: open, now: now), .handled)
        XCTAssertNil(next.receive(draft(), in: open, now: now))
    }

    func testLockedThereIsNoChipAndTheDraftIsGone() throws {
        for context in [
            with { $0.isPrivacyLocked = true }, with { $0.isVaultLocked = true }, with { $0.isPrivacyLocked = nil },
            with { $0.isVaultLocked = nil }
        ] {
            var fresh = YapContinueFromMacChipEngine()
            XCTAssertEqual(fresh.receive(draft(), in: context, now: now), .locked)
            XCTAssertNil(fresh.chip(in: open, now: now))

            var engine = engine(with: draft())
            let chip = try XCTUnwrap(engine.chip(in: open, now: now))
            XCTAssertNil(engine.insert(chip, in: context, now: now), "Locked between showing it and the tap")
            XCTAssertNil(engine.chip(in: open, now: now), "Unlocking does not bring it back")
        }
    }

    func testNoChipInASecureOrSpecialField() throws {
        var engine = engine(with: draft())
        let chip = try XCTUnwrap(engine.chip(in: open, now: now))
        for field in [
            YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(isCodeOrIdentifierField: true),
            YapTextFieldTraits(keyboardKind: .numberPad), YapTextFieldTraits(keyboardKind: .phonePad),
            YapTextFieldTraits(keyboardKind: .emailAddress), YapTextFieldTraits(keyboardKind: .url), nil
        ] {
            let context = with { $0.field = field }
            XCTAssertNil(engine.chip(in: context, now: now))
            XCTAssertNil(engine.insert(chip, in: context, now: now))
        }
        XCTAssertEqual(engine.chip(in: open, now: now), chip, "It waits for the next field")
    }

    func testItExpires() {
        var engine = engine(with: draft())
        XCTAssertNotNil(engine.chip(in: open, now: after(299)))
        XCTAssertNil(engine.chip(in: open, now: after(300)))
        XCTAssertNil(engine.chip(in: open, now: after(1)), "The draft is gone, not hidden")
    }

    func testClocksDoNotMakeItLastLonger() {
        var engine = YapContinueFromMacChipEngine()
        XCTAssertEqual(engine.receive(draft(at: after(-300)), in: open, now: now), .stale)
        XCTAssertEqual(engine.receive(draft(at: after(31)), in: open, now: now), .stale)
        XCTAssertEqual(engine.receive(draft(at: Date(timeIntervalSince1970: .nan)), in: open, now: now), .stale)
        XCTAssertNil(engine.receive(draft(at: after(20)), in: open, now: now))
        XCTAssertEqual(engine.expiresAt, after(300))
        XCTAssertNil(engine.chip(in: open, now: after(-3_600)), "The clock was set back")
        var long = YapContinueFromMacChipEngine(freshness: 86_400)
        XCTAssertEqual(long.receive(draft(at: after(-301)), in: open, now: now), .stale)
        var none = YapContinueFromMacChipEngine(freshness: .nan)
        XCTAssertEqual(none.receive(draft(), in: open, now: now), .stale)
    }

    func testOnlyFromAPairedMac() {
        var engine = YapContinueFromMacChipEngine()
        XCTAssertEqual(engine.receive(draft(from: "other"), in: open, now: now), .unpaired)
        XCTAssertNil(engine.receive(draft(), in: open, now: now))
        XCTAssertNil(engine.chip(in: with { $0.pairedMacIDs = [] }, now: now))
        XCTAssertNil(engine.chip(in: open, now: now))
    }

    func testDraftsWithSecretsAreRefused() {
        for secret in [
            "the password is swordfish", "swordfish is the wifi password",
            "pass\u{200D}word: swordfish", "p\u{AD}assword is swordfish", "482910", "482 910",
            "Your code is 482910", "482910 is your verification code", "4111 1111 1111 1111", "4111\u{200B}1111\u{200B}1111\u{200B}1111",
            "ghp_abcdefghijklmnopqrstuvwx", "Authorization: Bearer abc123def456ghi789", "hubkiq-Pozsy5-tifxon", "P@ssw0rd99",
            "pa\tssword: swordfish", "O\u{1B}TP\u{1B}482910", "pa\u{301}ssword: demo", "pássword: demo", "Authorization: bearer supabase",
            "Token supabase\nContent-Type: application/json", "API-Key abc-supabase\nAccept: b", "Basic abc+supabase\nHost: a",
            "Bearer supabase\nHost: a",
            "hello \u{202E}there", "hello\u{200B}there", "hel\u{AD}lo there",
            "hello\u{0}there", "hello\u{1B}[2Jthere", "hello\u{7F}there", "code ４８２９１０", "OTP is A7X9K2"
        ] {
            var engine = YapContinueFromMacChipEngine()
            XCTAssertEqual(engine.receive(draft(secret), in: open, now: now), .secret, secret.debugDescription)
            XCTAssertNil(engine.chip(in: open, now: now))
        }
        var engine = YapContinueFromMacChipEngine()
        XCTAssertEqual(engine.receive(draft(category: .passwordManager), in: open, now: now), .secret)
        XCTAssertEqual(engine.receive(draft(" \n…"), in: open, now: now), .empty)
        XCTAssertEqual(engine.receive(draft(String(repeating: "word ", count: 4_000)), in: open, now: now), .tooLong)
    }

    func testANewerDraftTakesThePlaceOfAnOlderOne() {
        let first = draft("The first one is here", at: after(-10))
        var engine = engine(with: first)
        XCTAssertNil(engine.receive(draft("The second one is here"), in: open, now: now))
        XCTAssertEqual(engine.receive(first, in: open, now: now), .outdated)
        XCTAssertEqual(engine.chip(in: open, now: now)?.snippet, "The second one is here")
    }

    /// The draft went on and now has a password in it: what it was before is not offered.
    func testADraftThatBecameSecretIsTakenBack() {
        let id = UUID()
        var engine = engine(with: draft(id: id, at: after(-10)))
        XCTAssertEqual(engine.receive(draft("the password is swordfish", id: id), in: open, now: now), .secret)
        XCTAssertNil(engine.chip(in: open, now: now))
    }

    func testATapOnAChipThatChangedDoesNothing() throws {
        let id = UUID()
        var engine = engine(with: draft(id: id, at: after(-10)))
        let old = try XCTUnwrap(engine.chip(in: open, now: now))
        XCTAssertNil(engine.receive(draft("Something else altogether", id: id), in: open, now: now))
        XCTAssertNil(engine.insert(old, in: open, now: now))
        XCTAssertNotNil(engine.chip(in: open, now: now))
    }

    /// The same draft at the same moment, as long and with the same first words: only the text is
    /// another, and the chip looks the same.
    func testAnOlderChipNeverInsertsANewerText() throws {
        let id = UUID(), beginning = String(repeating: "Can you look at the build ", count: 6)
        var engine = engine(with: draft(beginning + "today", id: id))
        let old = try XCTUnwrap(engine.chip(in: open, now: now))
        XCTAssertNil(engine.receive(draft(beginning + "never", id: id), in: open, now: now))
        let new = try XCTUnwrap(engine.chip(in: open, now: now))
        XCTAssertEqual(old.snippet, new.snippet)
        XCTAssertNotEqual(old, new)
        XCTAssertNil(engine.insert(old, in: open, now: now))
        XCTAssertEqual(engine.insert(new, in: open, now: now), beginning + "never")

        // To Swift these two are the same string.
        engine = self.engine(with: draft(beginning + "caf\u{E9}", id: id))
        let composed = try XCTUnwrap(engine.chip(in: open, now: now))
        XCTAssertNil(engine.receive(draft(beginning + "cafe\u{301}", id: id), in: open, now: now))
        XCTAssertNil(engine.insert(composed, in: open, now: now))
        // And back again: it is the version that counts, not what it says.
        XCTAssertNil(engine.receive(draft(beginning + "caf\u{E9}", id: id), in: open, now: now))
        XCTAssertNil(engine.insert(composed, in: open, now: now))
    }

    func testTheSameDraftSentTwiceKeepsItsChip() throws {
        let sent = draft()
        var engine = engine(with: sent)
        let chip = try XCTUnwrap(engine.chip(in: open, now: now))
        XCTAssertNil(engine.receive(sent, in: open, now: after(5)))
        XCTAssertEqual(engine.insert(chip, in: open, now: after(6)), text)
    }

    func testTheSnippetGivesNothingPrivateAway() throws {
        for private_ in ["Write to raj@yap.app about it", "Call +1 (415) 555-1234 today", "Look at https://yap.app/x today"] {
            var engine = engine(with: draft(private_))
            let chip = try XCTUnwrap(engine.chip(in: open, now: now))
            XCTAssertNil(chip.snippet)
            XCTAssertEqual(chip.characterCount, private_.count)
        }
        XCTAssertEqual(YapContinueFromMacChipEngine.snippet(of: "hello \u{202E}there\nagain", found: []), "hello there again")
        var lines = engine(with: draft("love it ❤️\n👩‍👩‍👧\tagain"))
        XCTAssertEqual(lines.chip(in: open, now: now)?.snippet, "love it ❤️ 👩‍👩‍👧 again")
        let sent = draft()
        var engine = engine(with: sent)
        let chip = try XCTUnwrap(engine.chip(in: open, now: now))
        for shown in ["\(sent)", String(reflecting: sent), "\(chip)", String(reflecting: chip)] {
            XCTAssertFalse(shown.contains("build") || shown.contains("Can you"), shown)
        }
    }

    func testWhatIsHandledIsLimited() throws {
        var handled = YapHandledMacDrafts()
        let ids = (0..<100).map { _ in UUID() }
        ids.forEach { handled.insert($0) }
        XCTAssertEqual(handled.ids, Array(ids.suffix(YapHandledMacDrafts.maximumCount)))
        let huge = try JSONEncoder().encode(["ids": ids])
        XCTAssertEqual(try JSONDecoder().decode(YapHandledMacDrafts.self, from: huge).ids.count, YapHandledMacDrafts.maximumCount)
    }

    func testADraftFromANewerMacIsRead() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft())) as? [String: Any])
        object["category"] = "hologram"
        let read = try JSONDecoder().decode(YapMacDraft.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(read.category, .other)
    }

    func testTheLargestDraftTakesLittleTime() {
        for piece in ["a ", "1 ", "password for ", "e\u{301}", "a\u{200B}", "👩‍👩‍👧", "@", "code "] {
            let text = String(repeating: piece, count: YapContinueFromMacChipEngine.maximumBytes / piece.utf8.count)
            var engine = YapContinueFromMacChipEngine()
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = engine.receive(draft(text), in: open, now: now)
            XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9, 1.5, piece.debugDescription)
        }
    }
}
