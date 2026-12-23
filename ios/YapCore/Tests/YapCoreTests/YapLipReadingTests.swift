import XCTest
@testable import YapCore

/// Silent Lip-Reading without a camera: a made-up mouth (`YapLipSynthesizer`) says the lines.
/// It shows that the machinery works. How well real lips are read, only real lips can show.
final class YapLipReadingTests: XCTestCase {
    private static let engines: [YapLipEngineKind] = [.arkitTrueDepth, .visionVisual]
    /// Made once: every sentence's look is worked out for it.
    private static let decoders = Dictionary(uniqueKeysWithValues: engines.map {
        ($0, YapLipDecoder(engine: $0, phrases: YapLipPhraseBank.builtIn))
    })

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// As the camera would see it: noisier and slower for Vision.
    private func mouth(
        _ engine: YapLipEngineKind, face: YapLipSynthesizer.Face = .usual, speed: Double = 1, pause: TimeInterval = 1
    ) -> YapLipSynthesizer {
        engine == .visionVisual
            ? YapLipSynthesizer(engine: engine, face: face, speed: speed, noise: 0.025, framesPerSecond: 30, pause: pause)
            : YapLipSynthesizer(engine: engine, face: face, speed: speed, noise: 0.01, framesPerSecond: 60, pause: pause)
    }

    private func events(
        _ frames: [YapLipFeatureFrame], _ endpointer: inout YapLipEndpointer
    ) -> [YapLipEndpointer.Event] {
        frames.compactMap { endpointer.ingest($0).event }
    }

    /// The line the endpointer finds by itself.
    private func line(
        _ phrase: String, _ mouth: YapLipSynthesizer, seed: UInt64 = 1, file: StaticString = #filePath, at: UInt = #line
    ) throws -> YapLipUtterance {
        var endpointer = YapLipEndpointer(engine: mouth.engine)
        for event in events(mouth.frames(saying: phrase, seed: seed), &endpointer) {
            if case .ended(let utterance) = event { return utterance }
        }
        return try XCTUnwrap(nil as YapLipUtterance?, "no line found for \(phrase)", file: file, line: at)
    }

    // MARK: - Features

    func testBlendShapesBecomeEighteenNumbersInOrder() throws {
        XCTAssertEqual(YapLipFeature.count, 18)
        let vector = YapLipFeatureVector([.jawOpen: 0.5, .tongueOut: 0.25, .mouthPucker: 7, .mouthClose: -1, .jawForward: .nan])
        XCTAssertEqual(vector.values.count, 18)
        XCTAssertEqual(vector[.jawOpen], 0.5)
        XCTAssertEqual(vector.values.last, 0.25)
        XCTAssertEqual(vector[.mouthPucker], 1, "kept within 0 and 1")
        XCTAssertEqual(vector[.mouthClose], 0)
        XCTAssertEqual(vector[.jawForward], 0, "not a number is at rest")
        XCTAssertEqual(vector[.mouthSmileLeft], 0, "not named is at rest")
        XCTAssertNil(YapLipFeatureVector(values: [1, 2, 3]))
        XCTAssertEqual(YapLipFeatureVector(values: vector.values), vector)
        XCTAssertGreaterThan(vector.openness, YapLipFeatureVector.neutral.openness)
    }

    /// A mouth `width` wide and open by `gap`, with lips `lip` thick, in units of the distance
    /// between the eyes.
    private func contours(
        width: Double = 0.8, gap: Double = 0.01, lip: Double = 0.13, lift: Double = 0,
        scale: Double = 100, tilt: Double = 0
    ) -> YapLipContours {
        func ring(_ halfWidth: Double, _ halfHeight: Double) -> [YapLipPoint] {
            (0..<16).map { index in
                let angle = Double(index) / 16 * 2 * .pi
                let x = halfWidth * cos(angle)
                let y = halfHeight * sin(angle) + lift * pow(x / (width / 2), 2)
                return YapLipPoint(
                    x: (x * cos(tilt) - y * sin(tilt)) * scale + 300, y: (x * sin(tilt) + y * cos(tilt)) * scale + 200
                )
            }
        }
        return YapLipContours(outer: ring(width / 2, gap / 2 + lip), inner: ring(width * 0.4, gap / 2), eyeDistance: scale)
    }

    private func features(_ contours: YapLipContours) throws -> YapLipFeatureVector {
        YapLipFeatureVector(try XCTUnwrap(YapLipGeometry(contours)))
    }

    func testAnOutlineIsReadAsTheSameMovements() throws {
        let rest = try features(contours())
        XCTAssertLessThan(rest[.jawOpen], 0.1)
        XCTAssertLessThan(rest[.mouthPucker], 0.1)
        XCTAssertLessThan(rest[.mouthStretchLeft], 0.1)

        XCTAssertGreaterThan(try features(contours(gap: 0.4))[.jawOpen], 0.6)
        let puckered = try features(contours(width: 0.58, gap: 0.05))
        XCTAssertGreaterThan(puckered[.mouthPucker], 0.6)
        XCTAssertEqual(puckered[.mouthStretchLeft], 0)
        // Narrow with a gap is a funnel, as in "sh".
        XCTAssertGreaterThan(try features(contours(width: 0.6, gap: 0.2))[.mouthFunnel], puckered[.mouthFunnel])
        let smile = try features(contours(width: 0.95, lift: 0.08))
        XCTAssertGreaterThan(smile[.mouthSmileLeft], 0.5)
        XCTAssertEqual(smile[.mouthPucker], 0)
        let pressed = try features(contours(lip: 0.05))
        XCTAssertGreaterThan(pressed[.mouthPressLeft], 0.4)
        XCTAssertGreaterThan(pressed[.mouthRollLower], 0.4)
        // An outline has no tongue in it.
        XCTAssertEqual(smile[.tongueOut], 0)
    }

