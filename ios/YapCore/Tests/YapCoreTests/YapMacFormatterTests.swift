import XCTest
@testable import YapCore

/// Yap for Mac's own formatter tests (`native/Tests/yap-helper-tests/FormatterTests.swift`),
/// run against the iPhone port so the two clean up a dictation identically. Inputs are real
/// Parakeet transcripts of dictated phrases. Tests of Mac-only pieces (screen vocabulary,
/// inverse text normalization, the Core ML models) are left on the Mac.
final class YapMacFormatterTests: XCTestCase {
    private func assertFormats(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(YapMacFormatter.format(input), expected, file: file, line: line)
    }

    func testCompanySuffixInsideNounPhrase() {
        assertFormats("Open the Blue Studio Inc. workspace. then check it.",
                      "Open the Blue Studio Inc. workspace. Then check it.")
        assertFormats("The Blue Ltd. team arrived.", "The Blue Ltd. team arrived.")
        assertFormats("I called Blue Inc. we agreed.", "I called Blue Inc. We agreed.")
    }

    func testLeavesCleanTextAlone() {
        let text = "Okay so I'm thinking we refactor the authentication middleware first, then move the session store to Redis."
        assertFormats(text, text)
        assertFormats("Hey, can you send me the updated deck before the 3 o'clock meeting? Thanks.",
                      "Hey, can you send me the updated deck before the 3 o'clock meeting? Thanks.")
        assertFormats("My iPhone runs macOS apps.", "My iPhone runs macOS apps.")
    }

    func testRemovesFillers() {
        assertFormats("Um, I think we should, uh, ship it tomorrow, you know, after the review.",
                      "I think we should ship it tomorrow, you know, after the review.")
        assertFormats("Great. Uhm, let's go.", "Great. Let's go.")
        assertFormats("Hmm, not sure.", "Not sure.")
        // Words that merely contain a filler survive.
        assertFormats("The umbrella is humming.", "The umbrella is humming.")
    }

    func testAdjacentGerundRepairNeedsAnObjectAndSingleVerbSlot() {
        let input = "Show the screenshot instead of licking linking me to the document."
        let fixed = "Show the screenshot instead of linking me to the document."
        assertFormats(input, fixed)
        XCTAssertEqual(YapMacFormatter.formatLivePauseSnap(input), fixed)
        assertFormats("Thanks for posting pasting it here.", "Thanks for pasting it here.")
        for text in [
            "The dog was licking and linking toys.",
            "Instead of licking, linking me to the document was helpful.",
            "We spoke about liking hiking in the mountains.",
            "Try sending linking me to the file.",
            "Instead of licking linking verbs, explain them.",
            "Instead of clicking linking me to the document.",
        ] { assertFormats(text, text) }
    }

    func testRemovesStutters() {
        assertFormats("The the build is failing because I I forgot to commit the the lock file",
                      "The build is failing because I forgot to commit the lock file")
        assertFormats("I think that that is fine and we had had enough.", "I think that that is fine and we had had enough.")
    }

    // The cases below follow disfluencies in real dictations, with the subject matter changed.

    func testDropsFillerLike() {
        assertFormats("It should like be able to do this on its own.", "It should be able to do this on its own.")
        assertFormats("We can set up like a schedule that runs for like an hour.",
                      "We can set up a schedule that runs for an hour.")
        assertFormats("Or, like, have it as an option first.", "Or, have it as an option first.")
        assertFormats("Yes should be enough, or even if, like, like I had said.", "Yes should be enough, or even if, I had said.")
        assertFormats("It sends you messages. Like it just does not wake up.", "It sends you messages. It just does not wake up.")
        assertFormats("Send it and get a like a response there.", "Send it and get a response there.")
        assertFormats("Stop once it hits like $20.", "Stop once it hits $20.")
    }

    func testKeepsLikeThatMeansSomething() {
        for text in [
            "All this music feels like elevator music.",
            "I don't like how the arrow looks here.",
            "I would like to see something like this.",
            "Tell me about normal platforms like Netflix or Amazon.",
            "What does it look like?",
            "Looks nothing like the design system.",
            "It should not restrict the approval like this.",
            "They really like it and we like to ship early.",
        ] {
            assertFormats(text, text)
        }
    }

    /// What both formatters are held to, on the Mac and on the iPhone.
    private struct LikeCase: Decodable { let said, written: String }

    private func likeCases() throws -> [LikeCase] {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode([LikeCase].self, from: Data(
            contentsOf: repository.appendingPathComponent("ios/YapCore/Tests/Fixtures/filler-like.json")))
    }

    /// `FormatterTests` runs the same cases through the Mac's own formatter.
    func testLikeIsTreatedAsOnTheMac() throws {
        let cases = try likeCases()
        XCTAssertGreaterThan(cases.count, 50)
        for item in cases { assertFormats(item.said, item.written) }
    }

