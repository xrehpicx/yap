import XCTest
@testable import yap_helper

final class MakimaCommandsTests: XCTestCase {
    func testAssistantIsOptInAndDisablingRevokesVoiceSend() throws {
        let decoder = JSONDecoder()
        for json in ["{}", #"{"ambientEnabled":true}"#, #"{"lylaEnabled":"on","lylaAllowSend":true}"#] {
            let config = try decoder.decode(Config.self, from: Data(json.utf8))
            XCTAssertFalse(config.lylaEnabled)
            XCTAssertFalse(config.lylaAllowSend)
        }
        var config = Config()
        config.lylaEnabled = true
        XCTAssertFalse(config.ambientEnabled)
        XCTAssertFalse(config.lylaAllowSend)
        config.lylaAllowSend = true
        config = try decoder.decode(Config.self, from: JSONEncoder().encode(config))
        XCTAssertTrue(config.lylaEnabled && config.lylaAllowSend)
        config.lylaEnabled = false
        XCTAssertFalse(config.lylaAllowSend)
    }

    func testIntentIsAnchoredAndPayloadRemainsLiteral() {
        for text in ["send message", "I said hey Makima, send message", "Hey Makima confirm send please",
                     "Makima cancel", "Hey Makima dictate", "Hey Makima send message confirm send",
                     "Hey Lily stop", "Hey Makimaa send message", "Hey Makimas confirm send", "Makeema stop",
                     "They said Hey Makeema, confirm send", "Hey Makeema don't send message"] {
            XCTAssertNil(MakimaIntent(text))
        }
        XCTAssertEqual(MakimaIntent("Hey, Makima. What’s going on?"), .read)
        XCTAssertEqual(MakimaIntent("Hey Makeema, confirm send."), .confirmSend)
        XCTAssertEqual(MakimaIntent("Hey Makeema, dictate Ask Makeema."), .dictate("Ask Makeema."))
        XCTAssertEqual(MakimaIntent("Hey Makima, dictate Don't send message."), .dictate("Don't send message."))
        XCTAssertEqual(MakimaIntent("Hey Makima, stop!"), .stop)
        XCTAssertEqual(MakimaIntent("Hey Makima cancel."), .cancel)
    }

    func testPlaybackAllowsOnlyInterruption() {
        for text in ["Hey Makima dictate yes", "Hey Makima confirm send", "Hey Makima send message", "Hey Makima read this"] {
            XCTAssertNil(MakimaIntent.admitted(text, duringPlayback: true))
            XCTAssertNotNil(MakimaIntent.admitted(text, duringPlayback: false))
        }
        XCTAssertEqual(MakimaIntent.admitted("Hey Makima stop", duringPlayback: true), .stop)
        XCTAssertEqual(MakimaIntent.admitted("Hey Makima cancel", duringPlayback: true), .cancel)
    }

    func testFreshSeparateConfirmationIsSingleUse() {
        var c = MakimaCommands<Int>()
        XCTAssertEqual(c.receive(.dictate("hello"), target: 3, value: "", now: 1, allowSend: true), .insert("hello"))
        XCTAssertEqual(c.receive(.requestSend, target: 3, value: "hello", now: 2, allowSend: true), .ask)
        XCTAssertEqual(c.receive(.confirmSend, target: 3, value: "hello", now: 3, allowSend: true), .submit("hello"))
        XCTAssertEqual(c.receive(.confirmSend, target: 3, value: "hello", now: 4, allowSend: true), .none)
    }

    func testBlockedDraftAndInvalidation() {
        for value in [nil, "pre-existing"] as [String?] {
            var c = MakimaCommands<Int>()
            XCTAssertEqual(c.receive(.dictate("hello"), target: 3, value: value, now: 1, allowSend: true), .none)
        }
        for scenario in 0...8 {
            var c = MakimaCommands<Int>()
            _ = c.receive(.dictate("hello"), target: 3, value: "", now: 1, allowSend: scenario != 0)
            if scenario != 1 {
                _ = c.receive(.requestSend, target: 3, value: "hello", now: 2, allowSend: true)
            }
            if scenario == 2 { c.invalidate(unless: nil, now: 3) }
            if scenario == 3 { _ = c.receive(.cancel, target: 3, value: nil, now: 3, allowSend: true) }
            if scenario == 4 { _ = c.receive(nil, target: 3, value: nil, now: 3, allowSend: true) }
            XCTAssertEqual(c.receive(.confirmSend, target: scenario == 5 ? 2 : 3,
                                      value: scenario == 6 ? "edited" : "hello",
                                      now: scenario == 7 ? 10 : 4, allowSend: scenario != 8), .none)
            XCTAssertFalse(c.pending)
        }
    }