    func testDistanceAndTiltMakeNoDifferenceToAnOutline() throws {
        let near = try XCTUnwrap(YapLipGeometry(contours(gap: 0.3, scale: 240)))
        for other in [contours(gap: 0.3, scale: 60), contours(gap: 0.3, scale: 100, tilt: 0.3)] {
            let geometry = try XCTUnwrap(YapLipGeometry(other))
            XCTAssertEqual(geometry.width, near.width, accuracy: 0.01)
            XCTAssertEqual(geometry.aperture, near.aperture, accuracy: 0.02)
            XCTAssertEqual(geometry.area, near.area, accuracy: 0.01)
        }
        XCTAssertNil(YapLipGeometry(YapLipContours(outer: [], inner: [], eyeDistance: 100)))
        XCTAssertNil(YapLipGeometry(contours(scale: 0)))
        var broken = contours()
        broken.outer[3].x = .nan
        XCTAssertNil(YapLipGeometry(broken))
    }

    func testTheMouthIsFoundInAFaceMesh() {
        // A sheet of squares with three holes: two eyes, and a wider mouth under them.
        let side = 30
        func isHole(_ x: Int, _ y: Int) -> Bool {
            ((5...9).contains(x) || (20...24).contains(x)) && (18...20).contains(y) || (9...20).contains(x) && (6...7).contains(y)
        }
        let vertices = (0...side).flatMap { y in (0...side).map { YapLipPoint(x: Double($0), y: Double(y)) } }
        var triangles: [Int] = []
        for y in 0..<side {
            for x in 0..<side where !isHole(x, y) {
                let corner = y * (side + 1) + x
                triangles += [corner, corner + 1, corner + side + 1, corner + 1, corner + side + 2, corner + side + 1]
            }
        }
        let loop = YapLipMesh.mouthLoop(vertices: vertices, triangles: triangles)
        XCTAssertEqual(loop.count, 28, "around a 12 by 2 hole")
        XCTAssertTrue(loop.allSatisfy { (9...21).contains(vertices[$0].x) && (6...8).contains(vertices[$0].y) })
        for (a, b) in zip(loop, loop.dropFirst()) {
            XCTAssertEqual(vertices[a].distance(to: vertices[b]), 1, "in order")
        }
        XCTAssertEqual(YapLipMesh.mouthLoop(vertices: vertices, triangles: [0, 1, 9_999]), [])
        XCTAssertEqual(YapLipMesh.mouthLoop(vertices: [], triangles: []), [])
    }

    // MARK: - Visemes

    func testWordsBecomeVisemes() {
        func visemes(_ phrase: String) -> [YapLipViseme] { YapLipLexicon.visemes(for: phrase).map(\.viseme) }
        XCTAssertEqual(visemes("map"), [.bilabial, .open, .bilabial])
        // What cannot be told apart by eye is the same.
        XCTAssertEqual(visemes("pat"), visemes("bad"))
        XCTAssertEqual(visemes("five"), [.labiodental, .open, .spread, .labiodental])
        XCTAssertEqual(visemes("she"), [.postalveolar, .spread])
        XCTAssertEqual(visemes("the"), [.dental, .central])
        XCTAssertEqual(visemes("zoo"), [.sibilant, .rounded])
        XCTAssertEqual(visemes("good dog"), [.velar, .rounded, .alveolar, .open, .velar], "the two Ds run together")
        XCTAssertEqual(visemes("..."), [])
        XCTAssertEqual(visemes("您好"), [])
    }

    func testAnyEnglishSpellingIsRead() {
        func sounds(_ word: String) -> [String] { YapLipLexicon.phonemes(for: word) }
        XCTAssertEqual(sounds("stripe"), ["S", "T", "R", "AY", "P"], "a silent E makes the vowel long")
        XCTAssertEqual(sounds("knight"), ["N", "AY", "T"])
        XCTAssertEqual(sounds("shopping"), ["SH", "AA", "P", "IH", "NG"])
        XCTAssertEqual(sounds("nation"), ["N", "AE", "SH", "AH", "N"])
        XCTAssertEqual(sounds("city"), ["S", "IH", "T", "IY"])
        XCTAssertEqual(sounds("pm"), ["P", "IY", "EH", "M"], "no vowel: spelled out")
        XCTAssertEqual(sounds("don't"), sounds("dont"))
        XCTAssertEqual(YapLipLexicon.words(in: "See you at 5pm, José’s — 21!"), ["see", "you", "at", "five", "pm", "jose's", "twenty", "one"])
        for phrase in YapLipPhraseBank.builtIn + YapLipCalibrationStore.prompts {
            XCTAssertTrue(YapLipPhraseBank.isReadable(phrase), phrase)
        }
    }

