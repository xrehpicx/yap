import Foundation
import XCTest
@testable import YapCore

final class YapTextSuperpowersTests: XCTestCase {
    private typealias Engine = YapTextSuperpowersEngine

    // MARK: Case

    func testCaseGoesRoundLowerTitleUpper() {
        let cycles: [[String]] = [
            ["hello", "Hello", "HELLO", "hello"],
            ["hello big world", "Hello Big World", "HELLO BIG WORLD", "hello big world"],
            ["don't stop", "Don't Stop", "DON'T STOP", "don't stop"],
            ["don’t", "Don’t", "DON’T", "don’t"],
            ["well-known (fact)", "Well-Known (Fact)", "WELL-KNOWN (FACT)", "well-known (fact)"],
            ["été à zürich", "Été À Zürich", "ÉTÉ À ZÜRICH", "été à zürich"],
            ["привет мир", "Привет Мир", "ПРИВЕТ МИР", "привет мир"],
            ["3rd  place\n1st", "3rd  Place\n1st", "3RD  PLACE\n1ST", "3rd  place\n1st"],
            ["a", "A", "a"]
        ]
        for cycle in cycles {
            for (from, to) in zip(cycle, cycle.dropFirst()) { XCTAssertEqual(Engine.cycledCase(from), to) }
        }
        XCTAssertEqual(Engine.cycledCase("iPhone OS"), "iphone os", "any other mixture starts at lowercase")
        XCTAssertEqual(Engine.cycledCase("straße"), "Straße")
        for text in ["", "123", "👍🏽", "日本語", " \n"] { XCTAssertEqual(Engine.cycledCase(text), text) }
    }

    // MARK: Pairs

    func testEveryTriggerWrapsTheSelection() {
        let pairs: [(Character, String)] = [
            ("\"", "\"word\""), ("'", "'word'"), ("(", "(word)"), ("[", "[word]"), ("{", "{word}"),
            ("`", "`word`"), ("*", "*word*"), ("~", "~word~"), ("_", "_word_")
        ]
        for (trigger, expected) in pairs { XCTAssertEqual(Engine.wrapped("word", with: trigger), expected) }
        XCTAssertNil(Engine.wrapped("", with: "("))
        XCTAssertNil(Engine.wrapped("word", with: ")"))
        XCTAssertNil(Engine.wrapped("word", with: "a"))
    }

    func testPairsCloseThemselvesWhereThatHelps() {
        for (trigger, text) in [("(", "()"), ("[", "[]"), ("{", "{}"), ("\"", "\"\"")] {
            let pair = Engine.autoClosedPair(for: Character(trigger), contextBefore: "say ", contextAfter: "")
            XCTAssertEqual(pair?.text, text)
            XCTAssertEqual(pair?.cursorOffset, -1)
        }
        XCTAssertNil(Engine.autoClosedPair(for: "(", contextBefore: "", contextAfter: "word"))
        XCTAssertNil(Engine.autoClosedPair(for: "\"", contextBefore: "word", contextAfter: ""), "it closes a quotation")
        XCTAssertNil(Engine.autoClosedPair(for: "'", contextBefore: "", contextAfter: ""))
        XCTAssertNotNil(Engine.autoClosedPair(for: "(", contextBefore: "f", contextAfter: ")"))
    }

    // MARK: Markdown

    func testMarkdown() {
        XCTAssertEqual(Engine.bold("word"), "**word**")
        XCTAssertEqual(Engine.bold(" word "), " **word** ")
        XCTAssertEqual(Engine.bold("  "), "  ")
        XCTAssertEqual(Engine.inlineCode("let x"), "`let x`")
        XCTAssertEqual(Engine.inlineCode("a `b` c"), "`` a `b` c ``")
        XCTAssertEqual(Engine.bulletList("one\n\n  two\n- three"), "- one\n\n  - two\n- three")
        XCTAssertEqual(Engine.checklist("one\n- two\n- [x] three"), "- [ ] one\n- [ ] two\n- [x] three")
        XCTAssertEqual(Engine.checklist(Engine.checklist("one\ntwo")), "- [ ] one\n- [ ] two")
    }

