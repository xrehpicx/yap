import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

/// Reed: the letter deck folded into one strip.
///
/// The accuracy figures are of synthetic taps, a Gaussian around each letter's middle. They say
/// how well the decoder makes up for a strip this low, and not how people will tap on it.
final class YapReedTests: XCTestCase {
    private static let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
    private static let tiered = YapReedGeometry(snapshot: snapshot)!
    private static let flat = YapReedGeometry(snapshot: snapshot, metrics: .flat)!

    private var geometry: YapReedGeometry { Self.tiered }

    private func decoder(_ indexes: [YapReedLexiconIndex] = [.english], after previous: String? = nil) -> YapReedDecoder {
        var decoder = YapReedDecoder(geometry: geometry, indexes: indexes)
        decoder.previousWord = previous
        return decoder
    }

    /// Dead on every letter of `word`.
    private func tap(_ word: String, into decoder: inout YapReedDecoder) {
        for letter in word { decoder.append(geometry.center(of: letter)!) }
    }

    private func read(_ word: String, after previous: String? = nil) -> [String] {
        var decoder = decoder(after: previous)
        tap(word, into: &decoder)
        return decoder.finalize().reedCommitCandidates
    }

    /// Between two letters: 0 is on the first, 1 on the second.
    private func between(_ one: Character, _ other: Character, _ part: CGFloat = 0.5) -> CGPoint {
        let a = geometry.center(of: one)!, b = geometry.center(of: other)!
        return CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part)
    }

    // MARK: Geometry

    func testLettersStandWhereTheFullDeckHasThem() throws {
        for (width, isLandscape) in [(320.0, false), (375, false), (390, false), (402, false), (440, false), (852, true)] {
            let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
                availableWidth: width, isCompactLandscape: isLandscape,
                safeAreaLeft: isLandscape ? 59 : 0, safeAreaRight: isLandscape ? 59 : 0
            ))
            let geometry = try XCTUnwrap(YapReedGeometry(snapshot: snapshot))
            for letter in "abcdefghijklmnopqrstuvwxyz" {
                XCTAssertEqual(geometry.center(of: letter)?.x, snapshot.key(typing: String(letter))?.visualFrame.midX)
            }
            XCTAssertEqual(geometry.stops.count, 19, "\(width)")
            for (upper, lower) in zip("sdfghjk", "zxcvbnm") {
                let a = try XCTUnwrap(geometry.center(of: upper)), b = try XCTUnwrap(geometry.center(of: lower))
                XCTAssertEqual(a.x, b.x, accuracy: 0.001)
                XCTAssertEqual(b.y - a.y, geometry.metrics.tierHeights[1], accuracy: 0.001)
            }
        }
    }

    func testFlatAndCustomTiers() throws {
        XCTAssertTrue(Self.flat.isFlat)
        XCTAssertEqual(Set(Self.flat.centers.map(\.y)).count, 1)
        XCTAssertEqual(Self.flat.metrics.totalHeight, 108)
        let uneven = try XCTUnwrap(YapReedGeometry(
            snapshot: Self.snapshot, metrics: YapReedMetrics(barHeight: 40, tierHeights: [14, 22, 30])
        ))
        XCTAssertEqual(uneven.center(of: "q")?.y, 51)
        XCTAssertEqual(uneven.center(of: "a")?.y, 69)
        XCTAssertEqual(uneven.center(of: "z")?.y, 95)
        // s and z are the same tap on one line, and are not on three.
        let s = try XCTUnwrap(Self.flat.center(of: "s"))
        XCTAssertEqual(Self.flat.logLikelihood(of: "s", at: s), Self.flat.logLikelihood(of: "z", at: s), accuracy: 0.001)
        let tiered = try XCTUnwrap(geometry.center(of: "s"))
        XCTAssertGreaterThan(geometry.logLikelihood(of: "s", at: tiered), geometry.logLikelihood(of: "z", at: tiered) + 1)
    }

    func testAnyArrangementOfLettersCanBeFolded() throws {
        // Dvorak, near enough: ten, ten and six.
        var centers: [Character: CGPoint] = [:]
        for (row, letters) in ["pyfgcrl", "aoeuidhtns", "qjkxbmwvz"].enumerated() {
            for (column, letter) in letters.enumerated() {
                centers[letter] = CGPoint(x: 20 + 36 * Double(column), y: 60 + 54 * Double(row))
            }
        }
        let geometry = try XCTUnwrap(YapReedGeometry(letterCenters: centers, width: 390))
        XCTAssertEqual(geometry.keyPitch, 36)
        XCTAssertEqual(geometry.center(of: "a"), CGPoint(x: 20, y: 74))
        var decoder = YapReedDecoder(geometry: geometry)
        for letter in "house" { decoder.append(try XCTUnwrap(geometry.center(of: letter))) }
        XCTAssertEqual(decoder.finalize().reedCommitCandidates.first, "house")

        centers["e"] = nil
        XCTAssertNil(YapReedGeometry(letterCenters: centers, width: 390))
        XCTAssertNil(YapReedGeometry(snapshot: YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: .numbers))))
    }

    func testNearestKeys() throws {
        let s = try XCTUnwrap(geometry.center(of: "s"))
        let nearest = geometry.nearestKeys(at: s, limit: 7)
        XCTAssertEqual(nearest.count, 7)
        XCTAssertEqual(nearest.first, "s")
        XCTAssertTrue(Set(nearest).isSuperset(of: ["a", "z", "w", "e", "d"]))
        XCTAssertEqual(geometry.nearestKeys(at: s, limit: 5).count, 5)
        XCTAssertEqual(geometry.nearestKeys(at: CGPoint(x: CGFloat.nan, y: 0)), [])
    }

    // MARK: Lexicon index

    func testDoubledLettersAreKeptApart() {
        let index = YapReedLexiconIndex.english
        XCTAssertEqual(index.count, YapGlideLexicon.english.count)
        for word in ["lose", "loose", "of", "off", "don't", "hello"] { XCTAssertTrue(index.contains(word), word) }
        XCTAssertFalse(index.contains("helo"))
        XCTAssertEqual(YapReedLexiconIndex.tapKeys(of: "loose")?.count, 5)
        XCTAssertEqual(YapReedLexiconIndex.tapKeys(of: "José’s"), YapReedLexiconIndex.tapKeys(of: "joses"))
        XCTAssertNil(YapReedLexiconIndex.tapKeys(of: "b2b"))
    }

    func testPrefixesAndBounds() throws {
        let lexicon = YapGlideLexicon.english, index = YapReedLexiconIndex.english
        let keyed = lexicon.words.indices.map { (keys: YapReedLexiconIndex.tapKeys(of: lexicon.words[$0])!, prior: lexicon.prior[$0]) }
        for prefix in ["t", "th", "the", "looki", "qu", "zebra", "s"] {
            let keys = try XCTUnwrap(YapReedLexiconIndex.tapKeys(of: prefix))
            let expected = keyed.filter { $0.keys.starts(with: keys) }
            XCTAssertEqual(index.count(withPrefix: prefix), expected.count, prefix)
            let node = try XCTUnwrap(index.node(for: keys))
            let least = try XCTUnwrap(expected.map(\.prior).min())
            // A lower bound must never be over the real one, or the beam drops the right word.
            XCTAssertLessThanOrEqual(index.leastPrior(node.low, node.high), least + 0.0001, prefix)
        }
        XCTAssertEqual(index.count(withPrefix: "zzq"), 0)
        XCTAssertLessThan(index.memoryFootprint, 450_000)
    }

    func testPurgingTheGlideListPurgesReedsToo() {
        _ = YapReedLexiconIndex.english
        XCTAssertTrue(YapReedLexiconIndex.isEnglishCached)
        let kept = decoder()
        let epoch = YapGlideLexicon.cacheEpoch
        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapReedLexiconIndex.isEnglishCached)
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)
        // A warm-up that comes too late does not bring it back.
        XCTAssertFalse(YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: epoch))
        XCTAssertFalse(YapReedLexiconIndex.isEnglishCached)
        var decoder = kept
        tap("hello", into: &decoder)
        XCTAssertEqual(decoder.finalize().reedCommitCandidates.first, "hello")
        XCTAssertTrue(YapReedLexiconIndex.warmEnglish(ifNotPurgedSince: YapGlideLexicon.cacheEpoch))
    }

    func testTheUsersOwnWords() {
        var decoder = decoder()
        tap("siobhan", into: &decoder)
        XCTAssertNotEqual(decoder.finalize().reedCommitCandidates.first, "Siobhan")
        decoder.setIndexes([.english, YapReedLexiconIndex(userWords: ["Siobhan", "Yap", "b2b"])])
        XCTAssertEqual(decoder.taps.count, 7)
        XCTAssertEqual(decoder.finalize().reedCommitCandidates.first, "Siobhan")
    }

    // MARK: Words

    func testWordsTappedSquarely() {
        for word in ["hello", "keyboard", "lose", "loose", "the", "tomorrow", "people", "a"] {
            XCTAssertEqual(read(word).first, word)
        }
        XCTAssertEqual(read("i").first, "I")
    }

    func testMissedDoublesApostrophesAndSlips() {
        XCTAssertEqual(read("helo").first, "hello")
        XCTAssertEqual(read("tomorow").first, "tomorrow")
        XCTAssertEqual(read("dont").first, "don't")
        XCTAssertEqual(read("im").first, "I'm")
        XCTAssertEqual(read("teh").first, "the")
        XCTAssertEqual(read("keybaord").first, "keyboard")
        XCTAssertEqual(read("beutiful").first, "beautiful")
        XCTAssertEqual(read("becausse").first, "because")
        XCTAssertTrue(read("lose").contains("loose"))
    }

    func testEditBudgetFollowsAutocorrect() {
        XCTAssertEqual((1...12).map(YapReedDecoder.editBudget(taps:)), [0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2])
    }

    func testNothingFitsIsTheLiteral() {
        var decoder = decoder()
        tap("xqzjvk", into: &decoder)
        let decode = decoder.finalize()
        XCTAssertEqual(decode.literal, "xqzjvk")
        XCTAssertFalse(decode.candidates.isEmpty)
        XCTAssertEqual(self.decoder().finalize(), .empty)
        XCTAssertFalse(decoder.append(CGPoint(x: CGFloat.nan, y: 1)))
    }

    // MARK: Loupe pins

    func testAPinIsKept() throws {
        // Sloppy taps for "cat", the first of them on the way to v.
        var sloppy = decoder()
        sloppy.append(between("v", "c", 0.2))
        sloppy.append(try XCTUnwrap(geometry.center(of: "a")))
        sloppy.append(try XCTUnwrap(geometry.center(of: "t")))

        var pinned = decoder()
        pinned.append(try XCTUnwrap(YapReedTap(pinned: "C", at: between("v", "c", 0.2))))
        for tap in sloppy.taps.dropFirst() { pinned.append(tap) }
        for candidate in pinned.finalize(limit: 20).candidates { XCTAssertTrue(candidate.word.lowercased().contains("c"), candidate.word) }
        XCTAssertEqual(pinned.finalize().candidates.first?.word, "cat")

        // Mixed: the middle letter is certain, and the ends are not.
        for (letter, word) in [("i", "hit"), ("o", "hot"), ("a", "hat")] {
            var decoder = decoder()
            decoder.append(between("h", "g", 0.2))
            decoder.append(try XCTUnwrap(YapReedTap(pinned: Character(letter))))
            decoder.append(between("t", "y", 0.2))
            XCTAssertEqual(decoder.finalize().candidates.first?.word, word)
        }
        XCTAssertNil(YapReedTap(pinned: "é"))
    }

    func testAWordSpelledOutInTheLoupeIsThatWord() throws {
        for (typed, wanted) in [("xqj", "xqj"), ("helo", "helo"), ("dont", "don't"), ("hello", "hello")] {
            var decoder = decoder()
            for letter in typed { decoder.append(try XCTUnwrap(YapReedTap(pinned: letter))) }
            XCTAssertEqual(decoder.finalize().candidates.first?.word, wanted)
        }
    }

    // MARK: Delete

    func testDeletePopsTheStack() throws {
        var random = ReedRandom(seed: 3)
        var decoder = decoder()
        var before: [YapReedDecode] = []
        for letter in "wonderful" {
            before.append(decoder.finalize())
            let center = try XCTUnwrap(geometry.center(of: letter))
            decoder.append(CGPoint(x: center.x + 12 * random.gaussian(), y: center.y + 6 * random.gaussian()))
        }
        XCTAssertEqual(decoder.beamSizes.count, 10)
        XCTAssertLessThanOrEqual(decoder.beamSizes.max() ?? 0, YapReedDecoder.beamWidth)
        while let expected = before.popLast() {
            let sizes = decoder.beamSizes
            XCTAssertNotNil(decoder.removeLast())
            // What is left is what was there: one level is gone and no other was touched.
            XCTAssertEqual(decoder.beamSizes, Array(sizes.dropLast()))
            XCTAssertEqual(decoder.finalize(), expected)
        }
        XCTAssertNil(decoder.removeLast())
        XCTAssertTrue(decoder.isEmpty)
    }

    // MARK: Context, the user, the voice

    func testTheWordBeforeSettlesACloseCall() {
        // Half way from o to i.
        func word(after previous: String?) -> [String] {
            var decoder = decoder(after: previous)
            decoder.append(geometry.center(of: "f")!)
            decoder.append(between("o", "i", 0.62))
            decoder.append(geometry.center(of: "r")!)
            return decoder.finalize().reedCommitCandidates
        }
        XCTAssertEqual(word(after: "looking").first, "for")
        XCTAssertGreaterThan(YapGlideContext.followers(of: "looking")["for"] ?? 0, 0)
        var with = decoder(after: "looking"), without = decoder()
        tap("for", into: &with)
        tap("for", into: &without)
        XCTAssertGreaterThan(with.finalize().confidenceGap, without.finalize().confidenceGap)
    }

    private struct User: YapGlidePersonalizing {
        var glideThumbDrift = YapThumbDriftProfile.neutral
        var boosts: [String: Double] = [:]
        var corrections: [YapGlideCorrection] = []
        func glideBoosts(for words: [String], after previousWord: String?) -> [Double] { words.map { boosts[$0] ?? 0 } }
        func glideCorrections(forPredicted predicted: Set<String>) -> [YapGlideCorrection] {
            corrections.filter { predicted.contains($0.predicted) }
        }
    }

    func testWhatIsKnownOfTheUserCounts() {
        func taps(_ decoder: inout YapReedDecoder) {
            decoder.append(geometry.center(of: "p")!)
            decoder.append(between("i", "u", 0.45))
            decoder.append(geometry.center(of: "t")!)
        }
        var plain = decoder()
        taps(&plain)
        let first = plain.finalize().reedCommitCandidates
        XCTAssertEqual(first.first, "put")
        var user = decoder()
        user.personalization = User(boosts: ["pit": 1])
        taps(&user)
        let boosted = user.finalize()
        XCTAssertGreaterThan(boosted.candidates.first { $0.word == "pit" }!.score, plain.finalize().candidates.first { $0.word == "pit" }!.score)
        user.personalization = User(corrections: [YapGlideCorrection(predicted: "put", intended: "pit", bonus: 2.4)])
        XCTAssertEqual(user.finalize().reedCommitCandidates.first, "pit")
    }

    func testVoiceFusion() throws {
        // "Lost" was heard as "list". The vowel is tapped between the two, nearer the i.
        func taps(_ decoder: inout YapReedDecoder) {
            decoder.append(geometry.center(of: "l")!)
            decoder.append(between("i", "o", 0.2))
            decoder.append(geometry.center(of: "s")!)
            decoder.append(geometry.center(of: "t")!)
        }
        var plain = decoder()
        taps(&plain)
        XCTAssertEqual(plain.finalize().reedCommitCandidates.first, "list")
        var fused = decoder()
        fused.voice = YapReedVoiceFusionContext(
            alternates: [YapAcousticRunnerUp(text: "lost", score: 0.88, source: .recognizer)], misheard: "list"
        )
        taps(&fused)
        XCTAssertEqual(fused.finalize().reedCommitCandidates.first, "lost")
        // It leans. Taps squarely on another word are that word.
        var clear = decoder()
        clear.voice = YapReedVoiceFusionContext(alternates: [YapAcousticRunnerUp(text: "lost", score: 0.88, source: .recognizer)])
        tap("water", into: &clear)
        XCTAssertEqual(clear.finalize().reedCommitCandidates.first, "water")
        // A name in no list.
        var name = decoder()
        name.voice = YapReedVoiceFusionContext(alternates: [YapAcousticRunnerUp(text: "Siobhan", score: 0.8, source: .lexicon)])
        tap("siobhab", into: &name)
        XCTAssertEqual(name.finalize().reedCommitCandidates.first, "Siobhan")
    }

    func testVoiceFusionFromTheEngines() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let words = ["send", "it", "to", "shiv", "on", "monday"].enumerated().map { index, text in
            YapTimedSpeechToken(
                text: text, startUptime: Double(index), endUptime: Double(index) + 0.5,
                confidence: text == "shiv" ? 0.4 : 0.95, alternates: text == "shiv" ? ["chip"] : []
            )
        }
        let engine = YapSecondHearingEngine()
        let evidence = engine.evidence(tokens: words, recordingStartUptime: 0, createdAt: now)
        let match = try XCTUnwrap(engine.match(
            in: evidence, documentContextBeforeInput: "Send it to shiv", documentContextAfterInput: " on Monday",
            isPrivacyLocked: false, isSensitiveField: false, now: now
        ))
        let heard = YapHeardPhraseIndex(turns: [
            YapHeardTurn(speaker: "Priya", timestampLabel: "10:42", text: "The Zephyrin launch is ready.", recordedAt: now),
            YapHeardTurn(speaker: "Priya", timestampLabel: "10:42", text: "Ancient Quorvax.", recordedAt: now - 48 * 3600)
        ])
        let context = try XCTUnwrap(YapReedVoiceFusionContext(
            secondHearing: match, heard: heard, isPrivacyLocked: false, isSensitiveField: false, now: now
        ))
        XCTAssertGreaterThan(context.gain(for: "chip"), 3)
        XCTAssertLessThan(context.gain(for: "shiv"), 0)
        XCTAssertGreaterThan(context.gain(for: "Zephyrin"), 0)
        XCTAssertEqual(context.gain(for: "Quorvax"), 0)
        XCTAssertNil(YapReedVoiceFusionContext(secondHearing: match, heard: heard, isPrivacyLocked: true, isSensitiveField: false, now: now))
        XCTAssertNil(YapReedVoiceFusionContext(secondHearing: match, heard: heard, isPrivacyLocked: false, isSensitiveField: true, now: now))
        XCTAssertNil(YapReedVoiceFusionContext(secondHearing: nil, isPrivacyLocked: false, isSensitiveField: false, now: now))
    }

    func testTheConfidenceTickIsForCloseCalls() {
        var sure = decoder()
        tap("keyboard", into: &sure)
        XCTAssertFalse(sure.finalize().shouldPlayConfidenceTick)
        var close = decoder()
        close.append(geometry.center(of: "p")!)
        close.append(between("i", "u", 0.2))
        close.append(geometry.center(of: "t")!)
        let decode = close.finalize()
        XCTAssertLessThan(decode.confidenceGap, YapReedDecoder.confidentGap)
        XCTAssertTrue(decode.shouldPlayConfidenceTick)
        XCTAssertFalse(YapReedDecode.empty.shouldPlayConfidenceTick)
    }

    // MARK: Touch model

    func testReedLearnsForItselfAlone() throws {
        var model = YapReedTouchModel()
        var decoder = decoder()
        for letter in "sad" {
            let center = try XCTUnwrap(geometry.center(of: letter))
            decoder.append(CGPoint(x: center.x + 8, y: center.y - 4))
        }
        let touches = decoder.touches(for: "sad")
        XCTAssertEqual(touches.map(\.letter), ["s", "a", "d"])
        XCTAssertEqual(touches[0].offset.dx, 8 / Double(geometry.unit), accuracy: 0.001)
        XCTAssertEqual(decoder.touches(for: "said"), [], "a guess which tap was which")
        for _ in 0..<200 { XCTAssertEqual(model.record(touches), 3) }
        XCTAssertGreaterThan(model.current.drift(for: "s").dx, 0.15)
        XCTAssertLessThan(model.current.sigma(for: "s").x, YapReedTouchTable.defaultSigmaX)
        XCTAssertTrue(model.fingertip.isNeutral)
        XCTAssertEqual(model.current.drift(for: "q"), .zero)

        // Bounded, and deaf to what was not aimed at the letter.
        XCTAssertEqual(model.record([YapReedTouch(letter: "q", offset: YapThumbDrift(dx: 3, dy: 0))]), 0)
        XCTAssertEqual(model.record([YapReedTouch(letter: "q", offset: YapThumbDrift(dx: .nan, dy: 0))]), 0)
        for _ in 0..<500 { model.record([YapReedTouch(letter: "p", offset: YapThumbDrift(dx: 1.2, dy: 1.2))]) }
        XCTAssertLessThanOrEqual(model.current.drift(for: "p").dx, YapReedTouchTable.driftLimit + 0.0001)

        let copy = try JSONDecoder().decode(YapReedTouchModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(copy, model)
        model.reset()
        XCTAssertTrue(model.isNeutral)

        // The full deck's drift is not read either.
        var drift = YapThumbDriftProfile()
        for _ in 0..<200 { drift.record(YapThumbDrift(dx: 0.7, dy: 0), for: "s") }
        var other = self.decoder()
        other.personalization = User(glideThumbDrift: drift)
        for tap in decoder.taps { other.append(tap) }
        XCTAssertEqual(other.finalize(), decoder.finalize())
    }

    func testTheTouchModelIsKeptInAFileOfItsOwn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A test's disk may have no protection classes; what is under test is the model.
        let folder = YapDrawerFolder(root: root, name: YapReedTouchModelStore.folderName, protector: YapDrawerProtector { _ in true })
        let store = YapReedTouchModelStore(folder: folder)
        XCTAssertEqual(try store.load(), .neutral)
        let touch = YapReedTouch(letter: "e", offset: YapThumbDrift(dx: 0.3, dy: 0.1))
        let saved = try store.record([touch], profile: .fingertip)
        XCTAssertEqual(saved.profile, .fingertip)
        XCTAssertGreaterThan(try store.load().fingertip.drift(for: "e").dx, 0)
        XCTAssertTrue(try store.load().thumb.isNeutral)
        try store.reset()
        XCTAssertTrue(try store.load().isNeutral)
        try Data("nonsense".utf8).write(to: folder.url.appendingPathComponent(YapReedTouchModelStore.fileName))
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.record([touch], profile: .thumb))
        try store.reset()
        XCTAssertEqual(try store.load(), .neutral)
    }
}