    func testEveryMouthShapeIsTakenForItself() {
        XCTAssertEqual(YapLipViseme.allCases.count, 12)
        let classifier = YapLipVisemeClassifier(engine: .arkitTrueDepth)
        for viseme in YapLipViseme.allCases {
            let shares = classifier.distribution(of: YapLipFeatureVector(values: viseme.shape) ?? .neutral)
            XCTAssertEqual(shares.count, 12)
            XCTAssertEqual(shares.reduce(0, +), 1, accuracy: 1e-9)
            XCTAssertEqual(classifier.viseme(of: YapLipFeatureVector(values: viseme.shape) ?? .neutral), viseme)
        }
        // Vision does not see the tongue. What it does see is still told apart.
        let outline = YapLipVisemeClassifier(engine: .visionVisual)
        for viseme in [YapLipViseme.bilabial, .rounded, .open, .spread, .postalveolar, .neutral] {
            XCTAssertEqual(outline.viseme(of: YapLipFeatureVector(values: viseme.shape) ?? .neutral), viseme)
        }
    }

    func testOneBadFrameIsSmoothedOver() {
        let open = YapLipFeatureFrame(timestamp: 0, features: YapLipFeatureVector(values: YapLipViseme.open.shape) ?? .neutral)
        let shut = YapLipFeatureFrame(timestamp: 0, features: YapLipFeatureVector(values: YapLipViseme.bilabial.shape) ?? .neutral)
        let classifier = YapLipVisemeClassifier(engine: .arkitTrueDepth)
        let smooth = classifier.distributions(of: [open, open, shut, open, open])
        let raw = classifier.distribution(of: shut.features)
        XCTAssertLessThan(smooth[2][YapLipViseme.bilabial.rawValue], raw[YapLipViseme.bilabial.rawValue])
        for shares in smooth { XCTAssertEqual(shares.reduce(0, +), 1, accuracy: 1e-9) }
        XCTAssertEqual(classifier.distributions(of: []), [])
    }

    func testThePhraseBankTakesTheUsersOwnLines() {
        XCTAssertGreaterThanOrEqual(YapLipPhraseBank.builtIn.count, 60)
        XCTAssertEqual(Set(YapLipPhraseBank.builtIn.map(YapLipPhraseBank.key)).count, YapLipPhraseBank.builtIn.count)
        for phrase in ["Sounds good, see you then", "On my way", "Can you hear me", "Give me five minutes", "I am in a meeting",
                       "Yes please", "No thanks", "Call me later", "Running a few minutes late"] {
            XCTAssertTrue(YapLipPhraseBank.builtIn.contains(phrase), phrase)
        }
        let long = Array(repeating: "word", count: 20).joined(separator: " ")
        let own = YapLipPhraseBank.phrases(own: ["Feed the cat", "on my way!", "feed the cat", long, "", "two\nlines here"])
        XCTAssertEqual(Array(own.dropFirst(YapLipPhraseBank.builtIn.count)), ["Feed the cat"])
        let many = YapLipPhraseBank.phrases(own: (100...400).map { "Meet at gate \($0)" })
        XCTAssertEqual(many.count, YapLipPhraseBank.builtIn.count + YapLipPhraseBank.maximumOwn)
    }

    // MARK: - Where a Line Starts and Ends

    func testALineStartsAndEndsByItself() throws {
        for engine in Self.engines {
            var endpointer = YapLipEndpointer(engine: engine)
            let mouth = mouth(engine)
            let found = events(mouth.frames(saying: "Running a few minutes late"), &endpointer)
            XCTAssertEqual(found.count, 2, engine.title)
            XCTAssertEqual(found.first, .started)
            guard case .ended(let line)? = found.last else { return XCTFail(engine.title) }
            let spoken = YapLipVisemeClassifier(engine: engine).trajectory(for: "Running a few minutes late").duration
            XCTAssertEqual(line.start, 1, accuracy: 0.3, engine.title)
            XCTAssertEqual(line.duration, spoken, accuracy: 0.45, engine.title)
            XCTAssertFalse(endpointer.isInLine)
        }
    }

    func testAStillFaceSaysNothing() {
        for engine in Self.engines {
            var endpointer = YapLipEndpointer(engine: engine)
            let still = mouth(engine, face: .init(seed: 4, strangeness: 0.3), pause: 6).frames(saying: "")
            XCTAssertGreaterThan(still.count, 300)
            XCTAssertEqual(events(still, &endpointer), [], engine.title)
        }
    }

    /// The jaw at `values`, sixty times a second.
    private func jaw(_ values: [Double]) -> [YapLipFeatureFrame] {
        values.enumerated().map {
            YapLipFeatureFrame(timestamp: Double($0.offset) / 60, features: YapLipFeatureVector([.jawOpen: $0.element]))
        }
    }

    func testAPauseInALineDoesNotCutItAndATwitchIsNone() {
        let still = [Double](repeating: 0, count: 60)
        let chatter = (0..<60).map { 0.3 - 0.3 * cos(Double($0) / 60 * 2 * .pi * 4) }
        var endpointer = YapLipEndpointer(engine: .arkitTrueDepth)
        // Half a second of thinking: less than it takes to be over.
        let found = events(jaw(still + chatter + still.prefix(30) + chatter + still + still), &endpointer)
        XCTAssertEqual(found.count, 2)
        guard case .ended(let line)? = found.last else { return XCTFail("the line did not end") }
        XCTAssertEqual(line.duration, 2.75, accuracy: 0.25, "both halves, with a moment of rest around them")
        XCTAssertTrue(line.frames.contains(where: \.isArticulating))

        endpointer.reset()
        let twitch = events(jaw(still + (0..<8).map { sin(Double($0) / 8 * .pi) * 0.5 } + still + still), &endpointer)
        XCTAssertEqual(twitch, [.started, .discarded])
    }

