import XCTest
@testable import yap_helper

final class MakimaMatcherTests: XCTestCase {
    private func rule(_ phrase: String = "open the calendar", _ id: String = "a",
                      semantic: Bool = true, threshold: Double = MakimaMatcher.defaultThreshold,
                      requiresWake: Bool = false) -> MakimaMatchRule {
        MakimaMatchRule(id: id, phrase: phrase, semantic: semantic, threshold: threshold, requiresWake: requiresWake)
    }

    func testBareTriggerAndBuiltInReservation() {
        XCTAssertEqual(MakimaMatcher.normalizedPhrase("  Open   THE calendar!  "), "open the calendar")
        for text in ["", " ", "PLEASE", "Hey Makima open calendar", "hey Makeema", "dictate",
                     "dictate hello", "please dictate hello", "read this", "what’s going on",
                     "what is going on?", "stop!", "cancel", "send message", "Confirm send",
                     "could you confirm send please", "open notes. close mail", "open notes and close mail",
                     "open notes then close mail", "don't open mail", "never open mail", "“open mail”",
                     "say open mail", "open mail\n", String(repeating: "a", count: 257)] {
            XCTAssertNil(MakimaMatcher.normalizedPhrase(text), text)
        }
    }

    func testRequiresWholeWakeAndWholeCommand() {
        let rules = [rule(requiresWake: true)]
        for text in ["Hey, Makeema. Open the Calendar.", "HEY MAKIMA: OPEN THE CALENDAR!", "hey Makima open the calendar"] {
            XCTAssertEqual(MakimaMatcher.match(text, rules: rules)?.score, 1, text)
        }
        for prefix in ["", "Makima ", "I said Hey Makima ", "Hey Lilac ", "Hey Lily ", "Hey Makima",
                       "‘Hey Makima ", "Hey Makima Hey Makima ", "Hey Makima quote ", "Hey Makima don't "] {
            XCTAssertNil(MakimaMatcher.match(prefix + "open the calendar", rules: rules), prefix)
        }
        for suffix in [" now", ". Stop.", ", close mail", " then launch mail", " and open notes",
                       " if you can", " tomorrow", " please don't", "\nlaunch mail", ".!", "…"] {
            XCTAssertNil(MakimaMatcher.match("Hey Makima open the calendar" + suffix, rules: rules), suffix)
        }
    }

    func testBareByDefaultAndWakeIsPerRule() {
        let plain = MakimaMatchRule(id: "a", phrase: "open Calendar", semantic: true, threshold: 0.90)
        let guarded = rule("launch Safari", "b", requiresWake: true)
        let rules = [plain, guarded]
        XCTAssertFalse(plain.requiresWake)
        XCTAssertEqual(MakimaMatcher.match("Open calendar.", rules: rules)?.score, 1)
        XCTAssertEqual(MakimaMatcher.match("please launch calendar", rules: rules)?.id, "a")
        XCTAssertEqual(MakimaMatcher.match("Hey Makeema, open Calendar", rules: rules)?.id, "a")
        XCTAssertEqual(MakimaMatcher.match("Hey Makima, open Safari", rules: rules)?.id, "b")
        for text in ["launch Safari", "open Safari", "Hey Lily open Calendar", "Makima open Calendar",
                     "I said Hey Makeema open Calendar", "Hey Makima Hey Makima open Calendar", "“Open Calendar”",
                     "open calendar. open Safari", "open calendar and stop", "don't open calendar",
                     "read this", "send message", "dictate open calendar", "cancel", "stop"] {
            XCTAssertNil(MakimaMatcher.match(text, rules: rules), text)
        }
    }

    func testWakeRequiredCompetitorCannotRedirectBareRequest() {
        let guarded = rule("launch calendar", "b", requiresWake: true)
        for rules in [[rule(), guarded], [guarded, rule()]] {
            XCTAssertNil(MakimaMatcher.match("launch calendar", rules: rules))
            XCTAssertNil(MakimaMatcher.match("please launch calendar", rules: rules))
            XCTAssertEqual(MakimaMatcher.match("open the calendar", rules: rules)?.id, "a")
            XCTAssertEqual(MakimaMatcher.match("Hey Makeema launch calendar", rules: rules)?.id, "b")
            XCTAssertNil(MakimaMatcher.match("Hey Makima pull up calendar", rules: rules))
        }
    }