// MARK: - Gestures

final class YapReedGestureTests: XCTestCase {
    private static let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
    private static let layout = YapReedLayoutEngine.layout(snapshot)!

    private var clock: TimeInterval = 100
    private var nextID: UInt64 = 0

    private func arbiter(_ posture: YapReedPosture = .reed, periodShortcut: Bool = true) -> YapReedGestureArbiter {
        YapReedGestureArbiter(layout: Self.layout, snapshot: Self.snapshot, posture: posture, periodShortcut: periodShortcut)
    }

    private let onStrip = CGPoint(x: 200, y: 74)
    private let onBar = CGPoint(x: 200, y: 20)

    /// One touch, from `start` by each of `offsets` in turn, 30 ms apart.
    private func drag(
        _ arbiter: inout YapReedGestureArbiter, from start: CGPoint? = nil, _ offsets: [(CGFloat, CGFloat)], lifts: Bool = true
    ) -> [YapReedEffect] {
        let start = start ?? onStrip
        nextID += 1
        var effects = arbiter.touchBegan(nextID, at: start, time: clock)
        var point = start
        for (dx, dy) in offsets {
            clock += 0.03
            point = CGPoint(x: start.x + dx, y: start.y + dy)
            effects += arbiter.touchMoved(nextID, to: point, time: clock)
        }
        clock += 0.03
        if lifts { effects += arbiter.touchEnded(nextID, at: point, time: clock) }
        return effects
    }