    func testTheButtonStartsAndEndsALine() throws {
        var endpointer = YapLipEndpointer(engine: .arkitTrueDepth, isAutomatic: false)
        let frames = mouth(.arkitTrueDepth).frames(saying: "Call me later")
        XCTAssertEqual(events(frames, &endpointer), [], "nothing by itself")
        endpointer.reset()
        endpointer.begin()
        XCTAssertTrue(endpointer.isInLine)
        XCTAssertEqual(events(frames, &endpointer), [])
        let line = try XCTUnwrap(endpointer.finish())
        XCTAssertLessThan(line.duration, 2, "the stillness around it is cut off")
        XCTAssertNil(endpointer.finish())
        // Held without a word.
        endpointer.begin()
        _ = events(mouth(.arkitTrueDepth).frames(saying: "", startingAt: 100), &endpointer)
        XCTAssertNil(endpointer.finish())
    }

    func testAFaceThatWentAwayEndsTheLineWithoutOne() {
        var endpointer = YapLipEndpointer(engine: .arkitTrueDepth)
        let frames = mouth(.arkitTrueDepth).frames(saying: "Running a few minutes late")
        XCTAssertEqual(events(Array(frames.prefix(100)), &endpointer), [.started])
        let later = YapLipFeatureFrame(timestamp: 20, features: .neutral)
        XCTAssertEqual(endpointer.ingest(later).event, .discarded)
    }

    func testTheBufferCutsBothEnginesAtTheSameTime() {
        var buffer = YapLipFrameBuffer(seconds: 2)
        for index in 0..<600 { buffer.append(YapLipFeatureFrame(timestamp: Double(index) / 60, features: .neutral)) }
        XCTAssertLessThan(buffer.frames.count, 160)
        let cut = buffer.frames(from: 9, to: 9.5)
        XCTAssertEqual(cut.first?.timestamp ?? 0, 9, accuracy: 0.02)
        XCTAssertEqual(cut.last?.timestamp ?? 0, 9.5, accuracy: 0.02)
        buffer.append(YapLipFeatureFrame(timestamp: 1, features: .neutral))
        XCTAssertEqual(buffer.frames.count, 1, "a clock that went back is another session")
    }

    // MARK: - Which Sentence It Was

    func testMadeUpMouthsAreRead() throws {
        let phrases = YapLipPhraseBank.builtIn.enumerated().filter { $0.offset % 4 == 0 }
        for engine in Self.engines {
            let decoder = try XCTUnwrap(Self.decoders[engine])
            var first = 0, inThree = 0
            for (index, phrase) in phrases {
                let face = YapLipSynthesizer.Face(seed: UInt64(index), strangeness: 0.3)
                let speed = [0.8, 1, 1.25][index % 3]
                let found = decoder.decode(try line(phrase, mouth(engine, face: face, speed: speed), seed: UInt64(index)))
                XCTAssertEqual(found.count, 3)
                XCTAssertEqual(found.map(\.confidence), found.map(\.confidence).sorted(by: >))
                XCTAssertEqual(found.map(\.distance), found.map(\.distance).sorted())
                XCTAssertLessThanOrEqual(found.reduce(0) { $0 + $1.confidence }, 1)
                XCTAssertTrue(found.allSatisfy { $0.engine == engine && !$0.matchedPersonalTemplate })
                if found.first?.text == phrase { first += 1 }
                if found.contains(where: { $0.text == phrase }) { inThree += 1 }
            }
            XCTAssertGreaterThanOrEqual(Double(first) / Double(phrases.count), 0.85, engine.title)
            XCTAssertGreaterThanOrEqual(Double(inThree) / Double(phrases.count), 0.95, engine.title)
        }
    }

    func testConfidenceIsHighForALineAndLowForNonsense() throws {
        let decoder = try XCTUnwrap(Self.decoders[.arkitTrueDepth])
        let known = decoder.decode(try line("Give me five minutes", mouth(.arkitTrueDepth)))
        XCTAssertEqual(known.first?.text, "Give me five minutes")
        XCTAssertGreaterThan(known.first?.confidence ?? 0, 0.6)
        let unknown = decoder.decode(try line("Purple elephants juggle bananas", mouth(.arkitTrueDepth)))
        XCTAssertLessThan(unknown.first?.confidence ?? 1, 0.4)
        XCTAssertGreaterThan(unknown.first?.distance ?? 0, (known.first?.distance ?? 1) * 2)
        // Nothing to go by.
        XCTAssertEqual(decoder.decode([]), [])
        XCTAssertEqual(decoder.decode(Array(repeating: YapLipFeatureFrame(timestamp: 0, features: .neutral), count: 40)), [])
        let still = mouth(.arkitTrueDepth).frames(saying: "")
        XCTAssertEqual(decoder.decode(still), [])
    }

    private func recording(_ phrase: String, as spoken: String? = nil, _ mouth: YapLipSynthesizer, seed: UInt64 = 40) throws -> YapLipPersonalTemplate {
        try XCTUnwrap(YapLipPersonalTemplate(
            phrase: phrase, engine: mouth.engine, utterance: try line(spoken ?? phrase, mouth, seed: seed),
            recordedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ))
    }

