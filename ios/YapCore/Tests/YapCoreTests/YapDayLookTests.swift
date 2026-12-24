import CryptoKit
import XCTest
@testable import YapCore

/// Day Look on the iPhone: how far a look may go, that it is the same on the Mac, what is never
/// shown in one, that no file is ever changed by one, and how it travels. `DayLookTests` has the
/// Mac's side.
final class YapDayLookTests: XCTestCase {
    private struct Keys: YapMomentKeyStoring {
        let stored = SymmetricKey(size: .bits256)
        func key(creating: Bool) -> SymmetricKey? { stored }
    }

    private let keys = Keys()
    private var folder: URL!
    private var store: YapSharedStore!
    private var suite = ""
    private let day = "2027-01-15"
    /// 2027-01-15 08:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-look-\(UUID().uuidString)")
        suite = "com.yap.tests.look.\(UUID().uuidString)"
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: suite)!, enableDarwinNotifications: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func look(_ choice: YapLookChoice? = nil) throws -> YapLookRecipe {
        try XCTUnwrap(YapLookRecipe(
            day: day, temperature: 0.12, saturation: 0.05, contrast: -0.03, splitTone: 0.06, shadowHue: 0.6, lightHue: 0.1,
            choice: choice))
    }

    private func moment(_ kind: YapVisualMomentKind = .ambientPhoto, _ change: (inout YapVisualMoment) -> Void = { _ in }) throws
        -> YapVisualMoment
    {
        var moment = YapVisualMoment(capturedAt: now, kind: kind, look: try look(), calendar: utc)
        change(&moment)
        return moment
    }

    private func vibes(_ key: String, _ moods: [(YapVibeMood, Double)], chill: Int? = nil, accent: String? = nil) -> YapVibesDay {
        let palette = accent.flatMap { YapVibesRGBColor(hex: $0) }.map { YapVibesPalette(dominant: $0, secondary: $0, accent: $0) }
        return YapVibesDay(
            date: key, title: key, chillScore: chill,
            moods: moods.map { YapVibesMoodShare(mood: $0.0.rawValue, label: $0.0.label, count: 1, fraction: $0.1) },
            palette: palette)
    }

    // MARK: - How Far a Look Goes

    func testEveryNumberIsHeldWithinItsBounds() throws {
        let wild = try XCTUnwrap(YapLookRecipe(
            day: day, temperature: 9, saturation: -9, contrast: 9, splitTone: 9, shadowHue: 7.25, lightHue: -0.25))
        XCTAssertEqual(wild.temperature, 0.15)
        XCTAssertEqual(wild.saturation, -0.08)
        XCTAssertEqual(wild.contrast, 0.06)
        XCTAssertEqual(wild.splitTone, 0.08)
        XCTAssertEqual(wild.shadowHue, 0.25)
        XCTAssertEqual(wild.lightHue, 0.75)
        let broken = try XCTUnwrap(YapLookRecipe(
            day: day, temperature: .nan, saturation: .infinity, contrast: -.infinity, splitTone: -1, shadowHue: .nan))
        XCTAssertEqual(broken, YapLookRecipe(day: day))
        // Neither what is read nor what a room adds gets round them.
        let read = try JSONDecoder().decode(YapLookRecipe.self, from: Data(#"{"day":"2027-01-15","temp":4,"sat":4,"con":-4,"split":4}"#.utf8))
        XCTAssertEqual([read.temperature, read.saturation, read.contrast, read.splitTone], [0.15, 0.08, -0.06, 0.08])
        XCTAssertEqual(wild.warmed(by: 3).temperature, 0.15)
        XCTAssertEqual(wild.warmed(by: -30).temperature, -0.15)
        XCTAssertEqual(YapLookRecipe.temperatureBounds, -0.15...0.15)
        XCTAssertEqual(YapLookRecipe.saturationBounds, -0.08...0.08)
        XCTAssertEqual(YapLookRecipe.contrastBounds, -0.06...0.06)
        XCTAssertEqual(YapLookRecipe.splitToneBounds, 0...0.08)
        for text in ["", "today", "2027-1-15", "2027-13-01", "2027-01-32", "2027-01-15 or so", "2027/01/15"] {
            XCTAssertNil(YapLookRecipe(day: text), text)
        }
    }

    /// "Nothing extreme", measured: at every corner of the bounds, and all round the wheel.
    func testNoLookMovesThePictureFar() throws {
        var worst = 0.0, furthest = 0.0
        for corner in 0..<8 {
            for turn in 0..<12 {
                let hue = Double(turn % 6) / 6
                let recipe = try XCTUnwrap(YapLookRecipe(
                    day: day, temperature: corner & 1 == 0 ? -1 : 1, saturation: corner & 2 == 0 ? -1 : 1,
                    contrast: corner & 4 == 0 ? -1 : 1, splitTone: 1, shadowHue: hue + (turn < 6 ? 0 : 0.5), lightHue: hue))
                let shift = Self.shift(YapDayLook.cube(recipe))
                worst = max(worst, shift.mean)
                furthest = max(furthest, shift.most)
            }
        }
        XCTAssertLessThan(worst, 0.045, "the mean distance from the picture as it is")
        XCTAssertLessThan(furthest, 0.15)
        XCTAssertGreaterThan(worst, 0.01, "and still something to see")
    }

    func testALookLeavesBlackWhiteAndNothingAlone() throws {
        let plain = YapDayLook.cube(try XCTUnwrap(YapLookRecipe(day: day)))
        XCTAssertEqual(plain.count, 33 * 33 * 33 * 4)
        XCTAssertEqual(Self.shift(plain).most, 0, "without a number there is no look")
        let cube = YapDayLook.cube(try look())
        XCTAssertEqual(Array(cube.prefix(4)), [0, 0, 0, 1], "blocks stay black")
        XCTAssertEqual(Array(cube.suffix(4)), [1, 1, 1, 1])
        XCTAssertTrue(cube.allSatisfy { $0 >= 0 && $0 <= 1 })
        XCTAssertEqual(YapDayLook.cubeData(try look()).count, cube.count * 4)
        // Warm is more red than blue, and cool the other way round.
        let middle = (16 * 33 * 33 + 16 * 33 + 16) * 4
        for (temperature, isWarm) in [(0.15, true), (-0.15, false)] {
            let grey = YapDayLook.cube(try XCTUnwrap(YapLookRecipe(day: day, temperature: temperature)))
            XCTAssertEqual(grey[middle] > grey[middle + 2], isWarm)
        }
    }

    func testThereIsNoGrainAndNoVignette() throws {
        for path in ["ios/YapCore/Sources/YapCore/Look/YapDayLook.swift", "ios/Yap/Services/YapLookRenderer.swift",
                     "native/Sources/yap-helper/Look/YapLookRenderer.swift"] {
            let text = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            for word in ["CIVignette", "CIRandomGenerator", "random", "CIPhotoEffect", "CINoise"] {
                XCTAssertFalse(text.contains(word), "\(path): \(word)")
            }
        }
    }

    // MARK: - The Same on the Mac

    /// `DayLookTests` on the Mac expects the same tables, from the same file.
    func testTheTableIsTheOneTheMacDraws() throws {
        let files = ["ios/YapCore/Sources/YapCore/Look/YapDayLook.swift", "native/Sources/yap-helper/Look/YapDayLook.swift"]
            .map { repository.appendingPathComponent($0) }
        XCTAssertEqual(try Data(contentsOf: files[0]), try Data(contentsOf: files[1]), "one file, twice")
        for (recipe, expected) in try Self.agreed() {
            XCTAssertEqual(Self.hash(YapDayLook.cubeData(recipe)), expected, recipe.drawingKey)
        }
    }

    static func agreed() throws -> [(YapLookRecipe, String)] {
        let warm = try XCTUnwrap(YapDayLook.recipe(for: .init(
            day: "2027-01-15", chillScore: 40, moods: ["happy": 0.7, "surprised": 0.3], accent: [0.9, 0.5, 0.2])))
        let cool = try XCTUnwrap(YapDayLook.recipe(for: .init(day: "2027-01-16", chillScore: 90, moods: ["sad": 0.6, "neutral": 0.4])))
        let bounds = try XCTUnwrap(YapLookRecipe(
            day: "2027-01-17", temperature: -0.15, saturation: 0.08, contrast: 0.06, splitTone: 0.08, shadowHue: 0.58, lightHue: 0.08))
        return [
            (warm, "7a7a9041d7e567ee0ece3b609abb992c7d6b53de655ada925c74e915867a9cbc"),
            (cool, "92ea33efd08554e577cae43d8c4defe4cc4e55a3bde2212fd812514c5bfeacda"),
            (bounds, "4df712951c30fa0262b0cc09c4418ea06d6736b467cccb64b974aa197f787e03")
        ]
    }

    // MARK: - From a Day to a Look

    func testADaysVibesMakeItsLookAndADayWithoutHasNone() throws {
        func recipe(_ day: YapVibesDay) -> YapLookRecipe? { YapDayLook.recipe(for: .init(day)) }
        let upbeat = try XCTUnwrap(recipe(vibes(day, [(.happy, 0.8), (.surprised, 0.2)])))
        let low = try XCTUnwrap(recipe(vibes(day, [(.sad, 0.8), (.neutral, 0.2)])))
        XCTAssertGreaterThan(upbeat.temperature, 0)
        XCTAssertLessThan(low.temperature, 0)
        XCTAssertGreaterThan(upbeat.saturation, low.saturation)
        XCTAssertNil(recipe(vibes(day, [])), "no Vibes, no look")
        XCTAssertNotNil(recipe(vibes(day, [], chill: 70)))
        XCTAssertEqual(recipe(vibes(day, [(.happy, 1)], accent: "#FF0000"))?.lightHue, 0)
        XCTAssertEqual(recipe(vibes(day, [(.happy, 1)], accent: "#808080"))?.lightHue, 0.09, "a grey has no hue")
        XCTAssertEqual(upbeat, recipe(vibes(day, [(.surprised, 0.2), (.happy, 0.8)])), "whatever order the moods are in")
        let encoder = JSONEncoder()
        XCTAssertLessThan(try encoder.encode(low.choosing(.off)).count, 200)
        XCTAssertEqual(try JSONDecoder().decode(YapLookRecipe.self, from: encoder.encode(low.choosing(.on))), low.choosing(.on))
    }

    func testTheStripHasTodayAndTheWeekBeforeAndNothingUnderPrivacyLock() throws {
        let days = ["2027-01-15", "2027-01-14", "2027-01-12", "2027-01-08", "2027-01-07", "2027-01-16"].map { vibes($0, [(.happy, 1)]) }
            + [vibes("2027-01-13", [])]
        func looks(locked: Bool = false, on: Bool = true) -> [String] {
            YapLookStrip.looks(
                days: days, now: now, calendar: utc, isPrivacyLocked: locked, rules: YapLookRules(isOn: on)).map(\.day)
        }
        XCTAssertEqual(looks(), ["2027-01-15", "2027-01-14", "2027-01-12", "2027-01-08"])
        XCTAssertEqual(looks(locked: true), [])
        XCTAssertEqual(looks(on: false), [])
    }

    func testADayIsCalledWhatItIs() {
        let us = Locale(identifier: "en_US")
        func label(_ day: String) -> String { YapDayLook.label(forDay: day, now: now, calendar: utc, locale: us) }
        XCTAssertEqual(label("2027-01-15"), "Today")
        XCTAssertEqual(label("2027-01-14"), "Thursday")
        XCTAssertEqual(label("2027-01-09"), "Saturday")
        XCTAssertEqual(label("2027-01-08"), "Jan 8")
        XCTAssertEqual(YapLookState.offDocument.label(), "Off · Document")
        XCTAssertEqual(YapLookState.original.label(), "Original")
    }

    // MARK: - Look Off

    func testAnythingWithWritingOnItIsShownAsItIsUntilTheUserSaysSo() throws {
        let rules = YapLookRules()
        XCTAssertEqual(try moment().lookState(rules), .look(day: day))
        var written = [try moment(.whiteboard), try moment(.slide), try moment { $0.ocrText = "Total 42" }]
        written.append(try moment {
            $0.page = YapVisualPage(quad: YapPageQuad(
                topLeft: .init(x: 0, y: 0), topRight: .init(x: 1, y: 0), bottomRight: .init(x: 1, y: 1),
                bottomLeft: .init(x: 0, y: 1)), otherFilename: YapVisualMoment.imageFilename(for: UUID()))
        })
        written += try YapVisualSubject.allCases.map { subject in try moment { $0.subject = subject } }
        for photo in written {
            XCTAssertEqual(photo.lookState(rules), .offDocument)
            XCTAssertNil(photo.drawnLook(rules))
            var on = photo
            on.look?.choice = .on
            XCTAssertEqual(on.lookState(rules), .look(day: day))
            XCTAssertEqual(photo.lookState(YapLookRules(staysOffDocuments: false)), .look(day: day))
        }
        XCTAssertNil(try moment { $0.look?.choice = .off }.drawnLook(rules))
        XCTAssertNil(try moment { $0.look = nil }.lookState(rules), "no row for a photo without one")
        XCTAssertNil(try moment().lookState(YapLookRules(isOn: false)))
        XCTAssertEqual(YapLookBypass.options(for: try look(), isDocument: true), [.look(day: day), .offDocument])
        XCTAssertEqual(YapLookBypass.options(for: try look(.off), isDocument: true), [.look(day: day), .original])
        XCTAssertEqual(YapLookBypass.options(for: try look(), isDocument: false), [.look(day: day), .original])
    }

    // MARK: - The File Stays

    func testNoLookEverChangesTheFileOfAPhoto() throws {
        let photo = try moment()
        let bytes = Data((0..<2_048).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: bytes))
        for choice in [YapLookChoice.off, .on, nil] {
            store.updateVisualMoment(id: photo.id) { $0.look?.choice = choice }
            let kept = try XCTUnwrap(store.loadVisualMoments().first)
            XCTAssertEqual(kept.look, try look(choice))
            XCTAssertEqual(kept.imageFilename, photo.imageFilename)
            XCTAssertEqual(store.visualMomentImageData(for: kept), bytes)
        }
        let copy = try XCTUnwrap(YapStagedMoment(jpegData: Data("in its look".utf8), inTemporary: folder))
        XCTAssertEqual(try Data(contentsOf: copy.url), Data("in its look".utf8))
        copy.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.url.path))
        XCTAssertNil(YapStagedMoment(jpegData: Data(), inTemporary: folder))
    }

    /// Text is read from the camera's own photo, and nothing that is drawn is ever kept.
    func testTheAppReadsTextFromTheFileAndKeepsNothingThatIsDrawn() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent("ios/Yap/\(path)"), encoding: .utf8)
        }
        let service = try source("Services/YapVisualCaptureService.swift")
        XCTAssertTrue(service.contains("readText(of: moment, jpegData: photo.jpegData)"))
        XCTAssertTrue(service.contains("saveToPhotos(jpegData: photo.jpegData"))
        XCTAssertEqual(service.components(separatedBy: "YapLookRenderer.").count - 1, 1, "only what is put on the screen")
        let renderer = try source("Services/YapLookRenderer.swift")
        for writing in ["write(", "FileManager", "addVisualMoment", "updateVisualMoment"] {
            XCTAssertFalse(renderer.contains(writing), writing)
        }
        // What Live Text and the lines are read from is the photo as it was taken.
        XCTAssertTrue(try source("Views/YapMomentViewer.swift").contains("let analyzer = Self.analyzer, let image = original else"))
        XCTAssertTrue(try source("Services/YapMediaViewerModel.swift").contains("let picture = loaded?.cgImage else { return }"))
    }

    // MARK: - Room Look

    func testAClipLeansToItsRoomWithinTheBounds() throws {
        let recipe = try look()
        XCTAssertEqual(YapRoomLook.recipe(recipe, liveliness: nil), recipe, "nothing heard, nothing changed")
        XCTAssertEqual(YapRoomLook.recipe(recipe, liveliness: 1).temperature, 0.15, "no further than the bounds")
        XCTAssertEqual(YapRoomLook.recipe(recipe, liveliness: 0).temperature, 0.07, accuracy: 1e-9)
        XCTAssertEqual(YapRoomLook.recipe(recipe, liveliness: .nan), recipe)

        func turn(_ speaker: String, _ words: Int, at offset: Double, _ tags: [YapSoundTag] = []) -> YapTranscriptTurn {
            YapTranscriptTurn(
                speaker: speaker, text: Array(repeating: "word", count: words).joined(separator: " "),
                timestamp: now.addingTimeInterval(offset), soundTags: tags)
        }
        func liveliness(_ turns: [YapTranscriptTurn]) -> Double? { YapLookStrip.liveliness(turns: turns, from: now, seconds: 10) }
        XCTAssertNil(liveliness([]))
        XCTAssertNil(liveliness([turn("Maya", 40, at: -60), turn("Maya", 40, at: 60)]), "too long before, and after")
        let calm = try XCTUnwrap(liveliness([turn("Maya", 4, at: 2)]))
        let lively = try XCTUnwrap(liveliness([
            turn("Maya", 40, at: -5), turn("Raj", 40, at: 1, [.laughter]), turn("Ana", 30, at: 4, [.applause]), turn("Lee", 20, at: 8)
        ]))
        XCTAssertLessThan(calm, 0.3)
        XCTAssertGreaterThan(lively, 0.7)
    }

    // MARK: - What a Record Can Have

    func testARecordFromBeforeAndOneThatCannotBeReadBothKeepThePhoto() throws {
        let encoder = JSONEncoder()
        let full = try moment {
            $0.subject = .receipt
            $0.glimpse = YapGlimpse(
                filename: YapGlimpse.filename(for: $0.id), stillSeconds: 1.5, durationSeconds: 3, audioSource: "meeting",
                audioSourceId: UUID(), audioSecondsAtStill: 42)
            $0.context = YapSnapContext(people: ["Hitesh"], topic: "Budget review")
        }
        XCTAssertEqual(try JSONDecoder().decode(YapVisualMoment.self, from: encoder.encode(full)), full)

        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoder.encode(full)) as? [String: Any])
        let extras = ["look", "subject", "glimpse", "context"]
        var before = object
        extras.forEach { before.removeValue(forKey: $0) }
        var odd = object
        for (key, value) in ["look": "blue", "subject": "poem", "glimpse": ["filename": "../../x.mov"], "context": 7] as [String: Any] {
            odd[key] = value
        }
        for record in [before, odd] {
            let read = try JSONDecoder().decode(YapVisualMoment.self, from: JSONSerialization.data(withJSONObject: record))
            XCTAssertEqual(read.id, full.id)
            XCTAssertNil(read.look)
            XCTAssertNil(read.subject)
            XCTAssertNil(read.glimpse)
            XCTAssertNil(read.context)
        }
        // A photo with none of them is written as it always was.
        let plain = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: encoder.encode(YapVisualMoment(capturedAt: now, kind: .slide))) as? [String: Any])
        XCTAssertTrue(Set(plain.keys).isDisjoint(with: extras))
    }

    /// What a photo is of and who was there are words like any other.
    func testALockSealsTheSubjectAndTheContextAndGivesThemBack() throws {
        var photo = try moment {
            $0.subject = .receipt
            $0.context = YapSnapContext(people: ["Hitesh"], topic: "Budget")
        }
        photo.glimpse = YapGlimpse(filename: YapGlimpse.filename(for: photo.id), stillSeconds: 1, durationSeconds: 2)
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data("photo".utf8)))
        let locked = try XCTUnwrap(store.lockVisualMoment(id: photo.id, keys: keys))
        XCTAssertNil(locked.subject)
        XCTAssertNil(locked.context)
        XCTAssertNil(locked.glimpse)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(locked), as: UTF8.self).contains("Hitesh"))
        var access = YapMomentAccess()
        access.grant(photo.id)
        let words = store.words(of: locked, access: access, keys: keys)
        XCTAssertEqual(words.subject, .receipt)
        XCTAssertEqual(locked.lookState(YapLookRules(), words: words), .offDocument, "open, it is a document still")
        let open = try XCTUnwrap(store.unlockVisualMoment(id: photo.id, access: access, keys: keys))
        XCTAssertEqual(open.subject, .receipt)
        XCTAssertEqual(open.context, photo.context)
        XCTAssertEqual(open.look, photo.look)
    }

    func testTheMotionOfAPhotoGoesAsItIsCovered() throws {
        let photo = try moment { $0.glimpse = YapGlimpse(filename: YapGlimpse.filename(for: $0.id), stillSeconds: 1, durationSeconds: 2) }
        XCTAssertTrue(photo.filenames.contains(YapGlimpse.filename(for: photo.id)))
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data("photo".utf8)))
        let recipe = YapRedactionRecipe([YapRedactionRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)])
        let covered = try XCTUnwrap(store.redactVisualMoment(
            id: photo.id, recipe: recipe, flattened: Data("blocks".utf8), visibleText: nil))
        XCTAssertNil(covered.glimpse, "it shows what the blocks cover")
        XCTAssertEqual(covered.look, photo.look)
    }

    // MARK: - To the Mac

    /// The body as a Mac from before looks reads it: every key it knows, and nothing it chokes on.
    private struct OlderMac: Decodable {
        var id, capturedAt, kind, mimeType, imageBase64: String
        var momentId, meetingId, caption, ocrText: String?
        var useAsDayCover: Bool
    }

    func testTheLookGoesBesideAPhotoThatIsUntouchedAndAnOlderMacTakesIt() throws {
        let photo = try moment { $0.look?.choice = .on }
        let bytes = Data("the photo as it was taken".utf8)
        let sent = YapMediaUploadRequest(moment: photo, jpegData: bytes)
        XCTAssertEqual(sent.look?.drawingKey, photo.look?.drawingKey)
        XCTAssertEqual(sent.look?.choice, .on)
        XCTAssertEqual(sent.look?.isDocument, false)
        let body = try JSONEncoder().encode(sent)
        let older = try JSONDecoder().decode(OlderMac.self, from: body)
        XCTAssertEqual(Data(base64Encoded: older.imageBase64), bytes)
        XCTAssertEqual(older.kind, "ambientPhoto")
        XCTAssertEqual(try JSONDecoder().decode(YapMediaUploadRequest.self, from: body), sent)

        // The Mac is told what only this iPhone knows, and never what is on the photo or who was there.
        let scanned = try moment {
            $0.subject = .document
            $0.context = YapSnapContext(people: ["Hitesh"])
        }
        let request = YapMediaUploadRequest(moment: scanned, jpegData: bytes)
        XCTAssertEqual(request.look?.isDocument, true)
        XCTAssertEqual(YapMediaUploadRequest(
            moment: scanned, jpegData: bytes, looks: YapLookRules(staysOffDocuments: false)).look?.isDocument, false)
        XCTAssertNil(YapMediaUploadRequest(moment: scanned, jpegData: bytes, looks: YapLookRules(isOn: false)).look)
        let text = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        XCTAssertFalse(text.contains("Hitesh") || text.contains("subject") || text.contains("context"))
        let plain = String(decoding: try JSONEncoder().encode(
            YapMediaUploadRequest(moment: YapVisualMoment(kind: .slide), jpegData: bytes)), as: UTF8.self)
        XCTAssertFalse(plain.contains("look"))
    }

    func testAnotherLookIsAnotherVersionForTheMac() throws {
        let photo = try moment()
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data("photo".utf8)))
        store.markVisualMomentSynced(photo)
        XCTAssertEqual(store.pendingVisualMoments(), [])
        let changed = try XCTUnwrap(store.updateVisualMoment(id: photo.id) { $0.look?.choice = .off })
        XCTAssertNotEqual(changed.uploadId, photo.uploadId)
        XCTAssertEqual(store.pendingVisualMoments().map(\.id), [photo.id])
    }

    // MARK: - Settings

    func testTheSixSwitchesAreOn() throws {
        let before = Data(#"{"dayChordEnabled":false}"#.utf8)
        for settings in [YapSettings(), try JSONDecoder().decode(YapSettings.self, from: Data("{}".utf8)), try JSONDecoder().decode(YapSettings.self, from: before)] {
            XCTAssertTrue(settings.dayLookEnabled)
            XCTAssertTrue(settings.lookOffForDocuments)
            XCTAssertTrue(settings.glimpseEnabled)
            XCTAssertTrue(settings.snapContextEnabled)
            XCTAssertTrue(settings.snapPasteEnabled)
            XCTAssertTrue(settings.showsDayChord, "nobody ever saw the switch an earlier build saved as off")
        }
        for (query, id) in [("day look", "vibes.dayLook"), ("look off for documents", "vibes.lookOffDocuments"), ("day chord", "vibes.dayChord")] {
            let found = try XCTUnwrap(YapSettingsCatalog.shown.search(query: query).first, query)
            XCTAssertEqual(found.id, id)
            XCTAssertEqual(YapSettingsCatalog.target(for: id)?.screen, .vibes)
        }
    }

    /// The three that switch nothing yet are saved, and are neither in Settings nor found by search.
    func testASwitchForWhatIsNotBuiltYetIsNowhereToBeSeen() throws {
        let page = try String(contentsOf: repository.appendingPathComponent("ios/Yap/Views/VibesSettingsView.swift"), encoding: .utf8)
        XCTAssertEqual(YapSettingsCatalog.notBuiltYet, ["vibes.glimpse", "vibes.snapContext", "vibes.snapPaste"])
        for id in YapSettingsCatalog.notBuiltYet {
            let title = try XCTUnwrap(YapSettingsCatalog.registry.setting(id: id), id).title
            XCTAssertNil(YapSettingsCatalog.shown.setting(id: id), id)
            XCTAssertNil(YapSettingsCatalog.target(for: id), id)
            XCTAssertFalse(YapSettingsCatalog.shown.search(query: title).contains { $0.id == id }, id)
            XCTAssertFalse(page.contains(title), id)
        }
        XCTAssertFalse(page.contains("on their way"))
        XCTAssertTrue(page.contains("\\.dayLookEnabled") && page.contains("\\.lookOffForDocuments"))
    }

    // MARK: - Privacy Lock

    private static let settingsKey = "yap.shared.settings.v1"
    private var settingsFile: URL { folder.appendingPathComponent("\(Self.settingsKey).json") }

    func testThereIsNoLookUnlessEverySavedCopySaysTheLockIsOff() throws {
        XCTAssertNil(store.lookPermit(), "nothing saved")
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        let off = try Data(contentsOf: settingsFile)
        XCTAssertNotNil(store.lookPermit())

        // The keyboard or a widget locked it: what another store saved counts at once.
        let other = YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: suite)!, enableDarwinNotifications: false)
        other.saveSettings(YapSettings(privacyLockEnabled: true))
        let on = try Data(contentsOf: settingsFile)
        XCTAssertNil(store.lookPermit(), "locked by another process")

        let defaults = UserDefaults(suiteName: suite)!
        for (file, copy, why) in [
            (off, on, "the copy says it is on"), (on, off, "the file says it is on"), (Data("{".utf8), off, "a damaged file"),
            (off, Data("{".utf8), "a damaged copy"), (Data("{}".utf8), off, "a file that does not say")
        ] {
            try file.write(to: settingsFile)
            defaults.set(copy, forKey: Self.settingsKey)
            XCTAssertNil(store.lookPermit(), why)
        }
        try FileManager.default.removeItem(at: settingsFile)
        defaults.removeObject(forKey: Self.settingsKey)
        XCTAssertNil(store.lookPermit(), "gone")
        defaults.set(off, forKey: Self.settingsKey)
        XCTAssertNil(store.lookPermit(), "only the copy is left")
        try off.write(to: settingsFile)
        defaults.set(off, forKey: Self.settingsKey)
        XCTAssertNotNil(store.lookPermit())
    }

    /// What is left in the defaults may be older than a lock that was in the file.
    func testALostSettingsFileIsALockAlsoWhenTheCopySaysUnlocked() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false)))
        let shutter = YapCaptureLook(try look(), permit: store.lookPermit())
        XCTAssertNotNil(shutter.look(under: store.lookPermit()))

        try FileManager.default.removeItem(at: settingsFile)
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertNotNil(defaults.data(forKey: Self.settingsKey), "the copy is still there")
        XCTAssertFalse(store.loadSettings().privacyLockEnabled, "and says unlocked")
        XCTAssertNil(store.lookPermit())
        XCTAssertFalse(store.isPrivacyLockConfirmedOff())
        XCTAssertNil(shutter.look(under: store.lookPermit()), "lost since the shutter was pressed")
        XCTAssertNil(try store.mediaUploadRequest(for: moment(), jpegData: Data("photo".utf8)).look)
        XCTAssertFalse(store.saveSettingsOnNewInstall(), "no new install: that would unlock it")
        XCTAssertNil(store.lookPermit())

        // Saving any setting writes the file again, with the lock on. Turning it off is the user's to do.
        XCTAssertTrue(store.saveSettings(store.loadSettings()))
        XCTAssertNil(store.lookPermit())
        XCTAssertTrue(store.loadSettings().privacyLockEnabled)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        XCTAssertNotNil(store.lookPermit())
    }

    /// Through the same intake as in the app: taken while the lock was on, and brought in once it is off.
    @MainActor
    func testWhatTheLockedCameraTookHasNoLookAlsoWhenItIsBroughtInUnlocked() async throws {
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        let files = [false, true].map { YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: now, isClip: $0) }
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        let store = try XCTUnwrap(self.store), calendar = utc
        XCTAssertNotNil(YapCaptureLook(try look(), permit: store.lookPermit()).look(under: store.lookPermit()), "Yap's own camera has one")

        var taken: [YapVisualMoment] = []
        let take: @MainActor (URL, YapLockedCaptureFile) async -> Bool = { _, file in
            let moment = YapVisualMoment(
                capturedAt: file.capturedAt, kind: file.kind, look: file.shutterLook.look(under: store.lookPermit()), calendar: calendar)
            taken.append(moment)
            return store.addVisualMoment(moment, jpegData: Data("photo".utf8))
        }
        let before = YapLockedCaptureIntake.takeClip
        defer { YapLockedCaptureIntake.takeClip = before }
        YapLockedCaptureIntake.takeClip = take
        var names = files.map(\.fileName)
        let intake = YapLockedCaptureIntake(
            mayImport: { true }, listing: { _ in names }, take: take,
            remove: { url in names.removeAll { $0 == url.lastPathComponent } }, handBack: { _ in })
        await intake.importSession(at: folder)

        XCTAssertEqual(taken.count, 2)
        let kept = store.loadVisualMoments()
        XCTAssertEqual(Set(kept.map(\.id)), Set(taken.map(\.id)))
        XCTAssertTrue(kept.allSatisfy { $0.look == nil })
    }

    /// The app's side: the photo and the clip are both handed over with the look of their file.
    func testTheAppTakesInWhatTheLockedCameraTookWithoutALook() throws {
        func source(_ name: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent("ios/Yap/Services/\(name).swift"), encoding: .utf8)
        }
        XCTAssertTrue(try source("YapLockedCaptureImporter").contains("look: file.shutterLook"))
        let service = try source("YapVisualCaptureService")
        let clip = try XCTUnwrap(service.components(separatedBy: "private func takeIn(lockedClip url: URL").last)
        XCTAssertTrue(clip.prefix(900).contains("look: file.shutterLook"))
        XCTAssertFalse(service.contains("lookAtShutter(takenAt"), "a look for another day than today")
    }

    func testALockThatCameOnSinceTheShutterTakesTheLookFromWhatIsStored() throws {
        func save(locked: Bool) { XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: locked), explicitUnlock: !locked)) }
        /// Stored the way the camera stores it, and read back from the disk.
        func stored(_ shutter: YapCaptureLook, locksSeen: Int = 0) throws -> YapLookRecipe? {
            let photo = YapVisualMoment(
                capturedAt: now, kind: .ambientPhoto, look: shutter.look(under: store.lookPermit(locksSeen: locksSeen)), calendar: utc)
            XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data("photo".utf8)))
            return try XCTUnwrap(store.loadVisualMoments().first { $0.id == photo.id }).look
        }
        save(locked: false)
        var shutter = YapCaptureLook(try look(), permit: store.lookPermit())
        XCTAssertEqual(try stored(shutter), try look())
        // Another setting saved meanwhile is no lock.
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false, autoCopyDictations: true)))
        XCTAssertEqual(try stored(shutter), try look())

        save(locked: true)
        XCTAssertNil(try stored(shutter), "locked while the photo was prepared")
        XCTAssertNil(try stored(YapCaptureLook(try look(), permit: store.lookPermit())), "locked all along")
        save(locked: false)
        XCTAssertNil(try stored(shutter), "locked and unlocked again while it was prepared")

        shutter = YapCaptureLook(try look(), permit: store.lookPermit())
        XCTAssertEqual(try stored(shutter), try look())
        XCTAssertNil(try stored(shutter, locksSeen: 1), "a lock the app saw and could not save")
        try Data("{".utf8).write(to: settingsFile)
        XCTAssertNil(try stored(shutter), "no telling any more")
    }

    func testNoLookIsSentToTheMacUnlessTheLockIsKnownToBeOff() throws {
        let photo = try moment()
        func sent() throws -> YapLookRecipe? { try store.mediaUploadRequest(for: photo, jpegData: Data("photo".utf8)).look }
        XCTAssertNil(try sent())
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        XCTAssertNotNil(try sent())
        // The file still says off, and is what `loadSettings` goes by.
        var locked = YapSettings()
        locked.privacyLockEnabled = true
        UserDefaults(suiteName: suite)!.set(try JSONEncoder().encode(locked), forKey: Self.settingsKey)
        XCTAssertFalse(store.loadSettings().privacyLockEnabled)
        XCTAssertNil(try sent())
    }

    /// Missing settings count as locked, and somebody who never changed one has none.
    func testANewInstallHasItsSettingsWrittenDownAndLostOnesStayLost() throws {
        XCTAssertNil(store.lookPermit())
        XCTAssertTrue(store.saveSettingsOnNewInstall())
        XCTAssertNotNil(store.lookPermit())
        XCTAssertEqual(store.loadSettings(), YapSettings())
        XCTAssertFalse(store.saveSettingsOnNewInstall(), "once")

        store.saveSettings(YapSettings(privacyLockEnabled: true))
        XCTAssertFalse(store.saveSettingsOnNewInstall())
        XCTAssertTrue(store.loadSettings().privacyLockEnabled)
        try FileManager.default.removeItem(at: settingsFile)
        UserDefaults(suiteName: suite)!.removeObject(forKey: Self.settingsKey)
        XCTAssertFalse(store.saveSettingsOnNewInstall(), "they were there")
        XCTAssertNil(store.lookPermit())

        try Data("{".utf8).write(to: settingsFile)
        XCTAssertFalse(store.saveSettingsOnNewInstall(), "damaged")
        XCTAssertEqual(try Data(contentsOf: settingsFile), Data("{".utf8))
    }

    /// The app's side of the above: it asks as the shutter is pressed, and again as it stores.
    func testTheCameraAsksTheSavedSettingsAtTheShutterAndAgainBeforeItStores() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent("ios/Yap/\(path)"), encoding: .utf8)
        }
        func ordered(_ parts: [String], in text: Substring, line: UInt = #line) {
            var rest = text
            for part in parts {
                guard let found = rest.range(of: part) else { return XCTFail("\(part) is not there, or too early", line: line) }
                rest = rest[found.upperBound...]
            }
        }
        let service = try source("Services/YapVisualCaptureService.swift")
        let photo = try XCTUnwrap(service.range(of: "        photoData: Data,"))
        ordered([
            "let look = shutterLook ?? (capturedAt == nil ? lookAtShutter() : .unattested)", "await Task.detached",
            "look: look.look(under: lookPermit()),", "store.addVisualMoment(moment, jpegData:"
        ], in: service[photo.upperBound...])
        let clip = try XCTUnwrap(service.range(of: "        clip: YapRecordedClip,"))
        ordered([
            "let look = shutterLook ?? lookAtShutter()", "await YapVisualVideoProcessor.prepare",
            "look: look.look(under: lookPermit()).map {", "store.addVisualMoment(moment, posterJPEG:"
        ], in: service[clip.upperBound...])
        XCTAssertTrue(service.contains("self?.isLockedNow() ?? true"), "what is sent asks the saved settings too")

        let camera = try source("Views/YapCameraCaptureView.swift")
        ordered(["let look = visual.lookAtShutter()", "camera.capturePhoto {", "look: look)"], in: camera[...])
        ordered(["let look = visual.lookAtShutter()", "camera.startRecording {", "look: look,"], in: camera[...])
        XCTAssertTrue(camera.contains(".onAppear {\n            visual.refreshPrivacyLock()"))
        let model = try source("Services/YapDictationBridge.swift")
        XCTAssertTrue(try XCTUnwrap(model.components(separatedBy: "private func adoptStoredSettings() {").last)
            .prefix(300).contains("refreshPrivacyLock()"))
    }

    // MARK: - On the Screen

    func testPrivacyLockLeavesNoLampNoStripAndNoLookOnThePage() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: repository.appendingPathComponent("ios/Yap/\(path)"), encoding: .utf8)
        }
        let service = try source("Services/YapVisualCaptureService.swift")
        XCTAssertFalse(service.contains("isPrivacyLocked: app.settings.privacyLockEnabled"))
        XCTAssertTrue(service.contains("var looks: [YapLookRecipe] { looks(isPrivacyLocked: isPrivacyLocked) }"))
        let camera = try source("Views/YapCameraCaptureView.swift")
        // The lamp and the strip are both drawn from the looks there are, and there are none.
        XCTAssertEqual(camera.components(separatedBy: "let looks = visual.looks\n        if !looks.isEmpty {").count - 1, 2)
        XCTAssertTrue(camera.contains("if locked { isChoosingLook = false }"))
        XCTAssertTrue(camera.contains("model.settings.privacyLockEnabled || visual.isPrivacyLocked"))
        // The viewer: the picture in its look goes with its page, and the clip's look with the clip.
        let viewer = try source("Views/YapMediaViewerController.swift")
        let lock = try XCTUnwrap(viewer.components(separatedBy: "func privacyLockChanged(isLocked: Bool) {").last?
            .components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(lock.contains("model.letGoForPrivacyLock()"))
        XCTAssertTrue(lock.contains("pager?.letGo()"))
        XCTAssertTrue(try XCTUnwrap(source("Views/YapMomentViewer.swift").components(separatedBy: "    func letGo() {").last?
            .components(separatedBy: "\n    }\n").first).contains("graded = nil"))
        XCTAssertTrue(try XCTUnwrap(source("Services/YapClipPlayback.swift").components(separatedBy: "    func evict() {").last?
            .components(separatedBy: "\n    }\n").first).contains("look = nil"))
    }

    func testTheDrawingIsTheAppsAloneAndTheExtensionsLinkNoneOfIt() throws {
        let project = try String(contentsOf: repository.appendingPathComponent("ios/Yap.xcodeproj/project.pbxproj"), encoding: .utf8)
        for file in ["YapLookRenderer", "YapCameraFrameTap", "YapLookViews", "YapPostcardComposer", "YapSnapOfferSlot"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 2, file)
        }
        let core = repository.appendingPathComponent("ios/YapCore/Sources/YapCore")
        for path in ["Look/YapDayLook.swift", "VisualCapture/YapMomentLook.swift", "VisualCapture/YapVisualMomentExtras.swift"] {
            let imports = try String(contentsOf: core.appendingPathComponent(path), encoding: .utf8)
                .components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], path)
        }
    }

    // MARK: - Helpers

    private var repository: URL {
        (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// How far a table is from the one that changes nothing, over every channel of every colour.
    static func shift(_ cube: [Float]) -> (mean: Double, most: Double) {
        let side = YapDayLook.cubeSide
        var sum = 0.0, most = 0.0
        for index in 0..<(side * side * side) {
            let place = [index % side, index / side % side, index / side / side]
            for channel in 0..<3 {
                let distance = abs(Double(cube[index * 4 + channel]) - Double(place[channel]) / Double(side - 1))
                sum += distance
                most = max(most, distance)
            }
        }
        return (sum / Double(side * side * side * 3), most)
    }
}
