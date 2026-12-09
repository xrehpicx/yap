import Combine
import Foundation
import XCTest

@testable import yap_helper

final class MeetingVocabularyTests: XCTestCase {
    func testSnapsUserVocabularyAndEnrolledSpeakersWithoutHijackingEverydayWords() {
        let ctx = MeetingVocabularyContext(
            userVocabulary: ["FluidAudio", "Supabase", "Kubernetes"],
            replacements: ["k8s": "Kubernetes"],
            learnedRules: .empty,
            enrolledSpeakerNames: ["You", "Speaker 1", "Pooja Sharma", "Mayank"],
            ephemeralScreen: nil
        )

        let input = "We deployed fluid audio on superbase and k8s with puja's help, yes the cloud works."
        let out = MeetingVocabularyCorrector.correctText(input, context: ctx)

        XCTAssertTrue(out.contains("FluidAudio"), "Expected FluidAudio, got: \(out)")
        XCTAssertTrue(out.contains("Supabase"), "Expected Supabase, got: \(out)")
        XCTAssertTrue(out.contains("Kubernetes"), "Expected Kubernetes, got: \(out)")
        XCTAssertTrue(out.contains("Pooja's"), "Expected Pooja's with possessive preserved, got: \(out)")
        // Everyday English words must NEVER be rewritten by vocab/speaker names alone.
        XCTAssertTrue(out.contains("yes"), "Everyday 'yes' must stay untouched: \(out)")
        XCTAssertTrue(out.contains("cloud"), "Everyday 'cloud' must stay untouched: \(out)")
    }

    func testAppliesActiveLearnedRulesAndEphemeralScreenIdentifiersAndPaths() {
        var screen = EphemeralScreenTerms()
        screen.merge(texts: [
            "Working on ticket RE-727 in native/Tests/yap-helper-tests/FormatterTests.swift with OpenRouter."
        ])

        let entry = LearnedEntry(
            heard: "open router",
            intended: "OpenRouter",
            kind: .spelling,
            status: .active,
            count: 3
        )
        let ctx = MeetingVocabularyContext(
            learnedRules: LearnedRules(entries: [entry]),
            ephemeralScreen: screen
        )

        let input = "Check re 727 in formatter test.swift using open router."
        let out = MeetingVocabularyCorrector.correctText(input, context: ctx)

        XCTAssertTrue(out.contains("RE-727"), "Expected RE-727, got: \(out)")
        XCTAssertTrue(out.contains("FormatterTests.swift"), "Expected FormatterTests.swift, got: \(out)")
        XCTAssertTrue(out.contains("OpenRouter"), "Expected OpenRouter, got: \(out)")
    }

    func testReconcileWordsPreservesTimestampsAndMergesCollapsedSpans() {
        let words = [
            MeetingWord(text: "We", start: 0.0, end: 0.2, speakerId: "S1"),
            MeetingWord(text: "used", start: 0.2, end: 0.5, speakerId: "S1"),
            MeetingWord(text: "fluid", start: 0.5, end: 0.9, speakerId: "S1"),
            MeetingWord(text: "audio", start: 0.9, end: 1.4, speakerId: "S1"),
            MeetingWord(text: "with", start: 1.4, end: 1.6, speakerId: "S1"),
            MeetingWord(text: "puja", start: 1.6, end: 2.0, speakerId: "S1"),
        ]
        var seg = MeetingSegment(
            speakerId: "S1",
            start: 0.0,
            end: 2.0,
            text: "We used fluid audio with puja",
            words: words
        )
        let ctx = MeetingVocabularyContext(
            userVocabulary: ["FluidAudio"],
            enrolledSpeakerNames: ["Pooja"]
        )
        var segments = [seg]
        MeetingVocabularyCorrector.apply(to: &segments, context: ctx)
        seg = segments[0]

        XCTAssertEqual(seg.text, "We used FluidAudio with Pooja")
        XCTAssertEqual(seg.words.map(\.text), ["We", "used", "FluidAudio", "with", "Pooja"])
        // Unchanged words preserve exact timestamps
        XCTAssertEqual(seg.words[0].start, 0.0, accuracy: 0.001)
        XCTAssertEqual(seg.words[1].end, 0.5, accuracy: 0.001)
        // Collapsed 2-word span inherits [first.start, last.end]
        XCTAssertEqual(seg.words[2].start, 0.5, accuracy: 0.001)
        XCTAssertEqual(seg.words[2].end, 1.4, accuracy: 0.001)
        // 1-to-1 corrected word preserves its exact span
        XCTAssertEqual(seg.words[4].start, 1.6, accuracy: 0.001)
        XCTAssertEqual(seg.words[4].end, 2.0, accuracy: 0.001)
    }

    func testSpeakerNameEligibilityFiltersGenericLabels() {
        XCTAssertFalse(MeetingVocabularyContext.isEligibleSpeakerName("You"))
        XCTAssertFalse(MeetingVocabularyContext.isEligibleSpeakerName("Speaker 1"))
        XCTAssertFalse(MeetingVocabularyContext.isEligibleSpeakerName("Me"))
        XCTAssertFalse(MeetingVocabularyContext.isEligibleSpeakerName("Al"))
        XCTAssertTrue(MeetingVocabularyContext.isEligibleSpeakerName("Pooja"))
        XCTAssertTrue(MeetingVocabularyContext.isEligibleSpeakerName("Raj Patel"))
    }

    func testPlayheadClockIsolatesCurrentTimeFromPlayerObjectWillChange() {
        let player = MeetingAudioPlayer()
        var playerPublishes = 0
        var clockPublishes = 0
        let c1 = player.objectWillChange.sink { _ in playerPublishes += 1 }
        let c2 = player.clock.objectWillChange.sink { _ in clockPublishes += 1 }
        defer { _ = (c1, c2) }

        player.currentTime = 1.25
        player.currentTime = 2.50
        player.currentTime = 2.50 // duplicate value must not fire

        XCTAssertEqual(playerPublishes, 0, "30 Hz currentTime updates must NOT trigger MeetingAudioPlayer.objectWillChange")
        XCTAssertEqual(clockPublishes, 2, "PlayheadClock must publish on distinct currentTime updates")
        XCTAssertEqual(player.currentTime, 2.50, accuracy: 0.0001)
        XCTAssertEqual(player.clock.currentTime, 2.50, accuracy: 0.0001)
    }
}
