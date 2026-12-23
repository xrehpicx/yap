import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest

@testable import yap_helper

final class InsertionAndVoiceCommandTests: XCTestCase {

    // MARK: - Mid-Sentence Insertion Formatting (`Formatter.fitIntoContext`)

    func testMidSentenceInsertionLowercasesStripsPeriodAndPreventsDoubleSpaces() {
        let ctx = InsertionContext(before: "We should ", after: " before Friday.")
        let plan = Formatter.fitIntoContext("Run the tests.", context: ctx, trailingSpace: true)
        XCTAssertEqual(plan.text, "run the tests")
        XCTAssertEqual(plan.pasteText, "run the tests")
        XCTAssertEqual(ctx.before + plan.pasteText + ctx.after, "We should run the tests before Friday.")
    }

    func testMidSentenceInsertionWithoutSurroundingSpacesAddsBothGlueSpaces() {
        let ctx = InsertionContext(before: "We should", after: "before Friday.")
        let plan = Formatter.fitIntoContext("Run the tests.", context: ctx, trailingSpace: true)
        XCTAssertEqual(plan.text, "run the tests")
        XCTAssertEqual(plan.pasteText, " run the tests ")
        XCTAssertEqual(ctx.before + plan.pasteText + ctx.after, "We should run the tests before Friday.")
    }

    func testMidSentenceInsertionBeforePeriodPreventsDoublePeriodAndTrailingSpace() {
        let ctx = InsertionContext(before: "Let's meet tomorrow", after: ".")
        let plan = Formatter.fitIntoContext("At 5 pm.", context: ctx, trailingSpace: true)
        XCTAssertEqual(plan.text, "at 5 pm")
        XCTAssertEqual(plan.pasteText, " at 5 pm")
        XCTAssertEqual(ctx.before + plan.pasteText + ctx.after, "Let's meet tomorrow at 5 pm.")
    }

    func testMidSentenceInsertionInsideParenthesesHasCleanSpacingAndCasing() {
        let ctx = InsertionContext(before: "Call me (", after: ")")
        let plan = Formatter.fitIntoContext("After lunch.", context: ctx, trailingSpace: true)
        XCTAssertEqual(plan.text, "after lunch")
        XCTAssertEqual(plan.pasteText, "after lunch")
        XCTAssertEqual(ctx.before + plan.pasteText + ctx.after, "Call me (after lunch)")
    }

    func testMidSentenceInsertionPreservesProperNounsIAndAcronyms() {
        let ctx = InsertionContext(before: "I met ", after: " Friday afternoon.")

        let pronoun = Formatter.fitIntoContext("Him on.", context: ctx)
        XCTAssertEqual(ctx.before + pronoun.pasteText + ctx.after, "I met him on Friday afternoon.")

        let person = Formatter.fitIntoContext("Sarah on.", context: ctx)
        XCTAssertEqual(ctx.before + person.pasteText + ctx.after, "I met Sarah on Friday afternoon.")

        let firstPerson = Formatter.fitIntoContext("I'm sure we met.", context: InsertionContext(before: "Because ", after: " yesterday."))
        XCTAssertEqual(firstPerson.text, "I'm sure we met")

        let acronym = Formatter.fitIntoContext("API v2.", context: InsertionContext(before: "We should use ", after: " here."))
        XCTAssertEqual(acronym.text, "API v2")

        let brand = Formatter.fitIntoContext("GitHub.", context: InsertionContext(before: "Push it to ", after: "."))
        XCTAssertEqual(brand.text, "GitHub")
        XCTAssertEqual("Push it to " + brand.pasteText + ".", "Push it to GitHub.")
    }

    func testMidSentenceInsertionPreservesScreenVocabularyCapitalization() {
        let screen = ScreenVocabulary(texts: ["Zorblax is running"], always: ["Zorblax"])
        let ctx = InsertionContext(before: "We need to restart ", after: " right now.")
        let plan = Formatter.fitIntoContext("Zorblax soon.", context: ctx, screen: screen)
        XCTAssertEqual(plan.text, "Zorblax soon")
    }

    func testBeginningOfExistingSentenceKeepsCapitalAndStripsTrailingPeriod() {
        let ctx1 = InsertionContext(before: "", after: " is going to be great.")
        let p1 = Formatter.fitIntoContext("This release.", context: ctx1)
        XCTAssertEqual(p1.text, "This release")
        XCTAssertEqual(ctx1.before + p1.pasteText + ctx1.after, "This release is going to be great.")

        let ctx2 = InsertionContext(before: "", after: "is going to be great.")
        let p2 = Formatter.fitIntoContext("This release.", context: ctx2)
        XCTAssertEqual(ctx2.before + p2.pasteText + ctx2.after, "This release is going to be great.")
    }