    // MARK: Typographer

    func testTheTypographerTouchesProseOnly() {
        XCTAssertEqual(Engine.typographed("wait -- what... go -> there"), "wait — what… go → there")
        XCTAssertEqual(Engine.typographed("one--two"), "one—two")
        for text in [
            "npm run --force", "a->b", "0...9", "---", "<!-- note -->", "....", "`a -- b ...`", "```\na -- b\n```",
            "https://x.com/a--b...", "me--you@x.com", "snake_case--x", "plain text"
        ] {
            XCTAssertEqual(Engine.typographed(text), text)
        }
        for kind in [YapKeyboardKind.url, .emailAddress, .asciiCapable] {
            XCTAssertEqual(Engine.typographed("a -- b", traits: YapTextFieldTraits(keyboardKind: kind)), "a -- b")
        }
        XCTAssertEqual(Engine.typographed("a ...", traits: YapTextFieldTraits(isCodeOrIdentifierField: true)), "a ...")
        XCTAssertEqual(Engine.typographed("a -- b...", traits: YapTextFieldTraits(smartDashesEnabled: false)), "a -- b…")
    }

    // MARK: Counting

    func testCounting() {
        XCTAssertEqual(Engine.count(nil), .zero)
        XCTAssertEqual(Engine.count(""), .zero)
        XCTAssertEqual(
            Engine.count("Hello, well-known world!"),
            .init(words: 3, characters: 24, charactersWithoutSpaces: 22)
        )
        XCTAssertEqual(Engine.count("a – b\n\nc 👨‍👩‍👧‍👦"), .init(words: 3, characters: 10, charactersWithoutSpaces: 5))
        XCTAssertEqual(Engine.count("don't  stop").words, 2)
        XCTAssertEqual(Engine.count("日本語").words, 3)
    }

    // MARK: Links

    func testTrackingParametersGoAndEverythingElseStays() {
        let cases = [
            "https://x.com/a?utm_source=n&utm_medium=e": "https://x.com/a",
            "https://x.com/a?id=5&utm_source=n&b=c%20d": "https://x.com/a?id=5&b=c%20d",
            "https://x.com/a?utm_source=n&id=5#part-2": "https://x.com/a?id=5#part-2",
            "https://x.com/a?fbclid=1#top": "https://x.com/a#top",
            "https://youtu.be/abc?si=XyZ&t=42": "https://youtu.be/abc?t=42",
            "https://www.instagram.com/p/x/?igsh=abc==": "https://www.instagram.com/p/x/",
            "https://x.com/?gclid=1&mc_cid=2&mc_eid=3&ref_src=4&q=a+b": "https://x.com/?q=a+b",
            "HTTPS://X.com/?UTM_Source=a&Q=1": "HTTPS://X.com/?Q=1",
            "https://x.com/?utm%5Fsource=a&q=1": "https://x.com/?q=1"
        ]
        for (dirty, clean) in cases { XCTAssertEqual(YapLinkCleaner.clean(url: dirty), clean) }
        for url in [
            "https://x.com/a", "https://x.com/a?", "https://x.com/?q=utm_source", "https://x.com/?site=1&mysi=2&utm=3",
            "https://x.com/#/route?utm_source=a", "https://x.com/?a=1&&b=2", "https://x.com/?r=https%3A%2F%2Fy.com%3Futm_source%3D1",
            "mailto:a@b.com?utm_source=1", "x.com?utm_source=1", ""
        ] {
            XCTAssertEqual(YapLinkCleaner.clean(url: url), url)
        }
    }

    func testLinksInsideTextAreCleanedInPlace() {
        XCTAssertEqual(
            YapLinkCleaner.clean(text: "See https://x.com/a?utm_source=n. And (https://y.com/b?fbclid=1), ok?"),
            "See https://x.com/a. And (https://y.com/b), ok?"
        )
        XCTAssertEqual(
            YapLinkCleaner.clean(text: "[a](https://x.com/A_(b)?si=1)\nhttp://z.com?q=1&si=2"),
            "[a](https://x.com/A_(b))\nhttp://z.com?q=1"
        )
        XCTAssertEqual(YapLinkCleaner.clean(text: "utm_source=1 http is a word"), "utm_source=1 http is a word")
    }

