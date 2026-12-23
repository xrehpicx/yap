import XCTest
@testable import YapCore

/// A dictation goes into a field that is known to be an ordinary one, and into no other.
final class YapFieldSensitivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let document = UUID()

    private func anchor(_ sensitivity: YapFieldSensitivity?, _ id: UUID? = nil) -> YapDocumentAnchor {
        YapDocumentAnchor(
            documentID: id ?? document, contextBeforeInput: "Long enough to be told apart",
            traits: YapTextTraitsFingerprint(
                keyboardType: 0, returnKeyType: 0, autocapitalizationType: 2, sensitivity: sensitivity
            ), at: now
        )
    }

    func testWhatIsRestrictedAndWhatNobodyKnows() {
        func sensitivity(
            _ traits: YapTextFieldTraits = YapTextFieldTraits(), _ contentType: String? = nil, saysAll: Bool = true
        ) -> YapFieldSensitivity {
            YapFieldSensitivity(traits: traits, contentType: contentType, saysAll: saysAll)
        }
        XCTAssertEqual(sensitivity(), .ordinary)
        XCTAssertEqual(sensitivity(YapTextFieldTraits(keyboardKind: .emailAddress), "email"), .ordinary)
        XCTAssertEqual(sensitivity(YapTextFieldTraits(keyboardKind: .url)), .ordinary)
        XCTAssertEqual(sensitivity(saysAll: false), .unknown)
        for contentType in ["one-time-code", "password", "new-password", "username", "cc-number", "cc-csc", "cellular-eid"] {
            XCTAssertEqual(sensitivity(YapTextFieldTraits(), contentType), .restricted, contentType)
            XCTAssertEqual(sensitivity(YapTextFieldTraits(), contentType, saysAll: false), .restricted, contentType)
        }
        XCTAssertEqual(sensitivity(YapTextFieldTraits(isSecureTextEntry: true)), .restricted)
        XCTAssertEqual(sensitivity(YapTextFieldTraits(isSecureTextEntry: true), saysAll: false), .restricted)
        XCTAssertEqual(sensitivity(YapTextFieldTraits(isCodeOrIdentifierField: true)), .restricted)
        XCTAssertEqual(sensitivity(YapTextFieldTraits(keyboardKind: .numberPad)), .restricted)
    }

    func testNothingIsPlacedWhereItMayNotGo() {
        func decide(asked: YapDocumentAnchor?, here: YapDocumentAnchor) -> YapPendingDeliveryDecision {
            YapPendingDeliveryLogic.decide(
                anchor: asked, current: here, completedAt: now, wake: YapWakeReturn(wokeAt: now, appearances: 1), now: now
            )
        }
        XCTAssertEqual(decide(asked: anchor(.ordinary), here: anchor(.ordinary)), .insert)
        // Asked for by an older build, or in a field that did not say: that is no "ordinary".
        for asked in [anchor(nil), anchor(.unknown), YapDocumentAnchor(documentID: document, contextBeforeInput: "Long enough to be told apart", at: now)] {
            let decision = decide(asked: asked, here: anchor(.ordinary))
            XCTAssertEqual(decision, .askFirst(.restrictedField))
            XCTAssertFalse(decision.insertsWithoutAsking)
        }
        XCTAssertFalse(decide(asked: nil, here: anchor(.ordinary)).insertsWithoutAsking)
        for sensitivity in [YapFieldSensitivity.restricted, .unknown, nil] {
            // The very same document, with the same text, and on the way back from waking Yap.
            XCTAssertEqual(decide(asked: anchor(.ordinary), here: anchor(sensitivity)), .askFirst(.restrictedField))
            XCTAssertEqual(decide(asked: anchor(sensitivity), here: anchor(sensitivity)), .askFirst(.restrictedField))
            XCTAssertEqual(decide(asked: nil, here: anchor(sensitivity)), .askFirst(.restrictedField))
        }
        // Shown again after it was hidden: it was asked for in a password all the same.
        XCTAssertEqual(decide(asked: anchor(.restricted), here: anchor(.ordinary)), .askFirst(.restrictedField))
        let bare = YapDocumentAnchor(documentID: document, contextBeforeInput: "", at: now)
        XCTAssertEqual(decide(asked: bare, here: bare), .askFirst(.restrictedField), "it says nothing of the field")
    }

    func testWhatIsAnotherField() {
        let here = anchor(.ordinary)
        XCTAssertFalse(here.isAnotherField(than: anchor(.ordinary)))
        XCTAssertTrue(here.isAnotherField(than: anchor(.ordinary, UUID())), "the same words in another chat")
        XCTAssertTrue(here.isAnotherField(than: anchor(.restricted)), "one document for a page with two fields")
        var typedOn = here
        typedOn.contextHash = "other"
        XCTAssertFalse(here.isAnotherField(than: typedOn), "typing is not going elsewhere")
        var unsaid = here
        unsaid.documentID = nil
        unsaid.traits = nil
        XCTAssertFalse(here.isAnotherField(than: unsaid))
    }

    func testTheActionButtonHasNoKeyboardThere() {
        let delivery = YapKeyboardDirectDelivery(
            id: UUID(), text: "On my way", createdAt: now, documentID: document.uuidString
        )
        for sensitivity in [YapFieldSensitivity.ordinary, .restricted, .unknown, nil] {
            let isOrdinary = sensitivity == .ordinary, here = anchor(sensitivity)
            XCTAssertEqual(
                YapKeyboardDirectInsert.accept(delivery, current: here, isOnScreen: true, handled: nil, now: now),
                isOrdinary ? .insert : .ignore
            )
            let presence = YapActiveKeyboardPresence(isVisible: true, updatedAt: now, anchor: here)
            XCTAssertEqual(
                YapKeyboardDirectInsert.route(presence: presence, now: now),
                isOrdinary ? .keyboard(documentID: document.uuidString) : .standard
            )
        }
    }

    func testTheAnchorIsReadWithAndWithoutIt() throws {
        for sensitivity in [YapFieldSensitivity.ordinary, .restricted, nil] {
            let saved = try JSONEncoder().encode(anchor(sensitivity))
            XCTAssertEqual(try JSONDecoder().decode(YapDocumentAnchor.self, from: saved), anchor(sensitivity))
        }
        XCTAssertFalse(anchor(.ordinary).hasSameTraits(as: anchor(.restricted)))
        let old = #"{"keyboardType":0,"returnKeyType":4,"autocapitalizationType":2}"#
        XCTAssertNil(try JSONDecoder().decode(YapTextTraitsFingerprint.self, from: Data(old.utf8)).sensitivity)
    }
}