    private func tap(_ arbiter: inout YapReedGestureArbiter, at point: CGPoint? = nil) -> [YapReedEffect] {
        drag(&arbiter, from: point, [])
    }

    private func isHeightTransition(_ effect: YapReedEffect) -> Bool {
        if case .heightTransition = effect { return true }
        return false
    }

    func testTapsAndRollover() {
        var arbiter = arbiter()
        XCTAssertEqual(tap(&arbiter), [.tap(onStrip)])
        // A finger that rolls a little is still where it came down.
        XCTAssertEqual(drag(&arbiter, [(6, 3)]), [.tap(onStrip)])
        // The second thumb comes down before the first is up.
        XCTAssertEqual(arbiter.touchBegan(90, at: onStrip, time: clock), [])
        let other = CGPoint(x: 60, y: 60)
        XCTAssertEqual(arbiter.touchBegan(91, at: other, time: clock + 0.05), [.tap(onStrip)])
        XCTAssertEqual(arbiter.touchEnded(90, at: onStrip, time: clock + 0.08), [])
        XCTAssertEqual(arbiter.touchEnded(91, at: other, time: clock + 0.1), [.tap(other)])
        XCTAssertEqual(arbiter.state.tapCount, 4)
    }

    func testFlickRightIsSpaceAndTwoAreAFullStop() {
        var arbiter = arbiter()
        _ = tap(&arbiter)
        XCTAssertEqual(drag(&arbiter, [(12, 0), (30, 2), (70, 3)]), [.commitWord])
        XCTAssertFalse(arbiter.state.isComposing)
        XCTAssertEqual(drag(&arbiter, [(30, 0)]), [.doubleSpacePeriod])
        clock += 1
        XCTAssertEqual(drag(&arbiter, [(30, 0)]), [.space])
        clock += 1
        XCTAssertEqual(drag(&arbiter, [(30, 0)]), [.space])

        var off = self.arbiter(periodShortcut: false)
        XCTAssertEqual(drag(&off, [(30, 0)]) + drag(&off, [(30, 0)]), [.space, .space])
        // The setting is on, and the field will not have it.
        _ = arbiter.fieldDidChange(YapTextFieldTraits(keyboardKind: .webSearch))
        XCTAssertEqual(drag(&arbiter, [(30, 0)]) + drag(&arbiter, [(30, 0)]), [.space, .space])
    }