    // MARK: Math

    func testSums() {
        let sums = [
            "245*18=": "4410", "(1400+320)/4=": "430", "15% of 240=": "36", "2+3*4=": "14", "(2+3)*4=": "20",
            "10/4=": "2.5", "7×6=": "42", "9÷3=": "3", "-5+2=": "-3", "2*-3=": "-6", "0.1+0.2=": "0.3",
            "1,400+320=": "1720", "1,234,567*2=": "2469134", "10-4-3=": "3", "100/10/5=": "2", "1/3=": "0.3333333333",
            ".5*4=": "2", "12.50 * 3 =": "37.5", "10% OF (100+50)=": "15", "5−8=": "-3", "50% of 10% of 200=": "10",
            "100+15% of 240=": "136", "1.1*1.1=": "1.21", "4.35*100=": "435"
        ]
        for (sum, answer) in sums {
            XCTAssertEqual(YapInlineMathEngine.result(forTextBeforeCursor: sum), answer, sum)
        }
        XCTAssertEqual(YapInlineMathEngine.evaluate("245*18"), 4410)
    }

    func testSumsAreFoundAtTheEndOfASentence() {
        let texts = [
            "Total is 245*18=": "4410", "that makes (12+8)*2 = ": "40", "tip: 15% of 240=": "36",
            "I paid $5, so 3*4=": "12", "line one\n6*7=": "42", "- 2*3=": "6"
        ]
        for (text, answer) in texts {
            XCTAssertEqual(YapInlineMathEngine.result(forTextBeforeCursor: text), answer, text)
        }
        for text in [
            "", "=", "5=", "x=", "a=5", "x5*3=", "1+=", "245*18", "hello=", "+=", "5==", "a==", "(3=", "of 5=",
            "3*4=5", "url?q=1*2=", "v1.2.3=", "1 2*3="
        ] {
            XCTAssertNil(YapInlineMathEngine.result(forTextBeforeCursor: text), text)
        }
    }

    func testNoSumCanTrap() {
        let deep = 5_000
        for text in [
            "1/0", "0/0", "1/(2-2)", "5% of", "%", "5%", "200+10%", "()", "((", "1..2", "1.2.3", ".", ",", "1,40+1",
            "9999999999999999*2", "999999999999*999999999999", "1,,000", "2**3", "*3", "3*", "NaN", "inf+1", "1e999",
            String(repeating: "9", count: 110), String(repeating: "(", count: 60) + "1" + String(repeating: ")", count: 59),
            String(repeating: "(", count: deep) + "1" + String(repeating: ")", count: deep),
            String(repeating: "-", count: deep) + "1", String(repeating: "1+", count: deep) + "1", "٣*٣", "½*2"
        ] {
            XCTAssertNil(YapInlineMathEngine.evaluate(text), String(text.prefix(40)))
            _ = YapInlineMathEngine.result(forTextBeforeCursor: text + "=")
        }
        XCTAssertNil(YapInlineMathEngine.result(forTextBeforeCursor: "0.00001*0.0000001="), "too small to show")
        XCTAssertEqual(YapInlineMathEngine.evaluate(String(repeating: "(", count: 20) + "7" + String(repeating: ")", count: 20)), 7)
        // Whatever the keys, in whatever order.
        var random = YapGlideTestRandom(seed: 11)
        let keys = Array("0123456789+-*/×÷%(). ,of=")
        for _ in 0..<4_000 {
            let text = String((0..<24).map { _ in keys[min(Int((random.next() + 1) / 2 * CGFloat(keys.count)), keys.count - 1)] })
            if let answer = YapInlineMathEngine.result(forTextBeforeCursor: text + "=") { XCTAssertNotNil(Double(answer)) }
        }
    }

    // MARK: Triggers

