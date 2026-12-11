import XCTest

@testable import yap_helper

final class VocabularyTests: XCTestCase {
    func testPicksUnusualWordsFromScreenText() {
        let screen = """
            #launch — Anusha: Supabase migration is done, Vercel deploy is running.
            Xiaomei: can someone review the shadcn PR? It uses pnpm and tRPC.
            Refactoring the dashboards next. See https://github.com/xrehpicx/yap for details.
            """
        let terms = Vocabulary.terms(in: [screen])
        for expected in ["Anusha", "Supabase", "Vercel", "Xiaomei", "shadcn", "pnpm", "tRPC", "xrehpicx"] {
            XCTAssertTrue(terms.contains(expected), "\(expected) missing from \(terms)")
        }
        for ordinary in ["migration", "running", "Refactoring", "dashboards", "review", "https", "com"] {
            XCTAssertFalse(terms.contains(ordinary), "\(ordinary) should not be a term")
        }
    }

    func testRanksByFrequencyAndKeepsAlwaysTermsFirst() {
        let terms = Vocabulary.terms(in: ["Vercel Vercel Supabase"], always: ["FluidAudio"])
        XCTAssertEqual(terms.prefix(3), ["FluidAudio", "Vercel", "Supabase"])
    }

    func testSkipsHashesAndShoutedWords() {
        XCTAssertFalse(Vocabulary.isTerm("a1b2c3d4e5"))
        XCTAssertFalse(Vocabulary.isTerm("THE"))
        XCTAssertTrue(Vocabulary.isTerm("JSON"))
    }

    func testFindsNearMisses() {
        // Real Parakeet mishearings of the terms.
        let transcript = "Ask Anusha about the superbase and Versal migration in the Shaden repo using Fluid Audio"
        let misses = Vocabulary.nearMisses(in: transcript, terms: ["Supabase", "Vercel", "shadcn", "FluidAudio", "Anusha"])
        // "Fluid Audio" has FluidAudio's exact letters, so `snap` fixes it without the audio check.
        XCTAssertEqual(Set(misses), ["Supabase", "Vercel", "shadcn"])
    }

    func testCorrectTranscriptsHaveNoNearMisses() {
        let transcript = "The same linear plan for Supabase and Vercel is fine, and that is all."
        XCTAssertEqual(Vocabulary.nearMisses(in: transcript, terms: ["Supabase", "Vercel", "Linear", "Sam"]), [])
    }

    func testEverydayWordsAreNeverNearMisses() {
        // Real transcripts that once triggered the check or a wrong replacement.
        let transcript = "Here's the plan. First, we refactor the auth module. Second, we migrate the database. New line, thanks."
        XCTAssertEqual(Vocabulary.nearMisses(in: transcript, terms: ["React", "Supabase", "Linear"]), [])
    }