    func testFlickLeftSweepsAndSlidesBack() {
        var arbiter = arbiter()
        _ = tap(&arbiter)
        _ = tap(&arbiter)
        XCTAssertEqual(
            drag(&arbiter, [(-26, 0), (-66, 0), (-106, 0), (-66, 0), (-50, 0), (0, 0)]),
            [.sweepComposition, .sweepBegan, .sweepDelete, .sweepDelete, .sweepRestore, .sweepRestore, .restoreComposition, .sweepEnded]
        )
        XCTAssertEqual(arbiter.state.tapCount, 2)
        XCTAssertEqual(drag(&arbiter, [(-30, 0)]), [.sweepComposition, .sweepEnded])
        XCTAssertEqual(arbiter.state.tapCount, 0)
        XCTAssertEqual(drag(&arbiter, [(-30, 0)]), [.sweepBegan, .sweepDelete, .sweepEnded])
    }

    func testFlickUpIsShift() {
        var arbiter = arbiter()
        XCTAssertEqual(drag(&arbiter, [(0, -22)]), [.shift(.manualOnce)])
        XCTAssertEqual(drag(&arbiter, [(0, -22)]), [.shift(.capsLock)])
        clock += 1
        XCTAssertEqual(drag(&arbiter, [(0, -22)]), [.shift(.off)])
        clock += 1
        _ = drag(&arbiter, [(0, -22)])
        _ = tap(&arbiter)
        _ = drag(&arbiter, [(30, 0)])
        XCTAssertEqual(arbiter.state.shift.state, .off, "one word had the capital")
    }

