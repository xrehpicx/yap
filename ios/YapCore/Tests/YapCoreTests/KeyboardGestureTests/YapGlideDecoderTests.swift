import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

final class YapGlideDecoderTests: XCTestCase {
    private let geometry = YapGlideKeyboardGeometry.standard()
    private let decoder = YapGlideDecoder()

    /// The words Raj named, and a few more of every length.
    static let namedWords = [
        "hello", "the", "meeting", "tomorrow", "thanks", "keyboard", "quick", "swipe", "apple", "world"
    ]

    /// The words Raj could not swipe, or got odd company for in the bar.
    static let reportedWords = [
        "border", "omg", "and", "andrew", "cramped", "dictation", "swipe", "keyboard", "tomorrow", "because",
        "through", "something", "definitely", "really", "people", "around", "better", "little"
    ]

    // MARK: The lexicon

    func testTheEnglishLexiconIsCompactAndHoldsTheEverydayWords() {
        let lexicon = YapGlideLexicon.english
        XCTAssertGreaterThanOrEqual(lexicon.count, 20_000)
        XCTAssertLessThanOrEqual(lexicon.count, 30_000)
        XCTAssertLessThan(YapGlideWordList.source.utf8.count, 260_000, "under 260 KB of source")
        XCTAssertLessThan(YapGlideContextPairs.source.utf8.count, 80_000)
        let texting = """
        omg idk tbh btw lmao brb wtf plz pls gonna wanna kinda yeah yep nope bro bruh ok okay thx app apps sync
        swipe iphone macbook wifi dm lol haha hahaha gotta lemme gimme dunno rofl omw ngl selfie texting
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        let inflected = ["bordered", "borders", "cramped", "running", "quickly", "stories", "bigger", "biggest", "tried"]
        for word in Self.namedWords + Self.reportedWords + texting + inflected
            + ["I'm", "don't", "it's", "that's", "you", "and", "because", "Monday", "iPhone"] {
            XCTAssertTrue(lexicon.contains(word), word)
        }
        // A slur is never what a swipe is read as. The list of them is the generator's.
        XCTAssertFalse(lexicon.contains("retard"))
        // What it holds in memory: the words, their keys and the index, well under 2 MB.
        let strings = lexicon.words.reduce(0) { $0 + max(16, $1.utf8.count + 32) }
        let packed = lexicon.keys.count + 4 * (lexicon.keyStart.count + lexicon.prior.count)
            + 4 * (lexicon.bucketStart.count + lexicon.bucketItems.count)
        XCTAssertLessThan(strings + packed, 2_000_000)
    }

    func testEveryWordInTheListIsWrittenOnceAndCanBeGlided() {
        let entries = YapGlideLexicon.parse(YapGlideWordList.source)
        XCTAssertEqual(entries.count, YapGlideWordList.wordCount)
        var seen = Set<String>()
        for entry in entries {
            XCTAssertTrue(seen.insert(entry.word.lowercased()).inserted, "\(entry.word) is listed twice")
            XCTAssertNotNil(YapGlideLexicon.keyPath(of: entry.word), "\(entry.word) has a character that is on no key")
        }
        // Most frequent first, each word's rank its place in the list.
        XCTAssertEqual(entries[0].word, "the")
        XCTAssertEqual(entries[0].rank, 0)
        XCTAssertEqual(entries.map(\.rank), entries.map(\.rank).sorted())
    }

    func testAWordsKeysAreItsLettersWithDoublesCountedOnce() {
        XCTAssertEqual(YapGlideLexicon.keyPath(of: "hello"), [7, 4, 11, 14])
        XCTAssertEqual(YapGlideLexicon.keyPath(of: "I'm"), [8, 12])
        XCTAssertEqual(YapGlideLexicon.keyPath(of: "don’t"), [3, 14, 13, 19])
        XCTAssertEqual(YapGlideLexicon.keyPath(of: "Wi-Fi"), [22, 8, 5, 8])
        XCTAssertEqual(YapGlideLexicon.keyPath(of: "café"), [2, 0, 5, 4])
        XCTAssertNil(YapGlideLexicon.keyPath(of: "b2b"))
        XCTAssertNil(YapGlideLexicon.keyPath(of: "two words"))
        // A word of one key cannot be glided, so it is not filed.
        XCTAssertFalse(YapGlideLexicon(userWords: ["a", "I", "aa"]).contains("a"))
        XCTAssertEqual(YapGlideLexicon(userWords: ["a", "I", "aa"]).count, 0)
    }

    func testCommonerWordsCostLess() {
        XCTAssertEqual(YapGlideLexicon.priorCost(rank: 0), 0)
        XCTAssertLessThan(YapGlideLexicon.priorCost(rank: 10), YapGlideLexicon.priorCost(rank: 100))
        XCTAssertLessThan(YapGlideLexicon.priorCost(rank: 100), YapGlideLexicon.priorCost(rank: 4_000))
    }

    // MARK: Geometry

    func testTheGeometryComesFromTheLettersLayerOfTheLayout() {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let geometry = try? XCTUnwrap(YapGlideKeyboardGeometry(snapshot: snapshot))
        XCTAssertEqual(geometry?.centers.count, 26)
        XCTAssertEqual(geometry?.centers[7], snapshot.center("h"))
        let q = snapshot.center("q"), w = snapshot.center("w")
        XCTAssertEqual(geometry?.keyPitch ?? 0, w.x - q.x, accuracy: 0.001)

        let numbers = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, layer: .numbers))
        XCTAssertNil(YapGlideKeyboardGeometry(snapshot: numbers), "there is nothing to glide on the numbers")
        let pad = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .numberPad))
        XCTAssertNil(YapGlideKeyboardGeometry(snapshot: pad))
    }

    // MARK: Decoding

    func testAnExactPathReadsAsItsWord() {
        for word in Self.namedWords {
            let path = YapGlideSynthesizer.exact(word, on: geometry)
            let candidates = decoder.decode(path: path, geometry: geometry)
            XCTAssertEqual(candidates.first?.word, word, "\(word): \(candidates.map(\.word))")
            XCTAssertLessThanOrEqual(candidates.count, 3)
            XCTAssertEqual(Set(candidates.map { $0.word.lowercased() }).count, candidates.count, "no word twice")
        }
    }

    func testAHandDrawnPathReadsAsItsWord() {
        for word in Self.namedWords {
            for seed in 1...6 {
                let path = YapGlideSynthesizer.human(word, on: geometry, seed: UInt64(seed))
                let candidates = decoder.decode(path: path, geometry: geometry)
                XCTAssertEqual(candidates.first?.word, word, "\(word), seed \(seed): \(candidates.map(\.word))")
            }
        }
    }

    /// Every word is offered at every width, and goes in by itself but for a close call:
    /// a path that ends between D and S is "works" as much as it is "world".
    func testTheSameWordsReadOnEveryWidthOfDeck() {
        var first = 0, total = 0
        func check(_ word: String, on geometry: YapGlideKeyboardGeometry, seed: UInt64, _ name: String) {
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: seed)
            let read = decoder.decode(path: path, geometry: geometry).map(\.word)
            XCTAssertTrue(read.contains(word), "\(word) \(name): \(read)")
            total += 1
            if read.first == word { first += 1 }
        }
        for width in [CGFloat(320), 375, 390, 402, 430] {
            let geometry = YapGlideKeyboardGeometry.standard(width: width)
            for word in Self.namedWords {
                check(word, on: geometry, seed: 11, "at \(width) pt")
            }
        }
        let landscape = YapKeyLayoutEngine.layout(
            YapKeyLayoutRequest(availableWidth: 844, isCompactLandscape: true, safeAreaLeft: 47, safeAreaRight: 47)
        )
        let wide = try? XCTUnwrap(YapGlideKeyboardGeometry(snapshot: landscape))
        for word in Self.namedWords {
            guard let wide else { continue }
            check(word, on: wide, seed: 5, "in landscape")
        }
        XCTAssertGreaterThanOrEqual(first, total - 2)
    }

    func testAPathThatFitsTwoWordsOffersBothAndPutsTheCommonerFirst() {
        // "to" and "too" are the same two keys.
        let candidates = decoder.decode(path: YapGlideSynthesizer.exact("too", on: geometry), geometry: geometry)
        XCTAssertEqual(candidates.first?.word, "to")
        XCTAssertTrue(candidates.map(\.word).contains("too"), "\(candidates.map(\.word))")
    }

    func testTheWordBeforeTipsACloseCall() {
        // After "thank", "you" is what the table expects; alone it must still be a candidate.
        let path = YapGlideSynthesizer.human("you", on: geometry, seed: 3)
        let alone = decoder.decode(path: path, geometry: geometry)
        let after = decoder.decode(path: path, geometry: geometry, previousWord: "thank")
        XCTAssertTrue(alone.map(\.word).contains("you"))
        XCTAssertEqual(after.first?.word, "you")
        let aloneScore = alone.first { $0.word == "you" }?.score ?? 0
        let afterScore = after.first { $0.word == "you" }?.score ?? 0
        XCTAssertGreaterThan(afterScore, aloneScore)
    }

    func testTheUsersOwnWordsAreReadAsTheyAreWritten() {
        let own = YapGlideLexicon(userWords: ["Yapster", "Anoushka", "Kubernetes"])
        let decoder = YapGlideDecoder(lexicons: [.english, own])
        for word in ["Yapster", "Anoushka", "Kubernetes"] {
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: 2)
            XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, word)
            XCTAssertNotEqual(self.decoder.decode(path: path, geometry: geometry).first?.word, word)
        }
        // And the language's words are still there beside them.
        let hello = YapGlideSynthesizer.human("hello", on: geometry, seed: 2)
        XCTAssertEqual(decoder.decode(path: hello, geometry: geometry).first?.word, "hello")
    }

    func testAPathThatIsNoWordReadsAsNothing() {
        XCTAssertTrue(decoder.decode(path: [], geometry: geometry).isEmpty)
        let h = geometry.centers[7]
        XCTAssertTrue(decoder.decode(path: [h], geometry: geometry).isEmpty)
        // A twitch on one key is not a glide.
        XCTAssertTrue(decoder.decode(path: [h, CGPoint(x: h.x + 6, y: h.y + 2)], geometry: geometry).isEmpty)
        // A scribble over the whole deck, back and forth, fits no word.
        var scribble: [CGPoint] = []
        for pass in 0..<9 {
            let y = geometry.centers[pass % 2 == 0 ? 16 : 25].y
            scribble.append(CGPoint(x: pass % 2 == 0 ? 10 : 380, y: y))
        }
        let read = decoder.decode(path: YapGlideSynthesizer.densify(scribble, spacing: 5), geometry: geometry)
        XCTAssertTrue(read.isEmpty, "\(read.map(\.word))")
    }

    /// Finite or not, no coordinate may trap on its way to being a number of samples.
    func testCoordinatesNoFingerCanReachReadAsNothing() {
        let extremes: [CGFloat] = [
            1e154, -1e154, 1e20, -1e20, 1e300, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
            .infinity, -.infinity, .nan
        ]
        let word = geometry.idealPath(for: "hello")
        for a in extremes {
            for path in [[.zero, CGPoint(x: a, y: 0)], [.zero, CGPoint(x: 0, y: a)], [CGPoint(x: a, y: a), .zero],
                         word + [CGPoint(x: a, y: 0)], [CGPoint(x: 0, y: a)] + word,
                         [CGPoint(x: a, y: a), CGPoint(x: a, y: a)]] {
                XCTAssertTrue(decoder.decode(path: path, geometry: geometry).isEmpty, "\(path)")
            }
            for b in extremes {
                let path = [CGPoint(x: a, y: b), .zero, CGPoint(x: b, y: a), CGPoint(x: -a, y: -b)]
                XCTAssertTrue(decoder.decode(path: path, geometry: geometry).isEmpty, "\(path)")
            }
        }
        // A deck no real one is like, under an ordinary path.
        for pitch in [0, -39, 1e-300, 1e300, .infinity, .nan, .leastNonzeroMagnitude] as [CGFloat] {
            let odd = YapGlideKeyboardGeometry(centers: geometry.centers, keyPitch: pitch)
            _ = decoder.decode(path: word, geometry: odd)
        }
        for center in extremes {
            let odd = YapGlideKeyboardGeometry(
                centers: [CGPoint](repeating: CGPoint(x: center, y: center), count: 26), keyPitch: geometry.keyPitch
            )
            _ = decoder.decode(path: word, geometry: odd)
        }
        // As long and as far as the limits let through, there and back many times.
        let far = geometry.keyPitch * YapGlideStroke.maximumCoordinate * 0.999
        let long = (0..<10_000).map { CGPoint(x: $0 % 2 == 0 ? far : -far, y: $0 % 2 == 0 ? -far : far) }
        XCTAssertTrue(decoder.decode(path: long, geometry: geometry).isEmpty)
        XCTAssertEqual(decoder.decode(path: word, geometry: geometry).first?.word, "hello")
    }

    // MARK: Speed and accuracy

    #if DEBUG
    private static let buildKind = "debug"
    private static let decodeLimit = 40.0
    #else
    private static let buildKind = "release"
    private static let decodeLimit = 2.5
    #endif

    /// Each word is decoded several times and its quickest decode is what is held to the
    /// limit: the others say how busy the Mac was, not how long the decoder takes. `swift
    /// test` runs a debug build, some fifty times slower here than the release build that
    /// ships (`swift test -c release -Xswiftc -enable-testing`), so each has its own limit.
    func testAGlideIsReadInWellUnderTenMilliseconds() {
        _ = YapGlideLexicon.english
        var slowestWord = 0.0
        var worst = 0.0
        var total = 0.0
        var decodes = 0
        for word in Self.namedWords + Self.reportedWords {
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: 4)
            var quickest = Double.infinity
            for _ in 0..<7 {
                let started = DispatchTime.now().uptimeNanoseconds
                let candidates = decoder.decode(path: path, geometry: geometry)
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                XCTAssertEqual(candidates.first?.word.lowercased(), word)
                quickest = min(quickest, elapsed)
                worst = max(worst, elapsed)
                total += elapsed
                decodes += 1
            }
            slowestWord = max(slowestWord, quickest)
        }
        print(String(
            format: "YapGlideDecoder: mean %.3f ms, slowest word %.3f ms, worst single decode %.3f ms over %d decodes of %d words (%d-word lexicon, %@ build)",
            total / Double(decodes), slowestWord, worst, decodes, Self.namedWords.count + Self.reportedWords.count, YapGlideLexicon.english.count,
            Self.buildKind
        ))
        XCTAssertLessThan(slowestWord, Self.decodeLimit, "the slowest word's quickest decode, in milliseconds")
    }

    func testTheLexiconIsParsedQuickly() {
        let started = DispatchTime.now().uptimeNanoseconds
        let lexicon = YapGlideLexicon(entries: YapGlideLexicon.parse(YapGlideWordList.source))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        print(String(format: "YapGlideLexicon: %d words parsed and indexed in %.2f ms (this build)", lexicon.count, elapsed))
        XCTAssertLessThan(elapsed, 1_500)
    }

    /// Every fifteenth word of the lexicon, drawn the way a hand draws it. Words that share their
    /// keys with a commoner one ("too" with "to") cannot come first, so what is asked is
    /// that the word is among the three offered nearly always, and first most of the time.
    func testMostOfTheLexiconReadsBackFromAHandDrawnPath() {
        let lexicon = YapGlideLexicon.english
        var first = 0
        var offered = 0
        var misses: [String] = []
        var count = 0
        for (index, word) in lexicon.words.enumerated() where index.isMultiple(of: 15) {
            count += 1
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: UInt64(index) + 17)
            let candidates = decoder.decode(path: path, geometry: geometry).map(\.word)
            if candidates.first == word { first += 1 }
            if candidates.contains(word) {
                offered += 1
            } else if misses.count < 40 {
                misses.append("\(word)→\(candidates.first ?? "∅")")
            }
        }
        let total = Double(count)
        print(String(format: "YapGlideDecoder accuracy over %d words, hand-drawn paths: first %.1f%%, in the three offered %.1f%%",
                     count, 100 * Double(first) / total, 100 * Double(offered) / total))
        print("YapGlideDecoder misses (first 40): \(misses.joined(separator: " "))")
        XCTAssertGreaterThan(Double(offered) / total, 0.90)
        XCTAssertGreaterThan(Double(first) / total, 0.80)
    }
}

// MARK: - Words that would not swipe

extension YapGlideDecoderTests {
    /// A tidy swipe of each reads as it, whoever draws it.
    func testTheReportedWordsReadFromATidySwipe() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        for word in Self.reportedWords {
            var paths = [YapGlideSynthesizer.exact(word, on: geometry)]
            paths += (1...8).map { YapGlideSynthesizer.human(word, on: geometry, seed: $0) }
            for (index, path) in paths.enumerated() {
                let read = decoder.decode(path: path, geometry: geometry).map { $0.word.lowercased() }
                XCTAssertEqual(read.first, word, "path \(index): \(read)")
            }
        }
    }

    /// A hurried thumb: half a key off where it lands, further where it lifts, corners cut.
    /// The word is offered nearly every time and goes in by itself most of the time.
    func testTheReportedWordsReadFromASloppySwipe() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        var first = 0, offered = 0, total = 0
        for word in Self.reportedWords {
            var ownFirst = 0, ownOffered = 0
            let seeds = 1...20
            for seed in seeds {
                let path = YapGlideSynthesizer.sloppy(word, on: geometry, seed: UInt64(seed))
                let read = decoder.decode(path: path, geometry: geometry).map { $0.word.lowercased() }
                if read.first == word { ownFirst += 1 }
                if read.contains(word) { ownOffered += 1 }
            }
            print("Sloppy \(word): first \(ownFirst), offered \(ownOffered) of \(seeds.count)")
            XCTAssertGreaterThanOrEqual(ownFirst, 13, word)
            XCTAssertGreaterThanOrEqual(ownOffered, 18, word)
            first += ownFirst
            offered += ownOffered
            total += seeds.count
        }
        XCTAssertGreaterThan(Double(first) / Double(total), 0.90)
        XCTAssertGreaterThan(Double(offered) / Double(total), 0.97)
    }

    /// Swipes by real people, none of whom the decoder was fitted to.
    func testRealSwipesReadAsWhatWasMeant() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        func letters(_ word: String) -> String { word.lowercased().filter(\.isLetter) }
        var first = 0, offered = 0
        var misses: [String] = []
        for swipe in YapGlideRealSwipes.all {
            let read = decoder.decode(
                path: swipe.path(on: geometry), geometry: geometry, previousWord: swipe.previousWord
            ).map(\.word)
            let wanted = letters(swipe.word)
            if read.first.map(letters) == wanted { first += 1 } else { misses.append("\(wanted)→\(read.joined(separator: "/"))") }
            if read.map(letters).contains(wanted) { offered += 1 }
        }
        let total = Double(YapGlideRealSwipes.all.count)
        print(String(format: "Real swipes: %d, first %.1f%%, in the three offered %.1f%%",
                     YapGlideRealSwipes.all.count, 100 * Double(first) / total, 100 * Double(offered) / total))
        print("Real swipes read as another word: \(misses.joined(separator: " "))")
        XCTAssertGreaterThan(Double(first) / total, 0.86)
        XCTAssertGreaterThan(Double(offered) / total, 0.94)
    }

    /// A thumb that lifts more than a key away from the last letter used to have no chance:
    /// the word was not even looked at.
    func testALiftWellPastTheLastKeyStillReads() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        for word in ["tomorrow", "something", "keyboard", "dictation"] {
            var path = YapGlideSynthesizer.human(word, on: geometry, seed: 3)
            let end = geometry.idealPath(for: word).last ?? .zero
            path[path.count - 1] = CGPoint(x: end.x - 0.6 * geometry.keyPitch, y: end.y + 1.05 * geometry.keyPitch)
            path = YapGlideSynthesizer.densify(path, spacing: 5)
            let read = decoder.decode(path: path, geometry: geometry).map(\.word)
            XCTAssertTrue(read.prefix(2).contains(word), "\(word): \(read)")
        }
    }

    // MARK: The other two words

    /// The word that was meant survives the first pass, however its letters repeat.
    func testWordsThatComeBackToALetterAreNeverDroppedBeforeTheCloseLook() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        for word in ["border", "tomorrow", "remember", "banana", "better", "different", "people", "error", "mirror"] {
            for seed in 1...20 {
                let path = YapGlideSynthesizer.sloppy(word, on: geometry, seed: UInt64(seed))
                guard let stroke = YapGlideStroke(path: path, geometry: geometry) else { return XCTFail(word) }
                let kept = decoder.shortlist(for: stroke).map { decoder.lexicons[$0.lexicon].words[$0.word] }
                XCTAssertTrue(kept.contains(word), "\(word), seed \(seed)")
                XCTAssertLessThanOrEqual(kept.count, YapGlideDecoder.shortlistLimit)
            }
        }
    }

    /// What the bar offers beside the word is a word somebody might have meant: never the
    /// same one twice, and never a rare one that fits much worse.
    func testTheAlternatesAreWordsWorthOffering() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        let lexicon = YapGlideLexicon.english
        var prior: [String: Float] = [:]
        for (index, word) in lexicon.words.enumerated() { prior[word] = lexicon.prior[index] }
        // A common word may be a good way behind, a rare one hardly at all.
        XCTAssertEqual(YapGlideDecoder.alternateReach(prior: YapGlideLexicon.priorCost(rank: 300)), 1.8)
        XCTAssertLessThan(YapGlideDecoder.alternateReach(prior: YapGlideLexicon.priorCost(rank: 12_000)), 0.7)
        for word in Self.reportedWords + Self.namedWords {
            for seed in 1...6 {
                let path = YapGlideSynthesizer.sloppy(word, on: geometry, seed: UInt64(seed))
                let read = decoder.decode(path: path, geometry: geometry)
                XCTAssertEqual(Set(read.map { $0.word.lowercased() }).count, read.count)
                guard let best = read.first else { continue }
                for other in read.dropFirst() {
                    XCTAssertLessThanOrEqual(
                        best.score - other.score,
                        YapGlideDecoder.alternateReach(prior: prior[other.word] ?? 99), "\(other.word) beside \(best.word)"
                    )
                }
            }
        }
    }

    /// A swear word can be swiped, and is not put beside another word that was meant.
    func testASwearWordIsNotOfferedForAnotherWord() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        for (meant, swear) in [("as", "ass"), ("duck", "fuck"), ("shot", "shit")] {
            XCTAssertTrue(YapGlideLexicon.english.contains(swear))
            let read = decoder.decode(path: YapGlideSynthesizer.exact(meant, on: geometry), geometry: geometry)
            XCTAssertEqual(read.first?.word, meant)
            XCTAssertFalse(read.map(\.word).contains(swear), "\(read.map(\.word))")
        }
    }

    /// A path between two words is read as the one that follows from the word before.
    func testTheWordBeforeDecidesBetweenWordsThatFitAlike() {
        let geometry = YapGlideKeyboardGeometry.standard()
        let decoder = YapGlideDecoder()
        // Halfway between "for" and "fir", as a thumb often is.
        let ends = geometry.idealPath(for: "for"), other = geometry.idealPath(for: "fir")
        let path = YapGlideSynthesizer.densify(
            [ends[0], CGPoint(x: (ends[1].x + other[1].x) / 2, y: ends[1].y), ends[2]], spacing: 5
        )
        XCTAssertEqual(decoder.decode(path: path, geometry: geometry, previousWord: "looking").first?.word, "for")

        XCTAssertGreaterThan(YapGlideContext.followers(of: "looking")["for"] ?? 0, 2)
        XCTAssertGreaterThan(YapGlideContext.followers(of: "Thank")["you"] ?? 0, 2, "whatever its case")
        XCTAssertTrue(YapGlideContext.followers(of: nil).isEmpty)
        XCTAssertTrue(YapGlideContext.followers(of: "zzzz").isEmpty)
    }
}

extension YapGlideDecoderTests {
    /// A fast finger: the touch events are 14 pt apart and miss the corners of the path.
    func testAFastGlideWithItsCornersCutBetweenSamplesStillReads() {
        let geometry = YapGlideKeyboardGeometry.standard(width: 402)
        let decoder = YapGlideDecoder()
        for word in Self.namedWords {
            let corners = geometry.idealPath(for: word)
            for step in [CGFloat(9), 14, 19] {
                // Walk the path at a fixed step that takes no notice of where the keys are.
                var samples = [corners[0]]
                var carry: CGFloat = 0
                for index in 0..<(corners.count - 1) {
                    let a = corners[index], b = corners[index + 1]
                    let dx = b.x - a.x, dy = b.y - a.y
                    let length = (dx * dx + dy * dy).squareRoot()
                    var along = step - carry
                    while along < length {
                        samples.append(CGPoint(x: a.x + dx * along / length, y: a.y + dy * along / length))
                        along += step
                    }
                    carry = length - (along - step)
                }
                samples.append(corners[corners.count - 1])
                XCTAssertEqual(
                    decoder.decode(path: samples, geometry: geometry).first?.word, word, "\(word), a sample every \(step) pt"
                )
            }
        }
    }
}

// MARK: - The English list is only kept while it is wanted

extension YapGlideDecoderTests {
    func testPurgingLetsTheParsedListGoAndTheNextGlideReadsItAgain() {
        // Other tests' decoders hold the list they were made with. Start from one that
        // only this test and the cache hold.
        let words = YapGlideLexicon.english.count
        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)

        weak var held: YapGlideLexicon?
        autoreleasepool {
            let first = YapGlideLexicon.english
            held = first
            XCTAssertTrue(YapGlideLexicon.isEnglishCached)
            XCTAssertTrue(YapGlideLexicon.english === first, "parsed once while it is kept")
            XCTAssertTrue(YapGlideDecoder().lexicons.first === first)
        }
        XCTAssertNotNil(held, "kept by the cache and by nothing else")

        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)
        XCTAssertNil(held, "freed: nothing else was holding it")
        // Purging what is not there is nothing.
        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)

        // The next decoder reads the list again, and reads glides as before.
        let decoder = YapGlideDecoder()
        XCTAssertTrue(YapGlideLexicon.isEnglishCached)
        XCTAssertEqual(decoder.lexicons.first?.count, words)
        for word in Self.namedWords {
            let path = YapGlideSynthesizer.human(word, on: geometry, seed: 7)
            XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, word)
        }
    }

    func testADecoderMadeBeforeAPurgeKeepsReadingAndIsWhatKeepsItsList() {
        YapGlideLexicon.purgeCache()
        weak var held: YapGlideLexicon?
        autoreleasepool {
            let decoder = YapGlideDecoder()
            held = decoder.lexicons.first
            YapGlideLexicon.purgeCache()
            XCTAssertNotNil(held, "the decoder still has it")
            let path = YapGlideSynthesizer.human("keyboard", on: geometry, seed: 7)
            XCTAssertEqual(decoder.decode(path: path, geometry: geometry).first?.word, "keyboard")
            XCTAssertFalse(YapGlideLexicon.isEnglishCached, "decoding with it does not put it back")
        }
        // The keyboard drops its decoder when it purges: with it goes the list.
        XCTAssertNil(held)
    }

    func testAWarmUpAskedForBeforeAPurgeIsNotCarriedOutAfterIt() {
        YapGlideLexicon.purgeCache()
        let asked = YapGlideLexicon.cacheEpoch
        // Memory ran short, or the field became a password field, before it could run.
        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapGlideLexicon.warmEnglish(ifNotPurgedSince: asked))
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)

        // One asked for since is carried out, off the main thread as the keyboard does it.
        let again = YapGlideLexicon.cacheEpoch
        let done = expectation(description: "warmed")
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertTrue(YapGlideLexicon.warmEnglish(ifNotPurgedSince: again))
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(YapGlideLexicon.isEnglishCached)
        // And a second one finds it there.
        let kept = YapGlideLexicon.english
        XCTAssertTrue(YapGlideLexicon.warmEnglish(ifNotPurgedSince: again))
        XCTAssertTrue(YapGlideLexicon.english === kept)
    }

    func testTheListIsParsedOnceHoweverManyThreadsAskAndPurgingIsSafeAmongThem() {
        let words = YapGlideLexicon.english.count
        YapGlideLexicon.purgeCache()
        let lock = NSLock()
        var seen: [YapGlideLexicon] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let lexicon = YapGlideLexicon.english
            lock.lock()
            seen.append(lexicon)
            lock.unlock()
        }
        XCTAssertEqual(seen.count, 8)
        XCTAssertTrue(seen.allSatisfy { $0 === seen[0] })

        // Readers, warm-ups and purges all at once: every reader gets a whole list.
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            switch index % 3 {
            case 0: YapGlideLexicon.purgeCache()
            case 1: YapGlideLexicon.warmEnglish(ifNotPurgedSince: YapGlideLexicon.cacheEpoch)
            default: XCTAssertEqual(YapGlideLexicon.english.count, words)
            }
        }
        YapGlideLexicon.purgeCache()
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)
    }
}