    private func expander(
        _ triggers: [String: String] = [:], shortcuts: [String: String] = [:], locale: String = "en_US"
    ) throws -> YapTriggerExpander {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        calendar.firstWeekday = 1
        return YapTriggerExpander(
            userTriggers: triggers, shortcuts: shortcuts, calendar: calendar, locale: Locale(identifier: locale)
        )
    }

    /// Thursday 31 December 2026, 4:30 in the afternoon in New York.
    private let newYearsEve = Date(timeIntervalSince1970: 1_798_752_600)

    func testDatesAreWrittenOut() throws {
        let expander = try expander()
        XCTAssertEqual(expander.expansion(of: "/today", at: newYearsEve), "Dec 31, 2026")
        XCTAssertEqual(expander.expansion(of: "/TMRW", at: newYearsEve), "Jan 1, 2027")
        XCTAssertEqual(expander.expansion(of: "/time", at: newYearsEve), "4:30 PM")
        XCTAssertEqual(expander.expansion(of: "/week", at: newYearsEve), "Dec 27, 2026 – Jan 2, 2027")
        XCTAssertEqual(expander.expansion(of: "/week", at: newYearsEve.addingTimeInterval(-9 * 86_400)), "Dec 20 – Dec 26, 2026")
        let now = try XCTUnwrap(expander.expansion(of: "/now", at: newYearsEve))
        XCTAssertTrue(now.hasPrefix("Dec 31, 2026") && now.hasSuffix("4:30 PM"), now)
        XCTAssertEqual(try self.expander(locale: "de_DE").expansion(of: "/today", at: newYearsEve), "31.12.2026")
        XCTAssertNil(expander.expansion(of: "/tomorrowish", at: newYearsEve))
    }

    func testTheUsersTriggersAndShortcutsExpand() throws {
        let expander = try expander(
            [";addr": "1 Main St\nSpringfield", ";Sig": "– R", "bad one": "x", "": "y", "/time": "teatime"],
            shortcuts: ["omw": "On my way!", ";sig": "from iOS"]
        )
        XCTAssertEqual(expander.expansion(forTextBeforeCursor: "ship to ;addr")?.text, "1 Main St\nSpringfield")
        XCTAssertEqual(expander.expansion(forTextBeforeCursor: ";SIG")?.text, "– R", "the user's own goes first")
        XCTAssertEqual(expander.expansion(forTextBeforeCursor: ";SIG")?.trigger, ";SIG")
        XCTAssertEqual(expander.expansion(of: "/time"), "teatime")
        XCTAssertEqual(expander.expansion(of: "omw"), "On my way!")
        for text in ["and/today", "/usr/now", "x;addr", "/today ", "", "bad one", "one"] {
            XCTAssertNil(expander.expansion(forTextBeforeCursor: text), text)
        }
    }

    func testTheUsersTriggersAndShortcutsShareOneLimit() throws {
        let most = YapTriggerExpander.maximumTriggers
        func table(_ prefix: String, _ count: Int, _ text: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: (0..<count).map { (prefix + String(format: "%03d", $0), text) })
        }
        func kept(_ expander: YapTriggerExpander, _ keys: [String: String]) -> [String] {
            keys.keys.filter { expander.expansion(of: $0) != nil }.sorted()
        }

        // Shortcuts sort before the user's own here, and still give way to them.
        let own = table(";u", 150, "own")
        let shortcuts = table("!s", 150, "ios")
        let both = try expander(own, shortcuts: shortcuts)
        XCTAssertEqual(kept(both, own).count, 150)
        XCTAssertEqual(kept(both, shortcuts), Array(shortcuts.keys.sorted().prefix(most - 150)))

        // More of either than fit, alone or together.
        let manyOwn = table(";u", most + 50, "own")
        let manyShortcuts = table("!s", most + 50, "ios")
        let full = try expander(manyOwn, shortcuts: manyShortcuts)
        XCTAssertEqual(kept(full, manyOwn), Array(manyOwn.keys.sorted().prefix(most)))
        XCTAssertEqual(kept(full, manyShortcuts), [])
        XCTAssertEqual(kept(try expander(shortcuts: manyShortcuts), manyShortcuts).count, most)
        XCTAssertEqual(full, try expander(manyOwn, shortcuts: manyShortcuts), "the same every time")