    func testFlickDownIsNumbersForOneCharacter() throws {
        var arbiter = arbiter()
        _ = tap(&arbiter)
        XCTAssertEqual(drag(&arbiter, [(0, 22)]), [.stripLayer(.numbers)])
        XCTAssertNil(arbiter.holdDeadline)
        let question = try XCTUnwrap(Self.layout.symbolKeys.first { $0.output == "?" })
        let point = CGPoint(x: question.frame.midX, y: question.frame.midY)
        XCTAssertEqual(tap(&arbiter, at: point), [.commitWord, .insertSymbol("?"), .stripLayer(.letters)])
        XCTAssertEqual(tap(&arbiter), [.tap(onStrip)])
        XCTAssertEqual(drag(&arbiter, [(0, 22)]) + drag(&arbiter, [(0, 22)]), [.stripLayer(.numbers), .stripLayer(.letters)])
    }

    func testHoldOpensTheLoupe() throws {
        var arbiter = arbiter()
        let s = try XCTUnwrap(Self.layout.geometry.center(of: "s"))
        XCTAssertEqual(arbiter.touchBegan(1, at: s, time: 10), [])
        XCTAssertEqual(arbiter.holdDeadline, 10.375)
        XCTAssertEqual(arbiter.tick(at: 10.374), [])
        guard case .loupeOpened(let loupe)? = arbiter.tick(at: 10.375).first else { return XCTFail("no Loupe") }
        XCTAssertEqual(loupe.selected, "s")
        XCTAssertEqual(loupe.letters.count, 7)
        XCTAssertNil(arbiter.holdDeadline)
        // One step to the right is the letter under s on the strip.
        guard case .loupeMoved(let moved)? = arbiter.touchMoved(1, to: CGPoint(x: s.x + 23, y: s.y), time: 10.5).first else {
            return XCTFail("did not move")
        }
        XCTAssertEqual(moved.selected, "z")
        XCTAssertEqual(arbiter.touchEnded(1, at: CGPoint(x: s.x + 23, y: s.y), time: 10.6), [.loupeClosed, .pin("z", at: s)])
        XCTAssertEqual(arbiter.state.tapCount, 1)
        // Cancelled, it pins nothing.
        _ = arbiter.touchBegan(2, at: s, time: 11)
        _ = arbiter.tick(at: 12)
        XCTAssertEqual(arbiter.touchCancelled(2), [.loupeClosed])
        XCTAssertEqual(arbiter.state.tapCount, 1)
    }

    func testExactModeMakesEveryTouchALoupe() {
        var arbiter = arbiter()
        let lamp = CGPoint(x: Self.layout.lampFrame.midX, y: Self.layout.lampFrame.midY)
        XCTAssertEqual(tap(&arbiter, at: lamp), [.exactLamp(isLit: true)])
        XCTAssertEqual(arbiter.state.posture, .reed)
        let effects = tap(&arbiter)
        XCTAssertEqual(effects.count, 3)
        guard case .loupeOpened? = effects.first, case .pin? = effects.last else { return XCTFail("\(effects)") }
        // Space is still a flick.
        XCTAssertTrue(drag(&arbiter, [(40, 0)]).contains(.commitWord))
        XCTAssertEqual(tap(&arbiter, at: lamp), [.exactLamp(isLit: false)])
        XCTAssertEqual(tap(&arbiter), [.tap(onStrip)])
    }

    func testTheBarsButtons() {
        var arbiter = arbiter()
        let delete = CGPoint(x: Self.layout.deleteFrame.midX, y: 20)
        let second = CGPoint(x: Self.layout.candidateFrames[1].midX, y: 20)
        _ = tap(&arbiter)
        XCTAssertEqual(tap(&arbiter, at: delete), [.removeLastTap])
        XCTAssertEqual(tap(&arbiter, at: delete), [.deleteBackward])
        XCTAssertEqual(tap(&arbiter, at: second), [.suggestion(1)])
        _ = tap(&arbiter)
        XCTAssertEqual(tap(&arbiter, at: second), [.commitCandidate(1)])
        XCTAssertFalse(arbiter.state.isComposing)
    }

