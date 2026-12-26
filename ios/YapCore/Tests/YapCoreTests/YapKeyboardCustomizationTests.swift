import CoreGraphics
import XCTest
@testable import YapCore

/// The Customization Studio's engines: keycaps, layouts, the bar, gestures, sound, fields and
/// voice, and how all of it is saved.
final class YapKeyboardCustomizationTests: XCTestCase {
    private func layout(
        _ width: CGFloat = 393, _ options: YapKeyLayoutOptions, type: YapKeyboardType = .default,
        layer: YapKeyboardLayer? = nil, landscape: Bool = false, returnKey: YapReturnKeyType = .default,
        mic: Bool = false, globe: Bool = false
    ) -> YapKeyLayoutSnapshot {
        YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
            availableWidth: width, isCompactLandscape: landscape, safeAreaLeft: landscape ? 47 : 0,
            safeAreaRight: landscape ? 47 : 0, keyboardType: type, layer: layer, returnKeyType: returnKey,
            showsGlobe: globe, showsMic: mic, options: options
        ))
    }

    private func makeStore() throws -> YapSharedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapCustomization-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "com.yap.tests.customization.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        return YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    /// The keys share the deck out between them: nothing uncovered, nothing twice, and each
    /// drawn inside its own touch area and found at its middle.
    private func assertTiles(_ snapshot: YapKeyLayoutSnapshot, _ name: String, line: UInt = #line) {
        XCTAssertFalse(snapshot.keys.isEmpty, name, line: line)
        XCTAssertEqual(Set(snapshot.keys.map(\.id)).count, snapshot.keys.count, "\(name): a key twice", line: line)
        let covered = snapshot.keys.reduce(CGFloat(0)) { $0 + $1.hitFrame.width * $1.hitFrame.height }
        XCTAssertEqual(covered, snapshot.deckFrame.width * snapshot.deckFrame.height, accuracy: 0.05, name, line: line)
        for key in snapshot.keys {
            XCTAssertTrue(
                key.hitFrame.insetBy(dx: -0.001, dy: -0.001).contains(key.visualFrame), "\(name) \(key.id)", line: line
            )
            XCTAssertTrue(
                snapshot.deckFrame.insetBy(dx: -0.001, dy: -0.001).contains(key.hitFrame), "\(name) \(key.id)", line: line
            )
            XCTAssertGreaterThan(key.visualFrame.width, 14, "\(name) \(key.id)", line: line)
        }
        assertHitTestable(snapshot, name, line: line)
        for (index, first) in snapshot.keys.enumerated() {
            for second in snapshot.keys[(index + 1)...] {
                let shared = first.hitFrame.intersection(second.hitFrame)
                XCTAssertTrue(
                    shared.isNull || shared.width < 0.001 || shared.height < 0.001, "\(name) \(first.id) on \(second.id)", line: line
                )
            }
        }
    }

    private func assertHitTestable(_ snapshot: YapKeyLayoutSnapshot, _ name: String, line: UInt = #line) {
        for (index, key) in snapshot.keys.enumerated() {
            let cap = key.visualFrame.insetBy(dx: 0.5, dy: 0.5)
            for point in [
                CGPoint(x: cap.midX, y: cap.midY), CGPoint(x: cap.minX, y: cap.minY), CGPoint(x: cap.maxX, y: cap.maxY)
            ] {
                XCTAssertEqual(snapshot.hitKey(at: point)?.id, key.id, "\(name) \(key.id)", line: line)
            }
            for second in snapshot.keys[(index + 1)...] {
                let shared = key.visualFrame.intersection(second.visualFrame)
                XCTAssertTrue(shared.isNull || shared.width < 0.001 || shared.height < 0.001, "\(name) \(key.id) over \(second.id)", line: line)
            }
        }
    }

    // MARK: - Layouts

    func testEveryLayoutHasEachLetterOnce() {
        for alpha in YapKeyboardAlphaLayout.allCases {
            let letters = alpha.rows.joined().filter { $0.first?.isLetter == true }
            XCTAssertEqual(letters.sorted(), "abcdefghijklmnopqrstuvwxyz".map(String.init), alpha.title)
            XCTAssertEqual(alpha.rows[0].count, 10, alpha.title)
            for key in alpha.homingKeys { XCTAssertTrue(alpha.rows[1].contains(key), "\(alpha.title) \(key)") }
        }
        XCTAssertEqual(YapKeyboardAlphaLayout.allCases.count, 7)
    }

    func testEveryLayoutTilesEveryDeck() {
        for alpha in YapKeyboardAlphaLayout.allCases {
            for width in yapPortraitWidths {
                for layer in [YapKeyboardLayer.letters, .numbers, .symbols] {
                    let snapshot = layout(width, YapKeyLayoutOptions(alphaLayout: alpha), layer: layer)
                    assertTiles(snapshot, "\(alpha) \(width) \(layer)")
                    XCTAssertNotNil(snapshot.key(.delete))
                    XCTAssertNotNil(snapshot.key(layer == .letters ? .shift : .symbolToggle))
                }
            }
            assertTiles(layout(844, YapKeyLayoutOptions(alphaLayout: alpha), landscape: true), "\(alpha) landscape")
            let shifted = layout(393, YapKeyLayoutOptions(alphaLayout: alpha))
            XCTAssertEqual(shifted.letterKeyIndices.count, 26, alpha.title)
            XCTAssertEqual(shifted.key(typing: "e")?.label(shifted: true), "E")
        }
    }

    func testTheDefaultOptionsChangeNothing() {
        for width in yapPortraitWidths {
            let plain = YapKeyLayoutRequest(availableWidth: width)
            XCTAssertEqual(plain.options, .default)
            XCTAssertEqual(
                YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false, options: .default),
                YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            )
            let snapshot = YapKeyLayoutEngine.layout(plain)
            XCTAssertEqual(snapshot.letterPitch, snapshot.center("w").x - snapshot.center("q").x)
            XCTAssertTrue(snapshot.keys.allSatisfy { $0.action == nil })
        }
        // The options are part of what a deck is, so they move its keys.
        var dvorak = YapKeyLayoutRequest(availableWidth: 393)
        dvorak.options.alphaLayout = .dvorak
        XCTAssertFalse(dvorak.hasSameGeometry(as: YapKeyLayoutRequest(availableWidth: 393)))
    }

    func testOrtholinearStandsInTenColumns() {
        let snapshot = layout(393, YapKeyLayoutOptions(alphaLayout: .ortholinear))
        let columns = snapshot.keys(inRow: 0).map(\.visualFrame.midX)
        for key in snapshot.keys where key.isLetter {
            XCTAssertTrue(columns.contains { abs($0 - key.visualFrame.midX) < 0.01 }, "\(key.id)")
        }
        XCTAssertEqual(snapshot.center("q").x, snapshot.center("a").x, accuracy: 0.01)
    }

    func testGlideReadsWordsOnEveryLayout() throws {
        let decoder = YapGlideDecoder()
        for alpha in YapKeyboardAlphaLayout.allCases {
            let snapshot = layout(393, YapKeyLayoutOptions(alphaLayout: alpha))
            let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: snapshot), alpha.title)
            // A full row's key and the gap beside it, on any of them.
            XCTAssertEqual(geometry.keyPitch, snapshot.metrics.keyGap + snapshot.keys[0].visualFrame.width, accuracy: 0.01, alpha.title)
            XCTAssertEqual(geometry.rowPitch, snapshot.metrics.keyHeight + snapshot.metrics.rowGap, accuracy: 0.01, alpha.title)
            for word in ["hello", "keyboard", "people", "morning"] {
                let path = YapGlideSynthesizer.exact(word, on: geometry)
                XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, word, "\(alpha.title) \(word)")
            }
        }
        XCTAssertNil(YapGlideKeyboardGeometry(snapshot: layout(393, .default, layer: .numbers)))
    }

    func testEditDistanceFollowsTheLettersOnTheDeck() throws {
        // On QWERTY R is beside E and I is not; on Dvorak it is the other way about.
        let dvorak = YapKeyboardAlphaLayout.dvorak.letterKeys
        XCTAssertTrue(YapKeyboardEditDistance.areAdjacent("e", "r"))
        XCTAssertFalse(YapKeyboardEditDistance.areAdjacent("e", "r", on: dvorak))
        XCTAssertTrue(YapKeyboardEditDistance.areAdjacent("e", "u", on: dvorak))
        XCTAssertFalse(YapKeyboardEditDistance.areAdjacent("e", "u"))
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "thr", candidate: "the"), 0.45, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "thr", candidate: "the", on: dvorak), 1.40, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "thu", candidate: "the", on: dvorak), 0.45, accuracy: 1e-9)

        // Measured on a laid-out QWERTY deck, every pair is what the built-in one says.
        for width in yapPortraitWidths {
            let measured = try XCTUnwrap(YapLetterKeyMap(snapshot: layout(width, .default)))
            for first in "abcdefghijklmnopqrstuvwxyz" {
                for second in "abcdefghijklmnopqrstuvwxyz" {
                    XCTAssertEqual(
                        YapKeyboardEditDistance.areAdjacent(first, second, on: measured),
                        YapKeyboardEditDistance.areAdjacent(first, second), "\(first)\(second) at \(width)"
                    )
                }
            }
        }
        XCTAssertNil(YapLetterKeyMap(rows: [(keys: ["a", "b"], start: 0)]))
    }

    func testTheCorrectorUsesTheLayout() {
        struct Checker: YapSpellChecking {
            func isMisspelled(_ word: String, language: String) -> Bool { word == "thr" }
            func guesses(forWord word: String, language: String) -> [String] { ["the"] }
            func completions(forPartialWord partial: String, language: String) -> [String] { [] }
        }
        var corrector = YapKeyboardCorrectorEngine(spellChecker: Checker())
        let context = YapCorrectorContext(contextBefore: "and thr")
        XCTAssertEqual(corrector.autoCorrection(in: context)?.replacement, "the")
        corrector.letterKeys = YapKeyboardAlphaLayout.dvorak.letterKeys
        XCTAssertNil(corrector.autoCorrection(in: context), "R is nowhere near E on Dvorak")
    }

    func testNumeralsAndFlicksKeepTheirPlaces() {
        XCTAssertEqual(YapKeyboardAlphaLayout.azerty.topRowNumeral(for: "a"), "1")
        XCTAssertEqual(YapKeyboardAlphaLayout.azerty.topRowNumeral(for: "P"), "0")
        XCTAssertNil(YapKeyboardAlphaLayout.azerty.topRowNumeral(for: "q"))
        for letter in "abcdefghijklmnopqrstuvwxyz".map(String.init) {
            XCTAssertEqual(YapKeyboardAlphaLayout.qwerty.flickSymbol(for: letter), YapKeyFlickMap.symbol(for: letter), letter)
            for alpha in YapKeyboardAlphaLayout.allCases { XCTAssertNotNil(alpha.flickSymbol(for: letter), "\(alpha) \(letter)") }
        }
    }

    // MARK: - Glide trail nodes

    func testADecodedGlideKnowsWhereItsLettersWere() throws {
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: layout(393, .default)))
        let path = YapGlideSynthesizer.human("banana", on: geometry, seed: 7)
        let best = try XCTUnwrap(YapGlideDecoder().decode(path: path, geometry: geometry).first)
        XCTAssertEqual(best.word, "banana")
        XCTAssertEqual(best.anchors.map(\.letter), Array("banana"))
        XCTAssertEqual(best.anchors.first?.progress, 0)
        XCTAssertEqual(best.anchors.last?.progress, 1)
        XCTAssertEqual(best.anchors.first?.pathPoint, path.first)
        XCTAssertEqual(best.anchors.last?.pathPoint, path.last)
        for (one, next) in zip(best.anchors, best.anchors.dropFirst()) { XCTAssertLessThan(one.progress, next.progress) }
        for anchor in best.anchors {
            let off = hypot(anchor.pathPoint.x - anchor.keyCenter.x, anchor.pathPoint.y - anchor.keyCenter.y)
            XCTAssertLessThan(off, geometry.keyPitch, "\(anchor.letter)")
        }
        // A doubled letter is one node.
        let hello = YapGlideLetterAnchor.anchors(
            of: "hello", along: YapGlideSynthesizer.exact("hello", on: geometry), geometry: geometry)
        XCTAssertEqual(String(hello.map(\.letter)), "helo")
        XCTAssertEqual(YapGlideLetterAnchor.anchors(of: "hi", along: [.zero], geometry: geometry), [])
    }

    // MARK: - Height, rows and slots

    func testHeightAndChinLift() {
        let plain = YapKeyLayoutEngine.preferredHeight(availableWidth: 393, isCompactLandscape: false)
        let options = YapKeyLayoutOptions(heightScale: 1.2, chinLiftPt: 20)
        let tall = layout(393, options)
        XCTAssertEqual(tall.size.height, plain + 0.2 * 205 + 20, accuracy: 0.01)
        XCTAssertEqual(tall.size.height, YapKeyLayoutEngine.preferredHeight(availableWidth: 393, isCompactLandscape: false, options: options), accuracy: 0.001)
        XCTAssertEqual(tall.deckBottom - tall.required(.space).visualFrame.maxY, 20, accuracy: 0.01)
        assertTiles(tall, "tall")
        // Any number is held to what the deck allows, however it gets there.
        var wild = YapKeyLayoutOptions(heightScale: 9, chinLiftPt: -4, keyGap: 40)
        XCTAssertEqual([wild.heightScale, wild.chinLiftPt, wild.keyGap], [1.3, 0, 8])
        wild.heightScale = .nan
        wild.chinLiftPt = 90
        XCTAssertEqual([wild.heightScale, wild.chinLiftPt], [1, 32])
        // On its side it only gets shorter.
        let side = layout(844, YapKeyLayoutOptions(heightScale: 1.3, chinLiftPt: 32), landscape: true)
        XCTAssertEqual(side.size.height, layout(844, .default, landscape: true).size.height)
        for gap in [0.0, 3, 8] { assertTiles(layout(393, YapKeyLayoutOptions(keyGap: gap)), "gap \(gap)") }
    }

    func testProgrammerTerminalAndPinnedRows() throws {
        let options = YapKeyLayoutOptions(extraRows: [.programmer, .terminal, .pinned(["é", "->", "é", "", "a"])])
        for layer in [YapKeyboardLayer.letters, .numbers, .symbols] {
            let snapshot = layout(393, options, layer: layer)
            assertTiles(snapshot, "extra rows \(layer)")
            XCTAssertEqual(snapshot.rows.count, 7)
            XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output), ["{", "}", "[", "]", "(", ")", ";", "=", "|", "_"])
            XCTAssertEqual(
                snapshot.keys(inRow: 1).compactMap(\.action),
                [.escape, .tab, .control, .arrowLeft, .arrowDown, .arrowUp, .arrowRight])
            XCTAssertTrue(snapshot.keys(inRow: 1).allSatisfy { $0.role == .blank })
            XCTAssertEqual(snapshot.keys(inRow: 2).compactMap(\.output), ["é", "->", "a"])
        }
        // A letter pinned to a row of its own is not where that letter is glided to.
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: layout(393, options)))
        XCTAssertEqual(geometry.centers[0], layout(393, options).center(of: .character("a")))
        XCTAssertEqual(layout(393, options, type: .decimalPad).rows.count, 4, "a keypad has none")
        XCTAssertEqual(layout(844, options, landscape: true).rows.count, 4)

        XCTAssertEqual(YapKeyAction.escape.terminalSequence, "\u{1B}")
        XCTAssertEqual(YapKeyAction.arrowUp.terminalSequence, "\u{1B}[A")
        XCTAssertEqual(YapKeyAction.arrowLeft.cursorOffset, -1)
        var control = YapTerminalControl()
        XCTAssertEqual(control.apply(to: "c"), "c")
        control.tap()
        XCTAssertEqual(control.apply(to: "c"), "\u{03}")
        XCTAssertEqual(control.state, .off, "for one key")
        control.tap()
        control.tap()
        XCTAssertEqual(control.apply(to: "["), "\u{1B}")
        XCTAssertEqual(control.state, .locked)
        XCTAssertEqual(control.apply(to: "é"), "é")
    }

    func testTheKeysBesideSpace() {
        let options = YapKeyLayoutOptions(leftOfSpace: .comma, rightOfSpace: .undo)
        let bottom = layout(393, options).keys(inRow: 3)
        XCTAssertEqual(bottom.map(\.id.rawValue), ["fn:layer", "bottom:,", "fn:space", "bottom:undo", "fn:return"])
        XCTAssertEqual(bottom[3].action, .undo)
        for slot in YapBottomRowSlot.allCases {
            for type in YapKeyboardType.allCases {
                for width in yapPortraitWidths {
                    let snapshot = layout(
                        width, YapKeyLayoutOptions(leftOfSpace: slot, rightOfSpace: .at), type: type, mic: true, globe: true)
                    assertTiles(snapshot, "\(slot) \(type) \(width)")
                    if let space = snapshot.key(.space), snapshot.keys.contains(where: { $0.action != nil }) {
                        XCTAssertGreaterThan(space.visualFrame.width, 50)
                    }
                }
            }
        }
        // An email field has its own @, and the slot does not make a second.
        let email = layout(430, YapKeyLayoutOptions(leftOfSpace: .at), type: .emailAddress)
        XCTAssertEqual(email.keys.filter { $0.output == "@" }.count, 1)
    }

    func testKeySizeBiasOnlyMovesTheLineBetweenKeys() {
        var history = YapKeyAccuracyHistory()
        for letter in "asdfghjkl".map(String.init) {
            for index in 0..<100 { history.record(letter, missed: letter == "f" && index % 4 == 0, isSensitiveField: false) }
        }
        let weights = YapKeySizeBias.weights(from: history)
        XCTAssertEqual(Array(weights.keys), ["f"])
        let plain = layout(393, .default), biased = layout(393, YapKeyLayoutOptions(keySizeBias: weights))
        assertTiles(biased, "biased")
        XCTAssertGreaterThan(biased.typing("f").hitFrame.width, plain.typing("f").hitFrame.width + 2)
        XCTAssertLessThan(biased.typing("d").hitFrame.width, plain.typing("d").hitFrame.width)
        for key in plain.keys { XCTAssertEqual(biased.key(key.id)?.visualFrame, key.visualFrame) }
        XCTAssertEqual(YapKeySizeBias.weights(from: YapKeyAccuracyHistory()), [:])
    }

    // MARK: - Split deck

    func testASplitDeckHasAPadInTheMiddle() throws {
        for alpha in YapKeyboardAlphaLayout.allCases {
            let options = YapKeyLayoutOptions(alphaLayout: alpha, splitsDeck: true)
            for (width, landscape) in [(CGFloat(430), false), (440, false), (844, true), (932, true)] {
                for layer in [YapKeyboardLayer.letters, .numbers, .symbols] {
                    let snapshot = layout(width, options, layer: layer, landscape: landscape, mic: true)
                    let name = "\(alpha) \(width) \(layer)"
                    assertTiles(snapshot, name)
                    let pad = snapshot.required(.mic)
                    XCTAssertEqual(pad.visualFrame.midX, width / 2, accuracy: 0.01, name)
                    XCTAssertEqual(pad.visualFrame.maxY, snapshot.required(.delete).visualFrame.maxY, accuracy: 0.01, name)
                    XCTAssertEqual(snapshot.keys.filter { $0.role == .mic }.count, 1, name)
                }
                let letters = layout(width, options, landscape: landscape)
                let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: letters))
                let first = letters.keys(inRow: 0)
                XCTAssertEqual(first[4].visualFrame.midX - first[3].visualFrame.midX, geometry.keyPitch, accuracy: 0.5, "not across the pad")
            }
        }
        XCTAssertNil(layout(393, YapKeyLayoutOptions(splitsDeck: true)).key(.mic), "too narrow to split")
        XCTAssertNil(layout(430, YapKeyLayoutOptions(splitsDeck: true), type: .numberPad).key(.mic))
    }

    // MARK: - Thumb arc

    private func sweep(center: CGPoint, radius: CGFloat, from start: CGFloat, to end: CGFloat, noise: CGFloat = 0) -> [CGPoint] {
        var random = YapGlideTestRandom(seed: 3)
        return (0...40).map { index in
            let angle = start + (end - start) * CGFloat(index) / 40
            let r = radius + random.next() * noise
            return CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
        }
    }

    func testOneSweepFitsAnArc() throws {
        let right = sweep(center: CGPoint(x: 350, y: 330), radius: 250, from: -.pi * 0.95, to: -.pi * 0.45, noise: 4)
        let arc = try XCTUnwrap(YapThumbArcGeometry(samples: right, deckWidth: 393))
        XCTAssertEqual(arc.centerX, 350, accuracy: 6)
        XCTAssertEqual(arc.centerY, 330, accuracy: 6)
        XCTAssertEqual(arc.radius, 250, accuracy: 6)
        XCTAssertEqual(arc.angularSpan, .pi * 0.5, accuracy: 0.05)
        XCTAssertEqual(arc.hand, .right)
        XCTAssertLessThan(arc.fitError, 4)
        XCTAssertEqual(try roundTrip(arc), arc)
        // The other hand, and drawn the other way.
        let left = right.reversed().map { CGPoint(x: 393 - $0.x, y: $0.y) }
        XCTAssertEqual(YapThumbArcGeometry(samples: left, deckWidth: 393)?.hand, .left)

        XCTAssertNil(YapThumbArcGeometry(samples: Array(right.prefix(4)), deckWidth: 393), "too few")
        XCTAssertNil(YapThumbArcGeometry(samples: (0..<20).map { CGPoint(x: $0 * 10, y: 100) }, deckWidth: 393), "a line")
        XCTAssertNil(YapThumbArcGeometry(samples: Array(repeating: CGPoint(x: 5, y: 5), count: 20), deckWidth: 393))
        XCTAssertNil(YapThumbArcGeometry(samples: right + [CGPoint(x: CGFloat.nan, y: 0)], deckWidth: 393))
        let upsideDown = right.map { CGPoint(x: $0.x, y: -$0.y) }
        XCTAssertNil(YapThumbArcGeometry(samples: upsideDown, deckWidth: 393), "bends over the keys")
    }

    func testTheLettersBendWithTheThumb() throws {
        for width in yapPortraitWidths {
            for alpha in [YapKeyboardAlphaLayout.qwerty, .dvorak, .ortholinear] {
                for mirrored in [false, true] {
                    let samples = sweep(center: CGPoint(x: width * 0.88, y: 330), radius: 250, from: -.pi * 0.95, to: -.pi * 0.45)
                        .map { mirrored ? CGPoint(x: width - $0.x, y: $0.y) : $0 }
                    let arc = try XCTUnwrap(YapThumbArcGeometry(samples: samples, deckWidth: width))
                    let options = YapKeyLayoutOptions(alphaLayout: alpha, thumbArc: arc, extraRows: [.programmer])
                    let bent = layout(width, options)
                    let name = "\(width) \(alpha) \(arc.hand)"
                    XCTAssertTrue(bent.isCurved)
                    assertHitTestable(bent, name)
                    for key in bent.keys { XCTAssertTrue(bent.deckFrame.contains(key.visualFrame), "\(name) \(key.id)") }
                    let top = bent.keys(inRow: 1)
                    let near = mirrored ? top[1] : top[8], far = mirrored ? top[9] : top[0]
                    XCTAssertGreaterThan(far.visualFrame.minY, near.visualFrame.minY + 6, "\(name): the far end hangs lower")
                    // Every point of the deck still belongs to a key.
                    for x in stride(from: CGFloat(1), to: width, by: 13) {
                        for y in stride(from: bent.deckTop + 1, to: bent.deckBottom, by: 7) {
                            XCTAssertNotNil(bent.hitKey(at: CGPoint(x: x, y: y)))
                        }
                    }
                    XCTAssertNotNil(YapGlideKeyboardGeometry(snapshot: bent))
                }
            }
        }
        let arc = try XCTUnwrap(YapThumbArcGeometry(
            samples: sweep(center: CGPoint(x: 350, y: 330), radius: 250, from: -.pi * 0.95, to: -.pi * 0.45), deckWidth: 393))
        XCTAssertFalse(layout(844, YapKeyLayoutOptions(thumbArc: arc), landscape: true).isCurved)
        XCTAssertFalse(layout(430, YapKeyLayoutOptions(splitsDeck: true, thumbArc: arc)).isCurved)
    }

    // MARK: - Radial key

    func testTheRadialKeyHasEightWaysAndAMiddle() {
        let key = YapRadialPunctuationKey()
        XCTAssertEqual(key.mark(for: key.selection(dx: 3, dy: -4)), ".")
        for sector in 0..<8 {
            let angle = CGFloat(sector) * .pi / 4
            let selection = key.selection(dx: 40 * sin(angle), dy: -40 * cos(angle))
            XCTAssertEqual(selection, .sector(sector))
            XCTAssertEqual(key.mark(for: selection), YapRadialPunctuationKey.defaultMarks[sector])
        }
        XCTAssertEqual(key.selection(dx: 300, dy: 0), .cancelled)
        XCTAssertNil(key.mark(for: .cancelled))
        XCTAssertEqual(key.selection(dx: .nan, dy: 0), .cancelled)
        // Just over the line to the next: still on the one it was on.
        let over = CGFloat(25) * .pi / 180
        XCTAssertEqual(key.selection(dx: 40 * sin(over), dy: -40 * cos(over)), .sector(1))
        XCTAssertEqual(key.selection(dx: 40 * sin(over), dy: -40 * cos(over), current: .sector(0)), .sector(0))
        XCTAssertEqual(YapRadialPunctuationKey(marks: ["#", ""]).marks.count, 8)
        XCTAssertEqual(YapRadialPunctuationKey(marks: ["#", ""]).marks[1], "!")
    }

    // MARK: - Keycap craft

    func testColorwayShapeAndLegendsAreChosenApart() {
        for theme in YapKeyboardThemeID.allCases {
            for isDark in [false, true] {
                let plain = YapKeyboardTheme.variant(theme, isDark: isDark)
                XCTAssertEqual(YapKeycapCraftConfig.default.variant(theme: theme, isDark: isDark), plain, "\(theme)")
                for profile in YapKeycapProfile.allCases {
                    let made = YapKeycapCraftConfig(profile: profile).variant(theme: theme, isDark: isDark)
                    XCTAssertEqual(made.surface, profile.surface)
                    XCTAssertEqual(made.alpha, plain.alpha, "the color is not the shape's")
                }
            }
        }
        var craft = YapKeycapCraftConfig(colorway: .bramsOrange, legendStyle: .centered, legendFont: .monospaced)
        craft.accents = YapEditionAccents(action: YapAccentTint(0xFF5A1F), space: YapAccentTint(0x101010), delete: YapAccentTint(0xFFFFFF))
        craft.seams = YapSeamTuning(keyGap: 3, cornerRadius: 99, frostTint: -1)
        let made = craft.variant(theme: .blank, isDark: true)
        XCTAssertEqual(made.themeID, .bramsOrange)
        XCTAssertEqual(made.legendDesign, .monospaced)
        XCTAssertFalse(made.hidesLetterLegends)
        XCTAssertEqual(made.cornerRadius, 14)
        XCTAssertEqual(craft.seams.frostTint, 0)
        XCTAssertEqual(made.space.fill, YapThemeColor(0x101010))
        for finish in [made.action, made.space, made.delete] {
            XCTAssertGreaterThan(finish.legend.contrast(against: finish.fill), YapKeyboardLegibility.symbol)
        }
        XCTAssertEqual(YapLegendStyle.sidePrint.resolved(for: .pbtDish), .sidePrint)
        XCTAssertEqual(YapLegendStyle.sidePrint.resolved(for: .flatGlass), .bottomCenter, "no wall to print on")
    }

    func testTheSmallChoicesOfTheKeycaps() {
        XCTAssertEqual(YapLegendCaseBehavior.alwaysCapitals.legend(for: "q", isShifted: false).text, "Q")
        XCTAssertEqual(YapLegendCaseBehavior.caseReactive.legend(for: "q", isShifted: false).text, "q")
        XCTAssertEqual(YapLegendCaseBehavior.caseReactive.legend(for: "q", isShifted: true).text, "Q")
        XCTAssertLessThan(YapLegendCaseBehavior.smallCaps.legend(for: "q", isShifted: false).scale, 1)
        XCTAssertEqual([false, true].map(YapSubLegendDensity.onHold.isShown), [false, true])
        XCTAssertFalse(YapKeyCalloutStyle.noneDeepTravel.showsCallout)
        XCTAssertGreaterThan(YapKeyCalloutStyle.noneDeepTravel.keyTravel, YapKeyCalloutStyle.balloon.keyTravel)
        XCTAssertEqual(YapSuggestionBarDress.embossedLabelMaker.display("hello"), "HELLO")

        XCTAssertEqual(YapRowSculpt.cherry.tiltDegrees(letterRow: 0), 9)
        XCTAssertEqual(YapRowSculpt.cherry.tiltDegrees(letterRow: 3), -8)
        XCTAssertEqual(YapRowSculpt(top: 80).shading(letterRow: 0), 1, accuracy: 1e-9)
        var artisans = YapArtisanKeys(return: .knurledBrass)
        artisans[.mic] = .shutterButton
        XCTAssertEqual(artisans.material(for: .return), .knurledBrass)
        XCTAssertEqual(artisans.material(for: .mic), .shutterButton)
        XCTAssertEqual(artisans.material(for: .character), .none)

        for ink in YapReactiveInk.allCases {
            XCTAssertEqual(ink.intensity(at: ink.duration), 0)
            XCTAssertEqual(ink.intensity(at: -1), 0)
            for step in 0..<50 {
                XCTAssertTrue((0...1).contains(ink.intensity(at: ink.duration * Double(step) / 50)), "\(ink) \(step)")
            }
        }
        XCTAssertEqual(YapReactiveInk.lampAfterglow.intensity(at: 0), 1)

        var spacebar = YapEngravedSpacebar(mode: .customText, text: "two\nlines")
        XCTAssertEqual(spacebar.legend(language: "en-US"), "two lines")
        spacebar.setText(String(repeating: "x", count: 90))
        XCTAssertEqual(spacebar.text.count, YapEngravedSpacebar.maximumTextLength)
        XCTAssertEqual(YapEngravedSpacebar(mode: .language).legend(language: "fr-FR"), "français")
        XCTAssertNil(YapEngravedSpacebar().legend(language: "en"))
        let line = YapEngravedSpacebar(mode: .liveVUHairline)
        XCTAssertLessThan(line.hairline(level: 0, phase: .listening(hold: true))!, line.hairline(level: 1, phase: .listening(hold: true))!)
        XCTAssertNil(YapEngravedSpacebar().hairline(level: 1, phase: .listening(hold: true)))
    }

    func testUnderglowIsForTheDarkAndForAVoice() throws {
        let glow = YapUnderglow(isEnabled: true, intensity: 1)
        XCTAssertNil(glow.glow(phase: .listening(hold: false), isDark: false, time: 0))
        XCTAssertNil(glow.glow(phase: .ready, isDark: true, time: 0))
        XCTAssertNil(YapUnderglow().glow(phase: .listening(hold: false), isDark: true, time: 0))
        let low = try XCTUnwrap(glow.glow(phase: .listening(hold: false), isDark: true, time: 0))
        let high = try XCTUnwrap(glow.glow(phase: .listening(hold: false), isDark: true, time: 1.6))
        XCTAssertLessThan(low.intensity, high.intensity, "it breathes")
        XCTAssertEqual(
            glow.glow(phase: .processing, isDark: true, time: 0, reducesMotion: true),
            glow.glow(phase: .processing, isDark: true, time: 0.9, reducesMotion: true))
    }

    func testHomingTicksOnceOnEachHomeKey() {
        var homing = YapHapticHoming()
        XCTAssertFalse(homing.moved(over: "d", at: 0))
        XCTAssertTrue(homing.moved(over: "f", at: 0.1))
        XCTAssertFalse(homing.moved(over: "f", at: 0.3))
        XCTAssertFalse(homing.moved(over: "g", at: 0.4))
        XCTAssertTrue(homing.moved(over: "J", at: 0.5))
        homing.lifted()
        XCTAssertTrue(homing.moved(over: "j", at: 0.9))
        var dvorak = YapHapticHoming(layout: .dvorak)
        XCTAssertFalse(dvorak.moved(over: "f", at: 0))
        XCTAssertTrue(dvorak.moved(over: "u", at: 1))
    }

    // MARK: - Patina and Graduated Blank

    func testPatinaIsOffUntilAskedForAndCanBeReset() throws {
        var tracker = YapKeycapPatinaTracker()
        tracker.recordPress("e", isSensitiveField: false)
        XCTAssertEqual(tracker.counts, [:], "off by default")
        tracker.isEnabled = true
        tracker.recordPress("e", times: 4_000, isSensitiveField: true)
        XCTAssertEqual(tracker.shine(for: "e"), 0, "nothing is counted in a password")
        tracker.recordPress("E", times: 4_000, isSensitiveField: false)
        tracker.recordPress("z", times: 100, isSensitiveField: false)
        XCTAssertEqual(tracker.shine(for: "e"), 1 - exp(-1), accuracy: 1e-9)
        XCTAssertLessThan(tracker.shine(for: "z"), 0.05)
        tracker.recordPress("e", times: .max, isSensitiveField: false)
        XCTAssertLessThanOrEqual(tracker.shine(for: "e"), 1)
        XCTAssertEqual(try roundTrip(tracker), tracker)
        tracker.isEnabled = false
        XCTAssertEqual(tracker.shine(for: "e"), 0)
        tracker.isEnabled = true
        tracker.reset()
        XCTAssertEqual(tracker.shine(for: "e"), 0)

        // From what the user types most, and only on to new keycaps.
        tracker.seed(from: ["see": 100, "x": .nan])
        XCTAssertEqual(tracker.counts, ["s": 100, "e": 200])
        tracker.seed(from: ["zoo": 500])
        XCTAssertNil(tracker.counts["z"])
        let model = YapPersonalKeyboardModel(storageURL: nil)
        for _ in 0..<5 { model.recordWord("yapping", isSensitiveField: false) }
        var seeded = YapKeycapPatinaTracker(isEnabled: true)
        seeded.seed(from: model)
        XCTAssertGreaterThan(seeded.shine(for: "p"), seeded.shine(for: "y"))
    }

    func testMasteredKeysGoBlankAndMissedOnesDoNot() {
        var history = YapKeyAccuracyHistory()
        for index in 0..<500 {
            history.record("e", missed: false, isSensitiveField: false)
            history.record("p", missed: index % 8 == 0, isSensitiveField: false)
        }
        for _ in 0..<20 { history.record("z", missed: false, isSensitiveField: false) }
        history.record("q", missed: true, isSensitiveField: true)
        let opacities = YapGraduatedBlankCalculator.opacities(history: history)
        XCTAssertEqual(opacities.count, 26)
        XCTAssertEqual(opacities["e"]!, 0, accuracy: 1e-9)
        XCTAssertEqual(opacities["p"], 1, "missed one time in eight")
        XCTAssertEqual(opacities["z"], 1, "still new")
        XCTAssertNil(history.record(for: "q"))
        XCTAssertEqual(YapGraduatedBlankCalculator.opacity(for: history.record(for: "e"), floor: 0.2), 0.2, accuracy: 1e-9)
        // It fades with practice, never comes and goes.
        var last = 1.0
        for presses in stride(from: 0.0, through: 600, by: 20) {
            let opacity = YapGraduatedBlankCalculator.opacity(for: .init(presses: presses, misses: 0))
            XCTAssertLessThanOrEqual(opacity, last)
            last = opacity
        }
        // A key that is missed again comes back.
        for _ in 0..<80 { history.record("e", missed: true, isSensitiveField: false) }
        XCTAssertGreaterThan(YapGraduatedBlankCalculator.opacity(for: history.record(for: "e")), 0.9)
        XCTAssertLessThanOrEqual(history.record(for: "e")!.presses, YapKeyAccuracyHistory.memory)
    }

    func testKeycapWearIsKeptAndReset() throws {
        let store = try makeStore()
        XCTAssertEqual(store.loadKeycapWear(), YapKeycapWear())
        try store.updateKeycapWear {
            $0.patina.isEnabled = true
            $0.patina.recordPress("a", times: 9, isSensitiveField: false)
            $0.accuracy.record("a", missed: true, isSensitiveField: false)
        }
        XCTAssertEqual(store.loadKeycapWear().patina.counts, ["a": 9])
        try store.resetKeycapWear()
        XCTAssertEqual(store.loadKeycapWear().patina, YapKeycapPatinaTracker(isEnabled: true))
        XCTAssertEqual(store.loadKeycapWear().accuracy.records, [:])
    }

    // MARK: - Command bar

    func testTheBarIsTheUsersToArrange() throws {
        var bar = YapCommandBarLayout()
        let everything = YapCommandBarLayout.Context(
            canUndo: true, hasMathResult: true, hasClipboard: true, offersPocket: true, offersReply: true)
        XCTAssertEqual(bar.visibleModules(in: everything), [.mic, .suggestions, .snippets, .catchUp], "as it always was")
        for module in YapCommandBarModule.allCases { bar.set(module, isOn: true) }
        bar.move(.toneDial, to: 0)
        XCTAssertEqual(bar.slots.count, YapCommandBarModule.allCases.count)
        XCTAssertEqual(bar.visibleModules(in: everything).first, .toneDial)
        XCTAssertEqual(Set(bar.visibleModules(in: everything)), Set(YapCommandBarModule.allCases))
        var locked = everything
        locked.isPrivacyLocked = true
        XCTAssertFalse(bar.visibleModules(in: locked).contains(where: \.isPrivate))
        XCTAssertEqual(
            bar.visibleModules(in: .init(allowsSuggestions: false, isSensitiveField: true, hasClipboard: true)), [.mic, .cursorNudge])

        for width in [CGFloat(320), 393, 430, 844] {
            let places = bar.placements(in: everything, size: CGSize(width: width, height: 44))
            XCTAssertTrue(places.contains { $0.module == .mic })
            let suggestions = try XCTUnwrap(places.first { $0.module == .suggestions })
            XCTAssertGreaterThanOrEqual(suggestions.frame.width, 132)
            for (one, next) in zip(places, places.dropFirst()) { XCTAssertLessThan(one.frame.maxX, next.frame.minX) }
            XCTAssertLessThanOrEqual(places.last!.frame.maxX, width)
        }
        XCTAssertEqual(try roundTrip(bar), bar)
        // A module this build has never heard of goes, and one that is missing is put last, off.
        let other = try JSONDecoder().decode(
            YapCommandBarLayout.self, from: Data(#"{"slots":[{"module":"hologram","isOn":true},{"module":"catchUp","isOn":true}]}"#.utf8))
        XCTAssertEqual(other.slots.count, 11)
        XCTAssertEqual(other.visibleModules(in: everything), [.catchUp])
    }

    func testTheProofStrip() {
        var strip = YapProofStrip()
        XCTAssertEqual(strip.flick(dx: 0, dy: 90), .none)
        strip.land("Meet Shivon, at  noon. ")
        XCTAssertEqual(strip.text, "Meet Shivon, at  noon. ")
        XCTAssertEqual(strip.words.count, 4)
        XCTAssertFalse(strip.replace(with: "x"), "no word was tapped")
        strip.tapWord(1)
        XCTAssertEqual(strip.state, .replacing(word: 1))
        XCTAssertTrue(strip.replace(with: "siobhan"))
        XCTAssertEqual(strip.text, "Meet Siobhan, at  noon. ")
        XCTAssertEqual(strip.flick(dx: 10, dy: 12), .none)
        XCTAssertEqual(strip.flick(dx: 40, dy: 0), .none, "right is nothing")
        XCTAssertEqual(strip.flick(dx: 5, dy: 40), .insert("Meet Siobhan, at  noon. "))
        XCTAssertEqual(strip.state, .empty)

        strip.land("one")
        strip.land("two")
        XCTAssertEqual(strip.flick(dx: -40, dy: 5), .discard("one two"))
        XCTAssertTrue(strip.restoreDiscarded())
        XCTAssertEqual(strip.insert(), .insert("one two"))
        strip.land("  ")
        XCTAssertEqual(strip.state, .empty)
        strip.land("secret")
        strip.reset()
        XCTAssertNil(strip.discarded)
        XCTAssertFalse(strip.restoreDiscarded())
    }

    func testMeterPillsShelvesAndTabs() throws {
        var meter = YapInstrumentMeter()
        for _ in 0..<60 { meter.advance(level: 1, by: 1 / 60.0) }
        XCTAssertGreaterThan(meter.needleAngle, 44)
        XCTAssertEqual(meter.ladder(of: 10).lit, 10)
        XCTAssertGreaterThan(meter.platterAngle, 180)
        for _ in 0..<18 { meter.advance(level: 0, by: 1 / 60.0) }
        XCTAssertNotNil(meter.ladder(of: 10).peak, "the peak lamp stays on")
        XCTAssertEqual(meter.history.count, YapInstrumentMeter.historyLength)
        XCTAssertEqual(meter.matrix(columns: 60, rows: 5).count, 60)
        XCTAssertTrue(meter.trace(points: 80).allSatisfy { abs($0) <= 1 })
        meter.advance(level: .nan, by: .infinity)
        XCTAssertTrue(meter.needle.isFinite && meter.platterAngle.isFinite)

        XCTAssertEqual(YapSelectionPill.offered([.copy, .bold, .cleanLinks], selection: "hi", hasFullAccess: false, isSensitiveField: false), [.bold])
        XCTAssertEqual(YapSelectionPill.offered(YapSelectionPill.allCases, selection: "hi", hasFullAccess: true, isSensitiveField: true), [])
        XCTAssertEqual(YapSelectionPill.bold.edit, .bold)

        let snippets = ["a", "b", "c"].map { YapSnippet(label: $0, trigger: $0, expansion: $0) }
        var shelves = YapSnippetShelves([.chat: [snippets[2].id, snippets[2].id]])
        XCTAssertEqual(shelves.snippets(for: .chat, from: snippets).map(\.label), ["c", "a", "b"])
        XCTAssertEqual(shelves.snippets(for: .email, from: snippets).map(\.label), ["a", "b", "c"])
        XCTAssertEqual(try roundTrip(shelves), shelves)
        shelves.set([], for: .chat)
        XCTAssertEqual(shelves, YapSnippetShelves())
        XCTAssertEqual(YapSnippetPlace(keyboardType: .default, returnKeyType: .send), .chat)
        XCTAssertEqual(YapSnippetPlace(keyboardType: .emailAddress, returnKeyType: .next), .email)
        XCTAssertEqual(YapSnippetPlace(keyboardType: .webSearch, returnKeyType: .default), .search)

        var tabs = YapDrawerTabLayout()
        XCTAssertEqual(tabs.tabs(isPrivacyLocked: false), YapKeyboardDrawer.allCases)
        tabs.move(.stickers, to: 0)
        tabs.setHidden(true, .emoji)
        XCTAssertEqual(tabs.tabs(isPrivacyLocked: false), [.stickers, .kaomoji, .clipboard, .notes])
        XCTAssertEqual(tabs.tabs(isPrivacyLocked: true), [.kaomoji])
        tabs.setHidden(true, .kaomoji)
        XCTAssertEqual(tabs.tabs(isPrivacyLocked: true).count, 1, "never none")
        XCTAssertEqual(try roundTrip(tabs), tabs)
    }

    func testTheBarBreathes() {
        var bar = YapBreathingBar()
        XCTAssertEqual(bar.height(full: 44, at: 0), 44)
        for index in 0..<4 { bar.keyTyped(at: Double(index) * 0.15) }
        XCTAssertEqual(bar.height(full: 44, at: 0.5), 44, "four keys are no burst")
        for index in 4..<12 { bar.keyTyped(at: Double(index) * 0.15) }
        XCTAssertEqual(bar.height(full: 44, at: 1.7), 44 * 0.62, accuracy: 0.01)
        XCTAssertTrue(bar.isMoving(at: 1.7))
        XCTAssertEqual(bar.height(full: 44, at: 3), 44, accuracy: 0.01, "whole again after a pause")
        XCTAssertFalse(bar.isMoving(at: 3))
        bar.keyTyped(at: 3)
        XCTAssertEqual(bar.height(full: 44, at: 3.05), 44, accuracy: 0.01)
    }

    // MARK: - Gestures

    func testTheGestureMap() throws {
        let context = YapGestureContext(hasSelection: false)
        for gesture in YapKeyboardGesture.allCases {
            XCTAssertNil(YapGestureResolver.action(for: gesture, map: .default, context: context), "nothing is mapped at first")
        }
        var map = YapGestureMapConfig.suggested
        XCTAssertEqual(YapGestureResolver.action(for: .deleteUp, map: map, context: context), .deleteSentence)
        XCTAssertNil(YapGestureResolver.action(for: .shiftFlickUp, map: map, context: context), "nothing is selected")
        XCTAssertNil(YapGestureResolver.action(for: .deleteUp, map: map, context: .init(isSensitiveField: true)))
        map[.returnHold] = .paste
        XCTAssertNil(YapGestureResolver.action(for: .returnHold, map: map, context: .init(hasFullAccess: false)))
        XCTAssertEqual(YapGestureResolver.action(for: .returnHold, map: map, context: context), .paste)
        XCTAssertEqual(try roundTrip(map), map)
        map[.returnHold] = .none
        XCTAssertEqual(map, .suggested)

        XCTAssertEqual(YapGestureResolver.flick(from: .space, dx: 4, dy: -30), .spaceUp)
        XCTAssertEqual(YapGestureResolver.flick(from: .space, dx: 4, dy: 30), .spaceDown)
        XCTAssertNil(YapGestureResolver.flick(from: .space, dx: 40, dy: -30), "along Space moves the cursor")
        XCTAssertNil(YapGestureResolver.flick(from: .delete, dx: 0, dy: -10))
        XCTAssertEqual(YapGestureResolver.flick(from: .return, dx: 0, dy: -30), .returnSlideUp)
        XCTAssertNil(YapGestureResolver.flick(from: .character, dx: 0, dy: -30))
        XCTAssertEqual(YapGestureResolver.hold(on: .return, for: 0.5, moved: 2), .returnHold)

        var taps = YapTapCounter()
        XCTAssertFalse(taps.tapped(at: 1))
        XCTAssertTrue(taps.tapped(at: 1.2))
        XCTAssertFalse(taps.tapped(at: 1.3), "a third begins again")
        XCTAssertFalse(taps.isSingle(at: 1.4))
        XCTAssertTrue(taps.isSingle(at: 2))
        XCTAssertFalse(taps.isSingle(at: 3))
        XCTAssertFalse(taps.tapped(at: 4))
        XCTAssertFalse(taps.tapped(at: 5), "too late to be the second")
        XCTAssertTrue(taps.tapped(at: 5.1))
        XCTAssertTrue(YapTapCounter.isTwoFingerTap(began: 1, 1.03, ended: 1.15, moved: 3))
        XCTAssertFalse(YapTapCounter.isTwoFingerTap(began: 1, 1.2, ended: 1.25, moved: 3))
    }

    func testSentencesGoOutAndComeBack() throws {
        func last(_ text: String) -> String { String(text.suffix(YapSentenceTape.sentenceLength(in: text))) }
        XCTAssertEqual(last("Hello there. How are you"), "How are you")
        XCTAssertEqual(last("Hello there. How are you? "), "How are you? ")
        XCTAssertEqual(last("One line\nand another"), "and another")
        XCTAssertEqual(last("I saw Dr. Smith today"), "I saw Dr. Smith today", "an abbreviation ends nothing")
        XCTAssertEqual(last("only this"), "only this")
        XCTAssertEqual(last("  "), "  ")
        XCTAssertEqual(last(""), "")

        var tape = YapSentenceTape()
        var text = "First one. Second one. Third"
        for expected in ["Third", "Second one. "] {
            let wipe = try XCTUnwrap(tape.wipe(contextBefore: text, documentIdentifier: "a"))
            XCTAssertEqual(wipe.removed, expected)
            text.removeLast(wipe.deleteCount)
        }
        XCTAssertEqual(text, "First one. ")
        while let back = tape.restore(contextBefore: text, documentIdentifier: "a") { text += back }
        XCTAssertEqual(text, "First one. Second one. Third")

        _ = tape.wipe(contextBefore: text, documentIdentifier: "a")
        XCTAssertNil(tape.restore(contextBefore: "something else", documentIdentifier: "a"))
        XCTAssertFalse(tape.canRestore)
        _ = tape.wipe(contextBefore: text, documentIdentifier: "a")
        XCTAssertNil(tape.restore(contextBefore: "First one. Second one. ", documentIdentifier: "b"), "another field")

        // The tape's own Undo goes back over a wipe as over any deletion.
        var journal = YapTapeJournalEngine()
        journal.sync(YapTapeField(documentIdentifier: "a", contextBeforeInput: text))
        let wipe = try XCTUnwrap(tape.wipe(contextBefore: text, documentIdentifier: "a"))
        journal.noteTyping(deleted: wipe.removed, inserted: "")
        let left = String(text.dropLast(wipe.deleteCount))
        XCTAssertEqual(
            journal.undo(in: YapTapeField(documentIdentifier: "a", contextBeforeInput: left)),
            .edit(YapTapeStepEdit(deleteBackwardCount: 0, insertText: "Third", targetIndex: 0)))

        XCTAssertEqual(YapReturnSlide.newline(returnKeyType: .default), "\n")
        XCTAssertEqual(YapReturnSlide.newline(returnKeyType: .send), "\u{2028}")
    }

    func testSpaceLeaderChords() throws {
        let snapshot = layout(393, .default)
        let space = snapshot.center(of: .space)
        var config = YapSpaceLeaderConfig(isEnabled: true, address: "1 Main St")
        config.bind("G", to: .text("good morning"))
        config.bind("??", to: .email)
        XCTAssertEqual(Set(config.bindings.keys), ["e", "a", "t", "g"])

        func chord(_ letter: String, after delay: TimeInterval = 0.3) -> YapLeaderBinding? {
            var engine = YapSpaceLeaderChordEngine(config: config)
            engine.began(at: space, time: 0)
            engine.moved(to: CGPoint(x: space.x + 2, y: space.y - 45), time: delay, in: snapshot)
            engine.moved(to: snapshot.center(letter), time: delay + 0.1, in: snapshot)
            return engine.ended()
        }
        XCTAssertEqual(chord("e"), .email)
        XCTAssertEqual(chord("a"), .address)
        XCTAssertEqual(chord("t"), .timestamp)
        XCTAssertEqual(chord("g"), .text("good morning"))
        XCTAssertNil(chord("q"), "nothing is bound to it")
        XCTAssertNil(chord("e", after: 0.05), "a flick is not a hold")

        var trackpad = YapSpaceLeaderChordEngine(config: config)
        trackpad.began(at: space, time: 0)
        XCTAssertEqual(trackpad.moved(to: CGPoint(x: space.x + 30, y: space.y), time: 0.4, in: snapshot), .trackpad)
        trackpad.moved(to: snapshot.center("e"), time: 0.6, in: snapshot)
        XCTAssertNil(trackpad.ended())
        var off = YapSpaceLeaderChordEngine()
        off.began(at: space, time: 0)
        XCTAssertEqual(off.state, .idle)

        let snippet = YapSnippet(label: "s", trigger: ";s", expansion: "Best, R")
        config.bind("s", to: .snippet(snippet.id))
        func text(_ binding: YapLeaderBinding) -> String? {
            YapSpaceLeaderChordEngine.text(
                for: binding, config: config, savedEmail: "a@b.co", snippets: [snippet],
                now: Date(timeIntervalSince1970: 1_800_000_000), locale: Locale(identifier: "en_US"))
        }
        XCTAssertEqual(text(.email), "a@b.co")
        XCTAssertEqual(text(.address), "1 Main St")
        XCTAssertEqual(text(.snippet(snippet.id)), "Best, R")
        XCTAssertNil(text(.snippet(UUID())))
        XCTAssertTrue(try XCTUnwrap(text(.timestamp)).contains("2027"))
        XCTAssertEqual(try roundTrip(config), config)
    }

    // MARK: - Sound and feel

    private func energy(_ samples: [Float]) -> Double { samples.reduce(0) { $0 + Double($1 * $1) } }

    func testEveryPackHasASwitchVoice() throws {
        let engine = YapKeySwitchAudioEngine()
        let config = YapKeySwitchVoiceConfig(isEnabled: true, humanizesPitch: false)
        for pack in YapSoundPack.allCases {
            var downs: [YapKeyZone: YapKeySwitchSound] = [:]
            for zone in YapKeyZone.allCases {
                let down = try XCTUnwrap(engine.sound(zone: zone, stroke: .down, pack: pack, config: config))
                let up = try XCTUnwrap(engine.sound(zone: zone, stroke: .up, pack: pack, config: config))
                for sound in [down, up] {
                    XCTAssertEqual(sound.left.count, sound.right.count)
                    XCTAssertTrue((0.02...0.25).contains(sound.duration), "\(pack) \(zone) \(sound.duration)")
                    XCTAssertTrue((sound.left + sound.right).allSatisfy { $0.isFinite && abs($0) <= 0.94 }, "\(pack) \(zone)")
                    XCTAssertGreaterThan(energy(sound.left), 0.001, "\(pack) \(zone)")
                }
                XCTAssertGreaterThan(energy(down.left), energy(up.left), "\(pack) \(zone): up is quieter")
                downs[zone] = down
            }
            XCTAssertGreaterThan(downs[.space]!.duration, downs[.alphas]!.duration, "\(pack): Space is lower, so longer")
            // With nothing changed a letter is the pack's own key.
            let press = pack.keySamples(for: .down)
            XCTAssertEqual(downs[.alphas]!.left.count, press.count)
            XCTAssertEqual(downs[.alphas]!.left[40], press[40] * 0.6, accuracy: 1e-4)
        }
    }

    func testPitchPanAndMix() throws {
        let engine = YapKeySwitchAudioEngine(seed: 1)
        var config = YapKeySwitchVoiceConfig(isEnabled: true)
        let lengths = Set((0..<60).compactMap { _ in
            engine.sound(zone: .alphas, stroke: .down, pack: .classic, config: config)?.left.count
        })
        XCTAssertEqual(lengths.count, YapKeySwitchAudioEngine.humanSteps, "no two presses quite alike")
        let plain = Double(YapSoundPack.classic.samples(for: .press).count)
        XCTAssertTrue(lengths.allSatisfy { abs(Double($0) / plain - 1) < 0.02 }, "and none far off")

        config.humanizesPitch = false
        func levels(_ x: Double) throws -> (left: Double, right: Double) {
            let sound = try XCTUnwrap(engine.sound(zone: .alphas, stroke: .down, pack: .walnut, config: config, x: x))
            return (energy(sound.left), energy(sound.right))
        }
        let left = try levels(-1), middle = try levels(0), right = try levels(1)
        XCTAssertGreaterThan(left.left, left.right * 5)
        XCTAssertGreaterThan(left.right, 0, "never hard over")
        XCTAssertEqual(middle.left, middle.right, accuracy: 1e-6)
        XCTAssertGreaterThan(right.right, right.left * 5)
        XCTAssertEqual(left.left + left.right, middle.left + middle.right, accuracy: 0.02 * middle.left, "equal power")
        config.pansStereo = false
        XCTAssertEqual(try levels(-1).left, try levels(-1).right, accuracy: 1e-6)

        let deck = layout(393, .default)
        XCTAssertLessThan(YapKeySwitchAudioEngine.panPosition(of: deck.typing("q"), in: deck), -0.85)
        XCTAssertGreaterThan(YapKeySwitchAudioEngine.panPosition(of: deck.typing("p"), in: deck), 0.85)

        config.mixer[.delete].gain = 0
        XCTAssertNil(engine.sound(zone: .delete, stroke: .down, pack: .classic, config: config))
        config.playsUpStroke = false
        XCTAssertNil(engine.sound(zone: .alphas, stroke: .up, pack: .classic, config: config))
        XCTAssertEqual(YapKeyZone(role: .shift), .modifiers)
        // An octave up is half as long.
        XCTAssertEqual(YapKeySwitchAudioEngine.resampled([Float](repeating: 0.5, count: 101), by: 2).count, 51)
    }

    func testTheKeysAreSilentWhileSomethingIsRecorded() {
        var config = YapKeySwitchVoiceConfig(isEnabled: true)
        XCTAssertFalse(YapKeySoundGate.isAudible(.default, in: .init()), "off by default")
        XCTAssertTrue(YapKeySoundGate.isAudible(config, in: .init()))
        XCTAssertFalse(YapKeySoundGate.isAudible(config, in: .init(isRecordingMeeting: true)))
        XCTAssertFalse(YapKeySoundGate.isAudible(config, in: .init(isAmbientListening: true, isOnHeadphones: true)))
        config.hushesWhileRecording = false
        XCTAssertTrue(YapKeySoundGate.isAudible(config, in: .init(isRecordingMeeting: true)))
        XCTAssertFalse(YapKeySoundGate.isAudible(config, in: .init(isDictating: true)), "never into a dictation")
        config.headphonesOnly = true
        XCTAssertFalse(YapKeySoundGate.isAudible(config, in: .init()))
        XCTAssertTrue(YapKeySoundGate.isAudible(config, in: .init(isOnHeadphones: true)))
    }

    func testTheGeigerSpeedsUp() {
        var geiger = YapDeleteGeiger()
        var ticks: [YapDeleteGeiger.Tick] = []
        for frame in 0...240 { ticks += geiger.due(held: Double(frame) / 60) }
        XCTAssertEqual(ticks.first?.time, 0)
        for (one, next) in zip(ticks, ticks.dropFirst()) { XCTAssertGreaterThanOrEqual(next.pitch, one.pitch) }
        let gaps = zip(ticks, ticks.dropFirst()).map { $1.time - $0.time }
        XCTAssertEqual(gaps.first!, YapDeleteGeiger.slowest, accuracy: 1e-9)
        XCTAssertEqual(gaps.last!, YapDeleteGeiger.fastest, accuracy: 1e-9)
        for (one, next) in zip(gaps, gaps.dropFirst()) { XCTAssertLessThanOrEqual(next, one + 1e-9) }
        XCTAssertEqual(ticks.last?.pitch, YapDeleteGeiger.highestPitch)
        XCTAssertLessThan(geiger.due(held: 60).count, 12, "what was missed is not made up for all at once")
        XCTAssertEqual(geiger.due(held: .nan), [])
    }

    func testFeedbackFadesInFlowAndReturnsOnAStumble() {
        var flow = YapFlowFade()
        var time = 0.0
        for _ in 0..<30 { flow.keyPressed(at: time); time += 0.15 }
        XCTAssertEqual(flow.level, YapFlowFade.quietest)
        XCTAssertEqual(flow.keyPressed(at: time, isCorrection: true), 1, "a stumble")
        for _ in 0..<30 { time += 0.15; flow.keyPressed(at: time) }
        XCTAssertEqual(flow.level, YapFlowFade.quietest)
        XCTAssertEqual(flow.keyPressed(at: time + 2), 1, "a pause")
        flow.reset()
        // Fast but in fits and starts is no flow.
        for index in 0..<30 { time += index % 2 == 0 ? 0.05 : 0.4; flow.keyPressed(at: time) }
        XCTAssertGreaterThan(flow.level, 0.9)
    }

    func testStrikeProxy() {
        XCTAssertEqual(YapStrikeProxy.intensity(majorRadius: 0, dwell: 1), 0.35, accuracy: 1e-9)
        XCTAssertEqual(YapStrikeProxy.intensity(majorRadius: 40, dwell: 0.01), 1, accuracy: 1e-9)
        XCTAssertGreaterThan(YapStrikeProxy.intensity(majorRadius: 14, dwell: 0.05), YapStrikeProxy.intensity(majorRadius: 14, dwell: 0.15))
        XCTAssertGreaterThan(YapStrikeProxy.intensity(majorRadius: 18), YapStrikeProxy.intensity(majorRadius: 9))
        XCTAssertTrue(YapStrikeProxy.intensityRange.contains(YapStrikeProxy.intensity(majorRadius: .nan, dwell: .nan)))
    }

    // MARK: - Fields

    private func field(
        _ returnKey: YapReturnKeyType = .default, type: YapKeyboardType = .default, content: String? = nil,
        document: String? = nil, secure: Bool = false
    ) -> YapFieldProfileEngine.Field {
        YapFieldProfileEngine.Field(
            fingerprint: YapFieldFingerprint(
                keyboardType: type, returnKeyType: returnKey, textContentType: content, documentIdentifier: document),
            keyboardType: type, returnKeyType: returnKey, isSecure: secure)
    }

    func testFingerprints() {
        let one = field(.send, document: "A").fingerprint
        XCTAssertEqual(one, field(.send, document: "A").fingerprint)
        XCTAssertEqual(one.kind, field(.send, document: "B").fingerprint.kind)
        XCTAssertNotEqual(one.document, field(.send, document: "B").fingerprint.document)
        XCTAssertNil(field(.send).fingerprint.document)
        let kinds = [
            field(), field(.send), field(type: .twitter), field(content: "name"),
        ].map(\.fingerprint.kind) + [
            YapFieldFingerprint(keyboardType: .default, returnKeyType: .default, autocapitalization: .words).kind
        ]
        XCTAssertEqual(Set(kinds).count, kinds.count)
        // The same on every launch: it is what is written to disk.
        XCTAssertEqual(field().fingerprint.kind, YapDocumentAnchor.hash("0|0|0:|-"))
    }

    func testFieldsAreRemembered() throws {
        var book = YapFieldProfileBook()
        let chat = field(.send, document: "A").fingerprint, other = field(.send, document: "B").fingerprint
        XCTAssertTrue(book.remember(.fieldsLikeThis, for: chat, isSensitiveField: false) { $0.tone = .verbatim })
        XCTAssertTrue(book.remember(.thisField, for: chat, isSensitiveField: false) { $0.tone = .bullets })
        XCTAssertEqual(book.profile(for: chat).tone, .bullets)
        XCTAssertEqual(book.profile(for: other).tone, .verbatim)
        XCTAssertNil(book.profile(for: field().fingerprint).tone)
        XCTAssertFalse(book.remember(.fieldsLikeThis, for: field().fingerprint, isSensitiveField: true) { $0.tone = .clean })
        XCTAssertFalse(book.remember(.thisField, for: field().fingerprint, isSensitiveField: false) { $0.tone = .clean })
        XCTAssertEqual(try roundTrip(book), book)
        book.forget(chat)
        XCTAssertEqual(book.count, 0)
        for index in 0..<300 {
            book.remember(.thisField, for: field(document: "\(index)").fingerprint, isSensitiveField: false) { $0.blend = 0.5 }
        }
        XCTAssertEqual(book.count, YapFieldProfileBook.capacity)

        let store = try makeStore()
        try store.updateFieldProfiles { $0 = book }
        XCTAssertEqual(store.loadFieldProfiles(), book)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(store.loadKeyboardProfile(now: now))
        let payload = YapKeyboardProfilePayload(preset: .terminal, appName: "Blink", setAt: now, lifetime: 60)
        try store.setKeyboardProfile(payload)
        XCTAssertEqual(store.loadKeyboardProfile(now: now.addingTimeInterval(30)), payload)
        XCTAssertNil(store.loadKeyboardProfile(now: now.addingTimeInterval(61)), "it ran out")
        try store.setKeyboardProfile(nil)
        XCTAssertNil(store.loadKeyboardProfile(now: now))
    }

    func testWhatAFieldIsGiven() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var config = YapFieldProfileConfig()
        func resolve(
            _ field: YapFieldProfileEngine.Field, book: YapFieldProfileBook = YapFieldProfileBook(),
            shortcut: YapKeyboardProfilePayload? = nil, _ conditions: YapFieldProfileEngine.Conditions? = nil
        ) -> YapResolvedFieldProfile {
            YapFieldProfileEngine.resolve(
                field: field, config: config, book: book, shortcut: shortcut, conditions: conditions ?? .init(now: now))
        }
        XCTAssertTrue(resolve(field(.send)).profile.isEmpty, "nothing changes until it is asked for")
        XCTAssertEqual(resolve(field(.send)).applied(to: .default), .default)

        config.returnKeyProfiles = true
        XCTAssertFalse(resolve(field(.send)).applied(to: .default).autoCapitalization)
        for key in [YapReturnKeyType.search, .go] {
            let search = resolve(field(key)).applied(to: .default)
            XCTAssertFalse(search.autoCapitalization)
            XCTAssertFalse(search.periodShortcut)
        }
        XCTAssertTrue(resolve(field()).applied(to: .default).periodShortcut)

        // The user's own choice is over Return's, and the Shortcut over both.
        var book = YapFieldProfileBook()
        book.remember(.fieldsLikeThis, for: field(.send).fingerprint, isSensitiveField: false) { $0.autoCapitalization = true }
        XCTAssertTrue(resolve(field(.send), book: book).applied(to: .default).autoCapitalization)
        let terminal = YapKeyboardProfilePayload(preset: .terminal, setAt: now)
        let shell = resolve(field(.send), book: book, shortcut: terminal).applied(to: .default)
        XCTAssertFalse(shell.autoCapitalization)
        XCTAssertFalse(shell.autoCorrection)
        XCTAssertEqual(shell.customization.layout.extraRows, [.terminal])
        // A profile never turns on what the user turned off.
        var off = YapKeyboardPreferences.default
        off.autoCapitalization = false
        XCTAssertFalse(resolve(field(.send), book: book).applied(to: off).autoCapitalization)

        // The lamp and the shutter.
        XCTAssertEqual(resolve(field()).learning, .active)
        XCTAssertEqual(resolve(field(), .init(isLearningEnabled: false, now: now)).learning, .paused)
        XCTAssertEqual(resolve(field(), .init(isPrivacyLocked: true, now: now)).learning, .off)
        XCTAssertEqual(resolve(field(secure: true)).learning, .off)
        XCTAssertEqual(resolve(field(secure: true)).micCap, .shutterClosed)
        XCTAssertEqual(resolve(field(), .init(isPrivacyLocked: true, now: now)).micCap, .open)
        config.closesShutterWhenLocked = true
        XCTAssertEqual(resolve(field(), .init(isPrivacyLocked: true, now: now)).micCap, .shutterClosed)

        // Notes only while a meeting is recorded, in a field to write in.
        config.meetingNotesProfile = true
        let meeting = YapFieldProfileEngine.Conditions(isMeetingRecording: true, now: now)
        XCTAssertFalse(resolve(field()).isTakingMeetingNotes)
        XCTAssertTrue(resolve(field(), meeting).putsHeardFirst)
        XCTAssertEqual(resolve(field(), meeting).applied(to: .default).customization.layout.rightOfSpace, .timestamp)
        XCTAssertFalse(resolve(field(.send), meeting).isTakingMeetingNotes)
        XCTAssertFalse(resolve(field(secure: true), meeting).isTakingMeetingNotes)
    }

    func testTheDarkroomSchedule() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func at(_ hour: Int, _ minute: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: hour, minute: minute)))
        }
        let night = YapDarkroomSchedule(isEnabled: true)
        for (hour, expected) in [(21, false), (22, true), (23, true), (0, true), (5, true), (6, false), (12, false)] {
            XCTAssertEqual(night.isActive(at: try at(hour), isDark: true, calendar: calendar), expected, "\(hour)")
        }
        XCTAssertFalse(night.isActive(at: try at(23), isDark: false, calendar: calendar))
        XCTAssertFalse(YapDarkroomSchedule().isActive(at: try at(23), isDark: true, calendar: calendar))
        let day = YapDarkroomSchedule(isEnabled: true, startMinute: 600, endMinute: 630, requiresDarkAppearance: false)
        XCTAssertTrue(day.isActive(at: try at(10, 29), isDark: false, calendar: calendar))
        XCTAssertFalse(day.isActive(at: try at(10, 30), isDark: false, calendar: calendar))
        for color in [YapThemeColor.white, YapThemeColor(0x3A8DDE), .black] {
            let lit = YapDarkroomSchedule.safelit(color)
            XCTAssertEqual(lit.blue, 0)
            XCTAssertLessThanOrEqual(lit.green, 0.061)
        }
    }

    func testMeetingNotes() {
        typealias Notes = YapMeetingNotesFormatter
        XCTAssertEqual(Notes.timestamp(754), "12:34")
        XCTAssertEqual(Notes.timestamp(3_754), "1:02:34")
        XCTAssertEqual(Notes.timestamp(.nan), "00:00")
        XCTAssertEqual(Notes.timestampEdit(elapsed: 5, contextBefore: "hello"), .init(deleteCount: 0, insert: " [00:05] "))
        XCTAssertEqual(Notes.timestampEdit(elapsed: 5, contextBefore: "a\n"), .init(deleteCount: 0, insert: "[00:05] "))
        XCTAssertEqual(Notes.returnEdit(contextBefore: "• ship it"), .init(deleteCount: 0, insert: "\n• "))
        XCTAssertEqual(Notes.returnEdit(contextBefore: "x\n  - sub"), .init(deleteCount: 0, insert: "\n  - "))
        XCTAssertEqual(Notes.returnEdit(contextBefore: "• ship it\n• "), .init(deleteCount: 2, insert: ""), "an empty one ends the list")
        XCTAssertNil(Notes.returnEdit(contextBefore: "plain"))
        XCTAssertEqual(Notes.openingBullet(contextBefore: "a\n"), "• ")
        XCTAssertNil(Notes.openingBullet(contextBefore: "a"))
    }

    // MARK: - Voice and keys

    func testVoiceModifiers() throws {
        typealias Engine = YapVoiceModifierEngine
        XCTAssertEqual(Engine.apply(.titleCase, to: "the lord of the rings, on iPhone"), "The Lord of the Rings, on iPhone")
        for (said, written) in [
            ("four one five", "415"), ("twenty three", "23"), ("two hundred and five people", "205 people"),
            ("nineteen eighty four", "1984"), ("one, two", "1, 2"), ("three thousand four hundred", "3400"),
            ("call five five five oh one two", "call 555012"), ("salt and pepper", "salt and pepper"), ("a hundred", "a hundred")
        ] {
            XCTAssertEqual(Engine.apply(.literalDigits, to: said), written, said)
        }
        for (said, written) in [
            ("foo dot bar open paren close paren", "foo.bar()"), ("x equals five plus y", "x = five + y"),
            ("if a double equals b", "if a == b"), ("user underscore name", "user_name"), ("hash include", "#include"),
            ("list open bracket zero close bracket semicolon", "list[zero];"), ("plain words", "plain words")
        ] {
            XCTAssertEqual(Engine.apply(.spokenSymbols, to: said), written, said)
        }
        XCTAssertEqual(Engine.apply(.emojiNames, to: "great job thumbs up!"), "great job 👍!")
        XCTAssertEqual(Engine.apply(.emojiNames, to: "nothing here at all"), "nothing here at all")

        var map = YapVoiceModifierMap()
        XCTAssertEqual(map.apply([.shift], to: "hello"), "hello", "off by default")
        map.isEnabled = true
        XCTAssertEqual(map.apply([.shift], to: "hello"), "Hello")
        XCTAssertEqual(map.apply([], to: "hello"), "hello")
        XCTAssertEqual(map.apply([.numbers, .shift], to: "room four one"), "Room 41")
        map[.shift] = .spokenSymbols
        XCTAssertEqual(map.apply([.shift], to: "a dot b"), "a.b")
        XCTAssertEqual(try roundTrip(map), map)
    }

    func testSpeakToPick() {
        let names = ["Siobhan", "Shawn", "Simon", "Sharon"]
        XCTAssertEqual(YapSpeakToPick.pick(heard: "Shivon", candidates: names)?.index, 0)
        XCTAssertEqual(YapSpeakToPick.pick(heard: "simon.", candidates: names)?.index, 2)
        XCTAssertEqual(YapSpeakToPick.pick(heard: "the second one", candidates: names)?.index, 1)
        XCTAssertEqual(YapSpeakToPick.pick(heard: "number three", candidates: names)?.index, 2)
        XCTAssertEqual(YapSpeakToPick.pick(heard: "last one", candidates: names)?.index, 3)
        XCTAssertNil(YapSpeakToPick.pick(heard: "number nine", candidates: names))
        XCTAssertNil(YapSpeakToPick.pick(heard: "refrigerator", candidates: names))
        XCTAssertNil(YapSpeakToPick.pick(heard: "", candidates: names))
        XCTAssertNil(YapSpeakToPick.pick(heard: "Simon", candidates: ["Simon", "Shawn"]), "two are a tap away")
        XCTAssertNil(YapSpeakToPick.pick(heard: "there", candidates: ["their", "they're", "house"]), "it could be either")
        XCTAssertEqual(YapSpeakToPick.pick(heard: "second", candidates: ["first", "minute", "second"])?.index, 2, "the word itself")
    }

    func testTheToneDialClicksFromNotchToNotch() {
        var dial = YapToneDial(setting: .clean)
        XCTAssertEqual(dial.drag(translation: 100), 0, "no finger is on it")
        dial.beginDrag()
        XCTAssertEqual(dial.drag(translation: 20), 0)
        XCTAssertEqual(dial.drag(translation: 27), 1)
        XCTAssertEqual(dial.setting, .polished)
        XCTAssertEqual(dial.drag(translation: 25), 0, "it does not rattle on the edge")
        XCTAssertEqual(dial.drag(translation: 500), 1)
        XCTAssertEqual(dial.setting, .bullets, "and stops at the end")
        XCTAssertEqual(dial.drag(translation: -500), 3)
        XCTAssertEqual(dial.setting, .verbatim)
        dial.endDrag()
        XCTAssertEqual(dial.drag(translation: 100), 0)
    }

    func testTheBlendIsSmooth() {
        XCTAssertEqual(YapVoiceKeyBlend.posture(0), .voiceOnly)
        XCTAssertEqual(YapVoiceKeyBlend.posture(0.5), .reed)
        XCTAssertEqual(YapVoiceKeyBlend.posture(1), .fullQwerty)
        XCTAssertEqual(YapVoiceKeyBlend.posture(0.26, current: .voiceOnly), .voiceOnly)
        XCTAssertEqual(YapVoiceKeyBlend.posture(0.24, current: .reed), .reed)
        XCTAssertEqual(YapVoiceKeyBlend.posture(.nan), .voiceOnly)
        var last = YapVoiceKeyBlend.layout(0)
        for step in 1...100 {
            let next = YapVoiceKeyBlend.layout(Double(step) / 100)
            XCTAssertLessThanOrEqual(next.padFraction, last.padFraction)
            XCTAssertGreaterThanOrEqual(next.keysOpacity, last.keysOpacity)
            XCTAssertGreaterThanOrEqual(next.barProportion, last.barProportion)
            XCTAssertLessThan(last.padFraction - next.padFraction, 0.02, "nothing jumps")
            last = next
        }
        XCTAssertEqual([last.padFraction, last.keysOpacity, last.micScale, last.barProportion], [0, 1, 1, 1])
        XCTAssertEqual(YapVoiceFusionConfig().blend(for: .voice), 0)
        XCTAssertEqual(YapVoiceFusionConfig().blend(for: .abc), 1)
        XCTAssertEqual(YapVoiceFusionConfig(blend: 4).blend(for: .voice), 1)
    }

    func testLandingAndMicCaps() {
        let text = "  One two,  three\nfour "
        let steps = YapLandingStyle.wordByWordTick.steps(for: text)
        XCTAssertEqual(steps.map(\.text).joined(), text)
        XCTAssertEqual(steps.count, 5)
        XCTAssertTrue(zip(steps, steps.dropFirst()).allSatisfy { $0.delay < $1.delay })
        let long = YapLandingStyle.wordByWordTick.steps(for: String(repeating: "word ", count: 400))
        XCTAssertLessThanOrEqual(long.last!.delay, 0.9001)
        XCTAssertEqual(YapLandingStyle.allAtOnce.steps(for: text).map(\.text), [text])
        XCTAssertEqual(YapLandingStyle.proofStrip.steps(for: text), [])
        XCTAssertEqual(YapMicCapPersonality.recButton.lamp(phase: .listening(hold: true)), 1)
        for cap in YapMicCapPersonality.allCases { XCTAssertEqual(cap.lamp(phase: .needsWake), 0) }
    }

    // MARK: - Saving

    /// Exactly what Build 13 writes for a user who changed a few things.
    private let build13 = """
    {"adaptiveHitboxes":true,"autoCapitalization":true,"autoCorrection":false,"autoListenOnKeyboardOpen":false,
     "autoReturnToLetters":true,"blendWithBottomDock":false,"checkSpelling":true,"defaultDeckMode":"abc",
     "dictionaryResetAt":"2026-12-01T10:00:00Z","dictionaryResetGeneration":2,"enableCapsLock":true,
     "gboardGestures":true,"glideTrailColor":"#FF5A1F","glideTyping":true,"hapticFeedbackEnabled":true,
     "hapticKeyPress":false,"hapticModifiers":true,"hapticTrackpad":true,"keyPressCallouts":true,
     "keyboardClicks":false,"longPressAlternates":true,"periodShortcut":true,"predictiveTextBar":true,
     "showToolbarExtras":true,"slideChords":true,"smartPunctuation":true,"spacebarTrackpad":true,
     "themeAppearance":"dark","themeID":"bramsOrange"}
    """

    func testBuild13PreferencesReadAsTheyWere() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let old = try decoder.decode(YapKeyboardPreferences.self, from: Data(build13.utf8))
        XCTAssertEqual(old.customization, .default)
        XCTAssertFalse(old.autoCorrection)
        XCTAssertEqual(old.themeID, .bramsOrange)
        XCTAssertEqual(old.glideTrailColor, .custom(hex: 0xFF5A1F))
        XCTAssertEqual(old.dictionaryResetGeneration, 2)
        XCTAssertEqual(old.backspaceSwipeSensitivity, 1)
        XCTAssertTrue(old.useAmbientContextForPredictions)
        // Written again it is the same file, key for key and value for value, with the two
        // settings Build 15 added, the two of Build 16 and the one for follow-ups at their defaults.
        func object(_ data: Data) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary) }
        let again = NSMutableDictionary(dictionary: try object(encoder.encode(old)))
        XCTAssertEqual(again["backspaceSwipeSensitivity"] as? Double, 1)
        XCTAssertEqual(again["useAmbientContextForPredictions"] as? Bool, true)
        XCTAssertEqual(again["suggestsFollowUps"] as? Bool, true)
        XCTAssertEqual(again["holdSpaceLens"] as? Bool, true)
        XCTAssertEqual(again["dragAnimationStyle"] as? String, "theme")
        again.removeObjects(forKeys: [
            "backspaceSwipeSensitivity", "useAmbientContextForPredictions", "holdSpaceLens", "dragAnimationStyle",
            "suggestsFollowUps"
        ])
        XCTAssertEqual(again, try object(Data(build13.utf8)))
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: old).customization, .default)

        // With a studio's worth of changes, the settings Build 13 knows are still as it reads them.
        let studio = customized
        var changed = old
        changed.customization = studio
        let saved = try object(encoder.encode(changed))
        for (key, value) in try object(Data(build13.utf8)) { XCTAssertEqual(saved[key] as? NSObject, value as? NSObject) }
        XCTAssertEqual(try decoder.decode(YapKeyboardPreferences.self, from: encoder.encode(changed)), changed)
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: changed).customization, studio)
        XCTAssertFalse(changed.isAtDefaults)
        XCTAssertEqual(changed.resettingSettings().customization, .default)
    }

    /// Something other than the default in every part.
    private var customized: YapKeyboardCustomization {
        let arc = YapThumbArcGeometry(
            samples: sweep(center: CGPoint(x: 350, y: 330), radius: 250, from: -.pi * 0.95, to: -.pi * 0.45), deckWidth: 393)
        return YapKeyboardCustomization(
            craft: YapKeycapCraftConfig(
                colorway: .blank, profile: .pbtDish, legendStyle: .graduatedBlank, legendFont: .condensedDIN,
                subLegends: .onHold, caseBehavior: .smallCaps, rowSculpt: .cherry,
                artisans: YapArtisanKeys(return: .resin, space: .knurledBrass, mic: .shutterButton),
                functionKeys: YapFunctionKeyCustomization([
                    .delete: YapFunctionKeyStyle(color: .swatch(.vermilion), finish: .outline),
                    .returnKey: YapFunctionKeyStyle(color: .custom(hex: 0x00FF7F))
                ]), reactiveInk: .phosphorDecay,
                underglow: YapUnderglow(isEnabled: true, intensity: 0.3), seams: YapSeamTuning(keyGap: 2, cornerRadius: 4, frostTint: 0.5),
                spacebar: YapEngravedSpacebar(mode: .customText, text: "yap"), callout: .nixie, suggestionDress: .underlines,
                patinaEnabled: true, hapticHoming: true, glideTrailNodes: true),
            layout: YapKeyLayoutOptions(
                alphaLayout: .workman, heightScale: 1.1, chinLiftPt: 12, keyGap: 5, splitsDeck: true, thumbArc: arc,
                leftOfSpace: .comma, rightOfSpace: .radialPunctuation, radialKey: YapRadialPunctuationKey(marks: ["#"], center: ","),
                extraRows: [.terminal, .pinned(["é"])], keySizeBias: ["f": 0.4]),
            commandBar: YapCommandBarLayout(
                slots: [YapCommandBarSlot(.toneDial)], waveform: .vuNeedle, selectionPills: [.quote],
                shelves: YapSnippetShelves([.chat: [UUID()]]), drawerTabs: YapDrawerTabLayout(hidden: [.kaomoji]), breathes: true),
            gestures: .suggested,
            spaceLeader: YapSpaceLeaderConfig(isEnabled: true, bindings: ["x": .text("y"), "s": .snippet(UUID())], address: "here"),
            switchVoice: YapKeySwitchVoiceConfig(
                isEnabled: true, pack: .marimba, volume: 0.2, mixer: YapKeyZoneMixer(space: YapKeyZoneMix(gain: 0.3, pitch: 1.4)),
                headphonesOnly: true, deleteGeiger: true, flowFade: true, strikeProxy: true),
            fields: YapFieldProfileConfig(
                returnKeyProfiles: true, meetingNotesProfile: true, showsLearningLamp: true,
                darkroom: YapDarkroomSchedule(isEnabled: true, startMinute: 5), closesShutterWhenLocked: true),
            fusion: YapVoiceFusionConfig(
                modifiers: YapVoiceModifierMap(isEnabled: true, [.code: .none]), speakToPick: true, tone: .bullets, blend: 0.4,
                landing: .proofStrip, micCap: .warmthLampRing),
            silent: YapSilentTypingConfig().switched(on: true))
    }

    func testTheWholeStudioIsSavedAndReadBack() throws {
        XCTAssertNotNil(customized.layout.thumbArc)
        let value = customized
        XCTAssertEqual(try roundTrip(value), value)
        XCTAssertEqual(try roundTrip(YapKeyboardCustomization.default), .default)
        // No part of it is still at its default, or this test would not have seen that part.
        for (part, usual) in zip(Mirror(reflecting: value).children, Mirror(reflecting: YapKeyboardCustomization.default).children) {
            XCTAssertNotEqual("\(part.value)", "\(usual.value)", part.label ?? "")
        }

        let store = try makeStore()
        XCTAssertEqual(store.loadKeyboardPreferences().customization, .default)
        store.updateKeyboardPreferences { $0.customization = value }
        XCTAssertEqual(store.loadKeyboardPreferences().customization, value)
        store.resetKeyboardPreferences()
        XCTAssertEqual(store.loadKeyboardPreferences().customization, .default)
    }

    func testOneUnreadableChoiceCostsOnlyItself() throws {
        let odd = #"""
        {"autoCorrection":false,"customization":{
          "craft":{"profile":"aerogel","legendStyle":"sidePrint","accents":{"space":"blue","delete":"#112233"},"seams":{"keyGap":"wide","cornerRadius":50}},
          "layout":{"alphaLayout":"hieroglyphs","heightScale":7,"extraRows":[{"kind":"emoji"},{"kind":"programmer"}],"thumbArc":{"radius":-1}},
          "gestures":{"spaceUp":"teleport","deleteUp":"undo"},
          "switchVoice":{"isEnabled":true,"mixer":{"space":{"gain":99}}},
          "spaceLeader":{"bindings":[{"letter":"e","binding":{"kind":"fax"}},{"letter":"z","binding":{"kind":"email"}}]},
          "fusion":"later","hologram":{"on":true}}}
        """#
        let read = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(odd.utf8))
        let studio = read.customization
        XCTAssertFalse(read.autoCorrection)
        XCTAssertNil(studio.craft.profile)
        XCTAssertEqual(studio.craft.legendStyle, .sidePrint)
        XCTAssertTrue(studio.craft.functionKeys[.space].isMatchTheme)
        XCTAssertEqual(studio.craft.functionKeys[.delete], YapFunctionKeyStyle(color: .custom(hex: 0x112233)))
        XCTAssertEqual(studio.craft.accents, YapEditionAccents(), "an accent is one of the function keys now")
        XCTAssertNil(studio.craft.seams.keyGap)
        XCTAssertEqual(studio.craft.seams.cornerRadius, 14)
        XCTAssertEqual(studio.layout.alphaLayout, .qwerty)
        XCTAssertEqual(studio.layout.heightScale, 1.3)
        XCTAssertEqual(studio.layout.extraRows, [.programmer])
        XCTAssertNil(studio.layout.thumbArc)
        XCTAssertEqual(studio.gestures[.spaceUp], .none)
        XCTAssertEqual(studio.gestures[.deleteUp], .undo)
        XCTAssertTrue(studio.switchVoice.isEnabled)
        XCTAssertEqual(studio.switchVoice.mixer.space.gain, 1.5)
        XCTAssertEqual(studio.spaceLeader.bindings, ["z": .email])
        XCTAssertEqual(studio.fusion, .default)
        for broken in [#"{"customization":7}"#, #"{"customization":null}"#, #"{"customization":[]}"#] {
            XCTAssertEqual(try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(broken.utf8)), .default)
        }
    }

    func testTheLayoutTakesItsGapAndItsWeightsFromTheStudio() {
        var studio = YapKeyboardCustomization.default
        XCTAssertEqual(studio.layoutOptions(), .default)
        studio.craft.seams.keyGap = 2
        XCTAssertEqual(studio.layoutOptions().keyGap, 2)
        XCTAssertEqual(studio.layoutOptions(accuracy: YapKeyAccuracyHistory()).keySizeBias, [:])
    }

    // MARK: - Sources

    /// The keyboard extension must stay far below its memory ceiling.
    func testTheStudioImportsNothingElseAndLogsNothing() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/Customization", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 11)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let imports = source.split(separator: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertTrue(imports.allSatisfy { ["import Foundation", "import CoreGraphics"].contains($0) }, file.lastPathComponent)
            for token in ["print(", "NSLog(", "os_log(", "Logger(", "YapDiagnosticLog"] {
                XCTAssertFalse(source.contains(token), "\(file.lastPathComponent) \(token)")
            }
        }
    }
}