    func testARecordedLineWinsOverASpelledOne() throws {
        for engine in Self.engines {
            // This user says a name in a way no spelling rule would guess.
            let face = YapLipSynthesizer.Face(seed: 9, strangeness: 0.5)
            let own = try recording("Ask Siobhan first", as: "Ask Shivawn first", mouth(engine, face: face))
            let phrases = YapLipPhraseBank.phrases(own: ["Ask Siobhan first"])
            let said = try line("Ask Shivawn first", mouth(engine, face: face, speed: 1.15), seed: 77)

            let before = YapLipDecoder(engine: engine, phrases: phrases).decode(said, limit: phrases.count)
            let after = YapLipDecoder(engine: engine, phrases: phrases, personal: [own]).decode(said, limit: phrases.count)
            XCTAssertEqual(after.first?.text, "Ask Siobhan first", engine.title)
            XCTAssertEqual(after.first?.matchedPersonalTemplate, true)
            XCTAssertEqual(after.count, before.count, "each sentence once, recorded or not")
            let spelled = try XCTUnwrap(before.first { $0.text == "Ask Siobhan first" })
            XCTAssertFalse(spelled.matchedPersonalTemplate)
            XCTAssertLessThan(try XCTUnwrap(after.first?.distance), spelled.distance * 0.8, engine.title)
            XCTAssertGreaterThan(try XCTUnwrap(after.first?.confidence), spelled.confidence)

            // The other engine does not see a mouth alike: its recordings are left out.
            let other = try XCTUnwrap(Self.engines.first { $0 != engine })
            let foreign = YapLipDecoder(engine: other, phrases: ["Yes please"], personal: [own])
            XCTAssertEqual(foreign.decode(try line("Yes please", mouth(other)), limit: 9).map(\.text), ["Yes please"])
        }
    }

    func testCalibratingBringsEveryOtherLineCloser() throws {
        let face = YapLipSynthesizer.Face(seed: 3, strangeness: 0.9)
        let mouth = mouth(.arkitTrueDepth, face: face)
        let recorded = try YapLipCalibrationStore.prompts.enumerated().map { try recording($1, mouth, seed: UInt64($0)) }
        let calibrated = YapLipDecoder(engine: .arkitTrueDepth, phrases: YapLipPhraseBank.builtIn, personal: recorded)
        let usual = try XCTUnwrap(Self.decoders[.arkitTrueDepth])
        XCTAssertNotEqual(calibrated.classifier, usual.classifier)
        var before = 0.0, after = 0.0
        for phrase in ["Where are you", "Can you help me", "I'll be home soon", "The baby is sleeping", "Text me instead"] {
            let said = try line(phrase, mouth, seed: 21)
            before += usual.decode(said, limit: 99).first { $0.text == phrase }?.distance ?? 1
            after += calibrated.decode(said, limit: 99).first { $0.text == phrase }?.distance ?? 1
        }
        XCTAssertLessThan(after, before)
    }

    func testAModelsVisemesTakeThePlaceOfTheClassifiers() throws {
        let decoder = try XCTUnwrap(Self.decoders[.visionVisual])
        let said = try line("On my way", mouth(.visionVisual))
        let ours = decoder.decode(said)
        let same = decoder.decode(said.frames, visemes: Array(repeating: Array(repeating: 1.0 / 12, count: 12), count: said.frames.count))
        XCTAssertNotEqual(ours.first?.distance, same.first?.distance)
        // One of the wrong size is not used.
        XCTAssertEqual(decoder.decode(said.frames, visemes: [[1]]), ours)
    }

    func testTwoEnginesTogetherPreferWhatBothSaw() {
        func candidate(_ text: String, _ confidence: Double, _ engine: YapLipEngineKind) -> YapLipCandidate {
            YapLipCandidate(text: text, confidence: confidence, distance: 1 - confidence, engine: engine, matchedPersonalTemplate: false)
        }
        let a = [candidate("Yes please", 0.5, .arkitTrueDepth), candidate("On my way", 0.45, .arkitTrueDepth)]
        let b = [candidate("On my way", 0.5, .visionVisual), candidate("No thanks", 0.4, .visionVisual)]
        let merged = YapLipDecoder.merge(a, b)
        XCTAssertEqual(merged.map(\.text), ["On my way", "Yes please", "No thanks"])
        XCTAssertEqual(merged[0].confidence, 0.475, accuracy: 1e-9)
        XCTAssertEqual(merged[0].engine, .dualBenchmark)
        XCTAssertEqual(merged[1].engine, .arkitTrueDepth)
        XCTAssertEqual(YapLipDecoder.merge(a, []), a)
        XCTAssertEqual(YapLipDecoder.merge([], b), b)
    }

    // MARK: - Metrics

    func testFramesPerSecondAndLatency() {
        var metrics = YapLipEngineMetrics(engine: .arkitTrueDepth)
        XCTAssertEqual(metrics.framesPerSecond, 0)
        XCTAssertEqual(metrics.p95Latency, 0)
        for index in 0..<100 {
            metrics.record(YapLipFeatureFrame(
                timestamp: Double(index) / 60, features: .neutral, isArticulating: index > 50, latencyMilliseconds: Double(index + 1)
            ))
        }
        XCTAssertEqual(metrics.framesPerSecond, 60, accuracy: 0.01)
        XCTAssertEqual(metrics.meanLatency, 50.5, accuracy: 0.001)
        XCTAssertEqual(metrics.p95Latency, 95)
        XCTAssertTrue(metrics.isArticulating)
        XCTAssertEqual(metrics.frameCount, 100)
        // Slower now, and only the last two seconds count.
        for index in 0..<90 { metrics.record(YapLipFeatureFrame(timestamp: 2 + Double(index) / 30, features: .neutral)) }
        XCTAssertEqual(metrics.framesPerSecond, 30, accuracy: 0.01)
        XCTAssertFalse(metrics.isArticulating)
        // The clock of another session.
        metrics.record(YapLipFeatureFrame(timestamp: 0.5, features: .neutral, latencyMilliseconds: .nan))
        XCTAssertEqual(metrics.framesPerSecond, 0)
        XCTAssertTrue(metrics.meanLatency.isFinite)
        metrics.recordDrop()
        metrics.recordDrop(3)
        metrics.recordDrop(-5)
        XCTAssertEqual(metrics.droppedFrames, 4)
    }

