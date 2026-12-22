import XCTest

@testable import yap_helper

/// Inputs are real Parakeet v2 transcripts of dictated phrases.
final class FormatterTests: XCTestCase {
    private func assertFormats(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Formatter.format(input), expected, file: file, line: line)
    }

    func testCompanySuffixInsideNounPhrase() {
        assertFormats("Open the Blue Studio Inc. workspace. then check it.",
                      "Open the Blue Studio Inc. workspace. Then check it.")
        assertFormats("The Blue Ltd. team arrived.", "The Blue Ltd. team arrived.")
        assertFormats("I called Blue Inc. we agreed.", "I called Blue Inc. We agreed.")
    }

    func testRunOnNeedsIndependentOpenerAndCombinedConfidence() {
        func joins(_ next: String, _ cls: Int = 2, _ prob: Float = 0.66, _ para: Float = 0.28) -> Bool {
            DisfluencyCleaner.longSentenceBoundary(next: next, boundaryClass: cls, probability: prob,
                                                   paragraph: para, threshold: 0.88)
        }
        XCTAssertTrue(joins("And"))
        XCTAssertTrue(joins("you"))
        for word in ["to", "because", "which", "unless", "of", "where", "that", "with"] {
            XCTAssertFalse(joins(word))
        }
        XCTAssertFalse(joins("and", 1))
        XCTAssertFalse(joins("and", 2, 0.6, 0.1))
        XCTAssertFalse(joins("and", 2, 0.53, 0.4))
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
        XCTAssertEqual(Formatter.formatLivePauseSnap(input), fixed)
        XCTAssertEqual(Dictation.text(from: input, format: true, useFDT: false, screen: nil), fixed)
        XCTAssertEqual(Dictation.text(from: input, format: false, useFDT: false, screen: nil), input)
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
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode([LikeCase].self, from: Data(
            contentsOf: repository.appendingPathComponent("ios/YapCore/Tests/Fixtures/filler-like.json")))
    }

    /// `YapMacFormatterTests` runs the same cases through the iPhone's port.
    func testLikeIsTreatedAsOnTheIPhone() throws {
        let cases = try likeCases()
        XCTAssertGreaterThan(cases.count, 50)
        for item in cases { assertFormats(item.said, item.written) }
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
        // Spoken dotfiles & filenames collapse cleanly in Formatter.format.
        assertFormats("Update dot env and dot gitignore plus Transcriber dot swift and package dot json.",
                      "Update .env and .gitignore plus Transcriber.swift and package.json.")
        // Inline code backticking wraps unambiguous code syntax while preserving punctuation & brands.
        let formatted = Formatter.formatInlineCode(
            "Check Transcriber.swift, .env, .gitignore, edit_logits, YAP_REQUIRE_SIGNING, unifyWithinNote, Formatter.format, /pricing, and --release.",
            screenCodeTokens: ["yap logs", "DisfluencyCleaner"])
        XCTAssertEqual(
            formatted,
            "Check `Transcriber.swift`, `.env`, `.gitignore`, `edit_logits`, `YAP_REQUIRE_SIGNING`, `unifyWithinNote`, `Formatter.format`, `/pricing`, and `--release`.")
        // Screen-backticked tokens & phrases wrap cleanly too.
        XCTAssertEqual(
            Formatter.formatInlineCode("Run yap logs to inspect DisfluencyCleaner.", screenCodeTokens: ["yap logs", "DisfluencyCleaner"]),
            "Run `yap logs` to inspect `DisfluencyCleaner`.")
        // Brand names, URLs, domains, emails, and decimals stay plain text (no stray backticks).
        let plain = "Use macOS, iPhone, iMessage, fal.ai, linear.app, r@raj.how, https://github.com/xrehpicx/yap, and Sol 6.2."
        XCTAssertEqual(Formatter.formatInlineCode(plain), plain)
        // App gating: T3 Code, Claude, Slack, Linear get inline code; shells, editors, browsers, iMessage, WhatsApp stay plain text.
        XCTAssertTrue(ScreenContext.supportsInlineCode(bundleIdentifier: "com.t3tools.t3code"))
        XCTAssertTrue(ScreenContext.supportsInlineCode(bundleIdentifier: "com.tinyspeck.slackmacgap"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "com.apple.Terminal"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "com.mitchellh.ghostty"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "com.microsoft.VSCode"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "com.google.Chrome"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "com.apple.MobileSMS"))
        XCTAssertFalse(ScreenContext.supportsInlineCode(bundleIdentifier: "net.whatsapp.WhatsApp"))
        // Arbitrary dotted names, abbreviations, and framework brands must NOT be backticked.
        XCTAssertEqual(Formatter.formatInlineCode("Raj.fps"), "Raj.fps")
        XCTAssertEqual(Formatter.formatInlineCode("U.S.A. uses Next.js and Node.js."), "U.S.A. uses Next.js and Node.js.")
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

    func testSpokenFilePathsSnapToScreenAndBacktick() {
        let screen = ScreenVocabulary(
            texts: [
                "yap/native/Tests/yap-helper-tests/FormatterTests.swift",
                "DisfluencyCleaner.swift",
                "Transcriber.swift",
                "src/Routes.ts",
                "https://docs.example.com/doc/install.md",
            ],
            always: ["RE-727"],
            supportsInlineCode: true)
        XCTAssertEqual(
            Dictation.text(
                from: "Test slash yap-helper test slash formatter test dot swift",
                format: true, useFDT: false, screen: screen),
            "`Tests/yap-helper-tests/FormatterTests.swift`")
        XCTAssertEqual(
            Dictation.text(
                from: "Check formatter test dot swift please.",
                format: true, useFDT: false, screen: screen),
            "Check `FormatterTests.swift` please.")
        XCTAssertEqual(
            Dictation.text(
                from: "Raj.fps 2000 at gmail.com.",
                format: true, useFDT: false, screen: screen),
            "raj.fps2000@gmail.com")
        // Never eat action/preposition words before exact paths, never overwrite distinct valid paths, never mutate emails.
        XCTAssertEqual(
            Dictation.text(from: "Open DisfluencyCleaner.swift", format: true, useFDT: false, screen: screen),
            "Open `DisfluencyCleaner.swift`")
        XCTAssertEqual(
            Dictation.text(from: "Fix the bug in Transcriber.swift", format: true, useFDT: false, screen: screen),
            "Fix the bug in `Transcriber.swift`")
        XCTAssertEqual(
            Dictation.text(from: "Open src/Router.ts now.", format: true, useFDT: false, screen: screen),
            "Open `src/Router.ts` now.")
        XCTAssertEqual(
            Dictation.text(from: "Send to re727@example.com.", format: true, useFDT: false, screen: screen),
            "Send to re727@example.com.")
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

    func testUncuedSentenceRepairerWhenModelPresent() throws {
        try XCTSkipUnless(SentenceRepairer.shared.isAvailable, "YapRepair-22M model not installed")
        XCTAssertEqual(
            SentenceRepairer.shared.repair(
                "Can you run auto update? Can you create an auto-update thing that just updates the app when there is a new release with an option to enable auto updating and just notification that there is an update also."),
            "Can you create an auto-update thing that just updates the app when there is a new release with an option to enable auto updating and just notification that there is an update also.")
        XCTAssertEqual(
            SentenceRepairer.shared.repair(
                "Can you email the landlord? Can you text the landlord about the leaking sink before Friday?"),
            "Can you text the landlord about the leaking sink before Friday?")
        // 3-attempt uncued false-start chain
        XCTAssertEqual(
            SentenceRepairer.shared.repair(
                "Can you run auto update? Can you check auto update? Can you build an auto-updater that checks GitHub releases?"),
            "Can you build an auto-updater that checks GitHub releases?")
        // Equal-length 1-slot uncued revisions
        XCTAssertEqual(
            SentenceRepairer.shared.repair("Is there season three in Chainsaw Man? Is there season two in Chainsaw Man?"),
            "Is there season two in Chainsaw Man?")
        XCTAssertEqual(SentenceRepairer.shared.repair("Meet me at 5. Meet me at 6."), "Meet me at 6.")
        XCTAssertEqual(SentenceRepairer.shared.repair("Send it to John. Send it to Sarah."), "Send it to Sarah.")
        XCTAssertEqual(SentenceRepairer.shared.repair("Open the settings tab. Open the history tab."), "Open the history tab.")
        // Hard negatives: two-step commands, continuation openers, and parallel multi-platform tests
        for keep in [
            "Can you build the app? Can you test the app on Apple Silicon to verify the updater?",
            "Can you check the logs? Can you summarize the logs and send them to the team before standup?",
            "Let's test it on macOS 14. Let's test it on macOS 15.",
            "Does it work on macOS 14? Does it work on macOS 15?",
            "Run it on Node 20. Run it on Node 22.",
            "Check region A. Check region B.",
            "We should use SQLite. And set the limit to 20 requests per second.",
        ] {
            XCTAssertEqual(SentenceRepairer.shared.repair(keep), keep)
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
            XCTAssertEqual(Formatter.format(sentence), sentence)
        }

        // Two-letter code-switched words and tech abbreviations must not be deleted as cut-off stubs.
        XCTAssertEqual(Formatter.format("For one second, ki bolchi and that gap."), "For one second, ki bolchi and that gap.")
        XCTAssertEqual(Formatter.format("Reduce the padding bottom, pb that's it."), "Reduce the padding bottom, pb that's it.")

        // Bidirectional indefinite article agreement (including post-deletion tidy).
        XCTAssertEqual(Formatter.tidy("Please think of an better way to simplify it."), "Please think of a better way to simplify it.")
        XCTAssertEqual(Formatter.tidy("It is an simple fix."), "It is a simple fix.")
        XCTAssertEqual(Formatter.tidy("An better option exists."), "A better option exists.")
        for keepAn in [
            "Wait an hour.", "Be an honest engineer.", "Use an HTML parser.", "Run an LLM locally.",
            "Use an M4 Max.", "Run an SQL query.", "Open an Xcode project.", "Use an Nvidia GPU.",
            "Plug in an Xbox controller.", "Train an ml model.", "Make an rpc call.", "Deploy an nginx server.",
            "Open an mdx file.", "Build an lru cache.", "Check an sqlite database.", "Ask An Nguyen.",
        ] {
            XCTAssertEqual(Formatter.tidy(keepAn), keepAn, keepAn)
        }

        // Overview/summary sentences before enumerations must survive SentenceRepairer.
        if SentenceRepairer.shared.isAvailable {
            let summary = "I have been to Scotland twice. I have been to Edinburgh once, and I have been to Glasgow once."
            XCTAssertEqual(SentenceRepairer.shared.repair(summary), summary)
        }
    }

    func testIsFastEnoughToIgnore() {
        let text = String(repeating: "Um, so the the plan is, uh, simple. First, we build. Second, we ship. ", count: 4)
        let started = Date()
        for _ in 0..<200 { _ = Formatter.format(text) }
        let perCall = Date().timeIntervalSince(started) / 200 * 1000
        print("Formatter.format: \(String(format: "%.3f", perCall)) ms per call for \(text.count) characters")
        XCTAssertLessThan(perCall, 2)
    }
}

// MARK: - Inverse text normalization (FluidAudio TextNormalizer)

final class InverseTextNormalizationTests: XCTestCase {
    private func assertITN(_ input: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(InverseTextNormalization.apply(input), expected, file: file, line: line)
    }

    func testCurrencyBecomesWrittenForm() {
        assertITN("five dollars and fifty cents", "$5.50")
        assertITN("It cost five dollars and fifty cents.", "It cost $5.50.")
        assertITN("We raised two point five million dollars.", "We raised $2.5 million.")
    }

    func testDatesGetMonthCapitalAndYearComma() {
        assertITN("january fifth twenty twenty five", "January 5, 2025")
        assertITN("The launch is on January fifth twenty twenty five.", "The launch is on January 5, 2025.")
    }

    func testPercentagesClocksAndBigNumbers() {
        assertITN("We grew twenty five percent this quarter.", "We grew 25% this quarter.")
        assertITN("Meet at three thirty p.m. tomorrow.", "Meet at 3:30 p.m. tomorrow.")
        assertITN("There were one thousand two hundred people.", "There were 1200 people.")
        assertITN("I need forty two widgets.", "I need 42 widgets.")
    }

    func testEverydaySmallNumbersStayWords() {
        assertITN("One of them said no one knows.", "One of them said no one knows.")
        assertITN("I have two kids and three dogs.", "I have two kids and three dogs.")
    }

    func testOrdinalsOutsideDatesStayWords() {
        assertITN("First of all, the second option is better.", "First of all, the second option is better.")
        assertITN("Give me a second and I'll check the third one.", "Give me a second and I'll check the third one.")
    }

    // MARK: Duration and measure units stay spelled out

    func testDictatedDurationsAreNeverAbbreviated() {
        // The dictation that came out as "the past 3 h" and "last three, 4 h".
        let dictated = "This may be something that happened in the past three hours, like something that happened in last three, four hours. So check if there is some check happening in parallel, do research also and see if other people are kind of experiencing this starting from last few hours."
        assertITN(dictated, dictated)
        let short = "This may be something that happened in the past three hours, something that happened in last three, four hours."
        assertITN(short, short)
        assertITN(
            "This happened in the past three hours, last three, four hours.",
            "This happened in the past three hours, last three, four hours.")
        // The whole dictation pipeline, with Yap's own formatting in front of the engine.
        let piped = Dictation.text(from: dictated, format: true, useFDT: false, screen: nil, itn: true)
        XCTAssertTrue(piped.contains("the past three hours"), piped)
        XCTAssertTrue(piped.contains("four hours"), piped)
        XCTAssertNil(piped.range(of: #"\d\s*h\b"#, options: .regularExpression), piped)
    }

    func testDurationsKeepTheirUnitWithSmallAndLargeNumbers() {
        assertITN("three hours", "three hours")
        assertITN("one hour", "one hour")
        assertITN("In the past twenty four hours", "In the past 24 hours")
        assertITN("one point five hours", "1.5 hours")
        assertITN("five minutes", "five minutes")
        assertITN("forty five minutes", "45 minutes")
        assertITN("ten seconds", "ten seconds")
        assertITN("thirty seconds", "30 seconds")
        assertITN("two hundred milliseconds", "200 milliseconds")
        assertITN("ninety days", "90 days")
        assertITN("It took two hours and fifteen minutes.", "It took two hours and 15 minutes.")
        assertITN(
            "I waited three hours, five minutes, and ten seconds.",
            "I waited three hours, five minutes, and ten seconds.")
        assertITN("twenty four hours a day, seven days a week", "24 hours a day, seven days a week")
        assertITN("at fifteen hundred hours", "at 1500 hours")
        // Punctuation, quotes, possessives, and capitals around the unit change nothing.
        assertITN("three hours, then four hours!", "three hours, then four hours!")
        assertITN("(\"three hours\")", "(\"three hours\")")
        assertITN("three hours' notice", "three hours' notice")
        assertITN("Three Hours later", "Three Hours later")
        assertITN("THREE HOURS", "THREE HOURS")
        assertITN("a twenty four hour window", "a 24 hour window")
        assertITN("a twenty-four-hour window", "a twenty-four-hour window")
        // Digits that are already written keep their unit too.
        assertITN("It is 3 hours and twenty five minutes", "It is 3 hours and 25 minutes")
    }

    func testPhysicalAndComputingMeasuresAreNeverAbbreviated() {
        assertITN("two meters", "two meters")
        assertITN("one thousand two hundred meters", "1200 meters")
        assertITN("five miles", "five miles")
        assertITN("three kilograms", "three kilograms")
        assertITN("sixteen gigabytes", "16 gigabytes")
        assertITN("ten feet tall", "ten feet tall")
        assertITN("six foot two", "six foot two")
        assertITN("eight ounces", "eight ounces")
        assertITN("a hundred watts", "100 watts")
        assertITN("two hundred and forty volts", "240 volts")
        assertITN("sixty hertz", "60 hertz")
        assertITN("I ran ten miles in ninety minutes", "I ran ten miles in 90 minutes")
        assertITN(
            "The file is two hundred megabytes and the limit is five gigabytes.",
            "The file is 200 megabytes and the limit is five gigabytes.")
        assertITN(
            "two liters of water and five hundred grams of flour",
            "two liters of water and 500 grams of flour")
        // Compound units are spelled out as spoken, never "mph", "mbps", "°C", or "m/s".
        assertITN("sixty miles per hour", "60 miles per hour")
        assertITN("twenty five megabits per second", "25 megabits per second")
        assertITN("sixty frames per second", "60 frames per second")
        assertITN("nine point eight meters per second squared", "9.8 meters per second squared")
        assertITN("It's thirty degrees celsius.", "It's 30 degrees celsius.")
        assertITN("It's seventy two degrees Fahrenheit outside.", "It's 72 degrees Fahrenheit outside.")
        assertITN("three astronomical units", "three astronomical units")
        assertITN("two watt hours", "two watt hours")
    }

    /// Every unit word, with a small, a large, and a decimal number in front. This is the guard
    /// against a FluidAudio update that starts abbreviating a unit it leaves alone today.
    func testEveryMeasureUnitSurvivesTheEngine() {
        XCTAssertGreaterThan(InverseTextNormalization.measureUnitWords.count, 150)
        for unit in InverseTextNormalization.measureUnitWords.sorted() {
            assertITN("three \(unit)", "three \(unit)")
            assertITN("twenty five \(unit)", "25 \(unit)")
            assertITN("two point five \(unit)", "2.5 \(unit)")
            assertITN("It took one thousand two hundred \(unit) today.", "It took 1200 \(unit) today.")
        }
    }

    func testMeasureUnitMaskLeavesCurrencyPercentAndDateWordsToTheEngine() {
        for word in ["percent", "second", "pound", "pounds", "dollar", "dollars", "cent", "cents", "euro", "euros"] {
            XCTAssertFalse(InverseTextNormalization.measureUnitWords.contains(word), word)
        }
        for word in ["hour", "hours", "minutes", "seconds", "meters", "miles", "kilograms", "gigabytes", "feet", "hertz"] {
            XCTAssertTrue(InverseTextNormalization.measureUnitWords.contains(word), word)
        }
        // Only the unit is masked; the number in front still reaches the engine.
        let (masked, restore) = InverseTextNormalization.maskProtectedSpans(in: "In the past twenty four hours.")
        XCTAssertEqual(Set(restore.values), ["hours"])
        XCTAssertTrue(masked.hasPrefix("In the past twenty four "))
        XCTAssertTrue(masked.hasSuffix("."))
        // "second" after a month is a date and stays visible; "percent" and "pounds" always do.
        XCTAssertTrue(InverseTextNormalization.maskProtectedSpans(in: "It's due March second.").restore.isEmpty)
        XCTAssertTrue(InverseTextNormalization.maskProtectedSpans(in: "twenty five percent").restore.isEmpty)
        XCTAssertTrue(InverseTextNormalization.maskProtectedSpans(in: "five pounds").restore.isEmpty)
    }

    func testMeasureUnitMaskKeepsCurrencyDatesPercentagesAndClocks() {
        // Currency
        assertITN("five dollars and fifty cents", "$5.50")
        assertITN("It cost five dollars and fifty cents for three hours.", "It cost $5.50 for three hours.")
        assertITN("one point five million dollars in three hours", "$1.5 million in three hours")
        assertITN("twenty dollars an hour", "$20 an hour")
        assertITN("it costs five dollars per hour", "it costs $5 per hour")
        assertITN("five euros", "five euros")
        assertITN("five pounds", "five pounds")
        assertITN("twenty five pounds", "25 pounds")
        // Dates, including "second" as a day of the month
        assertITN("January fifth twenty twenty five", "January 5, 2025")
        assertITN("March second", "March 2")
        assertITN("It's due March second.", "It's due March 2.")
        assertITN("March twenty second", "March 22")
        assertITN("May second two thousand twenty five", "May 2, 2025")
        assertITN("March second, three hours later", "March 2, three hours later")
        assertITN(
            "On March twenty second we ran twenty six miles in four hours.",
            "On March 22 we ran 26 miles in four hours.")
        // Percentages
        assertITN("twenty five percent", "25%")
        assertITN("We grew twenty five percent in six months.", "We grew 25% in six months.")
        // Clocks
        assertITN("three thirty p.m.", "3:30 p.m.")
        assertITN("Meet at three thirty p.m. for two hours.", "Meet at 3:30 p.m. for two hours.")
        // Large numbers, small numbers, ordinals, and code next to a unit
        assertITN("one thousand two hundred", "1200")
        assertITN("forty two", "42")
        assertITN("I need forty two widgets in ten seconds.", "I need 42 widgets in ten seconds.")
        assertITN("two kids and three dogs", "two kids and three dogs")
        assertITN("The second minute was worse.", "The second minute was worse.")
        assertITN("one second", "one second")
        assertITN(
            "Set `timeout_hours` to twenty four hours in config.json.",
            "Set `timeout_hours` to 24 hours in config.json.")
    }

    func testNeverManglesCodeFilesOrURLs() {
        let untouched = [
            "Open App.swift and fix the bug.",
            "Visit https://example.com/one-two now.",
            "Call useState in the component.",
            "Send it to raj@example.com, please.",
            "Set `max_retries` to five.",
            "Rename config_v2.json before the release.",
            "Run npm install in ~/projects/yap first.",
        ]
        for text in untouched { assertITN(text, text) }
        // Numbers next to protected tokens still convert, the tokens themselves do not move.
        assertITN("Bump app_version.json by twenty five percent", "Bump app_version.json by 25%")
        assertITN("Set max_retries to forty two in App.swift.", "Set max_retries to 42 in App.swift.")
    }

    func testSpokenOperatorsAndVersionsStayReadable() {
        assertITN("Plus one to that idea.", "Plus one to that idea.")
        assertITN("The point is we ship.", "The point is we ship.")
        assertITN("Version one point two point three ships today.", "Version 1.2.3 ships today.")
        // In the full pipeline Yap's digit rules run first, so room numbers never read as clocks.
        XCTAssertEqual(
            Dictation.text(from: "Meet me in room four oh four.", format: true, useFDT: false, screen: nil, itn: true),
            "Meet me in room 404.")
    }

    func testMaskingRoundTripsProtectedTokens() {
        let input = "Ping @raj about src/Formatter.swift, twenty five times."
        let (masked, restore) = InverseTextNormalization.maskProtectedSpans(in: input)
        XCTAssertFalse(masked.contains("src/Formatter.swift"))
        XCTAssertFalse(masked.contains("@raj"))
        var restored = masked
        for (sentinel, original) in restore { restored = restored.replacingOccurrences(of: String(sentinel), with: original) }
        XCTAssertEqual(restored, input)
    }

    func testFastPathSkipsTextWithoutNumberWords() {
        XCTAssertFalse(InverseTextNormalization.needsNormalization("Hey, how's it going? Let's ship it."))
        XCTAssertFalse(InverseTextNormalization.needsNormalization("The period of time was long."))
        XCTAssertTrue(InverseTextNormalization.needsNormalization("twenty-five apples"))
        XCTAssertTrue(InverseTextNormalization.needsNormalization("It's due March third."))
        let text = "Hey, how's it going? Let's ship it."
        assertITN(text, text)
    }

    func testDictationPipelineRunsITNOnlyWhenEnabled() {
        let raw = "It cost five dollars and fifty cents."
        XCTAssertEqual(Dictation.text(from: raw, format: true, useFDT: false, screen: nil, itn: true), "It cost $5.50.")
        XCTAssertEqual(Dictation.text(from: raw, format: true, useFDT: false, screen: nil, itn: false), raw)
        // Raw mode (format off) never normalizes, even if asked to.
        XCTAssertEqual(Dictation.text(from: raw, format: false, useFDT: false, screen: nil, itn: true), raw)
    }

    func testConfigEnablesITNByDefaultAndDecodesBackwardCompatibly() throws {
        XCTAssertTrue(Config().enableITN)
        let legacy = try JSONDecoder().decode(Config.self, from: Data(#"{"hotkey": "fn"}"#.utf8))
        XCTAssertTrue(legacy.enableITN)
        let off = try JSONDecoder().decode(Config.self, from: Data(#"{"enableITN": false}"#.utf8))
        XCTAssertFalse(off.enableITN)
        let bad = try JSONDecoder().decode(Config.self, from: Data(#"{"enableITN": "nope", "history": false}"#.utf8))
        XCTAssertTrue(bad.enableITN)
        XCTAssertFalse(bad.history, "a malformed ITN key must not wipe unrelated settings")
    }

    func testDanglingClauseOpenerRestartCollapsesWithoutFalsePositives() {
        let raw = "Yeah, you can do this. And also the UI SDK dependency thing. I think we can use the I think it's probably open source."
        let formatted = Formatter.format(raw)
        XCTAssertEqual(
            formatted,
            "Yeah, you can do this. And also the UI SDK dependency thing. I think it's probably open source."
        )
        // Parallel clause after a real conjunction ("because") must NOT be collapsed.
        let parallel = "I think we can use the tool because I think it's faster."
        XCTAssertEqual(Formatter.format(parallel), parallel)
    }

    func testAddsEssentiallyNoLatency() {
        InverseTextNormalization.warmUp()
        let texts = [
            "Okay so I think we refactor the authentication middleware first, then move the session store.",
            "It cost five dollars and fifty cents and we grew twenty five percent since January fifth.",
        ]
        for text in texts {
            let started = Date()
            for _ in 0..<200 { _ = InverseTextNormalization.apply(text) }
            let perCall = Date().timeIntervalSince(started) / 200 * 1000
            print("ITN: \(String(format: "%.3f", perCall)) ms per call for \(text.count) characters")
            XCTAssertLessThan(perCall, 3)
        }
    }
}

extension FormatterTests {
    func testStrandedModifierBeforeRepeatedVerb() {
        assertFormats("It works pretty it works perfectly here right now.", "It works perfectly here right now.")
        assertFormats("It looks pretty it looks perfectly fine.", "It looks pretty it looks perfectly fine.")
        assertFormats("It works pretty well. It works perfectly here.", "It works pretty well. It works perfectly here.")
    }
}

extension FormatterTests {
    func testInterruptedStartAndApproximateDurationWithoutPolish() {
        let input = "We waited for like solid two, three minutes. It started just randomly start it just started spinning."
        let expected = "We waited for a solid two or three minutes. It just randomly started spinning."
        assertFormats(input, expected)
        assertFormats(expected, expected)
        XCTAssertEqual(Dictation.text(from: input, format: true, useFDT: false, screen: nil), expected)
        XCTAssertEqual(Dictation.text(from: input, format: false, useFDT: false, screen: nil), input)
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

// MARK: - "I mean", spliced articles and email local parts (dictation history audit)

extension FormatterTests {
    func testLeadingIMeanIsKeptWhenItIntroducesAQuestionOrStatement() {
        // Was: "When are you doing?" and "I told now, but it just showed up as no."
        for said in [
            "I mean, when are you doing?",
            "I mean when are you doing?",
            "I told I mean now, but it just showed up as no.",
            "I mean, is it done?",
            "Okay. I mean, when are you doing?",
        ] {
            assertFormats(said, said)
            XCTAssertEqual(Dictation.text(from: said, format: true, useFDT: false, screen: nil), said)
        }
        // The neural tagger marks "I mean," as a filler; this is what stops the deletion.
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: ["I", "mean,", "when", "are", "you", "doing?"], at: 0))
        XCTAssertTrue(DisfluencyCleaner.shouldPreserveFillerPair(words: ["I", "mean", "when", "are", "you", "doing?"], at: 0))
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["Okay.", "I", "mean,", "is", "the", "build", "really", "done", "yet?"], at: 1))
        // After a quoting verb it is what was said, not a filler.
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["I", "told", "I", "mean", "now,", "but", "it", "just", "showed", "up", "as", "no."], at: 2))
        // Local AI polish is held to the same rule, wherever in the take the phrase is.
        for (input, output) in [
            ("I mean, when are you doing?", "When are you doing?"),
            ("I told I mean now, but it just showed up as no.", "I told now, but it just showed up as no."),
            ("That works for me. I mean, when are you doing the release?", "That works for me. When are you doing the release?"),
        ] {
            XCTAssertEqual(
                DictationRewriter.validate(input: input, output: output), .reject("dropped_meaningful_i_mean"), input)
            XCTAssertEqual(DictationRewriter.validate(input: input, output: input), .accept, input)
        }
        // A hedge in the middle of a question is still a filler.
        XCTAssertFalse(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["Could", "we,", "I", "mean,", "just", "ship", "the", "release", "tomorrow?"], at: 2))
    }

    func testLeadingIMeanSurvivesTheNeuralCleanup() throws {
        try XCTSkipUnless(DisfluencyCleaner.shared.isAvailable, "the disfluency model is not installed here")
        for said in ["I mean, when are you doing?", "I told I mean now, but it just showed up as no."] {
            XCTAssertEqual(Dictation.text(from: said, format: true, useFDT: true, screen: nil), said)
        }
    }

    func testIMeanCorrectionNeverLeavesTwoArticles() {
        // Was: "The the re rendering of the reaction."
        let said = "The reaction, I mean, the re rendering of the reaction."
        let expected = "The re rendering of the reaction."
        assertFormats(said, expected)
        assertFormats(expected, expected)
        XCTAssertEqual(Dictation.text(from: said, format: true, useFDT: false, screen: nil), expected)
        // Mid-sentence, the words before the corrected phrase stay.
        assertFormats(
            "We should fix the reaction, I mean, the re rendering of the reaction.",
            "We should fix the re rendering of the reaction.")
        assertFormats("Open my notes, I mean, my meeting notes.", "Open my meeting notes.")
        // Discourse that only starts with the same article is not a restated phrase.
        for untouched in [
            "I like the dog, I mean, the dog is loud.",
            "We saw the dog, I mean, the neighbor fed the dog.",
            "The meeting went well, I mean, the client loved the demo.",
            "It's fine, I mean, really, it's fine.",
            "Call John, I mean, tomorrow, not today.",
            "The code is messy. I mean, we should probably refactor it eventually.",
        ] {
            assertFormats(untouched, untouched)
        }
    }

    func testDeletionsNeverPushTwoArticlesTogether() {
        // What the neural pass returns for the sentence above once it deletes "reaction, I mean,".
        XCTAssertEqual(
            Formatter.collapseSpliceDuplicates(
                "The the re rendering of the reaction.", original: "The reaction, I mean, the re rendering of the reaction."),
            "The re rendering of the reaction.")
        XCTAssertEqual(
            Formatter.collapseSpliceDuplicates(
                "We should fix the the re rendering.", original: "We should fix the reaction, I mean, the re rendering."),
            "We should fix the re rendering.")
        XCTAssertEqual(
            Formatter.collapseSpliceDuplicates("Open my my notes and a a draft.", original: "Open my old, my notes and a, um, a draft."),
            "Open my notes and a draft.")
        // A pair the speaker's text already had is not this pass's to remove, and nothing else is touched.
        XCTAssertEqual(
            Formatter.collapseSpliceDuplicates("Say the the twice.", original: "Say the the twice, please."),
            "Say the the twice.")
        for same in ["I know that that works.", "She gave her her book.", "The theme is the thesis.", ""] {
            XCTAssertEqual(Formatter.collapseSpliceDuplicates(same, original: same + " Um."), same)
        }
    }

    func testNeuralCleanupDoesNotLeaveTheThe() throws {
        try XCTSkipUnless(DisfluencyCleaner.shared.isAvailable, "the disfluency model is not installed here")
        for said in [
            "The reaction, I mean, the re rendering of the reaction.",
            "We should fix the reaction, I mean, the re rendering of the reaction.",
        ] {
            let text = Dictation.text(from: said, format: true, useFDT: true, screen: nil)
            XCTAssertFalse(text.lowercased().contains("the the"), text)
            XCTAssertTrue(text.lowercased().hasSuffix("the re rendering of the reaction."), text)
        }
    }

    func testEmailLocalPartIsNeverInlineCode() {
        // Was: "`Raj.fps`. 2000 at gmail.com."
        let onScreen: Set<String> = ["Raj.fps", "john.doe", "user_name"]
        for said in [
            "Raj.fps 2000 at gmail.com.",
            "Raj.fps. 2000 at gmail.com.",
            "raj.fps 2000 at gmail.com",
            "Email john.doe at gmail.com please.",
            "Send it to user_name at gmail.com",
            "Send it to userName at gmail.com today.",
            "Send it to config.local 2000 at gmail.com today.",
            "Reach me on Raj.fps 2000 @ gmail.com",
            "Reach me on Raj.fps @gmail.com.",
            "Write to john.doe at company dot io.",
        ] {
            XCTAssertEqual(Formatter.formatInlineCode(said), said, said)
            XCTAssertEqual(Formatter.formatInlineCode(said, screenCodeTokens: onScreen), said, said)
        }
        // The whole pipeline, in an app that wants inline code: the address is assembled, never backticked.
        for format in [true, false] {
            let text = Dictation.text(
                from: "Raj.fps 2000 at gmail.com.", format: format, useFDT: false, screen: nil, inlineCode: true)
            XCTAssertFalse(text.contains("`"), text)
        }
        XCTAssertEqual(
            Dictation.text(from: "Raj.fps 2000 at gmail.com.", format: true, useFDT: false, screen: nil, inlineCode: true),
            "raj.fps2000@gmail.com")

        // Code next to an address, or before "at" something that is not one, is still code.
        XCTAssertEqual(
            Formatter.formatInlineCode("Check user_name and then email me at gmail.com."),
            "Check `user_name` and then email me at gmail.com.")
        XCTAssertEqual(Formatter.formatInlineCode("Look at fetch_data at line 40."), "Look at `fetch_data` at line 40.")
        XCTAssertEqual(
            Formatter.formatInlineCode("See config.json at docs.yap.dev for the keys."),
            "See `config.json` at docs.yap.dev for the keys.")
        XCTAssertEqual(
            Formatter.formatInlineCode("Is it in main.swift? At gmail.com they use it."),
            "Is it in `main.swift`? At gmail.com they use it.")
        XCTAssertEqual(
            Formatter.formatInlineCode("Run yap logs to inspect DisfluencyCleaner.", screenCodeTokens: ["yap logs", "DisfluencyCleaner"]),
            "Run `yap logs` to inspect `DisfluencyCleaner`.")
    }

    func testAnUnfinishedPhraseStaysOpen() {
        for open in [
            "I can just talk and then", "We try dictation, it will like", "It was built by", "We need to do this without",
        ] {
            assertFormats(open, open)
            XCTAssertTrue(Formatter.endsOpen(open), open)
            XCTAssertEqual(Formatter.keepingOpenEnd(open + ".", of: open), open)
        }
        for open in [
            "we ship it AND", "and then, ", "it depends on whether", "it is between", "we voted against",
            "it rang during", "we drove towards", "we went via", "ten dollars per", "we shipped despite",
        ] {
            XCTAssertTrue(Formatter.endsOpen(open), open)
        }
        for closed in [
            "", "This is insane", "Turn it on.", "Is it on?", "pens, paper, etc.", "we shipped the android", "the sign-on",
            "he said \"and\"", "open main.swift",
        ] {
            XCTAssertFalse(Formatter.endsOpen(closed), closed)
            XCTAssertEqual(Formatter.keepingOpenEnd(closed + ".", of: closed), closed + ".", closed)
        }
        // Spoken line breaks close a finished line, and leave an unfinished one as it is.
        assertFormats("I can just talk and then new line we ship it", "I can just talk and then\nWe ship it")
        assertFormats("Please turn the lights on. New line. We ship it.", "Please turn the lights on.\nWe ship it.")
        assertFormats("the release slipped again new line we ship it", "The release slipped again.\nWe ship it")
        assertFormats("It was built by new line we ship it", "It was built by\nWe ship it")
    }

    /// The same phrases as `YapBuild5Tests` on the iPhone.
    func testAFinishedSentenceThatEndsInAParticleIsClosed() {
        for closed in [
            "The meeting is over", "I'll be right over", "Come on", "Let's head out", "Turn it on", "Count me in", "He walked in",
            "The site is down", "The time is up", "The deal is off", "We made it through", "She turned around", "The end is near",
            "We are falling behind", "The company went under", "I have seen this before", "I think so", "I know that",
            "See you then", "The day after", "I will call her", "The book is his", "We chose plan A",
        ] {
            XCTAssertFalse(Formatter.endsOpen(closed), closed)
            XCTAssertEqual(Formatter.keepingOpenEnd(closed + ".", of: closed), closed + ".")
        }
        for open in [
            "I can just talk and then", "We try dictation, it will like", "It was built by", "We need to do this without",
            "I went to the", "Send it from", "Talked about", "Between", "During", "Into", "Without", "With", "Because", "And",
            "It is going to be a", "this is for my", "we put it underneath", "and so", "we moved it so that",
        ] {
            XCTAssertTrue(Formatter.endsOpen(open), open)
            XCTAssertEqual(Formatter.keepingOpenEnd(open + ".", of: open), open)
        }
        assertFormats("The meeting is over.", "The meeting is over.")
        assertFormats("I'll be right over.", "I'll be right over.")
        assertFormats("The meeting is over new line we ship it", "The meeting is over.\nWe ship it")
        assertFormats("I went to the new line we ship it", "I went to the\nWe ship it")
    }

    func testAnAbbreviationKeepsItsPeriodBeforeASpokenLineBreak() {
        assertFormats("Dear Dr. new line go", "Dear Dr.\nGo")
        assertFormats("Acme Inc. new paragraph go", "Acme Inc.\n\nGo")
        // Any other short line still ends in a comma.
        assertFormats("Dear team. new line go", "Dear team,\nGo")
        assertFormats("Dear team new line go", "Dear team,\nGo")
    }
}