    func testLikeStaysWithFillersSwitchedOff() {
        let options = YapMacFormatter.Options(removeFillers: false)
        XCTAssertEqual(YapMacFormatter.format("The build is like ready", options: options), "The build is like ready")
    }

    /// The rules for "like" are the Mac's to the letter. One changed there and not here fails this.
    func testTheRulesForLikeAreTheMacsOwn() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func code(_ path: String, from start: String, to end: String) throws -> String {
            let text = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            let first = try XCTUnwrap(text.range(of: start), "\(path): \(start)")
            let last = try XCTUnwrap(text.range(of: end, range: first.upperBound..<text.endIndex), "\(path): \(end)")
            return text[first.lowerBound..<last.lowerBound].replacingOccurrences(of: "LiteralCodeGuard.", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let mac = "native/Sources/yap-helper/Formatter.swift"
        let phone = "ios/YapCore/Sources/YapCore/YapMacFormatter.swift"
        let words = (from: "private static let like = regex(", to: "/// \"that okay, the user is away\"")
        XCTAssertEqual(
            try code(phone, from: words.from, to: words.to), try code(mac, from: words.from, to: words.to))
        let rules = "/// Drops \"like\" where it is a filler"
        XCTAssertEqual(
            try code(phone, from: rules, to: "// From the Mac's `LiteralCodeGuard`"),
            try code(mac, from: rules, to: "// MARK: - Self-corrections"))
        let literal = "native/Sources/yap-helper/LiteralCodeGuard.swift"
        let exact = "static func exactTokens(in text: String)"
        XCTAssertEqual(
            try code(phone, from: exact, to: "private static func isOperator"),
            try code(literal, from: exact, to: "private static func plainNumbers"))
        XCTAssertEqual(
            try code(phone, from: "private static func isOperator", to: "// MARK: - Self-corrections"),
            try code(literal, from: "private static func isOperator", to: "private static func words(in"))
    }

    func testDropsCutOffWords() {
        assertFormats("I think th if you give it the context, it can build the app.",
                      "I think if you give it the context, it can build the app.")
        assertFormats("Make a call to t test the alerts.", "Make a call to test the alerts.")
        // Short words, letters and units that were meant.
        for text in ["Go with plan b for the x axis.", "It is 5 km away, so use v 2 of the API.", "Is it ok to go up?"] {
            assertFormats(text, text)
        }
    }

    func testKeepsTheSecondAttempt() {
        assertFormats("If you need to store something you should you should still store it.",
                      "If you need to store something you should still store it.")
        assertFormats("The web UI the web UI version shows a dialog.", "The web UI version shows a dialog.")
        // The cut-off word goes first, which brings the two attempts together.
        assertFormats("They can ask to enable it for the ta enable it for the workspace.",
                      "They can ask to enable it for the workspace.")
        assertFormats("A way where the a creator can start a chat.", "A way where a creator can start a chat.")
        assertFormats("Otherwise you're you just don't wake up.", "Otherwise you just don't wake up.")
        assertFormats("Otherwise your you just don't wake up.", "Otherwise you just don't wake up.")
        assertFormats("It's it keeps capping the time.", "It keeps capping the time.")
        assertFormats("Start with the context that this was this is a shared thing.",
                      "Start with the context that this is a shared thing.")
    }

    func testRepeatsSaidOnPurposeStay() {
        for text in [
            "Delete this one and create it in the other one or create it in the other one first.",
            "It goes on and on and on.",
            "Maybe I'm missing an account or something or something just got logged out.",
            "That's that.",
            "I think it's it.",
        ] {
            assertFormats(text, text)
        }
    }

    func testDropsWordsThatHoldTheFloor() {
        assertFormats("It should know that okay, the user is not replying.", "It should know that the user is not replying.")
        assertFormats("Warn me that okay there's a reset coming.", "Warn me that there's a reset coming.")
        assertFormats("Is everything moved? Once it is, I mean.", "Is everything moved? Once it is.")
        assertFormats("Move it to a shared place basically.", "Move it to a shared place.")
        assertFormats("The fix is in. So, when the user asks, enable it.", "The fix is in. When the user asks, enable it.")
        assertFormats("So check if this is intended.", "Check if this is intended.")
        assertFormats("It resets weekly. So, what do you think we should do?", "It resets weekly. What do you think we should do?")
        assertFormats("This is gonna go down if the card fails.", "This is going to go down if the card fails.")
        for text in [
            "Is that okay with you?",
            "I hope that okay is enough.",
            "It basically works, and I mean that.",
            "So that it works, restart it.",
            "So far so good.",
            "So what?",
            "This is so much better. So is the other one.",
        ] {
            assertFormats(text, text)
        }
    }

    func testMeasurementsBecomeDigits() {
        assertFormats("This should not take thirty-five minutes.", "This should not take 35 minutes.")
        assertFormats("It needs more than sixty four MB of memory.", "It needs more than 64 MB of memory.")
        assertFormats("Check every fifteen or thirty minutes.", "Check every fifteen or 30 minutes.")
        assertFormats("Once it hits twenty dollars, stop.", "Once it hits $20, stop.")
        assertFormats("I am a hundred percent sure.", "I am 100% sure.")
    }

    func testScratchThat() {
        assertFormats("Let's meet at 5, scratch that, let's meet at 6", "Let's meet at 6")
        assertFormats("Send the report. Let's meet at 5. Scratch that. Six works for me.",
                      "Send the report. Six works for me.")
    }

    func testSpokenPunctuation() {
        assertFormats("Can you check if the tests pass question mark?", "Can you check if the tests pass?")
        assertFormats("We shipped it exclamation point", "We shipped it!")
    }

    func testLineBreaks() {
        assertFormats("Dear team, new paragraph, the release is delayed until Friday, new line, thanks, Raj",
                      "Dear team,\n\nThe release is delayed until Friday.\nThanks, Raj")
    }

    func testDigitList() {
        assertFormats("I need three things from the store. 1. Milk. 2. Eggs. 3. A loaf of bread.",
                      "I need three things from the store:\n1. Milk\n2. Eggs\n3. A loaf of bread")
    }

    func testOrdinalList() {
        assertFormats(
            "Here's the plan. First, we refactor the auth module. Second, we migrate the database. Third, we delete the old code.",
            "Here's the plan:\n1. We refactor the auth module\n2. We migrate the database\n3. We delete the old code")
    }

    func testNumberWordList() {
        assertFormats("Number one, update the docs. Number two, fix the tests. Number three, cut the release",
                      "1. Update the docs\n2. Fix the tests\n3. Cut the release")
        assertFormats("Two options. One, ship now, and two, wait a week.",
                      "Two options:\n1. Ship now\n2. Wait a week")
    }

    func testNumberWordsWithoutCommas() {
        // How Parakeet writes a list spoken at natural speed.
        assertFormats("I need three things from the store. One milk, two eggs, three a loaf of bread.",
                      "I need three things from the store:\n1. Milk\n2. Eggs\n3. A loaf of bread")
    }

    func testListSaidNaturally() {
        // Both of these are real transcripts of the same sentence.
        let expected = "I need three things from the store:\n- Milk\n- Eggs\n- A loaf of bread"
        assertFormats("I need three things from the store: milk, eggs, a loaf of bread", expected)
        assertFormats("I need three things from the store: milk, eggs and a loaf of bread.", expected)
        assertFormats("Grab these: milk, eggs, and bread.", "Grab these:\n- Milk\n- Eggs\n- Bread")
    }

    func testAnnouncedCountDecidesTheItems() {
        assertFormats("Pick up two things: milk and eggs.", "Pick up two things:\n- Milk\n- Eggs")
        assertFormats("We need three things: salt and pepper, bread, and cheese.",
                      "We need three things:\n- Salt and pepper\n- Bread\n- Cheese")
    }

    func testNaturalListKeepsSurroundingText() {
        assertFormats("Hey Sam. I need three things: milk, eggs, bread. Thanks!",
                      "Hey Sam. I need three things:\n- Milk\n- Eggs\n- Bread\n\nThanks!")
    }

    func testColonSentencesThatAreNotLists() {
        assertFormats("Quick note: I pushed the fix.", "Quick note: I pushed the fix.")
        assertFormats("Two options: ship it tonight.", "Two options: ship it tonight.")
        assertFormats(
            "The plan: we refactor the whole authentication module first, then we migrate every single table, then we delete it.",
            "The plan: we refactor the whole authentication module first, then we migrate every single table, then we delete it.")
        assertFormats("Meet at 3:30, bring snacks, and a charger.", "Meet at 3:30, bring snacks, and a charger.")
    }

    func testQuantitiesAreNotLists() {
        assertFormats("One of the tests failed, two of them passed.", "One of the tests failed, two of them passed.")
        assertFormats("We waited one day, two days, then three days.", "We waited one day, two days, then three days.")
        assertFormats("One more thing, two hundred people signed up.", "One more thing, two hundred people signed up.")
    }

    func testListFollowedByMoreText() {
        assertFormats("Steps. 1. Build it. 2. Test it. Then we can talk about the launch.",
                      "Steps:\n1. Build it\n2. Test it\n\nThen we can talk about the launch.")
    }

    func testSingleMarkerIsNotAList() {
        assertFormats("First, let me say thanks for the review.", "First, let me say thanks for the review.")
        assertFormats("One of the tests failed. We shipped version 2. It works.",
                      "One of the tests failed. We shipped version 2. It works.")
    }

    func testNumbersReadOutInPieces() {
        // Real transcripts.
        assertFormats("Re seven two seven of Re Seven Two Nine.", "Re 727 of Re 729.")
        assertFormats("I don't think the context window is one twenty eight k.", "I don't think the context window is 128k.")
        assertFormats("It returns a four oh four", "It returns a 404")
        assertFormats("Back in twenty twenty six", "Back in 2026")
        // Spoken hashtag/issue numbers.
        assertFormats("Finish uh hashtag 1, 2, 5, 4, 9, round org picker.", "Finish #12549 round org picker.")
        assertFormats("Check hash 42, then merge.", "Check #42, then merge.")
        assertFormats("Check pound one zero eight.", "Check #108.")
        assertFormats("Open issue 1, 2, 5, 4, 9, please.", "Open issue 12549 please.")
        assertFormats("Add a hashtag to the launch post.", "Add a hashtag to the launch post.")
    }

    func testSingleNumberWordsStayWords() {
        assertFormats("Oh, one or two things.", "Oh, one or two things.")
        assertFormats("One of the tests failed.", "One of the tests failed.")
        assertFormats("I have seven apples and twenty eight pears.", "I have seven apples and twenty eight pears.")
    }

    func testSelfCorrectionNotIMean() {
        assertFormats("Please sync and update the, not sync, I mean just update the proxy.",
                      "Please just update the proxy.")
    }

    func testSpokenSlashPaths() {
        assertFormats("Check the slash pricing page and slash settings tab.",
                      "Check the /pricing page and /settings tab.")
        // Ordinary "slash" without a route/page noun stays untouched.
        assertFormats("We should slash costs this quarter.", "We should slash costs this quarter.")
    }

    func testIndefiniteArticleAgreement() {
        assertFormats("It is a external service with a opt-in flow and a user token.",
                      "It is an external service with an opt-in flow and a user token.")
    }

    func testConsistentAcronymsWithinNote() {
        assertFormats("Your IMAI should approve it, because the web version of your IMI knows it is online.",
                      "Your IMAI should approve it, because the web version of your IMAI knows it is online.")
        // Common acronyms like API and APP must never be collapsed into each other.
        assertFormats("Check the API and the APP logs.", "Check the API and the APP logs.")
    }

    func testPreservesLegitimateDoubleTo() {
        assertFormats("The one I was talking to to rename the workspace.", "The one I was talking to to rename the workspace.")
        assertFormats("Who are you going to to get approval?", "Who are you going to to get approval?")
        assertFormats("We need to to ship this today.", "We need to ship this today.")
    }

    func testSpokenCodeNamesAndInlineBackticks() {
        // Spoken dotfiles & filenames collapse cleanly in YapMacFormatter.format.
        assertFormats("Update dot env and dot gitignore plus Transcriber dot swift and package dot json.",
                      "Update .env and .gitignore plus Transcriber.swift and package.json.")
        // Inline code backticking wraps unambiguous code syntax while preserving punctuation & brands.
        let formatted = YapMacFormatter.formatInlineCode(
            "Check Transcriber.swift, .env, .gitignore, edit_logits, YAP_REQUIRE_SIGNING, unifyWithinNote, Formatter.format, /pricing, and --release.",
            screenCodeTokens: ["yap logs", "DisfluencyCleaner"])
        XCTAssertEqual(
            formatted,
            "Check `Transcriber.swift`, `.env`, `.gitignore`, `edit_logits`, `YAP_REQUIRE_SIGNING`, `unifyWithinNote`, `Formatter.format`, `/pricing`, and `--release`.")
        // Screen-backticked tokens & phrases wrap cleanly too.
        XCTAssertEqual(
            YapMacFormatter.formatInlineCode("Run yap logs to inspect DisfluencyCleaner.", screenCodeTokens: ["yap logs", "DisfluencyCleaner"]),
            "Run `yap logs` to inspect `DisfluencyCleaner`.")
        // Brand names, URLs, domains, emails, and decimals stay plain text (no stray backticks).
        let plain = "Use macOS, iPhone, iMessage, fal.ai, linear.app, r@raj.how, https://github.com/xrehpicx/yap, and Sol 6.2."
        XCTAssertEqual(YapMacFormatter.formatInlineCode(plain), plain)
        // Arbitrary dotted names, abbreviations, and framework brands must NOT be backticked.
        XCTAssertEqual(YapMacFormatter.formatInlineCode("Raj.fps"), "Raj.fps")
        XCTAssertEqual(YapMacFormatter.formatInlineCode("U.S.A. uses Next.js and Node.js."), "U.S.A. uses Next.js and Node.js.")
    }

    func testSpokenEmailsAndSelfCorrectionAndBrands() {
        assertFormats("Raj.fps 2000 at gmail.com.", "raj.fps2000@gmail.com")
        assertFormats("My email is raj dot fps 2000 at gmail dot com.", "My email is raj.fps2000@gmail.com.")
        assertFormats("Send it to r at raj dot how.", "Send it to r@raj.how.")
        assertFormats("Email alice at dotfiles dot com.", "Email alice@dotfiles.com.")
        assertFormats("Email alice at godot dot org.", "Email alice@godot.org.")
        assertFormats("Keel, I mean Klee, is presenting a form button.", "Klee is presenting a form button.")
        assertFormats("Switch from Open router to Open AI and Git hub.", "Switch from OpenRouter to OpenAI and GitHub.")
        assertFormats("The cap is five hundred dollars. It took two hundred seconds.", "The cap is $500. It took 200 seconds.")
        assertFormats("Dot gitignore", ".gitignore")
        assertFormats("Use dot env local for testing.", "Use .env.local for testing.")
        assertFormats("README dot md and setup dot sh", "README.md and setup.sh")
        assertFormats("I am going to to the store.", "I am going to the store.")
        // Two-sentence "at five. So ..." must NOT become "meet@five.so" (opening "So" drops normally).
        assertFormats("Let's meet at five. So I can show you.", "Let's meet at five. I can show you.")
        // Adversarial no-op corpus: ordinary prose that MUST stay untouched!
        for unchanged in [
            "Meet me at 2000 tomorrow.",
            "We started at 9. In the morning we shipped.",
            "Look at that. How does it work?",
            "You can find documentation at example dot com.",
            "I am at apple.com right now.",
            "You can shop at amazon.com.",
            "The team at Linear dot app is great.",
            "../config.json",
            "src/Deploy/Run.sh now.",
            "It's fine, I mean, really, it's fine.",
            "Call John, I mean, tomorrow, not today.",
            "Let me know, I mean privately, if that happens.",
            "We use Docker for builds, and GitHub for reviews, not Docker, I mean Podman for builds.",
            "The files are linked in the ticket.",
            "We need a fast API for search.",
            "I'm going to open AI conferences.",
            "We should cut costs and slash prices and slash budgets.",
            "We should slash user settings.",
            "Track A and Track B are ready.",
            "Model A outperformed Model B.",
            "Check vitamin a intake and a USB drive.",
            "GDP and GDPR are different.",
            "We pass password hashes and call callbacks.",
            "Please read README when you type TypeScript.",
            "Push back backend changes before timeout.",
        ] {
            assertFormats(unchanged, unchanged)
        }
    }

    func testPhase0SentenceRestartsAndRetractionCues() {
        // Explicit multi-word retraction cues
        assertFormats(
            "Ship it today. Wait, no, ship it tomorrow.",
            "Ship it tomorrow.")
        assertFormats(
            "Delete the branch. No, wait, rebase it first.",
            "Rebase it first.")
        assertFormats(
            "Use Redis. Actually, no, use SQLite.",
            "Use SQLite.")
        assertFormats(
            "Open Settings. Never mind, open History.",
            "Open History.")
        // Strategy 2d: Repeated trailing prepositional phrase self-correction
        assertFormats(
            "Also, let me change the color indicators for users, I mean for speakers that I've configured.",
            "Also, let me change the color indicators for speakers that I've configured.")
        assertFormats(
            "Send the release link to John, I mean to Sarah from design.",
            "Send the release link to Sarah from design.")
        // Tier 1a: Verbatim cross-punctuation prefix restarts
        assertFormats(
            "Can you run auto update? Can you run auto update on startup when there is a new release?",
            "Can you run auto update on startup when there is a new release?")
        assertFormats(
            "We should move the button. We should move the button to the top right of the settings modal.",
            "We should move the button to the top right of the settings modal.")
        assertFormats(
            "Let's check the cache, let's check the cache invalidation logic in the worker.",
            "Let's check the cache invalidation logic in the worker.")
        assertFormats(
            "Fix the crash. Fix the crash that happens when you press the hotkey twice quickly.",
            "Fix the crash that happens when you press the hotkey twice quickly.")
        // Tier 1b: Syntactically dangling clauses before `.` / `?`
        assertFormats(
            "Can you add an option to? Can you add a setting that lets users disable notifications?",
            "Can you add a setting that lets users disable notifications?")
        assertFormats(
            "I think we should use a. I think we should use a background queue for transcription.",
            "I think we should use a background queue for transcription.")

        // Hard negatives: MUST NOT be altered!
        for unchanged in [
            "Did you run the tests? Did they pass?",
            "How much has moved? How much of Klee is implemented?",
            "Did the deploy finish? Did it roll out to all regions without errors?",
            "Wait, really? Really, we shipped that?",
            "No way. No way that actually passed on the first try.",
            "Can you fix the bug? Can you also write a test?",
            "Can you update the changelog? Can you bump the version in package.json too?",
            "Can you run the linter? Can you then commit the formatting fixes?",
            "Can you run it locally? Can you run it in CI too?",
            "Should we use Redis? Should we use SQLite instead for local caching?",
            "Does it work on macOS 14? Does it work on macOS 15?",
            "Can you check the logs? Can you summarize the logs and send them to the team before standup?",
            "Can you build the app? Can you test the app on Apple Silicon to verify the updater?",
            "Did you review the PR? Did you merge the PR after CI finished?",
            "Let's back up the database. Let's migrate the database to the new schema tonight.",
            "We are having things like browser based. We are having bot.dev.",
            "Can you check if auto-update is enabled? Can you leave auto-update off by default for new installs?",
            "Wait, no.",
            "Never mind.",
        ] {
            assertFormats(unchanged, unchanged)
        }
    }

    func testIMeanSlotAndPhraseSelfCorrections() {
        // Real dictated case: stumble word + "I mean" + overlapping phrase anchor
        assertFormats(
            "Is there season three in Chainsaw Man? In I mean season two in Chainsaw Man?",
            "Is there season two in Chainsaw Man?")
        assertFormats(
            "Is there season three in Chainsaw Man? I mean season two in Chainsaw Man?",
            "Is there season two in Chainsaw Man?")
        // Left content-word anchor splice (short replacement inside longer sentence)
        assertFormats(
            "Is there season three in Chainsaw Man? I mean season two.",
            "Is there season two in Chainsaw Man?")
        // Right anchor splice
        assertFormats(
            "Let's meet on Tuesday at 5. I mean Wednesday at 5.",
            "Let's meet on Wednesday at 5.")
        // Full-sentence restart with "I mean"
        assertFormats(
            "We should ship it on Friday. I mean we should ship it on Monday.",
            "We should ship it on Monday.")
        // Same-category single-token tail replacements
        assertFormats("Meet me at 5. I mean 6.", "Meet me at 6.")
        assertFormats("Send it to John. I mean Sarah.", "Send it to Sarah.")
        assertFormats("Let's ship on Tuesday. I mean Thursday.", "Let's ship on Thursday.")
        // Hard negatives: discourse "I mean" MUST remain untouched
        for unchanged in [
            "It's fine, I mean, really, it's fine.",
            "Call John, I mean, tomorrow, not today.",
            "The code is messy. I mean, we should probably refactor it eventually.",
            "I mean it works great.",
        ] {
            assertFormats(unchanged, unchanged)
        }
    }

    func testComprehensiveCuedInlineAndMultiCorrections() {
        // Multi-cue slot & phrase repairs
        assertFormats("Meet at 3 PM. I meant 4 PM.", "Meet at 4 PM.")
        assertFormats("Send it to John. Sorry, Sarah.", "Send it to Sarah.")
        assertFormats("Check line 42. Sorry, line 52.", "Check line 52.")
        assertFormats("Send it to John. Actually, send it to Sarah.", "Send it to Sarah.")
        assertFormats("Use Redis for caching. Actually, use SQLite for caching.", "Use SQLite for caching.")
        assertFormats("Let's meet Tuesday at 3. Wait, Wednesday at 4.", "Let's meet Wednesday at 4.")
        assertFormats("Allocate 5 GB of RAM. Wait, 10 GB.", "Allocate 10 GB of RAM.")
        assertFormats("Set the timeout to 10 seconds. No, 30 seconds.", "Set the timeout to 30 seconds.")
        assertFormats("Send it to John, no wait, Sarah.", "Send it to Sarah.")
        assertFormats("Ship on Tuesday. Wait, no, Wednesday.", "Ship on Wednesday.")
        assertFormats("Open Settings, my bad, open History.", "Open History.")
        assertFormats("Call Alex, or rather, message Alex on Slack.", "Message Alex on Slack.")
        assertFormats("Let's meet at 3. Make it 4.", "Let's meet at 4.")
        assertFormats("Let's meet at 5, scratch that, 6.", "Let's meet at 6.")

        // Delayed interior slot repairs (slip earlier in S1)
        assertFormats("Let's meet on Tuesday in the conference room. I mean Wednesday.", "Let's meet on Wednesday in the conference room.")
        assertFormats("Send the invoice to John before Friday. Sorry, Sarah.", "Send the invoice to Sarah before Friday.")
        assertFormats("Set the timeout to 5 seconds for retries. Actually, 15 seconds.", "Set the timeout to 15 seconds for retries.")
        assertFormats("Change the button to blue in the header. No, orange.", "Change the button to orange in the header.")
        assertFormats("Update App.swift before the release. Sorry, Updater.swift.", "Update Updater.swift before the release.")
        assertFormats("Change the font size to 14 pixels. No, 16.", "Change the font size to 16 pixels.")
        assertFormats("The cap is $50 per user. Actually, $100.", "The cap is $100 per user.")
        assertFormats("We got 20% conversion last week. Sorry, 30%.", "We got 30% conversion last week.")
        assertFormats("Let's meet at 3:30 in the lobby. I mean 4:30.", "Let's meet at 4:30 in the lobby.")
        assertFormats("Deploy to staging before noon. Wait, production.", "Deploy to production before noon.")
        assertFormats("Move the sidebar to the left side. Actually, right.", "Move the sidebar to the right side.")
        assertFormats("Switch the app to light mode. No, dark.", "Switch the app to dark mode.")

        // Inline mid-sentence slot repairs
        assertFormats("Can you send it to John, sorry, Sarah, before standup?", "Can you send it to Sarah before standup?")
        assertFormats("Set the timeout to 5 seconds, actually 15 seconds, so it doesn't flake.", "Set the timeout to 15 seconds so it doesn't flake.")
        assertFormats("Check season three, I mean season two, of Chainsaw Man when you get a chance.", "Check season two of Chainsaw Man when you get a chance.")
        assertFormats("Update the button to blue, no, orange, in the settings header.", "Update the button to orange in the settings header.")
        assertFormats("Move the meeting from Tuesday, wait Wednesday, to Friday.", "Move the meeting from Wednesday to Friday.")
        assertFormats("Deploy to staging, no wait production, before lunch.", "Deploy to production before lunch.")
        assertFormats("Use App.swift, no Updater.swift, for the check.", "Use Updater.swift for the check.")

        // "not X" retractions (without "I mean")
        assertFormats("We should ship Friday, no not Friday, Monday.", "We should ship Monday.")
        assertFormats("Update App.swift, not App.swift, Updater.swift.", "Update Updater.swift.")
        assertFormats("Book the flight for Tuesday, sorry not Tuesday, Thursday.", "Book the flight for Thursday.")
        assertFormats("Check season three, no not season three, season two.", "Check season two.")
        assertFormats("We should ship on Friday. No, not Friday, Monday.", "We should ship on Monday.")

        // Trailing "<new>, I mean." / "<new>, sorry."
        assertFormats("Let's meet at 3. 4, I mean.", "Let's meet at 4.")
        assertFormats("Send it to John. Sarah, I mean.", "Send it to Sarah.")
        assertFormats("Ship on Friday. Monday, I mean.", "Ship on Monday.")
        assertFormats("Meet at 3 PM. 4 PM, I mean.", "Meet at 4 PM.")
        assertFormats("Ship on Friday. Monday, sorry.", "Ship on Monday.")

        // Chained & multiple independent corrections in the same clip
        assertFormats("Let's meet at 3. I mean 4. Actually, make it 5.", "Let's meet at 5.")
        assertFormats("Send it to John, no Sarah, actually Priya.", "Send it to Priya.")
        assertFormats("Ship on Tuesday. Wait, no, Wednesday. Sorry, Thursday.", "Ship on Thursday.")
        assertFormats("Send it to John, no, Sarah, actually, Priya, before standup.", "Send it to Priya before standup.")
        assertFormats("Set the timeout to 5 seconds. Actually, 10 seconds. Wait, make it 15 seconds.", "Set the timeout to 15 seconds.")
        assertFormats(
            "Send the deck to John. I mean Sarah. And schedule the review for Tuesday. Sorry, Thursday.",
            "Send the deck to Sarah. And schedule the review for Thursday.")
        assertFormats(
            "We should use Redis. Actually, no, use SQLite. And set the limit to 10, I mean 20, requests per second.",
            "We should use SQLite. And set the limit to 20 requests per second.")
        assertFormats(
            "Book a table for 4. Make it 6. Put it under John, sorry, Sarah, and set the time to 7 PM. I mean 8 PM.",
            "Book a table for 6. Put it under Sarah and set the time to 8 PM.")

        // Hard negatives: MUST stay untouched
        for unchanged in [
            "I tried it yesterday. Actually, it worked way better than expected.",
            "I missed the call. Sorry, I was in a meeting.",
            "We shipped v0.1.5 yesterday. Wait, did we notarize v0.1.5 too?",
            "Send it to John, not Sarah.",
            "We use Docker, not Podman.",
            "Did John go? No, Sarah went.",
            "Send it to John. Sorry, thanks.",
        ] {
            assertFormats(unchanged, unchanged)
        }
    }

    func testPreservesLiteralPathsQuotedCommandsAndMultilingualUm() {
        assertFormats("/tmp/um/data.txt", "/tmp/um/data.txt")
        assertFormats("Open /tmp/um/data.txt right now.", "Open /tmp/um/data.txt right now.")
        assertFormats("Eu tenho um problema.", "Eu tenho um problema.")
        assertFormats("Say \"new paragraph\" to start a break.", "Say \"new paragraph\" to start a break.")
        assertFormats("I think um we should go.", "I think we should go.")
    }

    func testPreservesParallelClausesCodeSwitchingAndBidirectionalArticles() {
        // Parallel clauses and contrast structures must NEVER be collapsed by `restarts()`.
        let preserved = [
            "Also for this name I don't want to use the workspace slug, I want to use the workspace name.",
            "Checked when I gave merge access to zender God and removed merge access to zender God and gave it back.",
            "And align the sides of the Popover with the sides of the Chat input.",
            "In the timeline view clicking on the priority selector is opening the priority selector popover on the top left.",
            "Review this PR, take care of any findings, take care of any merge conflicts that it may have.",
            "At least the response is after the steer message before the steer message.",
            "Multiply it with the CTC of the model (actual cost of the model usage).",
            "Mr Harry Creswell and his sister, John Taylor and his sister, and Mr Charles Smith.",
            "Test the feature in the same route, in the same thread.",
            "Going on and on and generating more assets.",
        ]
        for sentence in preserved {
            XCTAssertEqual(YapMacFormatter.format(sentence), sentence)
        }

        // Two-letter code-switched words and tech abbreviations must not be deleted as cut-off stubs.
        XCTAssertEqual(YapMacFormatter.format("For one second, ki bolchi and that gap."), "For one second, ki bolchi and that gap.")
        XCTAssertEqual(YapMacFormatter.format("Reduce the padding bottom, pb that's it."), "Reduce the padding bottom, pb that's it.")

        // Bidirectional indefinite article agreement (including post-deletion tidy).
        XCTAssertEqual(YapMacFormatter.tidy("Please think of an better way to simplify it."), "Please think of a better way to simplify it.")
        XCTAssertEqual(YapMacFormatter.tidy("It is an simple fix."), "It is a simple fix.")
        XCTAssertEqual(YapMacFormatter.tidy("An better option exists."), "A better option exists.")
        for keepAn in [
            "Wait an hour.", "Be an honest engineer.", "Use an HTML parser.", "Run an LLM locally.",
            "Use an M4 Max.", "Run an SQL query.", "Open an Xcode project.", "Use an Nvidia GPU.",
            "Plug in an Xbox controller.", "Train an ml model.", "Make an rpc call.", "Deploy an nginx server.",
            "Open an mdx file.", "Build an lru cache.", "Check an sqlite database.", "Ask An Nguyen.",
        ] {
            XCTAssertEqual(YapMacFormatter.tidy(keepAn), keepAn, keepAn)
        }
    }

    func testIsFastEnoughToIgnore() {
        let text = String(repeating: "Um, so the the plan is, uh, simple. First, we build. Second, we ship. ", count: 4)
        let started = Date()
        for _ in 0..<200 { _ = YapMacFormatter.format(text) }
        let perCall = Date().timeIntervalSince(started) / 200 * 1000
        print("YapMacFormatter.format: \(String(format: "%.3f", perCall)) ms per call for \(text.count) characters")
        XCTAssertLessThan(perCall, 2)
    }

    func testStrandedModifierBeforeRepeatedVerb() {
        assertFormats("It works pretty it works perfectly here right now.", "It works perfectly here right now.")
        assertFormats("It looks pretty it looks perfectly fine.", "It looks pretty it looks perfectly fine.")
        assertFormats("It works pretty well. It works perfectly here.", "It works pretty well. It works perfectly here.")
    }

    func testInterruptedStartAndApproximateDurationWithoutPolish() {
        let input = "We waited for like solid two, three minutes. It started just randomly start it just started spinning."
        let expected = "We waited for a solid two or three minutes. It just randomly started spinning."
        assertFormats(input, expected)
        assertFormats(expected, expected)
        assertFormats("They started suddenly start they just started moving after a solid four, five hours.",
                      "They just suddenly started moving after a solid four or five hours.")
    }

    func testRestartRequiresAdjacentMatchingSubjectAndContinuation() {
        for input in [
            "It started randomly. Start it just started blinking.",
            "It started randomly start they just started blinking.",
            "It started randomly start it just started again.",
            "It started randomly start it just stopped blinking.",
            "We waited for a solid five, three minutes.",
            "We waited for a solid two, five minutes.",
            "Try two, three minutes each.",
            "We asked for solid two, three and four.",
        ] { assertFormats(input, input) }
    }
}