    func testPullsPreviewInPlaceAndCommitOnce() {
        var arbiter = arbiter()
        let up = drag(&arbiter, from: onBar, [(0, -14), (1, -20), (0, -40), (0, -60)])
        XCTAssertEqual(up.filter(isHeightTransition).count, 1)
        XCTAssertEqual(up.first, .posturePreview(.full, progress: 0.5))
        XCTAssertEqual(up.last, .heightTransition(YapReedHeightTransition(from: .reed, to: .full, height: Self.snapshot.size.height)))
        let down = drag(&arbiter, from: onBar, [(0, 20), (0, 60)])
        XCTAssertEqual(down.last, .heightTransition(YapReedHeightTransition(from: .full, to: .reed, height: 108)))
        // Not far enough: nothing changes.
        let short = drag(&arbiter, from: onBar, [(0, 20)])
        XCTAssertEqual(short.last, .posturePreviewCancelled)
        XCTAssertFalse(short.contains(where: isHeightTransition))
        let away = drag(&arbiter, from: onBar, [(0, 40)])
        XCTAssertEqual(away.last, .heightTransition(YapReedHeightTransition(from: .reed, to: .dismissed, height: 0)))
        XCTAssertEqual(tap(&arbiter), [])
        XCTAssertEqual(arbiter.keyboardDidAppear().count, 1)
        XCTAssertEqual(arbiter.state.posture, .reed)
        // The strip never changes the shape, however far the finger goes.
        XCTAssertFalse(drag(&arbiter, [(0, 90)]).contains(where: isHeightTransition))
        XCTAssertFalse(drag(&arbiter, [(0, -70)]).contains(where: isHeightTransition))
    }

    func testAWordUnderWayGoesInBeforeTheShapeChanges() {
        var arbiter = arbiter()
        _ = tap(&arbiter)
        let effects = drag(&arbiter, from: onBar, [(0, -40)])
        XCTAssertEqual(effects.suffix(2).first, .commitWord)
        XCTAssertTrue(effects.last.map(isHeightTransition) ?? false)
    }

    func testFieldsWhereNothingIsGuessedBringTheWholeDeckBack() {
        let fields: [(YapTextFieldTraits, YapReedFieldVerdict)] = [
            (YapTextFieldTraits(isSecureTextEntry: true), .requiresQWERTY),
            (YapTextFieldTraits(keyboardKind: .emailAddress), .requiresQWERTY),
            (YapTextFieldTraits(keyboardKind: .url), .requiresQWERTY),
            (YapTextFieldTraits(isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType("username")), .requiresQWERTY),
            (YapTextFieldTraits(isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType("one-time-code")), .requiresQWERTY),
            (YapTextFieldTraits(keyboardKind: .numberPad, isCodeOrIdentifierField: true), .requiresKeypad),
            (YapTextFieldTraits(keyboardKind: .namePhonePad), .requiresQWERTY)
        ]
        for (traits, verdict) in fields {
            var arbiter = arbiter()
            _ = arbiter.fieldDidChange(YapTextFieldTraits())
            _ = tap(&arbiter)
            let effects = arbiter.fieldDidChange(traits)
            XCTAssertEqual(arbiter.state.field, verdict)
            XCTAssertFalse(traits.policy.allowsPredictions)
            XCTAssertEqual(effects.first, .discardComposition)
            XCTAssertEqual(effects.filter(isHeightTransition).count, 1)
            XCTAssertEqual(effects.last, .exactLamp(isLit: true))
            XCTAssertTrue(arbiter.state.isExactLampLit)
            XCTAssertEqual(arbiter.state.posture, .full)
            // Once for a field, however often its traits are reported.
            XCTAssertEqual(arbiter.fieldDidChange(traits, isNewDocument: false), [])
            // No Reed here: one step down is all the way.
            let down = drag(&arbiter, from: onBar, [(0, 40)], lifts: false)
            XCTAssertEqual(down.last, .posturePreview(.dismissed, progress: 1))
            _ = arbiter.touchCancelled(nextID)
            // The next ordinary field is as the user left it.
            let back = arbiter.fieldDidChange(YapTextFieldTraits())
            XCTAssertEqual(back.filter(isHeightTransition).count, 1)
            XCTAssertEqual(arbiter.state.posture, .reed)
            XCTAssertFalse(arbiter.state.isExactLampLit)
        }
        var full = arbiter(.full)
        _ = full.fieldDidChange(YapTextFieldTraits(isSecureTextEntry: true))
        XCTAssertFalse(full.fieldDidChange(YapTextFieldTraits()).contains(where: isHeightTransition), "Reed was never asked for")
    }

    // MARK: Layout

