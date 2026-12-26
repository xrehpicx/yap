import CoreGraphics
import XCTest
@testable import YapCore

/// Build 8 (0.1.87), Track A1: when a touch near a boundary may be tipped toward the
/// likelier letter, and all the times it may not.
final class YapAdaptiveHitboxEngineTests: XCTestCase {
    private let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
    private let alphabet = Array("abcdefghijklmnopqrstuvwxyz")

    private func context(after previous: Character?, word: YapHitboxWordState = .unknown) -> YapAdaptiveHitboxContext {
        YapAdaptiveHitboxContext(previousCharacter: previous, wordState: word)
    }

    private func resolve(_ point: CGPoint, _ context: YapAdaptiveHitboxContext, in layout: YapKeyLayoutSnapshot? = nil) -> YapHitboxResolution {
        YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: layout ?? snapshot, context: context)
    }

    /// 0.5 pt on G's side of the G|H boundary: 4 pt from H's keycap.
    private var nearHFromG: CGPoint {
        CGPoint(x: snapshot.typing("h").visualFrame.minX - 4, y: snapshot.typing("g").visualFrame.midY)
    }

    // MARK: - The table

    func testTheLetterTableIsTinyAndWellFormed() {
        XCTAssertEqual(YapEnglishLetterModel.tableByteCount, 728)
        XCTAssertLessThan(YapEnglishLetterModel.tableByteCount, 10 * 1024)
        XCTAssertEqual(YapEnglishLetterModel.bigram.count, 26)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXY".utf8)
        for row in YapEnglishLetterModel.bigram + [YapEnglishLetterModel.unigram, YapEnglishLetterModel.initial] {
            XCTAssertEqual(row.utf8.count, 26)
            XCTAssertTrue(row.utf8.allSatisfy(allowed.contains))
        }
        for previous in alphabet.map(Optional.some) + [nil, " ", "7", "é"] {
            for letter in alphabet {
                let value = YapEnglishLetterModel.logProbability(of: letter, after: previous)
                XCTAssertTrue((-6...0).contains(value))
            }
        }
    }

    func testTheTableKnowsEnglish() {
        func after(_ previous: Character, _ letter: Character) -> Double {
            YapEnglishLetterModel.logProbability(of: letter, after: previous)
        }
        XCTAssertEqual(after("q", "u"), 0)
        XCTAssertEqual(after("q", "y"), -6)
        XCTAssertGreaterThan(after("t", "h"), after("t", "g"))
        XCTAssertGreaterThan(after("t", "h"), after("t", "j"))
        XCTAssertGreaterThan(after("i", "n"), after("i", "b"))
        XCTAssertGreaterThan(after("h", "e"), after("h", "w"))
        XCTAssertGreaterThan(after("e", "r"), after("e", "t") - 3)
        // Case does not matter, on either side.
        XCTAssertEqual(after("T", "h"), after("t", "h"))
        XCTAssertEqual(after("t", "H"), after("t", "h"))

        // At the start of a word it is how words begin that counts.
        let start = YapEnglishLetterModel.logProbability(of: "t", after: nil)
        XCTAssertEqual(YapEnglishLetterModel.logProbability(of: "t", after: " "), start)
        XCTAssertEqual(YapEnglishLetterModel.logProbability(of: "t", after: "."), start)
        XCTAssertGreaterThan(start, YapEnglishLetterModel.logProbability(of: "x", after: nil))
        // After a digit, how common the letter is anywhere.
        XCTAssertEqual(YapEnglishLetterModel.logProbability(of: "e", after: "7"), YapEnglishLetterModel.unigramLogProbability(of: "e"))
        XCTAssertGreaterThan(YapEnglishLetterModel.unigramLogProbability(of: "e"), YapEnglishLetterModel.unigramLogProbability(of: "z"))
        // Anything that is not a letter is as unlikely as it gets.
        XCTAssertEqual(YapEnglishLetterModel.logProbability(of: "5", after: "a"), -6)
        XCTAssertEqual(YapEnglishLetterModel.unigramLogProbability(of: "é"), -6)
    }

    // MARK: - The score

    func testTheScoreFormula() {
        let h = snapshot.typing("h")
        let cap = h.visualFrame
        XCTAssertEqual(YapAdaptiveHitboxEngine.score(point: CGPoint(x: cap.midX, y: cap.midY), key: h, logProbability: 0), 0)
        XCTAssertEqual(YapAdaptiveHitboxEngine.score(point: CGPoint(x: cap.midX, y: cap.midY), key: h, logProbability: -2), -0.50, accuracy: 1e-9)

        // One spread away horizontally, or vertically, costs half a point.
        let oneAcross = CGPoint(x: cap.midX + 0.55 * cap.width, y: cap.midY)
        XCTAssertEqual(YapAdaptiveHitboxEngine.score(point: oneAcross, key: h, logProbability: 0), -0.5, accuracy: 1e-9)
        let oneDown = CGPoint(x: cap.midX, y: cap.midY + 0.50 * cap.height)
        XCTAssertEqual(YapAdaptiveHitboxEngine.score(point: oneDown, key: h, logProbability: 0), -0.5, accuracy: 1e-9)

        let point = CGPoint(x: cap.midX + 10, y: cap.midY - 6)
        let dx = 10 / (0.55 * cap.width)
        let dy = -6 / (0.50 * cap.height)
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.score(point: point, key: h, logProbability: -1.5),
            -0.5 * (dx * dx + dy * dy) + YapAdaptiveHitboxEngine.languageWeight * -1.5, accuracy: 1e-9
        )
        // Log-probability is clamped to -6...0.
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.score(point: point, key: h, logProbability: -40),
            YapAdaptiveHitboxEngine.score(point: point, key: h, logProbability: -6)
        )
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.score(point: point, key: h, logProbability: 3),
            YapAdaptiveHitboxEngine.score(point: point, key: h, logProbability: 0)
        )
    }

    // MARK: - Core protection

    func testTheMiddleOfAKeyAlwaysWins() {
        var checked = 0
        for key in snapshot.keys where key.isLetter {
            let core = YapAdaptiveHitboxEngine.core(of: key)
            XCTAssertEqual(core.width, key.visualFrame.width / 2, accuracy: 0.001)
            XCTAssertEqual(core.height, key.visualFrame.height / 2, accuracy: 0.001)
            XCTAssertEqual(core.midX, key.visualFrame.midX, accuracy: 0.001)
            let points = [
                CGPoint(x: core.midX, y: core.midY),
                CGPoint(x: core.minX + 0.01, y: core.minY + 0.01),
                CGPoint(x: core.maxX - 0.01, y: core.maxY - 0.01),
                CGPoint(x: core.minX + 0.01, y: core.maxY - 0.01),
                CGPoint(x: core.maxX - 0.01, y: core.minY + 0.01)
            ]
            for previous in alphabet.map(Optional.some) + [nil] {
                for point in points {
                    let resolution = resolve(point, context(after: previous))
                    XCTAssertEqual(resolution.key?.id, key.id, "\(key.id) after \(String(describing: previous))")
                    XCTAssertEqual(resolution.reason, .core)
                    XCTAssertFalse(resolution.isAdapted)
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 26 * 27 * 5)
    }

    // MARK: - Language bias

    func testALikelierNeighbourWinsCloseToTheBoundary() {
        // "t" then a touch a hair on G's side of H: "th" is far likelier than "tg".
        XCTAssertEqual(snapshot.hitKey(at: nearHFromG)?.id, .character("g"))
        let biased = resolve(nearHFromG, context(after: "t"))
        XCTAssertEqual(biased.key?.id, .character("h"))
        XCTAssertEqual(biased.geometricKeyID, .character("g"))
        XCTAssertEqual(biased.reason, .scoredNeighbor)
        XCTAssertTrue(biased.isAdapted)

        // After "a" neither is likely and nothing favours H: the same touch is G.
        let plain = resolve(nearHFromG, context(after: "a"))
        XCTAssertEqual(plain.key?.id, .character("g"))
        XCTAssertEqual(plain.reason, .scoredGeometric)
        XCTAssertFalse(plain.isAdapted)
        // After "n", "ng" is the likely pair and G keeps it.
        XCTAssertEqual(resolve(nearHFromG, context(after: "n")).key?.id, .character("g"))
    }

    func testQPullsABoundaryTouchTowardU() {
        let y = snapshot.typing("y")
        let u = snapshot.typing("u")
        let point = CGPoint(x: u.visualFrame.minX - 4, y: y.visualFrame.midY)
        XCTAssertEqual(snapshot.hitKey(at: point)?.id, y.id)
        XCTAssertEqual(resolve(point, context(after: "q")).key?.id, u.id)
        XCTAssertEqual(resolve(point, context(after: nil)).key?.id, y.id)
        // And a touch on U's side stays U.
        let onU = CGPoint(x: u.visualFrame.minX - 3, y: u.visualFrame.midY)
        XCTAssertEqual(snapshot.hitKey(at: onU)?.id, u.id)
        XCTAssertEqual(resolve(onU, context(after: "q")).key?.id, u.id)
    }

    func testBiasIsTheSameTouchAfterTouch() {
        for _ in 0..<5 {
            XCTAssertEqual(resolve(nearHFromG, context(after: "t")), resolve(nearHFromG, context(after: "t")))
        }
    }

    // MARK: - 2D elliptical reach & vertical/prefix expansion

    func testHorizontalReachReachesOuterSkirtAndStopsBeforeCore() {
        let h = snapshot.typing("h")
        let g = snapshot.typing("g")
        let y = g.visualFrame.midY
        let maxX = YapAdaptiveHitboxEngine.maxNeighborReach(in: snapshot).width
        // Inside G's outer visual skirt (within keyGap + horizontalKeycapIncursion from H): H wins after "t".
        let insideGSkirt = CGPoint(x: h.visualFrame.minX - maxX + 0.5, y: y)
        XCTAssertTrue(g.visualFrame.contains(insideGSkirt))
        XCTAssertFalse(YapAdaptiveHitboxEngine.core(of: g).contains(insideGSkirt))
        XCTAssertEqual(resolve(insideGSkirt, context(after: "t")).key?.id, h.id)
        // Just beyond maxX: H cannot win even though still outside G's core.
        let beyondReach = CGPoint(x: h.visualFrame.minX - maxX - 0.5, y: y)
        XCTAssertEqual(resolve(beyondReach, context(after: "t")).key?.id, g.id)
    }

    func testNoTouchAnywhereEverJumpsFurtherThanTheEllipticalReach() {
        var adapted = 0
        var y = snapshot.deckTop
        while y < snapshot.deckBottom {
            var x: CGFloat = 0
            while x < snapshot.size.width {
                let point = CGPoint(x: x, y: y)
                let geometric = snapshot.hitKey(at: point)!
                for previous in alphabet.map(Optional.some) + [nil] {
                    let resolution = resolve(point, context(after: previous))
                    guard let key = resolution.key else { return XCTFail("no key at \(point)") }
                    XCTAssertEqual(resolution.geometricKeyID, geometric.id)
                    guard key.id != geometric.id else { continue }
                    adapted += 1
                    XCTAssertTrue(key.isLetter, "\(point) jumped to \(key.id)")
                    XCTAssertTrue(geometric.isLetter, "\(point) jumped off \(geometric.id)")
                    XCTAssertTrue(
                        YapAdaptiveHitboxEngine.isWithinNeighborReach(point, of: key, in: snapshot),
                        "\(point) → \(key.id)"
                    )
                    XCTAssertFalse(YapAdaptiveHitboxEngine.core(of: geometric).contains(point))
                    XCTAssertEqual(resolution.reason, .scoredNeighbor)
                }
                x += 3.1
            }
            y += 4.3
        }
        // The sweep did find touches that were tipped.
        XCTAssertGreaterThan(adapted, 0)
    }

    func testVerticalNeighborWinsAcrossPortraitRowGapForPredictedPrefix() {
        let lexicon = YapReedLexiconIndex.english
        let e = snapshot.typing("e")
        let d = snapshot.typing("d")
        // Just inside D's top outer skirt beneath E: after "th", "the" is vastly likelier than "thd".
        let overlapX = (max(e.visualFrame.minX, d.visualFrame.minX) + min(e.visualFrame.maxX, d.visualFrame.maxX)) / 2
        let topSkirtOfD = CGPoint(x: overlapX, y: d.visualFrame.minY + 2.0)
        XCTAssertEqual(snapshot.hitKey(at: topSkirtOfD)?.id, d.id)
        XCTAssertFalse(YapAdaptiveHitboxEngine.core(of: d).contains(topSkirtOfD))

        let ctx = YapAdaptiveHitboxContext(previousCharacter: "h", wordPrefix: "th")
        let resolution = YapAdaptiveHitboxEngine.resolveTouchDown(at: topSkirtOfD, in: snapshot, context: ctx, lexicon: lexicon)
        XCTAssertEqual(resolution.key?.id, e.id)
        XCTAssertEqual(resolution.reason, .scoredNeighbor)

        // Core of D still always wins even after "th".
        let centerOfD = CGPoint(x: d.visualFrame.midX, y: d.visualFrame.midY)
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.resolveTouchDown(at: centerOfD, in: snapshot, context: ctx, lexicon: lexicon).key?.id,
            d.id
        )
    }

    func testWholeWordPrefixOverridesSingleLetterBigram() {
        let lexicon = YapReedLexiconIndex.english
        let s = snapshot.typing("s")
        let d = snapshot.typing("d")
        // Touch inside D's left skirt near S: after "thank", "thanks" makes S far likelier than D
        // even though bigram "kd" vs "ks" alone would not know the full prefix.
        let nearSFromD = CGPoint(x: d.visualFrame.minX + 2.0, y: d.visualFrame.midY)
        XCTAssertEqual(snapshot.hitKey(at: nearSFromD)?.id, d.id)
        let prefixCtx = YapAdaptiveHitboxContext(previousCharacter: "k", wordPrefix: "thank")
        let res = YapAdaptiveHitboxEngine.resolveTouchDown(at: nearSFromD, in: snapshot, context: prefixCtx, lexicon: lexicon)
        XCTAssertEqual(res.key?.id, s.id)
        XCTAssertEqual(res.reason, .scoredNeighbor)

        // Synchronous Spacebar expansion from wordPrefix when wordState is .unknown:
        let space = snapshot.required(.space)
        let aboveSpace = CGPoint(x: space.visualFrame.midX, y: space.hitFrame.minY - 2.0)
        let completeWordCtx = YapAdaptiveHitboxContext(previousCharacter: "e", wordPrefix: "the", wordState: .unknown)
        XCTAssertEqual(
            YapAdaptiveHitboxEngine.resolveTouchDown(at: aboveSpace, in: snapshot, context: completeWordCtx, lexicon: lexicon).key?.id,
            .space
        )
        let incompleteCtx = YapAdaptiveHitboxContext(previousCharacter: "r", wordPrefix: "ther", wordState: .unknown)
        XCTAssertNotEqual(
            YapAdaptiveHitboxEngine.resolveTouchDown(at: aboveSpace, in: snapshot, context: incompleteCtx, lexicon: lexicon).key?.id,
            .space
        )
    }

    // MARK: - Space's upper edge

    func testSpaceRisesAfterAWholeWord() {
        let space = snapshot.required(.space)
        let edge = space.hitFrame.minY
        let x = space.visualFrame.midX
        let justAbove = CGPoint(x: x, y: edge - 2.0)
        let geometric = snapshot.hitKey(at: justAbove)!
        XCTAssertTrue(geometric.isLetter)

        let risen = resolve(justAbove, context(after: "e", word: .completeValidWord))
        XCTAssertEqual(risen.key?.id, .space)
        XCTAssertEqual(risen.reason, .spaceEdge)
        XCTAssertEqual(risen.geometricKeyID, geometric.id)
        XCTAssertEqual(
            resolve(CGPoint(x: x, y: edge - YapAdaptiveHitboxEngine.spaceExpansion), context(after: "e", word: .completeValidWord)).key?.id,
            .space
        )
        // Beyond spaceExpansion it stops.
        XCTAssertEqual(
            resolve(CGPoint(x: x, y: edge - YapAdaptiveHitboxEngine.spaceExpansion - 0.1), context(after: "e", word: .completeValidWord)).key?.id,
            geometric.id
        )
        // Nothing moves without a whole word.
        XCTAssertEqual(resolve(justAbove, context(after: "e", word: .unknown)).key?.id, geometric.id)
        XCTAssertEqual(resolve(justAbove, context(after: "e", word: .incompletePrefix)).key?.id, geometric.id)
        // Only over Space itself: the same height over `123` stays a letter-row key.
        let overToggle = CGPoint(x: snapshot.required(.layerToggle).visualFrame.midX, y: edge - 1.5)
        XCTAssertEqual(resolve(overToggle, context(after: "e", word: .completeValidWord)).key?.id, .shift)
        // Where Space horizontally overlaps Shift, Space never steals from Shift.
        let shift = snapshot.required(.shift)
        if space.hitFrame.minX < shift.hitFrame.maxX {
            let overlapX = (space.hitFrame.minX + shift.hitFrame.maxX) / 2
            let onShift = CGPoint(x: overlapX, y: edge - 1.5)
            XCTAssertEqual(resolve(onShift, context(after: "e", word: .completeValidWord)).key?.id, .shift)
            let underShift = CGPoint(x: overlapX, y: edge + 1.0)
            XCTAssertEqual(resolve(underShift, context(after: "h", word: .incompletePrefix)).key?.id, .space)
        }
        // Trailing apostrophe never falsely reports a complete word.
        XCTAssertNil(YapReedLexiconIndex.english.nextLetterProfile(for: "don'"))
    }

    func testSpaceDropsBackInTheMiddleOfAWord() {
        let space = snapshot.required(.space)
        let edge = space.hitFrame.minY
        let x = space.visualFrame.midX
        let justBelow = CGPoint(x: x, y: edge + 1.5)
        let above = snapshot.hitKey(at: CGPoint(x: x, y: edge - 0.5))!
        XCTAssertEqual(snapshot.hitKey(at: justBelow)?.id, .space)

        let dropped = resolve(justBelow, context(after: "h", word: .incompletePrefix))
        XCTAssertEqual(dropped.key?.id, above.id)
        XCTAssertEqual(dropped.geometricKeyID, .space)
        XCTAssertEqual(dropped.reason, .spaceEdge)
        XCTAssertTrue(dropped.isAdapted)
        // Up to spaceRetreat and no further.
        XCTAssertEqual(
            resolve(CGPoint(x: x, y: edge + YapAdaptiveHitboxEngine.spaceRetreat - 0.01), context(after: "h", word: .incompletePrefix)).key?.id,
            above.id
        )
        XCTAssertEqual(
            resolve(CGPoint(x: x, y: edge + YapAdaptiveHitboxEngine.spaceRetreat), context(after: "h", word: .incompletePrefix)).key?.id,
            .space
        )
        XCTAssertEqual(resolve(CGPoint(x: x, y: space.visualFrame.midY), context(after: "h", word: .incompletePrefix)).key?.id, .space)
        // Otherwise Space keeps its edge.
        XCTAssertEqual(resolve(justBelow, context(after: "h", word: .unknown)).key?.id, .space)
        XCTAssertEqual(resolve(justBelow, context(after: "h", word: .completeValidWord)).key?.id, .space)
    }

    // MARK: - Gates

    func testAdaptiveScoringIsOffWhereTextIsNotProse() {
        func plain(_ context: YapAdaptiveHitboxContext, _ layout: YapKeyLayoutSnapshot, _ name: String) {
            XCTAssertFalse(YapAdaptiveHitboxEngine.isEnabled(context: context, snapshot: layout), name)
            let g = layout.typing("g")
            let h = layout.typing("h")
            let point = CGPoint(x: h.visualFrame.minX - 4, y: g.visualFrame.midY)
            let resolution = YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: layout, context: context)
            XCTAssertEqual(resolution.key?.id, g.id, name)
            XCTAssertEqual(resolution.reason, .geometric, name)
            XCTAssertFalse(resolution.isAdapted, name)
        }

        // The same touch is tipped to H in an ordinary field.
        XCTAssertTrue(YapAdaptiveHitboxEngine.isEnabled(context: context(after: "t"), snapshot: snapshot))

        var secure = context(after: "t")
        secure.isSecure = true
        plain(secure, snapshot, "secure")
        var ascii = context(after: "t")
        ascii.isStrictASCII = true
        plain(ascii, snapshot, "strict ASCII")
        var noCorrection = context(after: "t")
        noCorrection.autocorrectionEnabled = false
        plain(noCorrection, snapshot, "autocorrection off")
        plain(.geometricOnly, snapshot, "geometric only")

        for type in [YapKeyboardType.URL, .emailAddress, .namePhonePad] {
            let layout = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: type))
            var typed = context(after: "t")
            typed.keyboardType = type
            plain(typed, layout, "\(type)")
            // The layout's own type gates it even if the context forgot to say.
            plain(context(after: "t"), layout, "\(type) by layout")
        }
        // And the context's type gates it even on an ordinary layout.
        var urlContext = context(after: "t")
        urlContext.keyboardType = .URL
        plain(urlContext, snapshot, "URL by context")
    }

    func testAdaptiveScoringIsOffOnNumbersSymbolsAndKeypads() {
        for layer in [YapKeyboardLayer.numbers, .symbols] {
            let layout = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: layer))
            XCTAssertFalse(YapAdaptiveHitboxEngine.isEnabled(context: context(after: "t"), snapshot: layout))
        }
        for type in [YapKeyboardType.numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad, .numbersAndPunctuation] {
            let layout = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: type))
            var typed = context(after: "t", word: .completeValidWord)
            typed.keyboardType = type
            XCTAssertFalse(YapAdaptiveHitboxEngine.isEnabled(context: typed, snapshot: layout), "\(type)")
            // Every point of the deck is plain geometry.
            var y = layout.deckTop
            while y < layout.deckBottom {
                var x: CGFloat = 0
                while x < layout.size.width {
                    let point = CGPoint(x: x, y: y)
                    let resolution = YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: layout, context: typed)
                    XCTAssertEqual(resolution.key?.id, layout.hitKey(at: point)?.id)
                    XCTAssertEqual(resolution.reason, .geometric)
                    x += 7.3
                }
                y += 6.1
            }
        }
        // Space's edge does not move on the numbers layer either.
        let numbers = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: .numbers))
        let space = numbers.required(.space)
        let justAbove = CGPoint(x: space.visualFrame.midX, y: space.hitFrame.minY - 1)
        XCTAssertNotEqual(resolve(justAbove, context(after: "e", word: .completeValidWord), in: numbers).key?.id, .space)
    }

    func testTheOrdinaryFieldTypesAllowIt() {
        for type in [YapKeyboardType.default, .asciiCapable, .webSearch, .twitter] {
            let layout = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: type))
            var typed = context(after: "t")
            typed.keyboardType = type
            XCTAssertTrue(YapAdaptiveHitboxEngine.isEnabled(context: typed, snapshot: layout), "\(type)")
            let point = CGPoint(x: layout.typing("h").visualFrame.minX - 4, y: layout.typing("g").visualFrame.midY)
            XCTAssertEqual(YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: layout, context: typed).key?.id, .character("h"), "\(type)")
        }
    }

    func testFunctionKeysAreNeverScored() {
        for id in [YapKeyID.shift, .delete, .layerToggle, .return, .space] {
            let key = snapshot.required(id)
            // Right at the edge of its touch area, beside a letter.
            for point in [
                CGPoint(x: key.hitFrame.minX + 0.2, y: key.hitFrame.midY),
                CGPoint(x: key.hitFrame.maxX - 0.2, y: key.hitFrame.midY),
                CGPoint(x: key.hitFrame.midX, y: key.hitFrame.minY + 0.2)
            ] {
                for previous in alphabet {
                    let resolution = resolve(point, context(after: previous))
                    XCTAssertEqual(resolution.key?.id, id, "\(id) at \(point) after \(previous)")
                    XCTAssertEqual(resolution.reason, .geometric)
                }
            }
        }
    }

    func testACollapsedLayoutResolvesNothing() {
        let collapsed = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, availableHeight: 60))
        let resolution = resolve(CGPoint(x: 100, y: 50), context(after: "t"), in: collapsed)
        XCTAssertNil(resolution.key)
        XCTAssertNil(resolution.geometricKeyID)
    }
}