    func testAfterCompletedSentenceKeepsCapitalAddsLeadingSpaceAndKeepsPeriod() {
        let ctx = InsertionContext(before: "We shipped v0.1.21.", after: "")
        let plan = Formatter.fitIntoContext("Now let's test it.", context: ctx, trailingSpace: true)
        XCTAssertEqual(plan.text, "Now let's test it.")
        XCTAssertEqual(plan.pasteText, " Now let's test it. ")
        XCTAssertEqual(ctx.before + plan.pasteText + ctx.after, "We shipped v0.1.21. Now let's test it. ")
    }

    func testAppendingToCapitalizedVsLowercaseCasualSentence() {
        let formal = InsertionContext(before: "We should probably ", after: "")
        let pFormal = Formatter.fitIntoContext("Ship it tomorrow.", context: formal, trailingSpace: true)
        XCTAssertEqual(pFormal.text, "ship it tomorrow.")
        XCTAssertEqual(formal.before + pFormal.pasteText, "We should probably ship it tomorrow. ")

        let casual = InsertionContext(before: "we should probably ", after: "")
        let pCasual = Formatter.fitIntoContext("Ship it tomorrow.", context: casual, trailingSpace: true)
        XCTAssertEqual(pCasual.text, "ship it tomorrow")
        XCTAssertEqual(casual.before + pCasual.pasteText, "we should probably ship it tomorrow ")

        // Explicit question mark is always preserved even in casual lowercase sentences.
        let pQuestion = Formatter.fitIntoContext("Ship it tomorrow?", context: casual, trailingSpace: true)
        XCTAssertEqual(pQuestion.text, "ship it tomorrow?")
    }

    func testBulletPrefixAndEmptyContextKeepStandaloneCapitalization() {
        let bullet = InsertionContext(before: "- ", after: "")
        let pBullet = Formatter.fitIntoContext("Ship it tomorrow.", context: bullet)
        XCTAssertEqual(pBullet.text, "Ship it tomorrow.")

        let empty = Formatter.fitIntoContext("Ship it tomorrow.", context: nil, trailingSpace: true)
        XCTAssertEqual(empty.text, "Ship it tomorrow.")
        XCTAssertEqual(empty.pasteText, "Ship it tomorrow. ")
    }

    func testAbbreviationAfterEgIsMidSentenceAndProtectedTrailingPeriodKept() {
        let afterEg = InsertionContext(before: "Use a fast format, e.g. ", after: " for audio.")
        let p1 = Formatter.fitIntoContext("Compact AAC.", context: afterEg)
        XCTAssertEqual(p1.text, "compact AAC")

        let keepEtc = InsertionContext(before: "Bring ", after: " tomorrow.")
        let p2 = Formatter.fitIntoContext("Snacks, drinks, etc.", context: keepEtc)
        XCTAssertEqual(p2.text, "snacks, drinks, etc.")
    }

    // MARK: - Configurable Voice Commands (`VoiceCommandMatcher` & `ShortcutKeyParser`)

    func testVoiceCommandMatchesTrailingSendMessageAndStripsTriggerCleanly() {
        let rules = VoiceCommandRule.defaults

        let m1 = VoiceCommandMatcher.match(in: "Hey I'm on my way, send message.", rules: rules)
        XCTAssertEqual(m1?.remainingText, "Hey I'm on my way")
        XCTAssertEqual(m1?.rule.action, .pressReturn)

        let m2 = VoiceCommandMatcher.match(in: "Are you free at 5? Send message.", rules: rules)
        XCTAssertEqual(m2?.remainingText, "Are you free at 5?")
        XCTAssertEqual(m2?.rule.action, .pressReturn)

        let m3 = VoiceCommandMatcher.match(in: "Ship the PR. Submit message!", rules: rules)
        XCTAssertEqual(m3?.remainingText, "Ship the PR.")
        XCTAssertEqual(m3?.rule.action, .pressCmdReturn)
    }

    func testVoiceCommandKeepsSentenceMarksAndDropsSeparators() {
        for (said, body) in [
            ("Can you check this? Send message", "Can you check this?"),
            ("Can you check this? Send message.", "Can you check this?"),
            ("Can you check this?send message", "Can you check this?"),
            ("Can you check this? , send message", "Can you check this?"),
            ("Ship it now! Send message!", "Ship it now!"),
            ("We are done. Send message", "We are done."),
            ("Let me think... send message", "Let me think..."),
            ("He asked \"is it done?\" Send message.", "He asked \"is it done?\""),
            ("Review the page, send message", "Review the page"),
            ("Review the page - send message.", "Review the page"),
            ("Review the page send message", "Review the page"),
            // Said in one breath: the recognizer puts the "?" after the command.
            ("Can you check this, send message?", "Can you check this?"),
            ("Can you check this send message?", "Can you check this?"),
            // Nothing in front of the command asks anything.
            ("Review the page, send message?", "Review the page"),
            ("What I meant was Friday, send message?", "What I meant was Friday"),
            ("Open package.json, send message?", "Open package.json"),
            ("Can you check this, send message!", "Can you check this"),
        ] {
            XCTAssertEqual(VoiceCommandMatcher.match(in: said, rules: VoiceCommandRule.defaults)?.remainingText, body, said)
        }
        for prose in [
            "I want to send message logs", "Can you send message logs to Raj?", "Open send_message.swift", "Did they send messages?",
        ] {
            XCTAssertNil(VoiceCommandMatcher.match(in: prose, rules: VoiceCommandRule.defaults), prose)
        }
    }