    func testFrames() throws {
        for (width, isLandscape, height) in [(390.0, false, 108.0), (320, false, 108), (440, false, 108), (852, true, 88)] {
            let inset: CGFloat = isLandscape ? 59 : 0
            let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
                availableWidth: width, isCompactLandscape: isLandscape, safeAreaLeft: inset, safeAreaRight: inset
            ))
            let layout = try XCTUnwrap(YapReedLayoutEngine.layout(snapshot))
            XCTAssertEqual(layout.size, CGSize(width: width, height: height))
            XCTAssertEqual(YapReedLayoutEngine.preferredHeight(isLandscape: isLandscape), height)
            assertApart([layout.barFrame] + layout.tierFrames, in: layout)
            assertApart([layout.lampFrame, layout.deleteFrame] + layout.candidateFrames, in: layout)
            assertApart(layout.symbolKeys.map(\.frame), in: layout)
            assertApart(layout.letterFrames, in: layout)
            for letter in "qsm" {
                let point = try XCTUnwrap(layout.geometry.center(of: letter))
                let loupe = try XCTUnwrap(YapReedLoupe(at: point, in: layout.geometry))
                let ribbon = YapReedLayoutEngine.loupeRibbon(loupe, in: layout)
                XCTAssertEqual(ribbon.count, 7)
                XCTAssertGreaterThanOrEqual(ribbon[0].width, 40)
                assertApart(ribbon, in: layout)
            }
            for key in layout.symbolKeys {
                XCTAssertEqual(layout.symbol(at: CGPoint(x: key.frame.midX, y: key.frame.midY)), key)
            }
        }
        XCTAssertNil(YapReedLayoutEngine.layout(YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: .symbols))))
    }

    private func assertApart(_ frames: [CGRect], in layout: YapReedLayout, line: UInt = #line) {
        for (index, frame) in frames.enumerated() {
            XCTAssertTrue(CGRect(origin: .zero, size: layout.size).insetBy(dx: -0.01, dy: -0.01).contains(frame), "\(frame)", line: line)
            for other in frames[(index + 1)...] {
                let shared = frame.intersection(other)
                XCTAssertTrue(shared.isNull || shared.width < 0.01 || shared.height < 0.01, "\(frame) \(other)", line: line)
            }
        }
    }

    func testLooks() {
        XCTAssertEqual(YapReedVisualStyle(theme: .systemGlass, deck: .alabaster), .systemGlass)
        XCTAssertEqual(YapReedVisualStyle(theme: .glassBlank), .glassBlank)
        XCTAssertEqual(YapReedVisualStyle(theme: .phantomGlass), .phantom)
        XCTAssertEqual(YapReedVisualStyle(theme: .swissGrid, deck: .teComposer), .teComposer)
        XCTAssertEqual(YapReedVisualStyle(theme: .bramsOrange, deck: .monolith), .monolith)
        XCTAssertEqual(YapReedVisualStyle(theme: .kyotoClay, deck: .alabaster), .alabaster)
        XCTAssertEqual(YapReedVisualStyle.allCases.filter(\.showsLetters).count, 4)
    }

    // MARK: Into the text

    func testWordsGoIntoTheText() {
        let bridge = YapInMemoryTextBridge()
        let coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: MockSpellChecker(), now: 0)
        XCTAssertTrue(coordinator.handleReed(candidates: ["hello", "help"], now: 1).contains(.glideInserted))
        XCTAssertEqual(coordinator.quickType.slots.compactMap { $0?.kind }, [.nextWord, .nextWord, .nextWord])
        coordinator.handleBackspaceDown(now: 1.2)
        coordinator.handleBackspaceUp(now: 1.25)
        XCTAssertEqual(coordinator.quickType.slots.compactMap { $0?.text }, ["Help"])
        coordinator.handleReed(candidates: ["hello", "help"], now: 1.5)
        coordinator.handleReed(candidates: ["there"], now: 2)
        XCTAssertEqual(bridge.text, "Hello there")
        XCTAssertTrue(coordinator.handleReedPeriod(now: 2.3).contains(.doubleSpacePeriod))
        XCTAssertEqual(bridge.text, "Hello there. ")
        coordinator.handleReed(candidates: ["good"], now: 3)
        XCTAssertEqual(bridge.text, "Hello there. Good")
        // A space first, and the second flick soon after it.
        coordinator.handleSpace(now: 4)
        XCTAssertTrue(coordinator.handleReedPeriod(now: 4.3).contains(.doubleSpacePeriod))
        XCTAssertEqual(bridge.text, "Hello there. Good. ")

        let email = YapInMemoryTextBridge()
        let strict = YapTypingSessionCoordinator(
            bridge: email, spellChecker: MockSpellChecker(), traits: YapTextFieldTraits(keyboardKind: .emailAddress), now: 0
        )
        XCTAssertTrue(strict.handleReed(candidates: ["hello"], now: 1).contains(.ignored))
        XCTAssertEqual(email.text, "")
    }
}

// MARK: - Accuracy

