import Foundation
import XCTest

@testable import yap_helper

/// Talking about somebody is not calling them, wherever in the sentence the name is.
final class AmbientNameCalloutTests: XCTestCase {
    private func calls(_ text: String) -> Bool {
        AmbientNameCallout.hits(in: text, targets: AmbientNameCallout.targets(for: ["raj"])).contains(where: AmbientNameCallout.isCall)
    }

    func testANameThatIsTheObjectOfTheSentenceIsNotACall() {
        for text in [
            "I need Raj", "I need Raj.", "we want Raj", "We want Raj!", "she needs Raj", "they needed Raj", "nobody wanted Raj",
            "so I think we need Raj", "do we need Raj?", "I need Raj, please", "we want Raj to join", "I called Raj",
            "I'm calling Raj", "can you call Raj", "could you ask Raj?", "I asked Raj", "we told Raj", "just text Raj",
            "I texted Raj", "somebody ping Raj", "I pinged Raj", "you should email Raj", "I emailed Raj", "she messaged Raj",
            "did you see Raj?", "go get Raj", "can you pick up Raj", "I'm going with Raj", "this is for Raj",
            "what did you tell Raj", "it was about Raj", "I heard it from Raj", "I'm looking at Raj", "Priya hired Raj",
            "they promoted Raj", "is it Raj?", "that's Raj", "the best engineer is Raj",
        ] {
            XCTAssertFalse(calls(text), text)
        }
    }

    func testCallingSomebodyStillCounts() {
        for text in [
            "Hey Raj", "Raj, quick question", "Can you hear me, Raj?", "Raj?", "Raj!", "Raj", "hi Raj", "okay Raj", "Raj, I need you",
            "can you hear me Raj", "are you there Raj?", "I need you Raj", "I need your help, Raj", "come here Raj", "come on Raj",
            "wake up Raj", "we're ready Raj", "good job Raj", "what do you need Raj?", "what do you want Raj",
            "we want lunch, Raj", "I need Priya. Raj, can you find her?",
        ] {
            XCTAssertTrue(calls(text), text)
        }
    }

    func testAnObjectIsCountedAsAMention() {
        let awareness = AmbientRoomAwareness()
        let turn = MeetingSegment(id: "a", speakerId: "S1", start: 0, end: 2, text: "I need Raj")
        let doc = MeetingTranscriptDocument(
            id: "ep", title: "T", createdAt: "2026-12-23T10:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Speaker 1")], segments: [turn])
        XCTAssertTrue(awareness.nameCalls(in: doc, targetNames: ["Raj"]).isEmpty)
        XCTAssertEqual(awareness.nameCalloutCounters.rejectedThirdPerson, 1)
        XCTAssertEqual(awareness.nameCalloutCounters.literalHit, 0)
    }
}
