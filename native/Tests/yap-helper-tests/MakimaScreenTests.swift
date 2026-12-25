import Foundation
import XCTest
@testable import yap_helper

final class MakimaScreenTests: XCTestCase {
    private let window = CGRect(x: 0, y: 0, width: 900, height: 600)

    func testBundleExclusionsIncludeHelpersAndRespectIdentifierBoundaries() {
        let blocked = [" com.example.Chat ", ""]
        for id in ["", "com.example.chat", "com.example.Chat.Helper", "com.apple.loginwindow",
                   "com.apple.loginwindow.agent"] {
            XCTAssertFalse(MakimaFocus.eligible(bundle: id, excluded: blocked), id)
        }
        XCTAssertTrue(MakimaFocus.eligible(bundle: "com.example.Chatty", excluded: blocked))
    }

    func testControlMetadataRejectsPrivateOrAmbiguousTargets() {
        let send = MakimaControl(role: "AXButton", enabled: true, labels: [" Send ", "Send message"])
        func select(_ items: [MakimaControl?], title: String? = "A conversation") -> Int? {
            MakimaControl.sendButton(title: title, field: -1, siblings: [-1] + Array(items.indices)) {
                items[$0]
            }
        }
        let attach = MakimaControl(role: "AXButton", enabled: true, labels: ["Attach"])
        XCTAssertEqual(select([attach, send]), 1)
        XCTAssertNil(select([send], title: nil))
        XCTAssertNil(select([send], title: "  "))
        XCTAssertNil(select([send, send]))
        XCTAssertNil(select([nil, send]))
        XCTAssertNil(select([attach]))
        XCTAssertNil(select([MakimaControl(role: "AXButton", enabled: true, labels: ["Send", "Delete"])]))
        XCTAssertNil(select([MakimaControl(role: "AXButton", labels: ["Send"])]))
        for unsafe in [MakimaControl(role: "AXTextField", subrole: "AXSecureTextField"),
                       MakimaControl(role: "AXGroup", subrole: "password"),
                       MakimaControl(role: "AXTextArea", hidden: true),
                       MakimaControl(role: "AXGroup", protected: true)] {
            XCTAssertFalse(unsafe.safe)
            XCTAssertNil(select([unsafe, send]))
        }
        for other in [MakimaControl(role: "AXTextArea"), MakimaControl(role: "AXButton"),
                      MakimaControl(role: "AXComboBox"), MakimaControl(role: "AXGroup", editable: true)] {
            XCTAssertNil(select([other, send]))
        }
        for siblings in [[1], [0, 0, 1], Array(0...16)] {
            XCTAssertNil(MakimaControl.sendButton(title: "Chat", field: 0, siblings: siblings) { _ in
                XCTFail("invalid composer must not be inspected")
                return send
            })
        }
    }

    func testWrappedRowsPreferNewestMeaningfulReplyFromBeginning() {
        let reply = MakimaNode(.message, "", [
            MakimaNode(.content, "First line"), MakimaNode(.container, "", [
                MakimaNode(.content, "Next paragraph"), MakimaNode(.excluded, "Copy")])])
        let log = MakimaNode(.conversation, "", [MakimaNode(.container, "", [
            MakimaNode(.message, "", [MakimaNode(.content, "Older message")]),
            reply, MakimaNode(.message, "", [MakimaNode(.content, "…")])])])
        let pane = MakimaNode(.container, "", [
            MakimaNode(.answer, "", [MakimaNode(.content, "Unrelated answer")]), log])
        XCTAssertEqual(pane.narration(), "First line\nNext paragraph")
    }

    func testWrappedUnlabelledGroupsStartAtTheLatestReply() {
        let earlier = MakimaNode(.container, "", [MakimaNode(.content, "Earlier reply")])
        let reply = MakimaNode(.container, "", [MakimaNode(.content, "First line"),
            MakimaNode(.container, "", [MakimaNode(.content, "Last paragraph")])])
        let wrapper = MakimaNode(.container, "", [earlier, reply, MakimaNode(.excluded, "Copy")])
        let nested = MakimaNode(.container, "", [wrapper, MakimaNode(.container, "", [MakimaNode(.content, "…")])])
        XCTAssertEqual(MakimaNode(.conversation, "", [nested]).narration(), "First line\nLast paragraph")
        XCTAssertEqual(MakimaNode(.conversation, "", [reply]).narration(), "First line\nLast paragraph")
        XCTAssertEqual(MakimaNode(.main, "", [nested]).narration(), "Earlier reply\nFirst line\nLast paragraph")
    }