/// The same numbers every time for the same seed.
struct ReedRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// 0 up to 1.
    mutating func unit() -> Double {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return Double((z ^ (z >> 31)) >> 11) / 9_007_199_254_740_992
    }

    mutating func gaussian() -> Double {
        (-2 * log(max(unit(), 1e-12))).squareRoot() * cos(2 * .pi * unit())
    }

    /// A place in a list, by the running totals of its weights.
    mutating func pick(_ totals: [Double]) -> Int {
        let wanted = unit() * (totals.last ?? 0)
        var low = 0, high = totals.count - 1
        while low < high {
            let middle = (low + high) / 2
            if totals[middle] < wanted { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// How often the right word comes out of sloppy taps.
///
/// Words are drawn as often as they are used, and every letter is tapped once with a Gaussian
/// miss of 0.4 of a key each way: 0.4 key widths along the strip (15.6 pt), and 0.4 of the 20 pt
/// row across it (8 pt). Flat is given the very same misses.
///
/// `testAMissAsWideAcrossTheRows` has the harder reading of "0.4 key widths", 15.6 pt both ways.
/// There 89.4% is about all that any decoder could get: a perfect one, told exactly how the taps
/// were made, was run over 4,000 words drawn in this way.
final class YapReedAccuracyTests: XCTestCase {
    private static let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
    private static let tiered = YapReedGeometry(snapshot: snapshot)!
    private static let flat = YapReedGeometry(snapshot: snapshot, metrics: .flat)!
    private static let sigma = 0.4
    private static let sigmaAcross = 0.4 * 20
    /// A debug build is some forty times slower. The figures to quote are a release build's.
    #if DEBUG
    private static let sampleCount = 600
    #else
    private static let sampleCount = 6_000
    #endif

    private struct Sample {
        var word: String
        var previous: String?
    }

    private struct Score {
        var count = 0, first = 0, top3 = 0, ticks = 0, missesTicked = 0
        var top1Share: Double { Double(first) / Double(count) }
        var top3Share: Double { Double(top3) / Double(count) }

        func report(_ name: String) {
            print(String(
                format: "Reed accuracy, %@: top-1 %.1f%%, top-3 %.1f%% of %d words; ticks for %.1f%%, and for %.0f%% of the misses",
                name, 100 * top1Share, 100 * top3Share, count,
                100 * Double(ticks) / Double(count), 100 * Double(missesTicked) / Double(max(count - first, 1))
            ))
        }
    }

    private static func totals(_ weights: some Sequence<Double>) -> [Double] {
        var total = 0.0
        return weights.map { total += $0; return total }
    }

    private static let weights = YapGlideLexicon.english.prior.map { exp(-Double($0)) }

    private func wordsByUse(_ count: Int, seed: UInt64) -> [Sample] {
        let totals = Self.totals(Self.weights), words = YapGlideLexicon.english.words
        var random = ReedRandom(seed: seed)
        return (0..<count).map { _ in Sample(word: words[random.pick(totals)]) }
    }

    /// Any word at all may follow; the ones that tend to are drawn that much more often.
    private func wordsAfterWords(_ count: Int, seed: UInt64) -> [Sample] {
        let words = YapGlideLexicon.english.words
        let keys = words.map(YapGlideContext.key)
        let previous = Array(words.indices.prefix(60).filter { !YapGlideContext.followers(of: words[$0]).isEmpty })
        let previousTotals = Self.totals(previous.map { Self.weights[$0] })
        var random = ReedRandom(seed: seed)
        var following: [Int: [Double]] = [:]
        return (0..<count).map { _ in
            let place = previous[random.pick(previousTotals)]
            if following[place] == nil {
                let followers = YapGlideContext.followers(of: words[place])
                following[place] = Self.totals(words.indices.map { Self.weights[$0] * exp(followers[keys[$0]] ?? 0) })
            }
            return Sample(word: words[random.pick(following[place]!)], previous: words[place])
        }
    }

    private func score(
        _ samples: [Sample], on geometry: YapReedGeometry, across: Double = sigmaAcross,
        model: YapReedTouchModel = .neutral, usesContext: Bool = true, seed: UInt64 = 11
    ) -> Score {
        var random = ReedRandom(seed: seed)
        var score = Score()
        var decoder = YapReedDecoder(geometry: geometry, touchModel: model)
        for sample in samples {
            decoder.removeAll()
            decoder.previousWord = usesContext ? sample.previous : nil
            for tap in taps(for: sample.word, on: geometry, across: across, &random) { decoder.append(tap) }
            let decode = decoder.finalize()
            let isRight = decode.candidates.first?.word == sample.word
            score.count += 1
            if isRight { score.first += 1 }
            if decode.candidates.contains(where: { $0.word == sample.word }) { score.top3 += 1 }
            if decode.shouldPlayConfidenceTick {
                score.ticks += 1
                if !isRight { score.missesTicked += 1 }
            }
        }
        return score
    }

    /// A touch past the edge of the strip is one on the edge.
    private func taps(for word: String, on geometry: YapReedGeometry, across: Double, _ random: inout ReedRandom) -> [CGPoint] {
        let frame = geometry.touchFrame
        return (YapReedLexiconIndex.tapKeys(of: word) ?? []).map { key in
            let center = geometry.centers[Int(key)]
            let x = center.x + random.gaussian() * Self.sigma * geometry.keyPitch
            let y = center.y + random.gaussian() * across
            return CGPoint(x: min(max(x, frame.minX), frame.maxX), y: min(max(y, frame.minY), frame.maxY))
        }
    }

    func testWithoutContext() {
        let samples = wordsByUse(Self.sampleCount, seed: 7)
        let tiered = score(samples, on: Self.tiered), flat = score(samples, on: Self.flat)
        tiered.report("20 pt rows, no context")
        flat.report("one line, no context")
        XCTAssertGreaterThanOrEqual(tiered.top1Share, 0.90)
        XCTAssertGreaterThanOrEqual(tiered.top3Share, 0.975)
        XCTAssertGreaterThan(tiered.top1Share, flat.top1Share + 0.06)
    }

    func testWithTheWordBefore() {
        let samples = wordsAfterWords(Self.sampleCount, seed: 7)
        let with = score(samples, on: Self.tiered), without = score(samples, on: Self.tiered, usesContext: false)
        with.report("20 pt rows, word before known")
        without.report("20 pt rows, the same words without it")
        XCTAssertGreaterThanOrEqual(with.top1Share, 0.93)
        XCTAssertGreaterThan(with.top1Share, without.top1Share)
    }

    /// Words real people chose, with the word before: the swipes of `YapGlideRealSwipes`, tapped.
    func testRealPeoplesWords() {
        let lexicon = YapGlideLexicon.english
        let written = Dictionary(lexicon.words.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let real = YapGlideRealSwipes.all.compactMap { swipe in
            written[swipe.word.lowercased()].map { Sample(word: $0, previous: swipe.previousWord) }
        }
        let score = score(Array(repeating: real, count: Self.sampleCount / 250).flatMap { $0 }, on: Self.tiered)
        score.report("20 pt rows, real words")
        XCTAssertGreaterThanOrEqual(score.top1Share, 0.92)
    }

    func testAMissAsWideAcrossTheRows() {
        let across = Self.sigma * Double(Self.tiered.keyPitch)
        let samples = wordsByUse(Self.sampleCount, seed: 7)
        let fresh = score(samples, on: Self.tiered, across: across)
        fresh.report("15.6 pt both ways")
        XCTAssertGreaterThanOrEqual(fresh.top1Share, 0.80)

        // Someone who taps like that is known for it after a few hundred words.
        var model = YapReedTouchModel(), random = ReedRandom(seed: 5)
        var decoder = YapReedDecoder(geometry: Self.tiered)
        for sample in wordsByUse(2 * Self.sampleCount, seed: 21) {
            decoder.removeAll()
            for tap in taps(for: sample.word, on: Self.tiered, across: across, &random).prefix(YapReedDecoder.maximumTaps) {
                decoder.append(tap)
            }
            model.record(decoder.touches(for: sample.word))
        }
        let learned = score(samples, on: Self.tiered, across: across, model: model)
        learned.report("15.6 pt both ways, once learned")
        XCTAssertGreaterThan(learned.top1Share, fresh.top1Share)
    }

    func testATapIsReadInTime() {
        var random = ReedRandom(seed: 2)
        var decoder = YapReedDecoder(geometry: Self.tiered)
        decoder.previousWord = "the"
        decoder.append(CGPoint(x: 100, y: 70))
        var tapTimes: [Double] = [], finishTimes: [Double] = []
        for sample in wordsByUse(150, seed: 4) {
            decoder.removeAll()
            for tap in taps(for: sample.word, on: Self.tiered, across: Self.sigmaAcross, &random) {
                let start = DispatchTime.now().uptimeNanoseconds
                decoder.append(tap)
                tapTimes.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            _ = decoder.finalize()
            finishTimes.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        // The median: another process taking the core for a while says nothing of the decoder.
        let tap = tapTimes.sorted()[tapTimes.count / 2], finish = finishTimes.sorted()[finishTimes.count / 2]
        print(String(format: "Reed timing: %.3f ms a tap, %.3f ms to finish a word (medians)", tap, finish))
        #if DEBUG
        XCTAssertLessThan(tap, 20)
        XCTAssertLessThan(finish, 80)
        #else
        XCTAssertLessThan(tap, 0.5)
        XCTAssertLessThan(finish, 2)
        #endif
    }
}