    func testTheVerdictGoesByConfidenceAndThenBySpeed() {
        func metrics(_ engine: YapLipEngineKind, confidence: Double?, latency: Double) -> YapLipEngineMetrics {
            var metrics = YapLipEngineMetrics(engine: engine)
            metrics.record(YapLipFeatureFrame(timestamp: 0, features: .neutral, latencyMilliseconds: latency))
            if let confidence {
                metrics.recordDecoding((0..<5).map {
                    YapLipCandidate(text: "\($0)", confidence: confidence, distance: 0, engine: engine, matchedPersonalTemplate: false)
                })
            }
            return metrics
        }
        let a = metrics(.arkitTrueDepth, confidence: 0.8, latency: 12)
        XCTAssertEqual(a.topCandidates.count, 3)
        XCTAssertEqual(a.decodedUtterances, 1)
        XCTAssertEqual(
            YapLipBenchmarkVerdict.compare(a, metrics(.visionVisual, confidence: 0.4, latency: 2)),
            YapLipBenchmarkVerdict(winner: .arkitTrueDepth, reason: .confidence)
        )
        XCTAssertEqual(
            YapLipBenchmarkVerdict.compare(a, metrics(.visionVisual, confidence: 0.79, latency: 2)),
            YapLipBenchmarkVerdict(winner: .visionVisual, reason: .latency)
        )
        XCTAssertNil(YapLipBenchmarkVerdict.compare(a, metrics(.visionVisual, confidence: 0.8, latency: 12)))
        XCTAssertNil(YapLipBenchmarkVerdict.compare(a, metrics(.visionVisual, confidence: nil, latency: 1)), "one has read nothing yet")
    }

    func testADeviceWithoutTrueDepthFallsBackToVision() {
        for asked in [YapLipEngineKind.arkitTrueDepth, .dualBenchmark] {
            let plan = YapLipEnginePlan.resolve(requested: asked, supportsTrueDepth: false, hasCamera: true)
            XCTAssertEqual(plan.engines, [.visionVisual])
            XCTAssertEqual(plan.notice, "TrueDepth required for ARKit — Vision engine active")
            XCTAssertFalse(plan.isDemo)
        }
        let vision = YapLipEnginePlan.resolve(requested: .visionVisual, supportsTrueDepth: false, hasCamera: true)
        XCTAssertEqual(vision, YapLipEnginePlan(engines: [.visionVisual], isDemo: false, notice: nil))
        let both = YapLipEnginePlan.resolve(requested: .dualBenchmark, supportsTrueDepth: true, hasCamera: true)
        XCTAssertEqual(both, YapLipEnginePlan(engines: [.arkitTrueDepth, .visionVisual], isDemo: false, notice: nil))
        let simulator = YapLipEnginePlan.resolve(requested: .dualBenchmark, supportsTrueDepth: false, hasCamera: false)
        XCTAssertTrue(simulator.isDemo)
        XCTAssertEqual(simulator.engines.count, 2)
        XCTAssertNotNil(simulator.notice)
    }

    // MARK: - Calibration

