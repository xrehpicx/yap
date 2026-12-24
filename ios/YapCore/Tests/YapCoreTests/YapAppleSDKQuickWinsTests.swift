import CoreGraphics
import ImageIO
import XCTest
@testable import YapCore

/// Nod to Keep, Keeper, Lift Sticker, Shelf Tags and Ask the Tape: what they decide, what Privacy
/// Lock leaves of them, and that none of their frameworks gets into an extension.
///
/// The sensors, Vision and the language model are the app's and are not run here. How the app puts
/// them together is checked by reading its source.
final class YapAppleSDKQuickWinsTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_790_000_000)
    private var root: URL!
    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-wins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// A lock that changes after it has been asked a number of times.
    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Bool]
        init(_ answers: Bool...) { self.answers = answers }
        /// The last answer stays.
        func isOn() -> Bool { lock.withLock { answers.count > 1 ? answers.removeFirst() : answers[0] } }
    }

    /// A lock that comes on after it was asked `openFor` times, and stays on.
    private final class LateLock: @unchecked Sendable {
        private let lock = NSLock()
        private let openFor: Int
        private var count = 0
        init(openFor: Int) { self.openFor = openFor }
        var asked: Int { lock.withLock { count } }
        func isOn() -> Bool {
            lock.withLock {
                count += 1
                return count > openFor
            }
        }
    }

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func turn(
        _ text: String, by speaker: String = "Maya", at offset: TimeInterval = 0, meeting: UUID? = nil,
        mood: YapMoodTag? = nil, origin: YapTurnOrigin? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: noon.addingTimeInterval(offset),
            source: meeting == nil ? .ambient : .meeting, sessionId: meeting, moodTag: mood, origin: origin
        )
    }

    private func episode(_ turns: YapTranscriptTurn...) -> YapAmbientEpisode { YapAmbientTimeline.episode(of: turns) }

    private func meetingEntry(_ title: String, turns: [YapTranscriptTurn], id: UUID, notes: String = "", isLocked: Bool = false) throws -> YapMeetingLibraryEntry {
        let session = YapMeetingSession(id: id, title: title, startedAt: noon, endedAt: noon.addingTimeInterval(600), notes: notes)
        return try XCTUnwrap(YapMeetingLibrary.entries(
            sessions: [session], vibes: [], turns: turns, privacyLockEnabled: isLocked, now: noon.addingTimeInterval(700)
        ).first)
    }

    // MARK: - Keeper

    private func photo(_ name: String, at offset: TimeInterval = 0, isCover: Bool = false, video: Bool = false) -> YapVisualMoment {
        YapVisualMoment(
            capturedAt: noon.addingTimeInterval(offset), kind: .ambientPhoto, imageFilename: name, useAsDayCover: isCover,
            video: video ? YapVisualVideo(filename: "clip.mov", durationSeconds: 3, hasAudio: false) : nil
        )
    }

    private func pick(_ moments: [YapVisualMoment], _ scores: [String: YapKeeperScore], isPrivacyLocked: Bool = false) -> String? {
        YapKeeper.coverCandidate(among: moments, scores: scores, isPrivacyLocked: isPrivacyLocked)?.imageFilename
    }

    func testTheBestLookingPhotoIsSuggested() {
        let moments = [photo("a.jpg"), photo("b.jpg", at: 60), photo("c.jpg", at: 120)]
        let scores = [
            "a.jpg": YapKeeperScore(aesthetics: 0.1, isUtility: false),
            "b.jpg": YapKeeperScore(aesthetics: 0.7, isUtility: false),
            "c.jpg": YapKeeperScore(aesthetics: -0.4, isUtility: false),
        ]
        XCTAssertEqual(pick(moments, scores), "b.jpg")
        XCTAssertEqual(pick(moments.reversed(), scores), "b.jpg", "whatever order they come in")
    }

    func testAUtilityPictureIsNeverSuggestedHoweverGoodItLooks() {
        let moments = [photo("receipt.jpg"), photo("dog.jpg", at: 60)]
        let receipt = YapKeeperScore(aesthetics: 0.95, isUtility: true)
        XCTAssertEqual(pick(moments, ["receipt.jpg": receipt, "dog.jpg": .init(aesthetics: -0.2, isUtility: false)]), "dog.jpg")
        XCTAssertNil(pick(moments, ["receipt.jpg": receipt]), "and a day of nothing else has no suggestion")
    }

    func testAFaceThatCameOutWellDecidesBetweenTwoLikePictures() {
        let blink = YapKeeperScore(aesthetics: 0.5, isUtility: false, faceQualities: [0.1])
        let smile = YapKeeperScore(aesthetics: 0.45, isUtility: false, faceQualities: [0.8, 0.7])
        XCTAssertEqual(pick([photo("blink.jpg"), photo("smile.jpg")], ["blink.jpg": blink, "smile.jpg": smile]), "smile.jpg")
        // But it does not make a bad picture a good one.
        let blurred = YapKeeperScore(aesthetics: -0.6, isUtility: false, faceQualities: [1])
        XCTAssertGreaterThan(YapKeeperScore(aesthetics: 0.2, isUtility: false).rank, blurred.rank)
    }

    func testNothingIsSuggestedUnderTheLockOrOverAChoice() {
        let scores = ["a.jpg": YapKeeperScore(aesthetics: 0.9, isUtility: false), "b.jpg": YapKeeperScore(aesthetics: 0.1, isUtility: false)]
        XCTAssertNil(pick([photo("a.jpg"), photo("b.jpg")], scores, isPrivacyLocked: true))
        XCTAssertNil(pick([photo("a.jpg"), photo("b.jpg", isCover: true)], scores), "the user chose one already")
        XCTAssertNil(pick([photo("a.jpg", video: true)], scores), "a clip is no cover")
        XCTAssertNil(pick([photo("new.jpg")], scores), "nor is one nobody has looked at")
        XCTAssertNil(pick([photo("a.jpg")], ["a.jpg": .init(aesthetics: .nan, isUtility: false)]))
    }

    func testALockedPhotoIsNotSuggested() {
        var locked = photo("a.jpg")
        locked.protection = YapVisualProtection(isLocked: true)
        XCTAssertFalse(YapKeeper.isEligible(locked))
        XCTAssertNil(pick([locked], ["a.jpg": .init(aesthetics: 0.9, isUtility: false)]))
    }

    func testTheLensHintWaitsForAFewFramesAndIsSaidOnce() {
        var policy = YapLensSmudgePolicy()
        policy.see(confidence: 0.95, at: 0)
        policy.see(confidence: 0.95, at: 1)
        policy.see(confidence: 0.95, at: 2)
        XCTAssertFalse(policy.isShowing, "a lamp in the picture is not a smudge")
        policy.see(confidence: 0.95, at: 3)
        XCTAssertTrue(policy.isShowing)
        policy.tick(at: 3 + YapLensSmudgePolicy.shownFor)
        XCTAssertFalse(policy.isShowing)
        for step in 0..<10 { policy.see(confidence: 0.95, at: 10 + Double(step)) }
        XCTAssertFalse(policy.isShowing, "it is not said again and again")
        policy.see(confidence: 0.1, at: 30)
        for step in 0..<4 { policy.see(confidence: 0.95, at: 31 + Double(step)) }
        XCTAssertTrue(policy.isShowing, "until the lens was clean in between")
        policy.see(confidence: 0.1, at: 35)
        XCTAssertFalse(policy.isShowing, "wiped")
        policy.see(confidence: .nan, at: 36)
        XCTAssertFalse(policy.isShowing)
    }

    func testAPhotoThatWasKeptIsEnoughForTheLensHint() {
        var policy = YapLensSmudgePolicy()
        policy.seePhoto(confidence: 0.6, at: 0)
        XCTAssertFalse(policy.isShowing)
        policy.seePhoto(confidence: 0.95, at: 1)
        XCTAssertTrue(policy.isShowing)
    }

    func testAnotherSmudgedPhotoHasItsOwnFewSeconds() {
        var policy = YapLensSmudgePolicy()
        XCTAssertNil(policy.hidesAt)
        policy.seePhoto(confidence: 0.95, at: 1)
        XCTAssertEqual(policy.hidesAt, 1 + YapLensSmudgePolicy.shownFor)
        policy.seePhoto(confidence: 0.95, at: 5)
        policy.tick(at: 1 + YapLensSmudgePolicy.shownFor)
        XCTAssertTrue(policy.isShowing, "the first one's time is up, and not the second one's")
        XCTAssertEqual(policy.hidesAt, 5 + YapLensSmudgePolicy.shownFor, "so whoever hides it has to look again")
        policy.tick(at: 5 + YapLensSmudgePolicy.shownFor)
        XCTAssertFalse(policy.isShowing)
        XCTAssertNil(policy.hidesAt)
    }

    func testVisionAsksTheSavedLock() throws {
        let service = try source("Yap/Services/YapPhotoKeeperService.swift")
        let see = try XCTUnwrap(service.components(separatedBy: "func see(photo:").last)
        let guarded = try XCTUnwrap(see.range(of: "guard #available(iOS 26.0, *), !isPrivacyLocked() else { return }"))
        XCTAssertLessThan(guarded.lowerBound, try XCTUnwrap(see.range(of: "YapVisualImageProcessor.decode")).lowerBound)
        XCTAssertTrue(service.contains("guard !isPrivacyLocked(), let confidence = await YapPhotoKeeperService.smudge(in: picture)"))
        let camera = try source("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertEqual(camera.components(separatedBy: "{ [store = visual.store] in !store.isPrivacyLockConfirmedOff() }").count, 3, "frames, and photos")
        XCTAssertTrue(try source("Yap/Views/YapVisualMomentViews.swift").contains(
            "model.settings.privacyLockEnabled || visual.isPrivacyLocked || !visual.store.isPrivacyLockConfirmedOff()"
        ))
    }

    // MARK: - Lift Sticker

    private func png(side: Int = 40) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0.35, blue: 0.12, alpha: 1))
        context.fillEllipse(in: CGRect(x: 4, y: 4, width: side - 8, height: side - 8))
        let data = NSMutableData()
        let file = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return data as Data
    }

    func testALiftedStickerIsKeptAndComesBackAsItWas() throws {
        let vault = YapStickerCutoutVault(containerURL: root)
        let data = try png()
        let sticker = try YapStickerLift.keep(data, caption: "The dog", in: vault) { false }
        XCTAssertEqual(vault.stickers(privacyLockEnabled: false).map(\.id), [sticker.id])
        XCTAssertEqual(vault.pngData(for: sticker.id, privacyLockEnabled: false), data)
        XCTAssertEqual(sticker.caption, "The dog")
        XCTAssertFalse(sticker.savedToPhotos)
    }

    func testNothingIsLiftedUnderTheLock() throws {
        let vault = YapStickerCutoutVault(containerURL: root)
        XCTAssertThrowsError(try YapStickerLift.keep(png(), in: vault) { true }) {
            XCTAssertEqual($0 as? YapStickerLiftError, .privacyLocked)
        }
        XCTAssertTrue(vault.stickers(privacyLockEnabled: false).isEmpty, "and nothing is there once it is off")
    }

    func testALockThatComesOnDuringTheSaveTakesTheStickerWithIt() throws {
        let vault = YapStickerCutoutVault(containerURL: root)
        let lock = Lock(false, true)
        XCTAssertThrowsError(try YapStickerLift.keep(png(), in: vault, isPrivacyLocked: lock.isOn)) {
            XCTAssertEqual($0 as? YapStickerLiftError, .privacyLocked)
        }
        XCTAssertTrue(vault.stickers(privacyLockEnabled: false).isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(YapStickerCutoutVault.directoryName).path)
        XCTAssertEqual(left, [], "not half of one either")
    }

    private func keyboard(_ isPrivacyLocked: @escaping @Sendable () -> Bool = { false }) -> YapCustomStickerStore {
        YapCustomStickerStore(containerURL: root, protector: YapDrawerProtector { _ in true }, isPrivacyLocked: isPrivacyLocked)
    }

    /// The names of the pictures, records and lists there are, in the vault and at the keyboard.
    private func stickerFiles() -> [String] {
        [root.appendingPathComponent(YapStickerCutoutVault.directoryName), keyboard().directory].flatMap {
            ((try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []).filter { $0.hasSuffix(".png") || UUID(uuidString: String($0.prefix(36))) != nil }
        }
    }

    func testTheKeyboardGetsTheSameFileWhenItIsSmallEnough() throws {
        let vault = YapStickerCutoutVault(containerURL: root)
        let data = try png()
        let kept = try YapStickerLift.keep(data, caption: "The dog", in: vault, keyboard: keyboard(), isPrivacyLocked: { false }) {
            XCTFail("nothing is drawn again")
            return nil
        }
        XCTAssertTrue(kept.isOnKeyboard)
        XCTAssertEqual(vault.stickers(privacyLockEnabled: false).map(\.id), [kept.id])
        let copy = try XCTUnwrap(keyboard().stickers().first)
        XCTAssertEqual(copy.label, "The dog")
        XCTAssertEqual(keyboard().imageData(for: copy), data)
    }

    func testAStickerTooLargeForTheKeyboardIsDrawnSmallerForIt() throws {
        let side = 480
        var noise = SystemRandomNumberGenerator()
        var pixels = (0..<side * side).map { _ in noise.next(upperBound: UInt32.max) | 0xFF00_0000 }
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let file = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(file, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let large = file as Data
        XCTAssertGreaterThan(large.count, YapCustomStickerStore.maximumImageBytes)
        let small = try png()
        let kept = try YapStickerLift.keep(large, in: YapStickerCutoutVault(containerURL: root), keyboard: keyboard(), isPrivacyLocked: { false }) { small }
        XCTAssertTrue(kept.isOnKeyboard)
        XCTAssertEqual(keyboard().stickers().first.flatMap(keyboard().imageData), small)
    }

    /// The lock comes on, or the page is closed, at every point where it is asked: before the vault,
    /// between the two, while the keyboard's copy is written, and right after.
    func testALockAtAnyPointOfALiftLeavesNothingAnywhere() throws {
        let data = try png()
        let vault = YapStickerCutoutVault(containerURL: root)
        let earlier = try keyboard().addImage(data, label: "Earlier")
        let before = stickerFiles().sorted()
        let open = LateLock(openFor: .max)
        let whole = try YapStickerLift.keep(data, in: vault, keyboard: keyboard(open.isOn), isPrivacyLocked: open.isOn) { nil }
        XCTAssertTrue(whole.isOnKeyboard)
        XCTAssertGreaterThanOrEqual(open.asked, 6)
        vault.delete(whole.id)
        try keyboard().delete(id: XCTUnwrap(keyboard().stickers().first).id)
        XCTAssertEqual(stickerFiles().sorted(), before)

        for point in 0..<open.asked {
            let lock = LateLock(openFor: point)
            XCTAssertThrowsError(try YapStickerLift.keep(data, in: vault, keyboard: keyboard(lock.isOn), isPrivacyLocked: lock.isOn) { nil }, "\(point)") {
                XCTAssertEqual($0 as? YapStickerLiftError, .privacyLocked)
            }
            XCTAssertEqual(vault.stickers(privacyLockEnabled: false), [], "in the vault, locked at \(point)")
            XCTAssertEqual(keyboard().stickers().map(\.id), [earlier.id], "at the keyboard, locked at \(point)")
            XCTAssertEqual(stickerFiles().sorted(), before, "on disk, locked at \(point)")
        }
    }

    func testTheStickerSheetAsksTheSavedLock() throws {
        let sheet = try source("Yap/Views/YapLiftedStickerSheet.swift")
        XCTAssertTrue(sheet.contains("guard !isLocked && visual.store.isPrivacyLockConfirmedOff() else {\n            hide()"))
        XCTAssertFalse(sheet.contains("loadPrivacyLockEnabled"), "which has the lock off when nothing was ever saved")
        XCTAssertFalse(sheet.contains("let png: Data\n"), "forty files are not held on to")
        let read = try XCTUnwrap(sheet.components(separatedBy: "private func read() async {").last)
        XCTAssertTrue(read.contains("}.value\n        guard !isLockedNow else {\n            hide()\n            return\n        }\n        stickers = found"))
    }

    func testAPictureThatIsNoStickerIsNotSaved() {
        XCTAssertThrowsError(try YapStickerLift.keep(Data("no".utf8), in: YapStickerCutoutVault(containerURL: root)) { false }) {
            XCTAssertEqual($0 as? YapStickerLiftError, .notSaved)
        }
    }

    func testAPhotoLockedWhileItIsCutLeavesNoSticker() throws {
        let service = try source("Yap/Services/YapStickerCutoutService.swift")
        XCTAssertTrue(service.contains("{ Task.isCancelled || isPrivacyLocked() }"))
        XCTAssertTrue(service.contains("onCancel: { work.cancel() }"))
        let viewerModel = try source("Yap/Services/YapMediaViewerModel.swift")
        let evict = try XCTUnwrap(viewerModel.components(separatedBy: "    private func evict() {").last?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(evict.contains("letGoOfSticker()"), "which is what its own lock calls")
    }

    func testLiftStickerIsOnlyOfferedForAPhotoAnybodyMaySee() {
        XCTAssertTrue(YapStickerLift.isOffered(for: photo("a.jpg"), isPrivacyLocked: false))
        XCTAssertFalse(YapStickerLift.isOffered(for: photo("a.jpg"), isPrivacyLocked: true))
        XCTAssertFalse(YapStickerLift.isOffered(for: photo("a.jpg", video: true), isPrivacyLocked: false))
        var locked = photo("a.jpg")
        locked.protection = YapVisualProtection(isLocked: true)
        XCTAssertFalse(YapStickerLift.isOffered(for: locked, isPrivacyLocked: false), "a sticker of it would be outside its lock")
    }

    // MARK: - Shelf Tags

    func testTagsAreCleanedAndCapped() {
        let tags = YapShelfTags(
            topics: ["#Budget", "budget", " “Launch Plan” ", "conversation", "", "a topic that is far too long to be one", "+49 170 1234567", "Hiring", "Rent", "Travel"],
            mood: " Urgent ", actions: [], source: .model
        )
        XCTAssertEqual(tags.topics, ["budget", "launch plan", "hiring", "rent"])
        XCTAssertEqual(tags.mood, .urgent)
        XCTAssertNil(YapShelfTags(topics: [], mood: "quizzical", actions: [], source: .model).mood, "only the moods Yap has")
        XCTAssertTrue(YapShelfTags(topics: ["n/a"], mood: nil, actions: ["-"], source: .model).isEmpty)
    }

    func testAnActionNobodySaidIsDropped() {
        let text = "I'll send Priya the slides tomorrow. The rent went up again."
        let tags = YapShelfTags(
            topics: ["rent"], mood: nil, actions: ["Send Priya the slides", "Book a flight to Lisbon"], source: .model, saidIn: text
        )
        XCTAssertEqual(tags.actions, ["Send Priya the slides"])
    }

    func testTagsFromAFileAreCleanedToo() throws {
        let file = Data(#"{"topics":["general","Budget","budget"],"mood":"nope","actions":[],"source":"later"}"#.utf8)
        let tags = try JSONDecoder().decode(YapShelfTags.self, from: file)
        XCTAssertEqual(tags.topics, ["budget"])
        XCTAssertNil(tags.mood)
        XCTAssertEqual(tags.source, .words)
        let whole = YapShelfTags(topics: ["budget"], mood: "calm", actions: ["Call the bank"], source: .model)
        XCTAssertEqual(try JSONDecoder().decode(YapShelfTags.self, from: JSONEncoder().encode(whole)), whole)
    }

    private func budgetMoment() throws -> YapShelfDocument {
        try XCTUnwrap(YapShelfDocument(episode: episode(
            turn("The budget is tight this quarter, really tight.", mood: .tense),
            turn("I'll send the budget to finance tomorrow.", at: 20, mood: .tense),
            turn("Then the budget decides what we can hire for.", at: 40, mood: .calm)
        )))
    }

    func testWithoutTheModelThereAreStillTags() throws {
        let document = try budgetMoment()
        let tags = document.fallbackTags(language: "en")
        XCTAssertEqual(tags.topics, ["budget"])
        XCTAssertEqual(tags.mood, .tense)
        XCTAssertEqual(tags.actions, ["I'll send the budget to finance tomorrow"])
        XCTAssertEqual(tags.source, .words)
        XCTAssertEqual(document.fallbackTags(language: "fr").topics, [], "its small words would be the topics")
        XCTAssertNil(YapShelfDocument(episode: episode(turn("Okay, see you."))), "too short to be about anything")
    }

    func testOnlyWhatIsNewOrChangedIsReadAgain() throws {
        let document = try budgetMoment()
        var shelf = YapTagShelf()
        XCTAssertEqual(shelf.unread(among: [document], hasModel: false, limit: 5).map(\.id), [document.id])
        shelf.file(document.fallbackTags(language: "en"), on: document)
        XCTAssertTrue(shelf.unread(among: [document], hasModel: false, limit: 5).isEmpty)
        XCTAssertEqual(shelf.unread(among: [document], hasModel: true, limit: 5).count, 1, "once there is a model it reads it")
        shelf.file(YapShelfTags(topics: ["budget"], mood: nil, actions: [], source: .model), on: document)
        XCTAssertTrue(shelf.unread(among: [document], hasModel: true, limit: 5).isEmpty)
        shelf.retain([], of: .meeting)
        XCTAssertNotNil(shelf.tags(for: document.id))
        shelf.retain([], of: .moment)
        XCTAssertNil(shelf.tags(for: document.id), "a deleted moment takes its tags with it")
    }

    func testAMeetingWithALockOfItsOwnLosesItsTags() throws {
        let ids = [UUID(), UUID()]
        let line = "The budget is tight this quarter, so the budget decides what we can hire for."
        var entries = try ids.map { try meetingEntry("Review", turns: [turn(line, meeting: $0)], id: $0) }
        let moment = try budgetMoment()
        var shelf = YapTagShelf()
        for document in try entries.map({ try XCTUnwrap(YapShelfDocument(meeting: $0)) }) + [moment] {
            shelf.file(YapShelfTags(topics: ["budget"], mood: nil, actions: [], source: .model), on: document)
        }
        entries[0].isLocked = true
        shelf.retainMeetings(among: entries)
        XCTAssertNil(shelf.tags(for: entries[0].id), "it is there, and locked")
        XCTAssertNotNil(shelf.tags(for: entries[1].id))
        XCTAssertNotNil(shelf.tags(for: moment.id), "and nothing else is touched")
        XCTAssertNil(YapShelfDocument(meeting: entries[0]), "nor is it read again")
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, query: "budget", tags: { _ in ["budget"] }).map(\.id), [entries[1].id])
        shelf.forget([entries[1].id])
        XCTAssertEqual(Array(shelf.records.keys), [moment.id])
    }

    func testTheTaggerAsksTheSavedLockRightBeforeTheModel() throws {
        let service = try source("Yap/Services/YapShelfTaggerService.swift")
        let wait = try XCTUnwrap(service.components(separatedBy: "private var mustWait: Bool {").last?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(wait.contains("|| !app.store.isPrivacyLockConfirmedOff()"))
        let loop = try XCTUnwrap(service.components(separatedBy: "for document in waiting {").last?.components(separatedBy: "\n            }\n").first)
        let asked = try XCTUnwrap(loop.range(of: "!self.mustWait")), model = try XCTUnwrap(loop.range(of: "YapShelfModel.tags("))
        XCTAssertLessThan(asked.lowerBound, model.lowerBound)
        // One that got a lock of its own while it was waiting for its turn is not read either.
        XCTAssertLessThan(try XCTUnwrap(loop.range(of: "guard self.isCurrent(document)")).lowerBound, model.lowerBound)
        XCTAssertEqual(loop.components(separatedBy: "guard self.isCurrent(document)").count, 3)
        XCTAssertFalse(loop.contains("save("), "one write for all of them")
        XCTAssertTrue(service.contains("next.retainMeetings(among: entries)"))
    }

    func testALongDocumentFitsBesideTheInstructions() throws {
        let long = (0..<400).map { turn("Sentence number \($0) says something about the harbour and the boats.", at: Double($0)) }
        let document = try XCTUnwrap(YapShelfDocument(episode: YapAmbientTimeline.episode(of: long)))
        XCTAssertLessThanOrEqual(YapModelBudget.tokens(in: document.text), YapShelfDocument.tokenLimit)
        XCTAssertLessThan(YapShelfDocument.tokenLimit + 800, YapModelBudget.contextSize)
    }

    func testWhatTheWeekKeptCircling() {
        func record(_ id: String, _ topics: [String], daysAgo: Double) -> YapShelfRecord {
            let line = "one two three four five six seven eight nine ten eleven twelve"
            return YapShelfRecord(
                document: YapShelfDocument(id: id, kind: .moment, date: noon.addingTimeInterval(-daysAgo * 86_400), lines: [line])!,
                tags: YapShelfTags(topics: topics, mood: nil, actions: [], source: .model)
            )
        }
        let shelf = YapTagShelf(records: [
            record("a", ["budget", "rent"], daysAgo: 1), record("b", ["budget", "hiring"], daysAgo: 2),
            record("c", ["budget", "rent"], daysAgo: 3), record("d", ["hiring"], daysAgo: 9),
        ])
        XCTAssertEqual(shelf.circling(now: noon).map(\.topic), ["budget", "rent"])
        XCTAssertEqual(shelf.circling(now: noon).map(\.count), [3, 2])
    }

    func testTheShelfIsWrittenAndIsGoneUnderTheLock() throws {
        let document = try budgetMoment()
        var shelf = YapTagShelf()
        shelf.file(document.fallbackTags(language: "en"), on: document)
        let open = YapShelfTagStore(directory: root) { false }
        XCTAssertTrue(open.save(shelf))
        XCTAssertEqual(open.load(), shelf)

        let file = root.appendingPathComponent(YapShelfTagStore.filename).path
        let locked = YapShelfTagStore(directory: root) { true }
        XCTAssertEqual(locked.load(), YapTagShelf())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        XCTAssertFalse(locked.save(shelf))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file), "what was there goes as well")

        let during = Lock(false, true)
        XCTAssertFalse(YapShelfTagStore(directory: root, isPrivacyLocked: during.isOn).save(shelf))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file), "and so does one the lock came on during")
    }

    func testASearchFindsAMomentAndAMeetingByTheirTags() throws {
        let moment = episode(turn("We are a few thousand short until March."))
        let items = [YapAmbientTimelineItem.episode(moment)]
        XCTAssertTrue(YapAmbientTimeline.search(items, for: "budget").isEmpty)
        XCTAssertEqual(YapAmbientTimeline.search(items, for: "Budget", tags: [moment.id: ["budget"]]).count, 1)

        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: [YapAmbientDay(key: "2026-09-21", items: items)])
        snapshot.update(tags: [moment.id: ["budget"]])
        snapshot.search(for: "budget")
        XCTAssertEqual(snapshot.found?.count, 1, "tags that came before the search count")
        snapshot.update(tags: [:])
        XCTAssertEqual(snapshot.found?.count, 0, "and are gone from what was found with the lock")

        let id = UUID()
        let entry = try meetingEntry("Monday", turns: [turn("We are a few thousand short.", meeting: id)], id: id)
        XCTAssertTrue(YapMeetingLibrary.filtered([entry], query: "budget").isEmpty)
        XCTAssertEqual(YapMeetingLibrary.filtered([entry], query: "budget", tags: { _ in ["budget"] }).count, 1)
    }

    // MARK: - Ask the Tape

    private func tape() throws -> (documents: [YapTapeDocument], meeting: UUID, budget: YapTranscriptTurn) {
        let id = UUID()
        let budget = turn("I promise to send the budget numbers by Friday.", by: "Priya", at: 60, meeting: id)
        let entry = try meetingEntry(
            "Launch Review", turns: [turn("Let's begin.", meeting: id), budget, turn("The launch moves to 12 March.", by: "Maya", at: 120, meeting: id)],
            id: id, notes: "Ask about the venue."
        )
        let walk = YapTapeDocument(episode: episode(turn("The bakery closes at six on Sundays.", at: -86_400)))
        return ([walk, try XCTUnwrap(YapTapeDocument(meeting: entry))], id, budget)
    }

    func testAQuestionFindsTheTurnItIsAbout() throws {
        let (documents, meeting, budget) = try tape()
        let hits = YapTapeSearch.hits(for: "What did Priya promise about the budget?", in: documents, limit: 6)
        XCTAssertEqual(hits.first?.passage.turnID, budget.id)
        XCTAssertEqual(hits.first?.documentID, YapMeetingLibrary.localID(meeting))
        XCTAssertEqual(hits.first?.title, "Launch Review")
        XCTAssertTrue(YapTapeSearch.hits(for: "Where is my passport?", in: documents, limit: 6).isEmpty)
        // Found by its meaning alone.
        let close = YapSemanticHit(documentID: YapMeetingLibrary.localID(meeting), passageID: budget.id.uuidString, text: "", score: 0.6)
        XCTAssertEqual(YapTapeSearch.hits(for: "money", in: documents, semantic: [close], limit: 6).map(\.passage.turnID), [budget.id])
    }

    func testATimeInTheQuestionHoldsTheSearchToIt() throws {
        let (documents, _, _) = try tape()
        let yesterday = try XCTUnwrap(YapTapeWhen.range(in: "What happened yesterday?", now: noon, calendar: utc))
        let hits = YapTapeSearch.hits(for: "What happened yesterday?", in: documents, during: yesterday, limit: 6)
        XCTAssertFalse(hits.isEmpty)
        XCTAssertTrue(hits.allSatisfy { yesterday.contains($0.passage.at) })
        XCTAssertNil(YapTapeWhen.range(in: "Who sends the budget by Friday?", now: noon, calendar: utc), "that is when it is due")
        XCTAssertNotNil(YapTapeWhen.range(in: "What did we say on Friday?", now: noon, calendar: utc))
    }

    func testALockedMeetingIsNotOnTheTape() throws {
        let id = UUID()
        let entry = try meetingEntry("Secret", turns: [turn("The code word is heron.", meeting: id)], id: id, notes: "heron", isLocked: true)
        let document = YapTapeDocument(meeting: entry)
        XCTAssertTrue(document?.passages.isEmpty ?? true, "Privacy Lock leaves nothing in it to find")
    }

    func testWhatTheModelIsShownStaysWithinItsContext() {
        var ledger = YapTapeLedger(calendar: utc)
        let long = String(repeating: "and then we talked about the harbour ", count: 60)
        for round in 0..<40 {
            let hits = (0..<YapTapeLedger.snippetsPerSearch).map { index in
                YapTapeSearch.hits(
                    for: "harbour", in: [YapTapeDocument(episode: episode(turn(long, at: Double(round * 10 + index))))], limit: 1
                )[0]
            }
            _ = ledger.handOver(hits)
        }
        XCTAssertLessThanOrEqual(ledger.tokensUsed, YapTapeLedger.tokenLimit)
        XCTAssertLessThanOrEqual(YapModelBudget.tokens(in: ledger.lines), YapTapeLedger.tokenLimit)
        XCTAssertGreaterThan(ledger.citations.count, 10)
        let shown = ledger.citations.count
        let hit = YapTapeSearch.hits(for: "harbour", in: [YapTapeDocument(episode: episode(turn(long, at: 9_999)))], limit: 1)
        XCTAssertEqual(ledger.handOver(hit), "No more lines fit. Answer from the ones you have.")
        XCTAssertEqual(ledger.citations.count, shown, "a line that was not shown cannot be cited")
        // Everything together, with several hundred to spare for the instructions and the schema.
        XCTAssertLessThan(
            YapTapeLedger.tokenLimit + YapTapeLedger.questionTokens + YapTapeLedger.answerTokens + 1_200, YapModelBudget.contextSize
        )
    }

    func testClippingKeepsWithinItsTokensInAnyScript() {
        for text in [String(repeating: "word ", count: 500), String(repeating: "漢字", count: 500), String(repeating: "👩‍👩‍👧‍👦", count: 200), String(repeating: "x", count: 2_000)] {
            let cut = YapModelBudget.clipped(text, toTokens: 70)
            XCTAssertLessThanOrEqual(YapModelBudget.tokens(in: cut), 71)
            XCTAssertTrue(cut.hasSuffix("…"))
        }
        XCTAssertEqual(YapModelBudget.clipped("short", toTokens: 70), "short")
    }

    private func ledger() throws -> (YapTapeLedger, YapTranscriptTurn) {
        let (documents, _, budget) = try tape()
        var ledger = YapTapeLedger(calendar: utc)
        let lines = ledger.handOver(YapTapeSearch.hits(for: "budget launch March", in: documents, limit: 6))
        XCTAssertTrue(lines.contains("T1 | "))
        XCTAssertTrue(lines.contains("Priya in Launch Review"))
        return (ledger, budget)
    }

    func testEverySentenceLeadsBackToATurn() throws {
        let (ledger, budget) = try ledger()
        let ref = try XCTUnwrap(ledger.citations.first { $0.turnID == budget.id }).ref
        let answer = try XCTUnwrap(YapTapeAnswer(YapTapeDraft(sentences: [
            .init(text: "Priya promised to send the budget numbers by Friday [\(ref)].", refs: [ref, ref]),
        ]), ledger: ledger))
        XCTAssertEqual(answer.sentences.map(\.text), ["Priya promised to send the budget numbers by Friday."])
        XCTAssertEqual(answer.sentences[0].citations.map(\.turnID), [budget.id])
        XCTAssertEqual(answer.sentences[0].citations[0].at, budget.timestamp)
    }

    func testACopiedLineSaysWhoseItIs() throws {
        let (ledger, budget) = try ledger()
        let ref = try XCTUnwrap(ledger.citations.first { $0.turnID == budget.id }).ref
        let answer = YapTapeAnswer(YapTapeDraft(sentences: [.init(text: "I promise to send the budget numbers by Friday.", refs: [ref])]), ledger: ledger)
        XCTAssertEqual(answer?.sentences.map(\.text), ["Priya: “I promise to send the budget numbers by Friday.”"])
        let twice = YapTapeAnswer(YapTapeDraft(sentences: [
            .init(text: "Priya sends the numbers by Friday.", refs: [ref]), .init(text: "I promise to send the budget numbers by Friday.", refs: [ref]),
        ]), ledger: ledger)
        XCTAssertEqual(twice?.sentences.map(\.text), ["Priya sends the numbers by Friday."], "it is under that one already")
    }

    func testTheModelMayLookOnlyAFewTimes() throws {
        XCTAssertEqual(YapTapeLedger.searchLimit, 3)
        var ledger = YapTapeLedger()
        XCTAssertEqual(ledger.handOver([]), "Nothing found.")
        XCTAssertEqual(ledger.searches, 1, "one that found nothing counts too")
        let service = try source("Yap/Services/YapAskTheTapeService.swift")
        XCTAssertTrue(service.contains("ledger.searches < YapTapeLedger.searchLimit else { return .spent }"))
        XCTAssertTrue(YapTapeSearch.namesASubject("What about the budget?"))
        XCTAssertFalse(YapTapeSearch.namesASubject("What happened yesterday?"))
    }

    /// Stands in for the model: which of the two ways it was asked, and with what.
    private final class Model: @unchecked Sendable {
        private(set) var searching: [String] = []
        private(set) var plain: [String] = []
        let end = YapTapeSearchEnd()
        let draft = YapTapeDraft(sentences: [.init(text: "Priya sends it.", refs: ["T1"])])

        /// - Parameter found: what each of its searches comes back with.
        func answer(lines: [String?], found: [YapTapeLookup]?, minds: Bool = true) async -> YapTapeDraft? {
            var lines = lines
            let search = found.map { found in
                { (some: String) async throws -> YapTapeDraft in
                    self.searching.append(some)
                    for next in found {
                        do { _ = try self.end.lines(next) } catch { if minds { throw error } }
                    }
                    return self.draft
                }
            }
            return await YapTapeWriting.draft(lines: { lines.removeFirst() }, end: end, searching: search) {
                self.plain.append($0)
                return self.draft
            }
        }
    }

    func testAModelThatLookedOftenEnoughAnswersFromWhatItHas() async {
        let model = Model()
        let draft = await model.answer(lines: ["T1", "T1 T2"], found: [.lines("T2"), .spent])
        XCTAssertEqual(draft, model.draft)
        XCTAssertEqual(model.searching, ["T1"])
        XCTAssertEqual(model.plain, ["T1 T2"], "with every line it found")
    }

    func testAModelThatNeedsNoMoreIsAskedOnce() async {
        let model = Model()
        let draft = await model.answer(lines: ["T1"], found: [.lines("T2")])
        XCTAssertEqual(draft, model.draft)
        XCTAssertEqual(model.plain, [])
        let plain = Model()
        _ = await plain.answer(lines: ["T1"], found: nil)
        XCTAssertEqual(plain.plain, ["T1"])
    }

    func testALockInTheMiddleOfASearchEndsItWithNoSecondModel() async {
        let model = Model()
        let draft = await model.answer(lines: ["T1", "T1"], found: [.lines("T2"), .stopped])
        XCTAssertNil(draft)
        XCTAssertEqual(model.plain, [], "that it was stopped is not that it looked often enough")

        // Also when it had, and when the framework went on after the search threw.
        let both = Model()
        let late = await both.answer(lines: ["T1", "T1"], found: [.spent, .stopped], minds: false)
        XCTAssertNil(late)
        XCTAssertFalse(both.end.allowsAnother)
        XCTAssertEqual(both.plain, [])
    }

    func testALockBeforeEitherModelIsAskedKeepsTheLinesFromIt() async {
        let between = Model()
        let draft = await between.answer(lines: ["T1", nil], found: [.spent])
        XCTAssertNil(draft)
        XCTAssertEqual(between.plain, [])
        let before = Model()
        let none = await before.answer(lines: [nil], found: [.spent])
        XCTAssertNil(none)
        XCTAssertEqual(before.searching + before.plain, [])
    }

    func testTheTapeDropsTheQuestionAsSoonAsItSeesTheLock() throws {
        let service = try source("Yap/Services/YapAskTheTapeService.swift")
        let look = try XCTUnwrap(service.components(separatedBy: "private func look(for query:").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertEqual(look.components(separatedBy: "guard isWanted(ticket)").count, 4, "at the start and after each wait")
        XCTAssertEqual(look.components(separatedBy: "return .stopped").count, 4)
        XCTAssertTrue(service.contains("String? { isWanted(ticket) ? ledger.lines : nil }"))
        XCTAssertTrue(service.contains("guard mayRead else {\n            close()\n            return false"), "which cancels the model")
        XCTAssertTrue(service.contains("private func close() {\n        clear()\n        draft = \"\"\n        isPresented = false"))
    }

    func testAMomentAcrossMidnightIsFoundOnTheDayItBegan() throws {
        let midnight = utc.startOfDay(for: noon)
        let turns = [-120.0, -30, 60].enumerated().map { index, offset in
            YapTranscriptTurn(speaker: "Maya", text: "Something about the harbour, part \(index).", timestamp: midnight.addingTimeInterval(offset), source: .ambient)
        }
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: YapAmbientTimeline.days(turns: turns, calendar: utc))
        let episode = try XCTUnwrap(snapshot.days.flatMap(\.episodes).first)
        XCTAssertEqual(episode.turns.count, 3, "one moment")
        let began = YapVibesDates.dayKey(for: turns[0].timestamp, calendar: utc)
        XCTAssertNotEqual(began, YapVibesDates.dayKey(for: turns[2].timestamp, calendar: utc))
        let hit = try XCTUnwrap(YapTapeSearch.hits(for: "harbour", in: [YapTapeDocument(episode: episode)], limit: 1).first)
        XCTAssertEqual(hit.passage.turnID, turns[2].id, "said after midnight")
        XCTAssertEqual(snapshot.dayKey(ofItem: hit.documentID), began)
        XCTAssertNil(snapshot.dayKey(ofItem: "gone"))
        XCTAssertTrue(try source("Yap/Views/AmbientTabView.swift").contains("library.ambient.dayKey(ofItem: citation.documentID)\n"))
    }

    func testAMeetingIsNotPlayedOnceItIsLockedOrLeft() throws {
        let page = try source("Yap/Views/MeetingDetailView.swift")
        let play = try XCTUnwrap(page.components(separatedBy: "private func play(from citation:").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(play.contains("!Task.isCancelled && !isPrivacyLocked && model.store.isPrivacyLockConfirmedOff()"))
        XCTAssertEqual(play.components(separatedBy: "guard mayPlay()").count, 4, "at the start and after each wait")
        XCTAssertTrue(play.contains("scroller.scrollTo(id, anchor: .center)"))
        XCTAssertTrue(page.contains(".onDisappear {\n            tapeJump?.cancel()"))
        XCTAssertTrue(page.contains("tapeJump?.cancel()\n                playback.unload()"))
    }

    /// The strip and the rail had the same ids, and a page told to scroll to a moment found its mark on
    /// the strip, which is on the screen already, and stayed there.
    func testTheDayStripDoesNotTakeTheRowsIDs() throws {
        let rows = try source("Yap/Views/AmbientTimelineRows.swift")
        XCTAssertFalse(rows.contains("ForEach(items) { item in"))
        XCTAssertTrue(rows.contains("ForEach(Array(items.enumerated()), id: \\.offset) { _, item in\n                    mark(item, x: x)"))
    }

    func testTheTaggingModelIsAskedForTheTopicsLast() throws {
        let draft = try XCTUnwrap(source("Yap/Services/YapShelfTaggerService.swift").components(separatedBy: "private struct YapShelfDraft").last)
        let order = ["var mood:", "var actions:", "var topics:"].compactMap { draft.range(of: $0)?.lowerBound }
        XCTAssertEqual(order.count, 3)
        XCTAssertEqual(order, order.sorted(), "it stops once it has written them")
    }

    func testCitationsAreReadHoweverTheyAreWritten() {
        XCTAssertEqual(YapTapeAnswer.refs(in: "T3"), ["T3"])
        XCTAssertEqual(YapTapeAnswer.refs(in: "[T3, t12]"), ["T3", "T12"])
        XCTAssertEqual(YapTapeAnswer.refs(in: "line 3, AT3 and T"), [])
    }

    func testASentenceThatLeadsNowhereIsLeftOut() throws {
        let (ledger, _) = try ledger()
        func answer(_ sentences: YapTapeDraft.Sentence...) -> YapTapeAnswer? { YapTapeAnswer(YapTapeDraft(sentences: sentences), ledger: ledger) }
        XCTAssertNil(answer(.init(text: "She will bring cake.", refs: [])), "no line")
        XCTAssertNil(answer(.init(text: "She will bring cake.", refs: ["T99"])), "a line it was never shown")
        XCTAssertNil(answer(.init(text: "[T1]", refs: ["T1"])), "nothing but a name")
        XCTAssertNil(answer(.init(text: "The launch is on 19 April.", refs: ledger.citations.map(\.ref))), "a number nobody said")
        XCTAssertNil(answer())
        let launch = ledger.citations.first { $0.quote.contains("March") }
        XCTAssertNotNil(answer(.init(text: "The launch moves to 12 March.", refs: [launch?.ref ?? ""])))
    }

    func testTheLockEmptiesTheConversationAndKeepsAnswersOut() throws {
        var conversation = YapTapeConversation()
        XCTAssertNil(conversation.ask("Anything?"), "locked until somebody says otherwise")
        conversation.setLocked(false)
        XCTAssertNil(conversation.ask("  ?! "))
        let ticket = try XCTUnwrap(conversation.ask("What about the budget?"))
        XCTAssertEqual(conversation.phase, .asking)
        conversation.setLocked(true)
        XCTAssertEqual(conversation.question, "")
        XCTAssertEqual(conversation.phase, .idle)
        XCTAssertFalse(conversation.settle(ticket, .notFound))
        conversation.setLocked(false)
        XCTAssertFalse(conversation.settle(ticket, .notFound), "nor once the lock is off again")
        XCTAssertEqual(conversation.phase, .idle)
    }

    func testOnlyTheLastQuestionIsAnswered() throws {
        var conversation = YapTapeConversation(isLocked: false)
        let first = try XCTUnwrap(conversation.ask("One?"))
        let second = try XCTUnwrap(conversation.ask("Two?"))
        XCTAssertFalse(conversation.settle(first, .failed))
        XCTAssertTrue(conversation.settle(second, .notFound))
    }

    func testNothingThatWasSaidIsInADescription() throws {
        let (ledger, _) = try ledger()
        XCTAssertFalse("\(ledger.citations[0])".contains("budget"))
        XCTAssertFalse("\(try budgetMoment())".contains("budget"))
        XCTAssertFalse("\(YapShelfTags(topics: ["budget"], mood: nil, actions: [], source: .model))".contains("budget"))
    }

    // MARK: - Nod to Keep

    private func circumstances(
        on: Bool = true, locked: Bool = false, route: YapAudioOutputRoute = .airPods, listening: Bool = true, active: Bool = true
    ) -> YapNodToKeep.Circumstances {
        .init(isSwitchedOn: on, isPrivacyLocked: locked, route: route, isListening: listening, isSceneActive: active)
    }

    func testNodToKeepIsOffUntilItIsTurnedOn() throws {
        XCTAssertFalse(YapSettings().nodToKeepEnabled)
        for old in [#"{"autoCopyDictations": true}"#, #"{"nodToKeepEnabled": "yes"}"#] {
            XCTAssertFalse(try JSONDecoder().decode(YapSettings.self, from: Data(old.utf8)).nodToKeepEnabled)
        }
        var settings = YapSettings()
        settings.nodToKeepEnabled = true
        XCTAssertTrue(try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(settings)).nodToKeepEnabled)
        XCTAssertEqual(YapSettingsCatalog.shown.search(query: "nod to keep").first?.id, "meetings.nodToKeep")
    }

    func testYapAsksOnlyWhenEverythingAllowsIt() {
        XCTAssertTrue(YapNodToKeep.isAllowed(circumstances()))
        XCTAssertTrue(YapNodToKeep.isAllowed(circumstances(route: .bluetoothHeadphones)), "AirPods somebody has renamed")
        XCTAssertFalse(YapNodToKeep.isAllowed(circumstances(on: false)))
        XCTAssertFalse(YapNodToKeep.isAllowed(circumstances(locked: true)))
        XCTAssertFalse(YapNodToKeep.isAllowed(circumstances(listening: false)))
        XCTAssertFalse(YapNodToKeep.isAllowed(circumstances(active: false)))
        for route in [YapAudioOutputRoute.builtInSpeaker, .builtInReceiver, .wiredHeadphones, .carAudio, .unknown] {
            XCTAssertFalse(YapNodToKeep.isAllowed(circumstances(route: route)), route.rawValue)
        }
    }

    func testYapAsksAboutSomethingToDoThatWasJustSaid() {
        let promise = turn("I'll send Priya the deck by Friday.", at: -5)
        let turns = [turn("It rained all morning.", at: -8), promise, turn("Right.", at: -2)]
        func offer(_ turns: [YapTranscriptTurn], meeting: UUID? = nil, asked: Set<UUID> = [], last: TimeInterval? = nil) -> UUID? {
            YapNodToKeep.offer(in: turns, meetingID: meeting, asked: asked, lastAskedAt: last.map(noon.addingTimeInterval), now: noon)?.id
        }
        XCTAssertEqual(offer(turns), promise.id)
        XCTAssertNil(offer(turns, asked: [promise.id]), "asked once")
        XCTAssertNil(offer(turns, last: -10), "and not one after the other")
        XCTAssertNil(offer(turns, meeting: UUID()), "nor about another session")
        XCTAssertNil(offer([turn("I'll send it.", at: -120)]), "nor about what was said two minutes ago")
        XCTAssertNil(offer([turn("I'll send it.", at: -2, origin: .mac)]))
        XCTAssertNil(offer([turn("Can you send it by Friday?", at: -2)]), "a question is no promise")
    }

    func testTheMarkIsOnTheWordsAndNotOnTheNod() throws {
        let meeting = UUID()
        let offer = try XCTUnwrap(YapNodToKeep.offer(
            in: [turn("I'll book the room.", at: -6, meeting: meeting)], meetingID: meeting, asked: [], lastAskedAt: nil, now: noon
        ))
        let mark = YapNodToKeep.bookmark(for: offer, elapsed: 100, now: noon)
        XCTAssertEqual(mark.timestamp, noon.addingTimeInterval(-6))
        XCTAssertEqual(mark.offsetSeconds, 94, accuracy: 0.001)
        XCTAssertEqual(mark.sessionId, meeting)
        XCTAssertEqual(mark.source, .meeting)
    }

    func testTheSensorIsReadOnlyWhileAQuestionIsOpen() throws {
        let service = try source("Yap/Services/YapHeadphoneMotionService.swift")
        XCTAssertTrue(service.contains("guard isReading, offer != nil else { return }"))
        XCTAssertTrue(service.contains("isLocked || app?.store.isPrivacyLockConfirmedOff() != true"), "the saved lock too")
        func body(_ name: String) throws -> String {
            try XCTUnwrap(service.components(separatedBy: name).last?.components(separatedBy: "\n    }\n").first)
        }
        for name in ["private var isAllowed: Bool {", "func startReading() {", "func take(_ sample:", "func askForPermission() {"] {
            XCTAssertTrue(try body(name).contains("!isLockedNow"), name)
        }
        // The sensor is on while iOS asks for it, and goes off with everything else.
        XCTAssertTrue(try body("private func close() {").contains("endPermissionProbe()"))
        XCTAssertTrue(try body("func endPermissionProbe() {").contains("motion.stopDeviceMotionUpdates()"))
        XCTAssertTrue(service.contains("app.$isAmbientFlipPaused, app.speechService.$isAmbientCapturing, app.speechService.$isEngineHot"))
        XCTAssertTrue(service.contains("private var isLocked = true"), "locked until the settings say otherwise")
        XCTAssertTrue(service.contains("if locked { self?.close() }"))
        XCTAssertTrue(service.contains("func headphoneMotionManagerDidDisconnect"))
        XCTAssertTrue(service.contains("if isReading { motion.stopDeviceMotionUpdates() }"))
        XCTAssertTrue(service.contains("YapHeadGestureController()"))
        let keep = try XCTUnwrap(source("Yap/Services/YapDictationBridge.swift").components(separatedBy: "func keep(_ offer:").last)
        XCTAssertTrue(keep.prefix(300).contains("store.isPrivacyLockConfirmedOff()"))
    }

    // MARK: - Where All of It May Be

    private let services = [
        "YapHeadphoneMotionService", "YapPhotoKeeperService", "YapStickerCutoutService", "YapShelfTaggerService", "YapAskTheTapeService",
    ]
    private let views = ["YapAskTheTapeView", "YapNodToKeepCard", "YapLiftedStickerSheet"]

    func testTheNewFilesAreInTheAppAndInNoExtension() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        // Each Sources phase by its id, and the target that has it.
        var phases: [String: String] = [:]
        for part in project.components(separatedBy: "isa = PBXSourcesBuildPhase;").dropFirst().enumerated() {
            let before = project.components(separatedBy: "isa = PBXSourcesBuildPhase;")[part.offset]
            let id = try XCTUnwrap(before.components(separatedBy: "\n").last { $0.contains("/* Sources */ = {") })
                .trimmingCharacters(in: .whitespaces).prefix(24)
            phases[String(id)] = try XCTUnwrap(part.element.components(separatedBy: ");").first)
        }
        var targets: [String: String] = [:]
        for part in project.components(separatedBy: "isa = PBXNativeTarget;").dropFirst() {
            let body = try XCTUnwrap(part.components(separatedBy: "\n\t\t};").first)
            let name = try XCTUnwrap(body.components(separatedBy: "\n\t\t\tname = ").last?.components(separatedBy: ";").first)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            targets[name] = try XCTUnwrap(phases.first { body.contains($0.key) }?.value, name)
        }
        let extensions = ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"]
        XCTAssertTrue(Set(extensions).isSubset(of: targets.keys), "\(targets.keys)")
        for file in services + views {
            XCTAssertTrue(try XCTUnwrap(targets["Yap"]).contains("/* \(file).swift in Sources */"), file)
            for name in extensions {
                XCTAssertFalse(try XCTUnwrap(targets[name]).contains(file), "\(file) in \(name)")
            }
        }
    }

    func testNoExtensionImportsAnyOfTheFrameworks() throws {
        let banned = ["FoundationModels", "Vision", "CoreMotion", "VisionKit"]
        for folder in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "Shared", "YapCore/Sources/YapCore/AppleIntelligence"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path))
                .compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }
            XCTAssertFalse(files.isEmpty, folder)
            for file in files {
                let text = try source("\(folder)/\(file)")
                for framework in banned {
                    XCTAssertNil(
                        text.range(of: #"(?m)^\s*(@\w+\s+)*import\s+(\w+\s+)?\#(framework)\b"#, options: .regularExpression),
                        "\(folder)/\(file) imports \(framework)"
                    )
                }
            }
        }
    }

    func testOnlyTheAppAsksForHeadMotion() throws {
        func plist(_ path: String) throws -> [String: Any] {
            try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: ios.appendingPathComponent(path)), format: nil
            ) as? [String: Any])
        }
        let words = try XCTUnwrap(plist("Yap/Info.plist")["NSMotionUsageDescription"] as? String)
        XCTAssertTrue(words.contains("Nod to Keep"))
        XCTAssertTrue(words.contains("never leaves this iPhone"))
        for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
            XCTAssertNil(try plist("\(target)/Info.plist")["NSMotionUsageDescription"], target)
        }
    }

    func testTheModelIsGuardedAndNothingGoesToTheNetwork() throws {
        for file in ["YapShelfTaggerService", "YapAskTheTapeService"] {
            let text = try source("Yap/Services/\(file).swift")
            XCTAssertTrue(text.contains("#if canImport(FoundationModels)\nimport FoundationModels\n#endif"), file)
            XCTAssertTrue(text.contains("if #available(iOS 26.0, *)"), file)
            XCTAssertTrue(text.contains("isPrivacyLockConfirmedOff()"), file)
        }
        for file in services {
            let text = try source("Yap/Services/\(file).swift")
            for banned in ["URLSession", "NWConnection", "PrivateCloudCompute", "yapLog("] {
                XCTAssertFalse(text.contains(banned), "\(file): \(banned)")
            }
        }
    }

    func testTheLockIsAskedWhereverSomethingIsShown() throws {
        let chrome = try source("Yap/Views/YapMediaViewerChrome.swift")
        XCTAssertTrue(chrome.contains("if YapStickerLift.isOffered(for: moment, isPrivacyLocked: model.isPrivacyLocked) {"))
        let camera = try source("Yap/Views/YapCameraCaptureView.swift")
        XCTAssertTrue(camera.contains("if locked { lens.purge() }"))
        XCTAssertTrue(camera.contains("lens.isShowing, !isPrivacyLocked"))
        XCTAssertTrue(try source("Yap/Views/YapScanSurfaceView.swift").contains("if isLensSmudged, !isPrivacyLocked"))
        XCTAssertTrue(try source("Yap/Views/VibesTabView.swift").contains("model.settings.privacyLockEnabled ? [] : tagger.shelf.circling("))
        XCTAssertTrue(try source("Yap/Views/YapNodToKeepCard.swift").contains("!model.settings.privacyLockEnabled"))
    }
}