        // One in both, whatever its case, takes one place and has the user's text.
        let shared = table(";U", most, "ios")
        let overlapping = try expander(table(";u", most - 1, "own"), shortcuts: shared)
        XCTAssertEqual(kept(overlapping, shared).count, most)
        XCTAssertEqual(overlapping.expansion(of: ";u000"), "own")
        XCTAssertEqual(overlapping.expansion(of: ";u199"), "ios")

        // Ones that cannot be used take no place.
        let unusable = Dictionary(uniqueKeysWithValues: (0..<most).map { ("! \($0)", "x") })
        XCTAssertEqual(kept(try expander(unusable, shortcuts: shortcuts), shortcuts).count, 150)
    }

    // MARK: Speed

    func testEveryEngineTakesUnderAMillisecond() {
        let prose = String(repeating: "wait -- what... go -> there, ", count: 6)
        let expander = YapTriggerExpander(userTriggers: [";addr": "1 Main St"])
        let timings: [(String, TimeInterval)] = [
            ("math", yapFastest { _ = YapInlineMathEngine.result(forTextBeforeCursor: "so that is (1400+320)/4=") }),
            ("math, longest", yapFastest {
                _ = YapInlineMathEngine.result(forTextBeforeCursor: String(repeating: "1+", count: 59) + "1=")
            }),
            ("no trigger", yapFastest { _ = expander.expansion(forTextBeforeCursor: prose) }),
            ("trigger", yapFastest { _ = expander.expansion(forTextBeforeCursor: "to ;addr") }),
            ("case", yapFastest { _ = Engine.cycledCase("hello big world") }),
            ("count", yapFastest { _ = Engine.count(prose) }),
            ("link", yapFastest { _ = YapLinkCleaner.clean(url: "https://x.com/a?id=5&utm_source=n&b=c") })
        ]
        for (name, seconds) in timings {
            print("Text superpowers: \(name) \(Int(seconds * 1e6)) µs")
            XCTAssertLessThan(seconds, 0.001, name)
        }
    }

    // MARK: In a typing session

    private func harness(
        _ text: String = "", _ superpowers: YapTextSuperpowers = .all, traits: YapTextFieldTraits = YapTextFieldTraits()
    ) -> TypingHarness {
        let harness = TypingHarness(text: text, traits: traits)
        harness.coordinator.superpowers = superpowers
        return harness
    }

    private func select(_ count: Int, in harness: TypingHarness) {
        harness.memory.moveCursor(toGraphemeOffset: harness.text.count - count)
        harness.memory.selectForward(graphemes: count)
        harness.hostCallback()
    }

    func testABracketGoesRoundTheSelection() {
        let harness = harness("say word")
        select(4, in: harness)
        harness.key("(")
        XCTAssertEqual(harness.text, "say (word)")
        select(6, in: harness)
        harness.key("a")
        XCTAssertEqual(harness.text, "say a", "a letter still replaces it")

        let plain = self.harness("say word", [])
        select(4, in: plain)
        plain.key("(")
        XCTAssertEqual(plain.text, "say (", "off unless it is asked for")
    }

    func testCaseCanBeCycledAgainAndAgain() {
        let harness = harness("say hello world")
        select(11, in: harness)
        XCTAssertTrue(harness.coordinator.canCycleCase)
        for expected in ["Hello World", "HELLO WORLD", "hello world", "Hello World"] {
            XCTAssertEqual(harness.coordinator.handleSelectionEdit(.cycleCase, now: harness.now).events, [.inserted])
            harness.hostCallback()
            XCTAssertEqual(harness.text, "say " + expected)
        }
        harness.key("!")
        XCTAssertFalse(harness.coordinator.canCycleCase)
        XCTAssertEqual(harness.coordinator.handleSelectionEdit(.cycleCase, now: harness.now).events, [.ignored])
        XCTAssertEqual(harness.text, "say Hello World!")
        harness.coordinator.handleDisappear()
        XCTAssertEqual(harness.coordinator.rememberedText, [])
    }

    func testSelectionEditsDoNothingInASecureField() {
        let harness = harness("secret", traits: YapTextFieldTraits(isSecureTextEntry: true))
        select(6, in: harness)
        XCTAssertFalse(harness.coordinator.canCycleCase)
        XCTAssertEqual(harness.coordinator.handleSelectionEdit(.bold, now: harness.now).events, [.ignored])
        XCTAssertEqual(harness.text, "secret")
    }

    func testOtherSelectionEdits() {
        for (edit, before, after) in [
            (YapSelectionEdit.bold, "word", "**word**"), (.inlineCode, "word", "`word`"), (.checklist, "word", "- [ ] word"),
            (.cleanLinks, "https://x.com/?utm_source=1", "https://x.com/"), (.wrap("["), "word", "[word]"),
            (.typographer, "a -- b", "a — b")
        ] {
            let harness = harness(before)
            select(before.count, in: harness)
            harness.coordinator.handleSelectionEdit(edit, now: harness.now)
            XCTAssertEqual(harness.text, after)
        }
    }

    func testBracketsCloseThemselvesAndAreSteppedOver() {
        let harness = harness("see ", .closesPairs)
        harness.key("(")
        XCTAssertEqual(harness.text, "see ()")
        XCTAssertEqual(harness.memory.textAfterCursor, ")")
        harness.type("here")
        harness.key(")")
        XCTAssertEqual(harness.text, "see (here)")
        XCTAssertEqual(harness.memory.textAfterCursor, "")
        harness.key(")")
        XCTAssertEqual(harness.text, "see (here))", "one it did not bring is typed")
    }

    func testTriggersExpandOnSpaceAndBackspaceTakesThemBack() throws {
        let harness = harness("on ")
        harness.coordinator.triggerExpander = try expander([";addr": "1 Main St"])
        harness.coordinator.currentDate = { self.newYearsEve }
        harness.type("/today")
        XCTAssertTrue(harness.space().contains(.textReplacementExpanded))
        XCTAssertEqual(harness.text, "on Dec 31, 2026 ")
        harness.backspace()
        XCTAssertEqual(harness.text, "on /today")
        harness.space()
        XCTAssertEqual(harness.text, "on /today ", "taken back once, it is left alone")
        harness.type(";addr.")
        XCTAssertEqual(harness.text, "on /today 1 Main St.")

        let off = self.harness("", [])
        off.type("/today ")
        XCTAssertEqual(off.text, "/today ")
    }

    func testArrowsAndEllipsesAsTheyAreTyped() {
        let harness = harness("go ", .typographer)
        harness.type("-> on...")
        XCTAssertEqual(harness.text, "go → on…")
        harness.backspace()
        XCTAssertEqual(harness.text, "go → on...")
        let code = self.harness("a", .typographer)
        code.type("->b")
        XCTAssertEqual(code.text, "a->b")
    }

    func testTheBarOffersAnswersAndEmoji() {
        let harness = harness("it is ")
        let math = harness.type("6*7=").quickType
        XCTAssertEqual(math?.primary?.text, "42")
        harness.suggestion(slot: 1)
        XCTAssertEqual(harness.text, "it is 6*7=42 ")

        let emoji = self.harness("so ")
        XCTAssertEqual(emoji.type("coffee").quickType?.secondary?.text, "☕️")
        XCTAssertEqual(emoji.space().quickType?.secondary?.text, "☕️")
        emoji.suggestion(slot: 2)
        XCTAssertEqual(emoji.text, "so coffee ☕️ ")
        let off = self.harness("so ", [])
        XCTAssertNil(off.type("coffee").quickType?.secondary)
        let url = self.harness("", traits: YapTextFieldTraits(keyboardKind: .url))
        XCTAssertEqual(url.type("6*7=").quickType, .suppressed)
    }
}