    func testCalibrationIsKeptAndErased() throws {
        let store = YapLipCalibrationStore(directory: directory) { false }
        XCTAssertTrue(store.summary().isEmpty)
        let first = try recording("Give me five minutes", mouth(.arkitTrueDepth))
        let second = try recording("Move over there with them", mouth(.visionVisual))
        XCTAssertEqual(first.rows.count, YapLipPersonalTemplate.frames)
        XCTAssertEqual(first.visemes.count, YapLipPersonalTemplate.frames)
        XCTAssertGreaterThan(Set(first.visemes).count, 3)
        try store.add([first, second])

        let again = YapLipCalibrationStore(directory: directory) { false }
        XCTAssertEqual(store.url.lastPathComponent, "lip_calibration_v1.json")
        XCTAssertEqual(again.templates(), [first, second])
        XCTAssertEqual(again.summary().count, 2)
        XCTAssertEqual(again.summary().phrases, ["Give me five minutes", "Move over there with them"])
        XCTAssertEqual(again.summary().lastRecordedAt, first.recordedAt)
        // Small, and nothing in it but the phrase and numbers.
        let data = try Data(contentsOf: store.url)
        XCTAssertLessThan(data.count, 40_000)
        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let saved = try XCTUnwrap((file["templates"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(saved.keys), ["id", "phrase", "engine", "recordedAt", "duration", "rows", "visemes"])
        XCTAssertEqual(try store.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        try again.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
        XCTAssertTrue(store.summary().isEmpty)
        try store.clearAll()
    }

    func testOnlyTheLastThreeTakesOfAPhraseAreKept() throws {
        let store = YapLipCalibrationStore(directory: directory) { false }
        let takes = try (0..<5).map { try recording("On my way", mouth(.arkitTrueDepth), seed: UInt64($0)) }
        for take in takes { try store.add([take]) }
        try store.add([try recording("On my way", mouth(.visionVisual))])
        XCTAssertEqual(store.templates().filter { $0.engine == .arkitTrueDepth }.map(\.id), takes.suffix(3).map(\.id))
        XCTAssertEqual(store.summary().count, 4)
        XCTAssertEqual(store.summary().phrases, ["On my way"])
    }

    func testPrivacyLockHidesTheCalibrationAndErasingStillWorks() throws {
        final class Lock: @unchecked Sendable { var isOn = false }
        let privacy = Lock()
        let store = YapLipCalibrationStore(directory: directory) { privacy.isOn }
        let template = try recording("On my way", mouth(.arkitTrueDepth))
        try store.add([template])
        privacy.isOn = true
        XCTAssertEqual(store.templates(), [])
        XCTAssertTrue(store.summary().isEmpty)
        XCTAssertThrowsError(try store.add([template])) {
            XCTAssertEqual($0 as? YapLipCalibrationStore.Failure, .privacyLocked)
        }
        privacy.isOn = false
        XCTAssertEqual(store.templates(), [template], "still there, and nothing added")
        privacy.isOn = true
        try store.clearAll()
        privacy.isOn = false
        XCTAssertEqual(store.templates(), [])
    }

    func testTheCalibrationFollowsTheStoresPrivacyLock() throws {
        let shared = YapSharedStore(
            customContainerURL: directory, customDefaults: UserDefaults(suiteName: "lip-\(UUID().uuidString)"),
            enableDarwinNotifications: false
        )
        let store = YapLipCalibrationStore(store: shared)
        try store.add([try recording("On my way", mouth(.arkitTrueDepth))])
        XCTAssertEqual(store.summary().count, 1)
        var settings = shared.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(shared.saveSettings(settings))
        XCTAssertEqual(store.summary().count, 0)
    }

    func testABrokenFileIsNoCalibration() throws {
        let store = YapLipCalibrationStore(directory: directory) { false }
        try Data("{\"version\":1,\"templates\":[{\"phrase\":".utf8).write(to: store.url)
        XCTAssertEqual(store.templates(), [])
        let template = try recording("On my way", mouth(.arkitTrueDepth))
        try store.add([template])
        // One with rows missing is left out, the whole one stays.
        var short = template
        short.rows.removeLast()
        try store.add([short])
        XCTAssertEqual(store.templates(), [template])
    }

    func testARecordingHasToBeAboutAsLongAsItsPhrase() throws {
        let short = try line("Yes please", mouth(.arkitTrueDepth))
        XCTAssertNotNil(YapLipPersonalTemplate(phrase: "Yes please", engine: .arkitTrueDepth, utterance: short))
        XCTAssertNil(YapLipPersonalTemplate(phrase: "Please mute your microphone before the next long meeting starts", engine: .arkitTrueDepth, utterance: short))
        XCTAssertNil(YapLipPersonalTemplate(phrase: "   ", engine: .arkitTrueDepth, utterance: short))
        XCTAssertNil(YapLipPersonalTemplate(phrase: "Yes please", engine: .dualBenchmark, utterance: short))
    }

    func testThePromptsCoverEveryMouthShape() {
        XCTAssertEqual(YapLipCalibrationStore.prompts.count, 10)
        var seen: [YapLipViseme: Int] = [:]
        for prompt in YapLipCalibrationStore.prompts {
            for viseme in Set(YapLipLexicon.visemes(for: prompt).map(\.viseme)) { seen[viseme, default: 0] += 1 }
        }
        for viseme in YapLipViseme.allCases where viseme != .neutral {
            XCTAssertGreaterThanOrEqual(seen[viseme] ?? 0, 2, "\(viseme)")
        }
        // Neutral is the rest around every one of them.
        let speaking = YapLipCalibrationStore.prompts.flatMap(YapLipLexicon.visemes(for:)).reduce(0) { $0 + $1.duration }
        XCTAssertLessThan(speaking, 20)
    }

    // MARK: - The Way There and Back

    func testTheLink() throws {
        XCTAssertEqual(YapLipReadLink.url(fromKeyboard: true).absoluteString, "yap://lip-read?source=keyboard")
        XCTAssertEqual(YapLipReadLink.url(fromKeyboard: false).absoluteString, "yap://lip-read")
        let id = UUID()
        XCTAssertEqual(
            YapLipReadLink.request(from: YapLipReadLink.url(fromKeyboard: true, requestID: id)),
            .init(isFromKeyboard: true, requestID: id)
        )
        XCTAssertEqual(
            YapLipReadLink.request(from: try XCTUnwrap(URL(string: "YAP://Lip-Read?request=nonsense"))),
            .init(isFromKeyboard: false, requestID: nil)
        )
        XCTAssertNil(YapLipReadLink.request(from: try XCTUnwrap(URL(string: "yap://dictate?source=keyboard"))))
        XCTAssertNil(YapWidgetLink.destination(for: YapLipReadLink.url(fromKeyboard: true)))
    }

    func testTheSentenceIsLeftWhereTheKeyboardLooks() throws {
        let store = YapSharedStore(
            customContainerURL: directory, customDefaults: UserDefaults(suiteName: "lip-\(UUID().uuidString)"),
            enableDarwinNotifications: false
        )
        let anchor = YapDocumentAnchor(documentID: UUID(), contextBeforeInput: "Hello there, ", traits: YapTextTraitsFingerprint(
            keyboardType: 0, returnKeyType: 0, autocapitalizationType: 2, sensitivity: .ordinary
        ))
        let asked = YapKeyboardPendingRequest(anchor: anchor, wake: YapWakeReturn(), isLipReading: true)
        store.savePendingKeyboardRequest(asked)

        // The keyboard's own request is answered, and the field it named is still in it.
        let session = try XCTUnwrap(store.stageLipReadText("  On my way ", requestID: asked.id))
        XCTAssertEqual(session.requestId, asked.id)
        XCTAssertEqual(store.loadKeyboardSession().status, .completed)
        XCTAssertEqual(store.loadKeyboardSession().finalText, "On my way")
        XCTAssertEqual(store.loadPendingKeyboardRequest()?.anchor, anchor)
        XCTAssertEqual(
            YapPendingDeliveryLogic.decide(anchor: anchor, current: anchor, completedAt: Date(), wake: asked.wake), .insert
        )
        // Another is another, even for the same request.
        XCTAssertNotEqual(store.stageLipReadText("No thanks", requestID: asked.id)?.finalTextId, session.finalTextId)

        // Nobody asked, or they have stopped waiting: a request that names no field, and so is
        // never put in without asking.
        store.clearPendingKeyboardRequest()
        let unasked = try XCTUnwrap(store.stageLipReadText("Yes please", requestID: asked.id))
        XCTAssertNotEqual(unasked.requestId, asked.id)
        let left = try XCTUnwrap(store.loadPendingKeyboardRequest())
        XCTAssertEqual(left.id, unasked.requestId)
        XCTAssertNil(left.anchor)
        XCTAssertEqual(left.isLipReading, true)
        XCTAssertFalse(
            YapPendingDeliveryLogic.decide(anchor: left.anchor, current: anchor, completedAt: Date()).insertsWithoutAsking
        )

        XCTAssertNil(store.stageLipReadText("  ", requestID: nil))
        // A voice dictation under way is not cut off.
        XCTAssertNil(store.stageLipReadText("Yes please", requestID: nil, isDictating: true))
        XCTAssertEqual(store.loadKeyboardSession().finalText, "Yes please")
    }

    func testARequestSavedBeforeLipReadingStillLoads() throws {
        let old = Data(#"{"id":"\#(UUID().uuidString)","startedAt":1,"trigger":"tap"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(YapKeyboardPendingRequest.self, from: old).isLipReading)
    }

    // MARK: - Nothing of the Camera in the Extensions

    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    func testTheExtensionsNeverSeeTheCamera() throws {
        // An extension that so much as links ARKit or the camera is turned away by the system.
        let camera = ["ARKit", "CoreML", "Vision", "AVFoundation", "SceneKit", "RealityKit"]
        for folder in ["Shared", "YapKeyboard", "YapLiveActivity", "YapCore/Sources/YapCore/LipReading"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path))
            var count = 0
            while let file = files.nextObject() as? String {
                guard file.hasSuffix(".swift") else { continue }
                count += 1
                let text = try String(contentsOf: ios.appendingPathComponent("\(folder)/\(file)"), encoding: .utf8)
                let code = text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.hasPrefix("//") }
                let imports = code.filter { $0.hasPrefix("import ") || $0.contains(" import ") && $0.hasPrefix("@") }
                for framework in camera {
                    XCTAssertFalse(
                        imports.contains { $0.split(separator: " ").contains(Substring(framework)) }, "\(folder)/\(file): \(framework)"
                    )
                }
                XCTAssertFalse(code.contains { $0.contains("AVCapture") }, "\(folder)/\(file)")
            }
            XCTAssertGreaterThan(count, 0, folder)
        }
        let locked = try String(
            contentsOf: ios.appendingPathComponent("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"), encoding: .utf8
        )
        XCTAssertFalse(locked.contains("ARKit"))
    }

    func testARKitAndTheLipReadingScreenAreInTheAppAlone() throws {
        let project = try String(contentsOf: ios.appendingPathComponent("Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        func block(_ id: String) throws -> Substring {
            let start = try XCTUnwrap(project.range(of: "\n\t\t\(id) /* "), id)
            let end = try XCTUnwrap(project[start.upperBound...].range(of: "\n\t\t};"))
            return project[start.lowerBound..<end.lowerBound]
        }
        let app = (sources: "8682261519D15BD64A9E5D31", frameworks: "F001BC2AF9EB5498B3360756")
        let others = [
            "1354BA372DBE8B8AD46CFAE6", "3355F9DDF4C213E17EBE00C3", "4D1A37D2255DBA104C4B312C", "B4715F1FE4B53A14A19FF17F",
            "D9A100000000000000000021", "D9A100000000000000000022"
        ]
        XCTAssertTrue(try block(app.frameworks).contains("ARKit.framework in Frameworks"))
        let folders = ["Yap/Services", "Yap/Views"]
        let files = try folders.flatMap { folder in
            try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent(folder).path).filter { $0.hasPrefix("YapLip") }
        }
        XCTAssertGreaterThanOrEqual(files.count, 2)
        for file in files { XCTAssertTrue(try block(app.sources).contains("\(file) in Sources"), file) }
        for id in others {
            let phase = try block(id)
            XCTAssertFalse(phase.contains("ARKit"), id)
            XCTAssertFalse(phase.contains("YapLip"), id)
        }
    }
}
