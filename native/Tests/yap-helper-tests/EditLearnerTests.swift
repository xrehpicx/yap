import XCTest

@testable import yap_helper

final class EditLearnerTests: XCTestCase {
    func testExtractsPhoneticNameAndProductCorrections() {
        let c1 = EditDiff.extractCorrections(
            original: "Tell Ania to check the deploy.",
            edited: "Tell Anya to check the deploy.")
        XCTAssertEqual(c1.count, 1)
        XCTAssertEqual(c1[0].wrong, "Ania")
        XCTAssertEqual(c1[0].right, "Anya")
        XCTAssertTrue(c1[0].isUnusualTerm)

        let c2 = EditDiff.extractCorrections(
            original: "I told you your IMEI should approve it.",
            edited: "I told you your IMAI should approve it.")
        XCTAssertEqual(c2.count, 1)
        XCTAssertEqual(c2[0].wrong, "IMEI")
        XCTAssertEqual(c2[0].right, "IMAI")
        XCTAssertTrue(c2[0].isUnusualTerm)

        let c3 = EditDiff.extractCorrections(
            original: "Push the super base migration.",
            edited: "Push the Supabase migration.")
        XCTAssertEqual(c3.count, 1)
        XCTAssertEqual(c3[0].wrong, "super base")
        XCTAssertEqual(c3[0].right, "Supabase")
        XCTAssertTrue(c3[0].isUnusualTerm)
    }

    func testRejectsMeaningChangesAndStopWords() {
        // User changed their mind ("five" -> "six"): not a phonetic/spelling mishearing.
        XCTAssertTrue(
            EditDiff.extractCorrections(
                original: "Let's meet at five tomorrow.",
                edited: "Let's meet at six tomorrow."
            ).isEmpty)

        // Stop-words must never be hijacked.
        XCTAssertTrue(
            EditDiff.extractCorrections(
                original: "Send the report to Sam.",
                edited: "Send a report to Sam."
            ).isEmpty)

        // Whole-sentence rewrite (>65% changed) is ignored.
        XCTAssertTrue(
            EditDiff.extractCorrections(
                original: "Deploy the app now.",
                edited: "Actually wait until Monday morning."
            ).isEmpty)

        // Meaning-reversing antonyms must never be learned.
        XCTAssertTrue(
            EditDiff.extractCorrections(
                original: "Enable password resets.",
                edited: "Disable password resets."
            ).isEmpty)

        // Replacing an everyday word ("cloud") with a proper noun ("Claude") must NOT promote on 1 sighting.
        let cloudToClaude = EditDiff.extractCorrections(
            original: "Ask cloud about it.",
            edited: "Ask Claude about it.")
        XCTAssertTrue(cloudToClaude.allSatisfy { !$0.isUnusualTerm })
    }

    func testEverydayWordRequiresTwoSightingsWhileUnusualTermLearnsImmediately() {
        var store = LearnedStore()

        let unusual = LearnedCorrection(wrong: "Ania", right: "Anya", isUnusualTerm: true)
        XCTAssertTrue(store.record(unusual))

        let everyday = LearnedCorrection(wrong: "broad", right: "prod", isUnusualTerm: false)
        XCTAssertFalse(store.record(everyday))
        XCTAssertTrue(store.record(everyday))
    }

    func testExtractsEditedSpanWithPrefixAndSuffixAnchors() {
        let span = EditDiff.extractEditedSpan(
            pasted: "Check Ania logs",
            prefix: "Hey team, ",
            suffix: " when you get a chance.",
            from: "Hey team, Check Anya logs when you get a chance.")
        XCTAssertEqual(span, "Check Anya logs")
    }

    func testExtractsCorrectionEvenWhenUserAppendsMoreTextAfterFixing() {
        let corrections = EditDiff.extractCorrections(
            original: "Tell Ania to check the deploy",
            edited: "Tell Anya to check the deploy before five pm today")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "Ania")
        XCTAssertEqual(corrections[0].right, "Anya")
    }

    func testSingleWordCorrectionWorks() {
        let corrections = EditDiff.extractCorrections(original: "super base", edited: "Supabase")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "super base")
        XCTAssertEqual(corrections[0].right, "Supabase")
    }

    func testStopWordFixLearnsSafeContextualPhraseAndVocabTerm() {
        let corrections = EditDiff.extractCorrections(
            original: "Finish #12549 round or picker.",
            edited: "Finish #12549 round org picker.")
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "round or picker")
        XCTAssertEqual(corrections[0].right, "round org picker")
        XCTAssertEqual(corrections[0].vocabularyTerm, "org")
        XCTAssertTrue(corrections[0].addToReplacements)
    }

    func testExtractEditedSpanNormalizesChromiumNonBreakingSpaces() {
        let span = EditDiff.extractEditedSpan(
            pasted: "Check Ania logs",
            prefix: "Hey team, ",
            suffix: "",
            from: "Hey\u{00A0}team,\u{00A0}Check\u{00A0}Anya\u{00A0}logs")
        XCTAssertEqual(span, "Check Anya logs")
    }

    func testBoundedDiffHandlesLargeDocumentWithoutQuadraticBlowup() {
        let head = String(repeating: "alpha beta gamma delta epsilon ", count: 150)
        let tail = String(repeating: "zeta eta theta iota kappa ", count: 150)
        let corrections = EditDiff.extractCorrections(
            original: head + "Check Ania logs " + tail,
            edited: head + "Check Anya logs " + tail)
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(corrections[0].wrong, "Ania")
        XCTAssertEqual(corrections[0].right, "Anya")
    }
}