    func testReplacementRules() {
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "superbase", with: "Supabase"))
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "Shaden", with: "shadcn"))
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "Fluid Audio", with: "FluidAudio"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "refactor", with: "React"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "database", with: "Supabase"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "Linear", with: "linear"))
    }

    func testApplyKeepsPunctuationAndSkipsRejected() {
        let applied = Vocabulary.apply(
            [("superbase", "Supabase"), ("database", "Supabase"), ("Fluid Audio", "FluidAudio")],
            to: "Move the superbase data. Then check the database, and Fluid Audio.")
        XCTAssertEqual(applied.text, "Move the Supabase data. Then check the database, and FluidAudio.")
        XCTAssertEqual(applied.count, 2)
    }

    func testMishearingsSplitIntoEverydayWords() {
        // Real transcripts where Parakeet split an unusual word into ordinary ones.
        XCTAssertEqual(
            Vocabulary.nearMisses(in: "Counterfeiting, security, notice, change lock.", terms: ["changelog"]), ["changelog"])
        XCTAssertEqual(Vocabulary.nearMisses(in: "Move it to super base today", terms: ["Supabase"]), ["Supabase"])
        XCTAssertEqual(Vocabulary.nearMisses(in: "Ask cloud code to fix it", terms: ["Claude Code"]), ["Claude Code"])
        XCTAssertEqual(Vocabulary.nearMisses(in: "I want to PMPM install something.", terms: ["pnpm"]), ["pnpm"])
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "change lock", with: "changelog"))
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "super base", with: "Supabase"))
    }

    func testTermWithANeighbourIsNotAMishearing() {
        XCTAssertEqual(Vocabulary.nearMisses(in: "We use a React app on the Supabase stack", terms: ["React", "Supabase"]), [])
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "a React", with: "React"))
    }

    func testFindsIdentifiersOnScreen() {
        let ids = Vocabulary.identifiers(in: ["Fix RE-727 and RE-729 before ENG-4521. Version 2.1, PR42."])
        XCTAssertEqual(Set(ids), ["RE-727", "RE-729", "ENG-4521", "PR42"])
    }

    func testSnapsToScreenSpelling() {
        // After formatting turned "Re seven two seven" into digits.
        XCTAssertEqual(Vocabulary.snap("Re 727 of Re 729.", to: ["RE-727", "RE-729"]), "RE-727 of RE-729.")
        XCTAssertEqual(Vocabulary.snap("look at re-727 now", to: ["RE-727"]), "look at RE-727 now")
        XCTAssertEqual(Vocabulary.snap("whether Fluid Audio runs", to: ["FluidAudio"]), "whether FluidAudio runs")
        // Case alone never changes a plain word.
        XCTAssertEqual(Vocabulary.snap("a linear plan", to: ["Linear"]), "a linear plan")
        XCTAssertEqual(Vocabulary.snap("nothing to change", to: ["RE-727"]), "nothing to change")
    }

    func testSoundKeys() {
        XCTAssertEqual(Vocabulary.soundKey("yeah") + Vocabulary.soundKey("plugs"), Array("YPLKS".utf8))
        XCTAssertEqual(Vocabulary.soundKey("Vercel"), Vocabulary.soundKey("Versal"))
        XCTAssertEqual(Vocabulary.soundKey("changelog"), Array("XNJLK".utf8))
    }

    func testSoundAlikePhrasesFromScreen() {
        // Real transcripts, dictated while "yap logs" was on screen.
        let screen = Vocabulary.phraseIndex(from: ["Then run `yap logs` to see what happened. Open diff"])
        XCTAssertEqual(Vocabulary.soundAlike("Yeah, plugs.", phrases: screen), "yap logs.")
        XCTAssertEqual(Vocabulary.soundAlike("Yeah, blogs.", phrases: screen), "yap logs.")
        XCTAssertEqual(Vocabulary.soundAlike("Check the yap logs.", phrases: screen), "Check the yap logs.")
        // Only the misheard word changes; the speaker's own words keep their case.
        XCTAssertEqual(Vocabulary.soundAlike("Run YAP logs and open div.", phrases: screen), "Run YAP logs and open diff.")
        // An unusual single word, spelled as on screen.
        XCTAssertEqual(
            Vocabulary.soundAlike("Deploy it to Versal.", phrases: Vocabulary.phraseIndex(from: ["Vercel dashboard"])),
            "Deploy it to Vercel.")
        // Contextual trigram snapping: short misheard word flanked on both sides by exact screen words.
        let orgScreen = Vocabulary.phraseIndex(from: [
            "Round org picker (#12549): Sol found two problems, and a new agent is fixing them.",
            "Finish #12549 round org picker.",
        ])
        XCTAssertEqual(
            Vocabulary.soundAlike("Round or picker Sol found two problems. Finish #12549 round or picker.", phrases: orgScreen),
            "Round org picker Sol found two problems. Finish #12549 round org picker.")
        // Antonyms and numbers inside matching flanks must NEVER be flipped.
        let toggleScreen = Vocabulary.phraseIndex(from: ["Turn the switch on now. Check version 2 release."])
        XCTAssertEqual(
            Vocabulary.soundAlike("Turn the switch off now. Check version 3 release.", phrases: toggleScreen),
            "Turn the switch off now. Check version 3 release.")
    }

    func testSoundAlikeLeavesOrdinaryWordsAlone() {
        let screen = Vocabulary.phraseIndex(from: ["the logs are here", "React and Supabase"])
        // A single ordinary word is never swapped for another.
        XCTAssertEqual(Vocabulary.soundAlike("Check the locks.", phrases: screen), "Check the locks.")
        XCTAssertEqual(Vocabulary.soundAlike("We refactor the database.", phrases: screen), "We refactor the database.")
        XCTAssertEqual(Vocabulary.soundAlike("Yeah, plugs.", phrases: Vocabulary.phraseIndex(from: ["nothing here"])), "Yeah, plugs.")
    }

    // MARK: - Unrelated text on screen

    /// Code on screen while the user dictates something else: none of it was said.
    private static let codeOnScreen = [
        "YAP_CODESIGN_IDENTITY=\"Apple Development\" npm run build:app",
        "IDENTITY ENABLED NSWindow Exit README MAX_RETRIES iMessage Vercel",
    ]

    func testEverydayWordsSurviveCodeOnScreen() {
        let screen = ScreenVocabulary(texts: Self.codeOnScreen, always: [])
        // Each of these was once rewritten: "IDENTITY know.", "Yes, ENABLED", "IDENTITY have Exit this email."
        for said in [
            "I don't know.",
            "Yes, enable the",
            "I don't have access to this email.",
            "Because I don't see the new models in the list.",
            "It also feels like it's very slow-paced.",
            "Okay, make it send the message to them and back.",
            "I can send a message to it and get a response.",
        ] {
            XCTAssertEqual(Dictation.text(from: said, format: false, screen: screen), said)
            XCTAssertEqual(Vocabulary.nearMisses(in: said, terms: screen.terms), [], said)
        }
    }

    func testContractionsAreEverydayWords() {
        for word in ["don't", "Don’t", "it's", "we'll", "can't", "won't", "they're", "I've", "she'd", "I'm"] {
            XCTAssertTrue(Vocabulary.isEveryday(word), word)
        }
        // A name does not become ordinary by owning something.
        XCTAssertFalse(Vocabulary.isEveryday("Xiaomei's"))
        XCTAssertFalse(Vocabulary.isEveryday("shadcn't"))
    }

    func testSoundAloneIsNotEnough() {
        // The same consonants, but nothing like the same letters.
        XCTAssertEqual(Vocabulary.soundKey("I") + Vocabulary.soundKey("don't"), Vocabulary.soundKey("identity"))
        let screen = Vocabulary.phraseIndex(from: ["IDENTITY", "Exit", "ENABLED", "iMessage"])
        XCTAssertEqual(Vocabulary.soundAlike("I don't know.", phrases: screen), "I don't know.")
        XCTAssertEqual(Vocabulary.soundAlike("He has access to it.", phrases: screen), "He has access to it.")
        XCTAssertEqual(Vocabulary.soundAlike("Send a message.", phrases: screen), "Send a message.")
        // A made-up word does not take the ordinary words after it into a name.
        let models = Vocabulary.phraseIndex(from: ["Claude Sonnet"])
        XCTAssertEqual(Vocabulary.soundAlike("The clawd does not load.", phrases: models), "The clawd does not load.")
    }

    func testAnEverydayWordInsideATermIsNotAMishearing() {
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "message", with: "iMessage"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "thread", with: "Threads"))
        XCTAssertEqual(Vocabulary.nearMisses(in: "send the message in the thread", terms: ["iMessage", "Threads"]), [])
    }

    func testMadeUpWordsNeedTheSameSoundAndStart() {
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "Lina", with: "Leena"))
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "Versal", with: "Vercel"))
        // The same consonants, but a different start or different letters.
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "Tanya", with: "Danna"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "Lina", with: "Mirra"))
    }

    func testHomophonesOfNamesAreCheckedAgainstTheAudio() {
        // "cloud" is a real word, so only the audio can say whether Claude was meant.
        XCTAssertEqual(Vocabulary.nearMisses(in: "Set up cloud for the team", terms: ["Claude"]), ["Claude"])
        // Never without a name that sounds the same.
        XCTAssertEqual(Vocabulary.nearMisses(in: "Set up the call for the team", terms: ["Claude"]), [])
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "refactor", with: "React"))
    }

    func testSnapKeepsWordsHeardInCapitals() {
        // A hostname on screen does not swallow an acronym and the word after it.
        XCTAssertEqual(Vocabulary.snap("in the ACME server.", to: ["acmeserver"]), "in the ACME server.")
        XCTAssertEqual(Vocabulary.snap("in the acme server.", to: ["acmeserver"]), "in the acmeserver.")
    }

    func testReplacementKeepsThePossessive() {
        let applied = Vocabulary.apply([("Anushaa's", "Anusha")], to: "Check Anushaa's feedback first.")
        XCTAssertEqual(applied.text, "Check Anusha's feedback first.")
    }

    func testUnifyWithinNoteFixesNearMissesToSameNoteTerms() {
        XCTAssertEqual(
            Vocabulary.unifyWithinNote("Ask Mayank if my Yank can check Mayan's notes."),
            "Ask Mayank if Mayank can check Mayank's notes.")
        XCTAssertEqual(
            Vocabulary.unifyWithinNote("Compare Gemini against Gemni on the benchmark."),
            "Compare Gemini against Gemini on the benchmark.")
        XCTAssertEqual(
            Vocabulary.unifyWithinNote("We use OpenRouter because open router has lower latency."),
            "We use OpenRouter because OpenRouter has lower latency.")
        // Everyday English words, distinct names, and email addresses must NEVER be corrupted.
        for safe in [
            "Check the locks and the logs on the server today.",
            "Ask Apple whether we can apply for the program.",
            "Ask Stripe to strip the metadata first.",
            "After writing Rust all day I took a rest.",
            "Claude works great with the cloud storage bucket.",
            "Notion is rolling out nation wide next month.",
            "I used Codex to compare two codecs.",
            "Invite Brian and Bryan to the call.",
            "Tell Christina and Christine to review both.",
            "Tell Johnathan and Jonathan to review both. Jonathan has the file.",
            "Tell Brian to email bryan@example.com about the trip.",
        ] {
            XCTAssertEqual(Vocabulary.unifyWithinNote(safe), safe, safe)
        }
    }

    func testNearHomophoneDistractorsNeverCorruptEverydayWords() {
        let distractors = ["Stuart", "Linux", "Andrew", "Seedream", "better auth", "Typecheck", "orgThreads", "OrgChatInput"]
        let screen = ScreenVocabulary(texts: distractors, always: ["Seedream", "better auth"])
        for said in [
            "Start the server and check the start button.",
            "Open the links in the sidebar.",
            "Stream the audio to the model.",
            "Check the battery, it is low.",
            "Commit and re-release the package.",
            "Run type check on the repo.",
            "List the org threads now.",
            "Update the Org Chat input styling.",
        ] {
            XCTAssertEqual(Dictation.text(from: said, format: false, screen: screen), said, said)
        }
        // Explicit user-vocabulary single-capital brands ("Datadog", "Cloudflare") must still snap.
        let userBrands = ScreenVocabulary(texts: [], always: ["Datadog", "Cloudflare", "Dropbox", "Windsurf"])
        XCTAssertEqual(Dictation.text(from: "Check data dog and cloud flare logs.", format: false, screen: userBrands), "Check Datadog and Cloudflare logs.")
    }

    func testNearMissCheckIsFast() {
        let terms = (0..<100).map { "Term\($0)Name" }
        let transcript = String(repeating: "we should ship the new release to production tomorrow morning ", count: 10)
        // The app loads the English word list at startup; do the same before timing.
        Vocabulary.warmUp()
        // Best of three, so a busy machine cannot fail the test.
        let fastest = (0..<3).map { _ in
            let started = Date()
            _ = Vocabulary.nearMisses(in: transcript, terms: terms)
            return Date().timeIntervalSince(started)
        }.min()!
        // This is the worst case: 100 screen words and a 100-word dictation. The release app
        // takes ~15 ms; debug builds, which the tests use, take ~120 ms on an M4 Max and over
        // 250 ms on a busy machine. The bound catches a change in kind, not a slow machine.
        XCTAssertLessThan(fastest, 1.0)
    }

    func testSpokenDotFilenamesSnapToScreenFiles() {
        let screenTexts = [
            "Fixed MeetingModelsSetup to check nested coremldata.bin bundles recursively",
            "Updated package.json and MeetingModels.swift",
        ]
        let paths = Vocabulary.filePaths(in: screenTexts)
        XCTAssertTrue(paths.contains("coremldata.bin"))
        XCTAssertTrue(paths.contains("package.json"))
        XCTAssertTrue(paths.contains("MeetingModels.swift"))

        XCTAssertEqual(
            Vocabulary.snapPaths("Fixed MeetingModelsSetup to check nested core ml data dot bin.", to: paths),
            "Fixed MeetingModelsSetup to check nested coremldata.bin."
        )
        XCTAssertEqual(
            Vocabulary.snapPaths("check nested core ML data dot bit.", to: paths),
            "check nested coremldata.bin."
        )
        XCTAssertEqual(
            Vocabulary.snapPaths("Open package dot json and meeting models dot swift.", to: paths),
            "Open package.json and MeetingModels.swift."
        )
        // Ordinary prose containing "dot" must never be corrupted.
        let prose = "Connect the red dot bit by bit."
        XCTAssertEqual(Vocabulary.snapPaths(prose, to: paths), prose)
    }

    // MARK: - Learned terms

    func testLearnedClassAAliasesAreExactAndFast() {
        let aliases = ["ania": "Anya", "super base": "Supabase"]
        XCTAssertEqual(Vocabulary.nearMisses(in: "Tell Ania hi", terms: [], aliases: aliases), ["Anya"])
        XCTAssertEqual(Vocabulary.nearMisses(in: "Push the super base migration", terms: [], aliases: aliases), ["Supabase"])
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "Ania", with: "Anya", aliases: aliases))
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "ania,", with: "Anya", aliases: aliases))
    }

    func testLearnedClassBTriggerRunsTheAudioCheckForEverydayTerms() {
        // "prod" is an everyday word, so fuzzy matching alone never asks the audio about "broad".
        XCTAssertEqual(Vocabulary.nearMisses(in: "Deploy it to broad tonight", terms: ["prod"]), [])
        XCTAssertEqual(
            Vocabulary.nearMisses(in: "Deploy it to broad tonight", terms: ["prod"], classBTriggers: ["broad": ["prod"]]),
            ["prod"])
        XCTAssertEqual(
            Vocabulary.nearMisses(in: "A wide range", terms: ["prod"], classBTriggers: ["broad": ["prod"]]), [])
    }

    func testLearnedClassBTermsAreNeverBlindlyReplaced() {
        XCTAssertTrue(Vocabulary.acceptsReplacement(of: "cloud", with: "Claude"))
        XCTAssertFalse(Vocabulary.acceptsReplacement(of: "cloud", with: "Claude", blocked: ["claude"]))
        let applied = Vocabulary.apply([("cloud", "Claude")], to: "Upload to the cloud.", blocked: ["claude"])
        XCTAssertEqual(applied.text, "Upload to the cloud.")
        XCTAssertEqual(applied.count, 0)
    }

    func testLearnedVocabSpecsKeepClassBCanonicalOnly() {
        let entries = [
            LearnedEntry(heard: "Ania", intended: "Anya", kind: .term, status: .active, count: 1),
            LearnedEntry(heard: "super base", intended: "Supabase", kind: .spelling, status: .active, count: 1),
            LearnedEntry(heard: "cloud", intended: "Claude", kind: .termFromWord, status: .active, count: 2),
            LearnedEntry(heard: "broad", intended: "prod", kind: .confusion, status: .active, count: 3),
            LearnedEntry(heard: "Tanya", intended: "Tania", kind: .term, status: .pending, count: 0),
        ]
        let rules = LearnedRules(entries: entries)
        let specs = Dictionary(uniqueKeysWithValues: rules.vocabSpecs.map { ($0.text, $0) })
        XCTAssertEqual(specs["Anya"]?.aliases, ["Ania"])
        XCTAssertEqual(specs["Supabase"]?.aliases, ["super base"])
        XCTAssertEqual(specs["Claude"]?.aliases, [])
        XCTAssertEqual(specs["Claude"]?.contextOnly, true)
        // Everyday terms are still listened for when they are learned Class B targets.
        XCTAssertEqual(specs["prod"]?.aliases, [])
        XCTAssertEqual(specs["prod"]?.contextOnly, true)
        XCTAssertNil(specs["Tania"])
        // `.termFromWord` ("Claude") is included canonically in `alwaysTerms` (with NO alias!) so
        // non-everyday mishearings like "clawd" snap right away without hijacking everyday "cloud".
        XCTAssertEqual(rules.alwaysTerms, ["Anya", "Supabase", "Claude"])
        XCTAssertEqual(rules.exactAliases, ["ania": "Anya", "super base": "Supabase"])
        XCTAssertEqual(rules.classBTriggers["broad"], ["prod"])
        XCTAssertEqual(rules.classBTriggers["cloud"], ["Claude"])
    }

    // MARK: - Phonetic sound-alike & multi-candidate PhraseIndex

    func testPhoneticNormalizedMatchesConsonantEquivalents() {
        XCTAssertEqual(String(bytes: Vocabulary.phoneticNormalized("UIMAX"), encoding: .utf8), "uimaks")
        XCTAssertEqual(String(bytes: Vocabulary.phoneticNormalized("UIMocks"), encoding: .utf8), "uimoks")
        XCTAssertGreaterThanOrEqual(
            Vocabulary.similarity(Vocabulary.phoneticNormalized("UIMAX"), Vocabulary.phoneticNormalized("UIMocks")),
            0.83)
        XCTAssertEqual(
            Vocabulary.phoneticNormalized("Photoshop"),
            Vocabulary.phoneticNormalized("Fotoshop"))
        XCTAssertEqual(
            Vocabulary.phoneticNormalized("quick clocks"),
            Vocabulary.phoneticNormalized("kwik klox"))
        // Soft c before e/i/y and ch stay distinct from hard k.
        XCTAssertEqual(String(bytes: Vocabulary.phoneticNormalized("check"), encoding: .utf8), "chek")
        XCTAssertEqual(String(bytes: Vocabulary.phoneticNormalized("cell"), encoding: .utf8), "cel")
    }

    func testSoundAlikeSnapsUIMAXToUIMocksEvenWithEarlierDecoys() {
        // Exact production case: "a mix" appears earlier on screen and shares sound key AMKS with "UI Mocks".
        let texts = [
            "Here is a mix of notes, a mock layout, a max width, i make edits, i mix colors, a mac build.",
            "Fable 5.2 UI Mocks",
        ]
        let phrases = Vocabulary.phraseIndex(from: texts)
        XCTAssertTrue(phrases.contains(phrase: "UI Mocks"))
        XCTAssertEqual(
            Vocabulary.soundAlike("The UIMAX thing may take time", phrases: phrases),
            "The UI Mocks thing may take time")
        XCTAssertEqual(
            Vocabulary.soundAlike("The uimax thing may take time", phrases: phrases),
            "The UI Mocks thing may take time")
        // Speaking the decoy phrase literally must NEVER be rewritten to "UI Mocks".
        XCTAssertEqual(
            Vocabulary.soundAlike("It is a mix of styles.", phrases: phrases),
            "It is a mix of styles.")

        // Full dictation pipeline with ScreenVocabulary.
        let screen = ScreenVocabulary(texts: texts, always: [])
        XCTAssertEqual(
            Dictation.text(from: "The UIMAX thing may take time", format: false, screen: screen),
            "The UI Mocks thing may take time")
    }

    func testPhoneticSoundAlikePreservesFalsePositiveGuards() {
        // Without "UI Mocks" on screen, an unrelated decoy ("a mix") sharing AMKS must NOT hijack "UIMAX".
        let decoyOnly = Vocabulary.phraseIndex(from: ["Here is a mix of styles."])
        XCTAssertEqual(
            Vocabulary.soundAlike("The UIMAX thing may take time", phrases: decoyOnly),
            "The UIMAX thing may take time")

        // Existing guards must all stay intact.
        let screen = Vocabulary.phraseIndex(from: [
            "IDENTITY ENABLED Exit iMessage Andrew Claude Sonnet better auth subconsciousThreadId Stuart Linux Seedream",
        ])
        for safe in [
            "I don't know.",
            "Yes, enable the option.",
            "He has access to it.",
            "Send a message.",
            "Commit and re-release the package.",
            "The clawd does not load.",
            "Check the battery, it is low.",
            "Read the subconscious thread carefully.",
            "Start the links stream now.",
        ] {
            XCTAssertEqual(Vocabulary.soundAlike(safe, phrases: screen), safe, safe)
        }
    }
}
