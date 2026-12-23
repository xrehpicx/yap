import XCTest
@testable import YapCore

final class YapDragAnimationTests: XCTestCase {
    // MARK: Which style

    func testUntilOneIsPickedTheThemeDecides() {
        let unset: YapDragAnimationStyle? = nil
        XCTAssertEqual(unset.effectiveStyle(isBlankGlass: true, isSensitiveField: false, reduceMotion: false), .frost)
        XCTAssertEqual(unset.effectiveStyle(isBlankGlass: false, isSensitiveField: false, reduceMotion: false), .spool)
        for style in YapDragAnimationStyle.allCases {
            for isBlank in [true, false] {
                XCTAssertEqual(
                    Optional(style).effectiveStyle(isBlankGlass: isBlank, isSensitiveField: false, reduceMotion: false), style
                )
            }
        }
        XCTAssertEqual(YapKeyboardThemeID.allCases.filter(\.isBlankGlass), [.glassBlank, .phantomGlass])
        XCTAssertEqual(YapDragAnimationStyle.allCases.map(\.title), ["Spool", "Rule", "Frost", "Beads"])
    }

    func testAPrivateFieldAndReduceMotionAlwaysGetTheRule() {
        for style in YapDragAnimationStyle.allCases.map(Optional.some) + [nil] {
            for isBlank in [true, false] {
                for (sensitive, still) in [(true, false), (false, true), (true, true)] {
                    XCTAssertEqual(
                        style.effectiveStyle(isBlankGlass: isBlank, isSensitiveField: sensitive, reduceMotion: still), .rule
                    )
                }
            }
        }
        XCTAssertFalse(YapDragAnimationStyle.rule.drawsText)
    }