    func testSemanticTiersAreInclusiveAndOptIn() {
        XCTAssertTrue(MakimaMatcher.semanticAvailable)
        XCTAssertTrue(MakimaMatcher.supportsSemantic("launch Safari"))
        XCTAssertFalse(MakimaMatcher.supportsSemantic("purple banana"))
        XCTAssertFalse(MakimaMatcher.supportsSemantic("read this"))
        let pairs = [
            ("open the calendar", "could you please open the calendar?", 0.98),
            ("open the calendar", "open calendar", 0.96),
            ("open the calendar", "launch the calendar", 0.94),
            ("open the calendar", "please launch calendar", 0.92),
            ("enable focus mode", "switch focus mode on", 0.90)
        ]
        for (phrase, spoken, score) in pairs {
            let text = "Hey Makeema, " + spoken
            XCTAssertEqual(MakimaMatcher.match(text, rules: [rule(phrase, threshold: score)])?.score, score)
            XCTAssertNil(MakimaMatcher.match(text, rules: [rule(phrase, threshold: score.nextUp)]))
            XCTAssertNil(MakimaMatcher.match(text, rules: [rule(phrase, semantic: false)]))
        }
    }

    func testOppositesArgumentsAndOrderAreNeverFuzzy() {
        for (phrase, spoken) in [
            ("enable focus mode", "turn focus mode off"), ("turn on the lights", "switch off the lights"),
            ("lower volume", "raise volume"), ("mute microphone", "unmute microphone"),
            ("launch calendar", "close calendar"), ("open the office", "launch office"),
            ("set a timer for five minutes", "set a timer for ten minutes"),
            ("open project 7", "launch project 8"), ("send Alice to Bob", "send Bob to Alice"),
            ("show Katie", "display Katy"), ("start meeting", "stop meeting"),
            ("open calendar", "can you open calendar and stop"), ("open calendar", "can you open calendar later")
        ] {
            XCTAssertNil(MakimaMatcher.match("Hey Makima " + spoken, rules: [rule(phrase, threshold: 0)]), spoken)
        }
    }

    func testCommonCommandsAndScopedProperName() {
        for (phrase, spoken) in [
            ("open my calendar", "pull up my calendar, please"),
            ("pull up calendar", "please, open the calendar"), ("open Safari", "launch Safari"),
            ("begin recording", "start recording"), ("take a screenshot", "capture a screen shot"),
            ("turn on do not disturb", "switch Do Not Disturb on"), ("disable do not disturb", "turn off Do Not Disturb")
        ] {
            XCTAssertTrue(MakimaMatcher.supportsSemantic(phrase), phrase)
            XCTAssertEqual(MakimaMatcher.match("Hey Makeema, " + spoken, rules: [rule(phrase)])?.id, "a", spoken)
        }
        for phrase in ["do not disturb", "do not turn on do not disturb", "do not open calendar",
                       "open calendar close mail", "open notes cancel", "open calendar plus mail",
                       "turn off do not disturb then open mail", "disable do not disturb later"] {
            XCTAssertNil(MakimaMatcher.normalizedPhrase(phrase), phrase)
        }
        XCTAssertFalse(MakimaMatcher.supportsSemantic("take a message"))
        XCTAssertNil(MakimaMatcher.match("Hey Makima turn Do Not Disturb off", rules: [rule("enable do not disturb")]))
        XCTAssertNil(MakimaMatcher.match("Hey Makima open your calendar", rules: [rule("open my calendar")]))
    }

    func testExactWinsAndSemanticCollisionsAbstainInEitherOrder() {
        let exact = rule("launch calendar", "b", semantic: false)
        for rules in [[rule(), exact], [exact, rule()]] {
            XCTAssertEqual(MakimaMatcher.match("Hey Makima launch calendar", rules: rules)?.id, "b")
            XCTAssertNil(MakimaMatcher.match("Hey Makima launch the calendar", rules: rules))
        }
        let text = "Hey Makima open the calendar"
        XCTAssertNil(MakimaMatcher.match(text, rules: [rule(), rule("OPEN the calendar!", "b")]))
        XCTAssertNil(MakimaMatcher.match(text, rules: [rule(), rule("open notes")]))
        XCTAssertNil(MakimaMatcher.match(text, rules: Array(repeating: rule(), count: 257)))
        for threshold in [Double.nan, .infinity, -1, 1.01] {
            XCTAssertNil(MakimaMatcher.match(text, rules: [rule(threshold: threshold)]))
        }
    }
}