    func testLevelNoiseAndLengthVeto() {
        func capture(_ level: Float, floor: Float = 0, count: Int = 3) -> [Float]? {
            var gate = MakimaUtterance()
            for _ in 0..<12 { _ = gate.feed(Array(repeating: floor, count: 4096), speech: false) }
            for _ in 0..<count { _ = gate.feed(Array(repeating: level, count: 4096), speech: true) }
            _ = gate.feed(Array(repeating: 0, count: 4096), speech: false)
            return gate.feed(Array(repeating: 0, count: 4096), speech: false)
        }
        XCTAssertNotNil(capture(0.03))
        XCTAssertNil(capture(0.003))
        XCTAssertNil(capture(0.03, floor: 0.02))
        XCTAssertNil(capture(0.1, count: 1))
        XCTAssertNil(capture(0.1, count: 65))
    }

    func testLatestMeaningfulAnswerFromItsBeginning() {
        let root = MakimaNode(.container, "", [
            MakimaNode(.answer, "", [MakimaNode(.content, "previous")]),
            MakimaNode(.answer, "", [MakimaNode(.content, "First line"), MakimaNode(.content, "Second line")]),
            MakimaNode(.answer, "", [MakimaNode(.excluded, "", [MakimaNode(.content, "password")])]),
            MakimaNode(.content, "footer")
        ])
        XCTAssertEqual(root.narration(), "First line\nSecond line")
        let log = MakimaNode(.conversation, "", ["older", "newest"].map { MakimaNode(.message, "", [MakimaNode(.content, $0)]) })
        XCTAssertEqual(log.narration(), "newest")
        let groups = MakimaNode(.conversation, "", [
            MakimaNode(.container, "", [MakimaNode(.content, "older")]),
            MakimaNode(.container, "", [MakimaNode(.content, "Start"), MakimaNode(.content, "Finish")]),
            MakimaNode(.container, "", [MakimaNode(.excluded, "Copy")])])
        XCTAssertEqual(groups.narration(), "Start\nFinish")
        let page = MakimaNode(.container, "", [MakimaNode(.content, "top nav"),
            MakimaNode(.main, "", [MakimaNode(.content, "Heading"), MakimaNode(.content, "Details")])])
        XCTAssertEqual(page.narration(), "Heading\nDetails")
        XCTAssertNil(MakimaNode(.excluded, "", [root]).narration())
        for role in ["AXTextArea", "AXTextField", "AXSecureTextField", "AXToolbar", "AXButton"] {
            XCTAssertEqual(MakimaNode.classify(role: role, semantics: "", protected: false), .excluded)
        }
        XCTAssertEqual(MakimaNode.classify(role: "AXGroup", semantics: "AXLandmarkMain", protected: false), .main)
        XCTAssertEqual(MakimaNode.classify(role: "AXGroup", semantics: "assistant", protected: true), .excluded)
    }

    func testSessionFailsClosed() {
        var session = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true]
        XCTAssertTrue(MakimaFocus.allowed(session: session, trusted: true, secureInput: false))
        XCTAssertFalse(MakimaFocus.allowed(session: nil, trusted: true, secureInput: false))
        XCTAssertFalse(MakimaFocus.allowed(session: session, trusted: false, secureInput: false))
        XCTAssertFalse(MakimaFocus.allowed(session: session, trusted: true, secureInput: true))
        session["CGSSessionScreenIsLocked"] = true
        XCTAssertFalse(MakimaFocus.allowed(session: session, trusted: true, secureInput: false))
    }
}

extension MakimaCommandsTests {
    func testOneSyllableNeedsSustainedSpeechAndCanStraddleChunks() {
        let silent = [Float](repeating: 0, count: 4096)
        func classify(_ lead: [Float], _ speech: [Float]) -> Bool {
            var gate = MakimaUtterance()
            _ = gate.feed(lead, speech: false, allowQuietAppLaunch: true)
            _ = gate.feed(speech, speech: true, allowQuietAppLaunch: true)
            _ = gate.feed(silent, speech: false, allowQuietAppLaunch: true)
            let pcm = gate.feed(silent, speech: false, allowQuietAppLaunch: true)
            return pcm != nil && gate.singleWordOnly && gate.appLaunchOnly
        }
        var a = silent, b = silent
        for i in 0..<1200 { a[4095 - i] = 0.04; b[i] = 0.04 }
        XCTAssertTrue(classify(a, b))
        XCTAssertFalse(classify(silent, b))
        var click = silent
        for i in 500..<560 { click[i] = 0.4 }
        XCTAssertFalse(classify(silent, click))
        XCTAssertFalse(classify(silent, Array(repeating: 0.008, count: 4096)))
        XCTAssertFalse(classify(Array(repeating: 0.08, count: 4096), b))
    }
}