    func testTheChoiceIsKept() throws {
        func decoded(_ json: String) throws -> YapKeyboardPreferences {
            try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(json.utf8))
        }
        XCTAssertNil(YapKeyboardPreferences.default.dragAnimationStyle)
        XCTAssertTrue(YapKeyboardPreferences.default.holdSpaceLens)
        for style in YapDragAnimationStyle.allCases.map(Optional.some) + [nil] {
            let saved = YapKeyboardPreferences(holdSpaceLens: false, dragAnimationStyle: style)
            let read = try JSONDecoder().decode(YapKeyboardPreferences.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(read, saved)
            let runtime = YapKeyboardRuntimeSettings(preferences: read)
            XCTAssertEqual(runtime.dragAnimationStyle, style)
            XCTAssertFalse(runtime.holdSpaceLens)
        }
        // From before Build 16, and from a build with a style this one does not have.
        XCTAssertNil(try decoded("{}").dragAnimationStyle)
        XCTAssertTrue(try decoded("{}").holdSpaceLens)
        XCTAssertNil(try decoded(#"{"dragAnimationStyle":"lava"}"#).dragAnimationStyle)
        XCTAssertNil(try decoded(#"{"dragAnimationStyle":4}"#).dragAnimationStyle)
        XCTAssertEqual(try decoded(#"{"dragAnimationStyle":"beads"}"#).dragAnimationStyle, .beads)
    }

    func testSettingsFindsBothInPlainWords() {
        for (words, id) in [
            ("drag animation", "keyboard.dragAnimation"), ("spool", "keyboard.dragAnimation"),
            ("hold space lens", "keyboard.holdSpaceLens"), ("magnifier", "keyboard.holdSpaceLens")
        ] {
            XCTAssertEqual(YapSettingsCatalog.shown.search(query: words).first?.id, id, words)
            XCTAssertEqual(YapSettingsCatalog.target(for: id)?.screen, .studioErgonomics)
        }
    }

    // MARK: What is drawn

    func testDeletedWordsStackUpAndComeBackInTurn() {
        var state = YapDragAnimationState()
        XCTAssertEqual(state.swept(to: ["fox"], by: .word), .character, "nothing is being dragged")
        XCTAssertTrue(state.deleted.isEmpty)
        state.begin(.deleteSweep, style: .spool, thumb: 0.9)
        XCTAssertEqual(state.swept(to: ["fox"], by: .word), .word)
        XCTAssertEqual(state.swept(to: ["fox", "brown "], by: .word), .word)
        XCTAssertFalse(state.isAtSentenceSeam)
        XCTAssertEqual(state.swept(to: ["fox", "brown ", "ended. "], by: .word), .sentence)
        XCTAssertTrue(state.isAtSentenceSeam)
        XCTAssertEqual(state.deleted.map(\.text), ["fox", "brown ", "ended. "])
        XCTAssertEqual(state.travel, 16)
        XCTAssertEqual(state.wordDetents, 3)
        XCTAssertEqual(state.swept(to: ["fox", "brown "], by: .word), .sentence)
        XCTAssertFalse(state.isAtSentenceSeam)
        XCTAssertEqual(state.swept(to: ["fox"], by: .word), .word)
        XCTAssertEqual(state.deleted.map(\.text), ["fox"])
        XCTAssertEqual(state.travel, 3)
        // Letters are felt as such, but where one word stops and the next begins.
        XCTAssertEqual(state.swept(to: ["fox", " "], by: .character), .word)
        XCTAssertEqual(state.swept(to: ["fox", "n "], by: .character), .character)
        XCTAssertEqual(state.travel, 5)
        XCTAssertEqual(state.wordDetents, 6)
        XCTAssertEqual(state.swept(to: ["fox", "brown "], by: .word), .word, "the rest of a word is one")
        state.swept(to: [], by: .word)
        XCTAssertEqual(state.swept(to: [], by: .word), .character, "there is nothing left to put back")
        XCTAssertEqual(state.travel, 0)
        state.moveThumb(to: 4)
        XCTAssertEqual(state.thumb, 1)
        state.moveThumb(to: .nan)
        XCTAssertEqual(state.thumb, 1)
        state.end()
        XCTAssertEqual(state, YapDragAnimationState())
    }

    func testStylesWithoutTextHoldNone() {
        for style in [YapDragAnimationStyle.rule, .beads] {
            var state = YapDragAnimationState()
            state.begin(.deleteSweep, style: style, thumb: 0.5)
            state.swept(to: ["secret "], by: .word)
            XCTAssertEqual(state.deleted.map(\.text), [nil])
            XCTAssertEqual(state.deleted.map(\.count), [7])
            state.begin(.spaceSlide, style: style, thumb: 0.5)
            state.setNearby(YapHoldSpaceSnapshot(before: "my secret", after: " word"))
            XCTAssertEqual(state.nearby.map(\.count), [2, 6, 4])
            XCTAssertTrue(state.nearby.allSatisfy { $0.text == nil })
        }
        // A private field gives not even where its words begin.
        var state = YapDragAnimationState()
        state.begin(.spaceSlide, style: .rule, thumb: 0.5)
        state.setNearby(YapHoldSpaceSnapshot(before: "my secret", after: "", isSensitive: true))
        XCTAssertTrue(state.nearby.isEmpty)
        XCTAssertEqual(state.slid(by: 3), .character)
        XCTAssertFalse("\(state)".contains("secret"))
    }

    func testSlidingFeelsTheWordsItGoesOver() {
        var state = YapDragAnimationState()
        state.begin(.spaceSlide, style: .spool, thumb: 0.5)
        state.setNearby(YapHoldSpaceSnapshot(before: "It ended. Then", after: " it rained"))
        XCTAssertEqual(state.nearby.map(\.offset), [-14, -11, -4, 1, 4])
        XCTAssertEqual(state.nearby.map(\.endsSentence), [false, true, false, false, false])
        XCTAssertEqual(state.slid(by: 1), .character)
        XCTAssertEqual(state.travel, 1)
        state.setNearby(YapHoldSpaceSnapshot(before: "It ended. Then ", after: "it rained"))
        XCTAssertEqual(state.slid(by: 2), .word)
        state.setNearby(YapHoldSpaceSnapshot(before: "It ended. Then it", after: " rained"))
        XCTAssertEqual(state.slid(by: -12), .sentence)
        XCTAssertTrue(state.isAtSentenceSeam)
        XCTAssertEqual(state.travel, -9)
    }
}