    func testVoiceCommandStandaloneReturnsEmptyRemainingText() {
        let m = VoiceCommandMatcher.match(in: "Send message.", rules: VoiceCommandRule.defaults)
        XCTAssertEqual(m?.remainingText, "")
        XCTAssertEqual(m?.rule.action, .pressReturn)
    }

    func testVoiceCommandDoesNotFalseTriggerMidSentenceOrOnDisabledRules() {
        let mid = VoiceCommandMatcher.match(
            in: "I need to send message to Sarah later.",
            rules: VoiceCommandRule.defaults)
        XCTAssertNil(mid, "trigger phrase in the middle of a sentence must not fire")

        let partialWord = VoiceCommandMatcher.match(
            in: "Please resend message.",
            rules: VoiceCommandRule.defaults)
        XCTAssertNil(partialWord, "partial word suffix must not match word boundary")

        let disabled = [VoiceCommandRule(phrase: "send message", action: .pressReturn, enabled: false)]
        XCTAssertNil(VoiceCommandMatcher.match(in: "Hello, send message", rules: disabled))
    }

    func testVoiceCommandPrefersLongestMatchingRuleAndCustomShortcuts() {
        let rules = [
            VoiceCommandRule(phrase: "send", action: .pressReturn),
            VoiceCommandRule(phrase: "send it now", action: .keyCombo, shortcut: "cmd+shift+return"),
        ]
        let m = VoiceCommandMatcher.match(in: "Looks good, send it now.", rules: rules)
        XCTAssertEqual(m?.remainingText, "Looks good")
        XCTAssertEqual(m?.rule.action, .keyCombo)
        XCTAssertEqual(m?.rule.shortcut, "cmd+shift+return")

        let stroke = ShortcutKeyParser.parse("cmd+shift+return")
        XCTAssertEqual(stroke?.keyCode, CGKeyCode(kVK_Return))
        XCTAssertTrue(stroke?.flags.contains(.maskCommand) == true)
        XCTAssertTrue(stroke?.flags.contains(.maskShift) == true)
        XCTAssertEqual(ShortcutKeyParser.parse("⌘k")?.keyCode, CGKeyCode(kVK_ANSI_K))
        XCTAssertNil(ShortcutKeyParser.parse("notakey"))
    }

    func testFinalizeDetailedPreservesTrailingVoiceCommandAndPrecedingWords() async {
        // Previously, "Hello, this is just a text message, send message." lost "message," during formatting,
        // and localPolish rewrote "Send message." into "Send a message." before VoiceCommandMatcher ran.
        let out = await Dictation.finalizeDetailed(
            from: "Hello, this is just a text message, send message.",
            format: true,
            localPolish: false,
            useFDT: false,
            screen: nil,
            voiceCommands: VoiceCommandRule.defaults
        )
        let matched = VoiceCommandMatcher.match(in: out.text, rules: VoiceCommandRule.defaults)
        XCTAssertEqual(matched?.remainingText, "Hello, this is just a text message")
        XCTAssertEqual(matched?.rule.action, .pressReturn)

        let standalone = await Dictation.finalizeDetailed(
            from: "Send message.",
            format: true,
            localPolish: false,
            useFDT: false,
            screen: nil,
            voiceCommands: VoiceCommandRule.defaults
        )
        let standaloneMatch = VoiceCommandMatcher.match(in: standalone.text, rules: VoiceCommandRule.defaults)
        XCTAssertEqual(standaloneMatch?.remainingText, "")
        XCTAssertEqual(standaloneMatch?.rule.action, .pressReturn)
    }

    func testConfigDecodesVoiceCommandsWithSafeDefaults() throws {
        let legacy = Data(#"{"hotkey": "fn"}"#.utf8)
        let cfg = try JSONDecoder().decode(Config.self, from: legacy)
        XCTAssertTrue(cfg.voiceCommandsEnabled)
        XCTAssertEqual(cfg.voiceCommands.count, 2)
        XCTAssertEqual(cfg.voiceCommands.first?.phrase, "send message")
        XCTAssertEqual(cfg.voiceCommands.first?.action, .pressReturn)
    }
}