    func testFocusChoosesConversationEvenWhenEditorIsExcluded() {
        let panes = ["one", "two"].map { label in
            MakimaNode(.main, "", [
                MakimaNode(.conversation, "", [MakimaNode(.answer, "", [MakimaNode(.content, label)])]),
                MakimaNode(.excluded, "draft", focused: label == "one")])
        }
        XCTAssertEqual(MakimaNode(.container, "", panes).narration(), "one")
        XCTAssertEqual(MakimaNode(.container, "", panes.reversed()).narration(), "one")
        let visible = MakimaNode(.main, "", [MakimaNode(.content, "Heading", focused: true),
                                           MakimaNode(.content, "Visible paragraph")])
        XCTAssertEqual(MakimaNode(.container, "", [visible] + panes.suffix(1)).narration(),
                       "Heading\nVisible paragraph")
    }

    func testTraversalDropsPrivateAndOffscreenSubtreesBeforeFetchingValues() {
        let visible = CGRect(x: 10, y: 10, width: 30, height: 30)
        let below = CGRect(x: 10, y: 400, width: 30, height: 30)
        let tree: [Int: MakimaElement<Int>] = [
            0: .init(role: "AXWindow", children: [1]),
            1: .init(role: "AXScrollArea", frame: CGRect(x: 0, y: 0, width: 70, height: 70),
                     children: Array(2...13)),
            2: .init(role: "AXStaticText", hidden: true, frame: visible),
            3: .init(role: "AXStaticText", protected: true, frame: visible),
            4: .init(role: "AXStaticText", editable: true, frame: visible),
            5: .init(role: "AXStaticText", frame: below),
            6: .init(role: "AXGroup", semantics: "AXApplicationStatus", children: [100]),
            7: .init(role: "AXTextField", children: [100]),
            8: .init(role: "AXGroup", semantics: "outgoing message", children: [100]),
            9: .init(role: "AXGroup", semantics: "AXLandmarkNavigation", children: [100]),
            10: .init(role: "AXProgressIndicator", children: [100]),
            11: .init(role: "AXHeading", frame: visible),
            12: .init(role: "AXStaticText", frame: visible),
            13: .init(role: "AXCell", frame: visible, children: [14]),
            14: .init(role: "AXSecureTextField", frame: visible)
        ]
        var reads = [Int]()
        let result = MakimaReader.read(window: 0, bounds: window, describe: {
            XCTAssertNotEqual($0, 100)
            return tree[$0]
        }, value: {
            reads.append($0)
            return $0 == 11 ? "Heading" : "The first paragraph."
        }, allowed: { true })
        XCTAssertEqual(reads, [11, 12])
        XCTAssertEqual(result, "Heading\nThe first paragraph.")
    }

    func testPartialScansNeverReturnStaleContent() {
        for failure in ["timeout", "locked", "missing", "depth", "nodes", "text"] {
            var now = 0.0, unlocked = true
            let result = MakimaReader.read(window: 0, bounds: window, describe: { index -> MakimaElement<Int>? in
                if index == 0 { return .init(role: "AXWindow", children: [1, 2]) }
                if index == 1 { return .init(role: "AXStaticText", frame: self.window) }
                switch failure {
                case "timeout": now = 0.81
                case "locked": unlocked = false
                case "missing": return nil
                case "depth": return .init(role: "AXGroup", children: [index + 1])
                case "nodes": if index == 2 { return .init(role: "AXGroup", children: Array(3...1100)) }
                default: break
                }
                return .init(role: "AXStaticText", frame: self.window)
            }, value: { index in
                index == 1 ? "Stale" : String(repeating: "a", count: failure == "text" ? 32000 : 1)
            }, allowed: { unlocked }, now: { now })
            XCTAssertNil(result, failure)
        }
    }

    func testBoundedPrefixPreservesBeginningAndLiteralSpokenContent() {
        let raw = "[urgent] v0.2.3 /tmp/example.swift\n" + String(repeating: "文", count: 7000)
        XCTAssertEqual(MakimaNode(.content, raw).narration(), String(raw.prefix(6000)))
    }
}
