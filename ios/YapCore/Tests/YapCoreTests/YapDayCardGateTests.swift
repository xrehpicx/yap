import XCTest
@testable import YapCore

/// What never gets onto a Glimpse, a Postcard, a Day Sheet or a Day Chord on the iPhone, and that no card is
/// made or kept under Privacy Lock.
final class YapGlimpsePostcardDaySheetGateTests: XCTestCase {
    private var folder: URL!
    private var suite = ""
    private var store: YapSharedStore!
    private let calendar = Calendar.current
    private lazy var midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-day-cards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "yap.day-cards.\(UUID().uuidString)"
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: UserDefaults(suiteName: suite)!, enableDarwinNotifications: false)
    }

    override func tearDownWithError() throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func at(_ hour: Int, _ minute: Int = 0, _ second: Double = 0) -> Date {
        midnight.addingTimeInterval(Double(hour * 3_600 + minute * 60) + second)
    }

    private func turn(_ text: String, _ date: Date, speaker: String = "Priya", mood: YapMoodTag? = nil, tags: [YapSoundTag] = []) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: speaker, text: text, timestamp: date, soundTags: tags, moodTag: mood)
    }

    private func day(
        _ turns: [YapTranscriptTurn] = [], marks: [YapMomentBookmark] = [], photos: [YapVisualMoment] = [], isPrivacyLocked: Bool = false,
        gaps: [YapTimelineGapSpan] = []
    ) -> YapAmbientTimelineSnapshot {
        var timeline = YapAmbientTimelineSnapshot(isPrivacyLocked: isPrivacyLocked)
        timeline.update(days: YapAmbientTimeline.days(turns: turns, bookmarks: marks, visualMoments: photos, calendar: calendar))
        timeline.update(gaps: YapAmbientTimeline.gapsByDay(gaps, isPrivacyLocked: isPrivacyLocked, calendar: calendar))
        return timeline
    }

    private var key: String { YapVibesDates.dayKey(for: midnight, calendar: calendar) }

    func testAPhotoBehindALockIsOnNoCard() throws {
        let open = YapVisualMoment(capturedAt: at(10), kind: .ambientPhoto)
        let locked = YapVisualMoment(capturedAt: at(11), kind: .ambientPhoto, useAsDayCover: true, protection: YapVisualProtection(isLocked: true))
        let source = try XCTUnwrap(day(photos: [open, locked]).cardSource(on: key))
        XCTAssertEqual(source.moments.map(\.id), [open.id])
        XCTAssertEqual(source.picked.map(\.id), [open.id])
        XCTAssertEqual(source.events.count, 1, "not even that there was one")
        XCTAssertEqual(source.sheet(chord: nil, hasQuote: true)?.photoCount, 1)
        XCTAssertTrue(try XCTUnwrap(day(photos: [locked]).cardSource(on: key)).isEmpty)
    }

    func testWhatWasSaidOrTakenWhilePausedIsLeftOut() throws {
        let paused = YapTimelineGapSpan(startDate: at(10, 0), endDate: at(10, 30), reason: .user)
        let call = YapTimelineGapSpan(startDate: at(12, 0), endDate: at(12, 30), reason: .interruption)
        let turns = [
            turn("We decided to keep the lens ring on the deck.", at(9, 58)), turn("We decided to sell the boat to Hitesh.", at(10, 5)),
            turn("Shall we go to the harbour before it is dark?", at(10, 31))
        ]
        let photos = [at(9, 50), at(10, 10), at(12, 10)].map { YapVisualMoment(capturedAt: $0, kind: .ambientPhoto) }
        let marks = [YapMomentBookmark(timestamp: at(10, 5, 3)), YapMomentBookmark(timestamp: at(9, 58, 4))]
        let source = try XCTUnwrap(day(turns, marks: marks, photos: photos, gaps: [paused, call]).cardSource(on: key))
        XCTAssertEqual(source.moments.map(\.id), [photos[0].id, photos[2].id], "a call hides nothing the user took")
        XCTAssertFalse(source.episodes.flatMap(\.turns).contains { $0.text.contains("Hitesh") })
        XCTAssertEqual(source.marks.map(\.timestamp), [at(9, 58, 4)])
        XCTAssertFalse(source.events.contains { $0.start < at(10, 30) && $0.end > at(10) }, "nor how long it went on")
        let sheet = try XCTUnwrap(source.sheet(chord: nil, hasQuote: true))
        XCTAssertEqual(sheet.quote?.text, "We decided to keep the lens ring on the deck.")
        XCTAssertFalse("\(sheet)".contains("Hitesh"))
    }

    /// The lines a Glimpse or a Postcard offers go by the rules of the Day Sheet.
    func testAPhotoCardOffersNothingThatWasSaidWhilePausedOrCanStillBeTakenBack() {
        let photo = YapVisualMoment(capturedAt: at(10, 0, 10), kind: .ambientPhoto)
        let turns = [
            turn("The lens ring stays on the deck.", at(10)), turn("We sell the boat to Hitesh.", at(10, 0, 12)),
            turn("Shall we go to the harbour?", at(10, 0, 20)), turn("Bring the spare film too.", at(10, 0, 30))
        ]
        let paused = YapTimelineGapSpan(startDate: at(10, 0, 5), endDate: at(10, 0, 20), reason: .user)
        let call = YapTimelineGapSpan(startDate: at(10, 0, 25), endDate: at(10, 0, 40), reason: .interruption)
        let timeline = day(turns, photos: [photo], gaps: [paused, call])
        XCTAssertEqual(
            timeline.cardQuotes(around: photo, turns: turns).map(\.text),
            ["The lens ring stays on the deck.", "Shall we go to the harbour?", "Bring the spare film too."])
        XCTAssertEqual(
            timeline.cardQuotes(around: photo, turns: turns, settledBefore: at(10, 0, 25)).map(\.text),
            ["The lens ring stays on the deck.", "Shall we go to the harbour?"])
        XCTAssertEqual(day(turns, photos: [photo], isPrivacyLocked: true).cardQuotes(around: photo, turns: turns), [])
        var locked = photo
        locked.protection = YapVisualProtection(isLocked: true)
        XCTAssertEqual(timeline.cardQuotes(around: locked, turns: turns), [])
    }

    /// A gap is kept with the day it began on.
    func testAPauseThatWentOnPastMidnightHidesWhatWasAfterItToo() throws {
        let paused = YapTimelineGapSpan(startDate: at(-1), endDate: at(1), reason: .user)
        let photos = [at(0, 30), at(9)].map { YapVisualMoment(capturedAt: $0, kind: .ambientPhoto) }
        let turns = [turn("We sell the boat to Hitesh.", at(0, 30, 5)), turn("Shall we go to the harbour?", at(9, 0, 5))]
        let timeline = day(turns, photos: photos, gaps: [paused])
        XCTAssertTrue(timeline.gaps(on: key).isEmpty)
        let source = try XCTUnwrap(timeline.cardSource(on: key))
        XCTAssertEqual(source.moments.map(\.id), [photos[1].id])
        XCTAssertEqual(source.episodes.flatMap(\.turns).map(\.text), ["Shall we go to the harbour?"])
        XCTAssertEqual(timeline.cardQuotes(around: photos[0], turns: turns), [])
    }

    /// Somebody in Ghost Mode who is near can have the last minute or so taken back: it is on no card
    /// before that can no longer happen.
    func testWhatCanStillBeTakenBackForAGhostWaits() throws {
        let turns = [turn("We decided to leave at six.", at(9)), turn("We decided to bring the spare film.", at(9, 5))]
        let timeline = day(turns, marks: [YapMomentBookmark(timestamp: at(9, 5, 2))], photos: [YapVisualMoment(capturedAt: at(9, 6), kind: .ambientPhoto)])
        let source = try XCTUnwrap(timeline.cardSource(on: key, settledBefore: at(9, 4)))
        XCTAssertEqual(source.episodes.flatMap(\.turns).map(\.text), ["We decided to leave at six."])
        XCTAssertEqual(source.marks, [])
        XCTAssertEqual(source.moments.count, 1, "a photo is never taken back")
        XCTAssertEqual(try XCTUnwrap(timeline.cardSource(on: key)).episodes.flatMap(\.turns).count, 2)
    }

    func testWithoutItsWordsASheetHasNothingThatWasSaid() throws {
        let turns = [turn("We decided to leave at six.", at(9), mood: .calm)]
        let source = try XCTUnwrap(day(turns, marks: [YapMomentBookmark(timestamp: at(9, 0, 2))]).cardSource(on: key))
        XCTAssertTrue(source.hasWords)
        let quiet = try XCTUnwrap(source.sheet(chord: nil, hasQuote: false))
        XCTAssertNil(quiet.quote)
        XCTAssertEqual(quiet.marks, [])
        XCTAssertEqual(quiet.markCount, 1)
        XCTAssertNotNil(source.sheet(chord: nil, hasQuote: true)?.quote)
    }

    func testThereIsNothingToMakeACardOfUnderPrivacyLock() {
        let turns = [turn("We decided to leave at six.", at(9))]
        XCTAssertNil(day(turns, isPrivacyLocked: true).cardSource(on: key))
        var timeline = day(turns)
        XCTAssertNotNil(timeline.cardSource(on: key))
        timeline.update(isPrivacyLocked: true)
        XCTAssertNil(timeline.cardSource(on: key))
    }

    /// The pass every card is made under: `YapCardPass` in the app is these two questions.
    func testTheSavedSettingsHaveToSayThatTheLockIsOffAndHaveBeenSaying() throws {
        XCTAssertNil(store.confirmedUnlockedGeneration, "nothing was ever saved")
        store.saveSettings(YapSettings(privacyLockEnabled: false))
        let before = try XCTUnwrap(store.confirmedUnlockedGeneration)
        XCTAssertFalse(store.loadPrivacyLockEnabled())
        store.saveSettings(YapSettings(privacyLockEnabled: true))
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        XCTAssertNil(store.confirmedUnlockedGeneration)
        store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true)
        XCTAssertNotEqual(store.confirmedUnlockedGeneration, before, "on and off again is another generation")
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("yap.shared.settings.v1.json"))
        XCTAssertNil(store.confirmedUnlockedGeneration)
    }

    // MARK: - Files

    func testACardIsAPrivateFileThatGoesWithWhoeverHasIt() throws {
        var copy = try XCTUnwrap(YapStagedMoment(card: Data("png".utf8), name: "Glimpse-2026-12-22", as: .png, inTemporary: folder)) as YapStagedMoment?
        let url = try XCTUnwrap(copy?.url)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("Glimpse-2026-12-22-") && url.pathExtension == "png")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, YapStagedMoment.directoryName)
        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o077, 0)
        copy = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        for bad in ["", "../../evil", "a/b", "a.b", "é", String(repeating: "a", count: 41)] {
            XCTAssertNil(YapStagedMoment(card: Data("png".utf8), name: bad, as: .png, inTemporary: folder), bad)
        }
        XCTAssertNil(YapStagedMoment(card: Data(), name: "Glimpse", as: .pdf, inTemporary: folder))

        let left = try XCTUnwrap(YapStagedMoment(card: Data("pdf".utf8), name: "Day-Sheet", as: .pdf, inTemporary: folder))
        YapStagedMoment.removeLeftovers(inTemporary: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.url.path), "what a crash left goes at launch")
    }

    // MARK: - Places

    func testATownIsOnTheCardByItselfAndAPlaceOfTheUsersOnlyWhenTheySay() throws {
        func event(_ label: String, _ precision: YapTraceEvent.Precision, from: Date, to: Date?) -> YapTraceEvent {
            YapTraceEvent(
                kind: .place, start: from.timeIntervalSince1970, end: to?.timeIntervalSince1970, rev: 1, expires: .greatestFiniteMagnitude,
                deviceId: "phone", deviceName: "iPhone", deviceClass: .iphone, place: .init(label: label, precision: precision, devices: ["phone"]))
        }
        let home = event("Home", .named, from: at(8), to: at(9)), town = event("Lisbon", .city, from: at(12), to: nil)
        let desk = event("Desk", .desk, from: at(8), to: nil)
        XCTAssertEqual(YapCardPlace(at: at(8, 30), events: [home, town, desk])?.isOnByDefault, false)
        XCTAssertEqual(YapCardPlace(at: at(8, 30), events: [home, town, desk])?.label, "Home")
        XCTAssertEqual(YapCardPlace(at: at(13), events: [home, town, desk]), YapCardPlace(at: at(14), events: [town]))
        XCTAssertEqual(YapCardPlace(at: at(13), events: [town])?.isOnByDefault, true)
        XCTAssertNil(YapCardPlace(at: at(10), events: [home, town, desk]))
    }

    // MARK: - In the App

    private var repository: URL { (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() } }
    private func text(_ path: String) throws -> String { try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8) }

    func testEveryStepOfACardAsksTheSavedSettingsAgain() throws {
        let session = try text("ios/Yap/Services/YapCardSession.swift")
        func body(_ start: String, until end: String = "\n    }\n") throws -> String {
            try XCTUnwrap(XCTUnwrap(session.components(separatedBy: start).dropFirst().first, start).components(separatedBy: end).first)
        }
        XCTAssertTrue(try body("init?(_ store: YapSharedStore) {").contains("!store.loadPrivacyLockEnabled(), let generation = store.confirmedUnlockedGeneration"))
        XCTAssertTrue(session.contains("var isValid: Bool { !store.loadPrivacyLockEnabled() && store.confirmedUnlockedGeneration == generation }"))
        let picture = try body("func picture(of moment:")
        XCTAssertTrue(picture.contains("guard isValid, !moment.isLocked") && picture.contains("return isValid ? drawn : nil"))
        // Before it is made, after it was, and once it is a file.
        let make = try body("private func make(")
        XCTAssertEqual(make.components(separatedBy: "mayGoOn").count - 1, 2)
        let share = try body("func share(as kind:")
        XCTAssertTrue(share.contains("session.mayGoOn") && share.contains("copies.forEach { $0.remove() }"))
        // Asked before each side of a postcard: the lock can come on between the two.
        let save = try body("func saveToPhotos() {")
        let sides = try XCTUnwrap(save.components(separatedBy: "for one in data {").last?.components(separatedBy: "session.visual.saveToPhotos(card: one)").first)
        XCTAssertTrue(sides.contains("guard !Task.isCancelled, session.mayGoOn else { return }"))
        // Every private word goes with the pictures.
        let letGo = try body("override func letGo() {")
        for step in ["faces = []", "photo = nil", "picked = nil", "words = \"\"", "place = \"\"", "lines = []", "knownPlace = nil"] {
            XCTAssertTrue(letGo.contains(step), step)
        }
        XCTAssertTrue(session.contains("app.library.ambient.cardQuotes(around: moment, turns: app.turns, settledBefore: app.settledBefore)"))
        // The lock ends the page, its pictures and its files in one turn.
        XCTAssertTrue(session.contains("lock = visual.$isPrivacyLocked.filter { $0 }.sink { [weak self] _ in self?.end() }"))
        let end = try body("final func end() {")
        for step in ["work?.cancel()", "letGo()", "sharer.dismiss()"] { XCTAssertTrue(end.contains(step), step) }
        XCTAssertTrue(session.contains("options: [.localOnly: true]"), "the clipboard of no other device")

        let tab = try text("ios/Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("if locked { sheetDay = nil }"))
        XCTAssertTrue(tab.contains("if chords.day == dayKey, filter == .all, !isPrivacyLocked {"))
        XCTAssertTrue(try text("ios/Yap/Services/YapVisualCaptureService.swift").contains("Self.addToPhotos(.photo(png), of: UUID(), gate: gate"))
    }

    func testNothingOfACardGoesOverTheNetwork() throws {
        let files = [
            "ios/Yap/Services/YapCardSession.swift", "ios/Yap/Views/YapPostcardComposer.swift", "ios/Yap/Views/YapDaySheetView.swift",
            "ios/YapCore/Sources/YapCore/Look/YapDayCards.swift", "ios/YapCore/Sources/YapCore/VisualCapture/YapDayCardSource.swift",
            "ios/YapCore/Sources/YapCards/YapCardRenderer.swift", "ios/YapCore/Sources/YapCards/YapDayChordStrip.swift"
        ]
        for file in files {
            let source = try text(file)
            for word in ["URLSession", "URLRequest", "import Network", "http", "mediaSync", "yapLog"] { XCTAssertFalse(source.contains(word), "\(word) in \(file)") }
        }
    }

    func testOnlyTheAppLinksTheDrawingAndNoExtensionHasAnyOfIt() throws {
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        var linked: [String] = []
        for part in project.components(separatedBy: "isa = PBXNativeTarget;").dropFirst() {
            let body = part.components(separatedBy: "productType").first ?? part
            if body.contains("/* YapCards */") { linked.append(body.components(separatedBy: "name = ")[1].components(separatedBy: ";")[0]) }
        }
        XCTAssertEqual(linked.sorted(), ["Yap", "YapCoreTests"])
        for file in ["YapCardSession", "YapDaySheetView", "YapPostcardComposer"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file).swift in Sources */").count - 1, 2, file)
        }
        for folder in ["ios/YapKeyboard", "ios/YapLiveActivity", "ios/YapShareExtension", "ios/YapLockedCameraCapture", "ios/Shared", "ios/YapCore/Sources/YapCore"] {
            let names = try XCTUnwrap(FileManager.default.enumerator(atPath: repository.appendingPathComponent(folder).path))
            for case let name as String in names where name.hasSuffix(".swift") {
                XCTAssertFalse(try text("\(folder)/\(name)").contains("import YapCards"), name)
            }
        }
        for path in ["Look/YapDayCards.swift", "VisualCapture/YapDayCardSource.swift"] {
            let imports = try text("ios/YapCore/Sources/YapCore/\(path)").components(separatedBy: .newlines).filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], path)
        }
    }
}
