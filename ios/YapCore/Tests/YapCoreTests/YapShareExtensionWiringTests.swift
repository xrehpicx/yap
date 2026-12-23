import XCTest
@testable import YapCore

/// "Save to Ambient" in the share sheet, and photos picked from the library: what is taken in, what
/// is added to it later and when, and what of it Privacy Lock leaves.
///
/// Neither the app nor the extension is part of this package. What they do is decided in YapCore
/// and tested here; how they are put together is checked by reading their source.
final class YapShareExtensionWiringTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_790_000_000)
    private var root: URL!
    private var inbox: YapShareInboxStore!
    private var rationales: YapShareRationaleStore!
    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        inbox = YapShareInboxStore(directory: root.appendingPathComponent("ShareInbox", isDirectory: true))
        rationales = YapShareRationaleStore(inbox: inbox)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func turn(
        _ text: String, at offset: TimeInterval, meeting: UUID? = nil, origin: YapTurnOrigin? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: "You", text: text, timestamp: noon.addingTimeInterval(offset),
            source: meeting == nil ? .ambient : .meeting, sessionId: meeting, origin: origin
        )
    }

    private func link(
        _ string: String = "https://example.com/a", at offset: TimeInterval = 0, generation: UInt64? = 0
    ) throws -> YapShareInboxItem {
        try YapShareInboxItem(
            createdAt: noon.addingTimeInterval(offset), mediaKind: .link, canonicalURL: XCTUnwrap(URL(string: string)),
            privacyLockGeneration: generation
        )
    }

    /// Yap's settings and turns as a process that was just started finds them.
    private func startedStore() throws -> YapSharedStore {
        let suite = "yap.share-lock.\(root.lastPathComponent)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return YapSharedStore(
            customContainerURL: root.appendingPathComponent("container"), customDefaults: defaults, enableDarwinNotifications: false
        )
    }

    private func setLock(_ isOn: Bool, in store: YapSharedStore) {
        var settings = store.loadSettings()
        settings.privacyLockEnabled = isOn
        XCTAssertTrue(store.saveSettings(settings, explicitUnlock: !isOn))
    }

    @discardableResult
    private func settle(
        _ item: YapShareInboxItem, after seconds: TimeInterval, turns: [YapTranscriptTurn],
        unlockedGeneration: () -> UInt64? = { 0 },
        lockedSpans: [ClosedRange<Date>] = []
    ) -> Bool {
        YapShareRationaleSettler.settle(
            [item], in: rationales, now: noon.addingTimeInterval(seconds), unlockedGeneration: unlockedGeneration,
            turns: { turns }, lockedSpans: lockedSpans, calendar: utc
        )
    }

    // MARK: - What Is Taken

    func testEachTypeIsTakenForWhatItIs() {
        func kind(_ types: String...) -> YapShareAttachmentKind? { YapShareIntakePlan.kind { types.contains($0) } }
        XCTAssertEqual(kind("public.image"), .image)
        XCTAssertEqual(kind("com.adobe.pdf"), .pdf)
        XCTAssertEqual(kind("public.url"), .link)
        XCTAssertEqual(kind("public.plain-text"), .text)
        // A file comes with its address: it is the file that was shared.
        XCTAssertEqual(kind("public.image", "public.url", "public.file-url"), .image)
        XCTAssertEqual(kind("com.adobe.pdf", "public.url", "public.file-url"), .pdf)
        XCTAssertEqual(kind("public.plain-text", "public.url", "public.file-url"), .text)
        XCTAssertNil(kind("public.url", "public.file-url"))
        XCTAssertNil(kind("public.zip-archive"))
        XCTAssertNil(kind())
    }

    func testAFileOverItsLimitIsNotCopied() {
        let megabyte = 1_024 * 1_024
        XCTAssertEqual(YapShareIntakePlan.imageByteLimit, 25 * megabyte)
        XCTAssertEqual(YapShareIntakePlan.pdfByteLimit, 50 * megabyte)
        XCTAssertTrue(YapShareIntakePlan.keepsFile(.image, byteCount: 25 * megabyte))
        XCTAssertFalse(YapShareIntakePlan.keepsFile(.image, byteCount: 25 * megabyte + 1))
        XCTAssertTrue(YapShareIntakePlan.keepsFile(.pdf, byteCount: 50 * megabyte))
        XCTAssertFalse(YapShareIntakePlan.keepsFile(.pdf, byteCount: 50 * megabyte + 1))
        XCTAssertFalse(YapShareIntakePlan.keepsFile(.image, byteCount: 0))
        XCTAssertFalse(YapShareIntakePlan.keepsFile(.image, byteCount: nil))
    }

    func testTheCopyItselfStopsAtTheLimitAndLeavesNothing() throws {
        let original = root.appendingPathComponent("original")
        try Data(repeating: 7, count: 300_000).write(to: original)
        XCTAssertTrue(try inbox.importMedia(from: original, as: "a.jpg", maximumBytes: 300_000))
        XCTAssertEqual(try Data(contentsOf: inbox.mediaDirectory.appendingPathComponent("a.jpg")), try Data(contentsOf: original))
        XCTAssertFalse(try inbox.importMedia(from: original, as: "b.jpg", maximumBytes: 299_999))
        // Never over a file that is there, nor out of the folder, nor from a folder.
        XCTAssertThrowsError(try inbox.importMedia(from: original, as: "a.jpg", maximumBytes: 300_000))
        XCTAssertThrowsError(try inbox.importMedia(from: original, as: "../b.jpg", maximumBytes: 300_000))
        XCTAssertThrowsError(try inbox.importMedia(from: root, as: "c.jpg", maximumBytes: 300_000))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.mediaDirectory.path), ["a.jpg"])
    }

    func testAFileTooLargeIsKeptAsAnItemThatSaysSo() throws {
        let items = YapShareIntakePlan.items(
            for: [.file(YapSharedFile(kind: .image)), .file(YapSharedFile(kind: .pdf, title: "Lease"))], ambientWasRunning: true
        )
        XCTAssertEqual(items.map(\.mediaKind), [.image, .document])
        XCTAssertEqual(items.map(\.optionalNote), ["Photo over 25 MB, not kept in Yap", "PDF over 50 MB, not kept in Yap"])
        XCTAssertTrue(items.allSatisfy(YapShareIntakePlan.isMissingItsFile))
        XCTAssertEqual(items[1].title, "Lease")
        let saved = YapShareIntakePlan.item(items[0], savedAt: noon, index: 2, note: " the \n roof ", privacyLockGeneration: 7)
        XCTAssertEqual(saved.privacyLockGeneration, 7)
        XCTAssertEqual(saved.optionalNote, "the roof · Photo over 25 MB, not kept in Yap")
        XCTAssertEqual(saved.createdAt.timeIntervalSince(noon), 0.002, accuracy: 1e-6)
        let long = YapShareIntakePlan.item(items[0], savedAt: noon, index: 0, note: String(repeating: "a", count: 900), privacyLockGeneration: nil)
        XCTAssertTrue(try XCTUnwrap(long.optionalNote).hasSuffix("not kept in Yap"))
    }

    func testOnlyWebLinksAreKept() {
        for refused in ["file:///etc/passwd", "javascript:alert(1)", "tel:112", "mailto:a@example.com", "shareddocuments:///x", ""] {
            XCTAssertEqual(YapShareIntakePlan.items(for: [.link(refused)], ambientWasRunning: false), [], refused)
        }
        let kept = YapShareIntakePlan.items(for: [.link("https://www.youtube.com/shorts/x")], title: "A page", ambientWasRunning: false)
        XCTAssertEqual(kept.map(\.mediaKind), [.short])
        XCTAssertEqual(kept.first?.title, "A page")
        XCTAssertEqual(kept.first?.ambientWasRunning, false)
    }

    func testTextAndTheLinkItCameWithAreOneItem() throws {
        let quote = "The proof is in the crust.\nRest the dough overnight, and always bake it dark."
        let quoted = YapShareIntakePlan.items(for: [.text(quote), .link("https://example.com/bread")], title: "Bread", ambientWasRunning: true)
        XCTAssertEqual(quoted.count, 1)
        XCTAssertEqual(quoted[0].canonicalURL?.absoluteString, "https://example.com/bread")
        XCTAssertEqual(quoted[0].title, "Bread")
        XCTAssertEqual(quoted[0].transcriptText, quote)
        XCTAssertEqual(quoted[0].highlightQuote, quote.replacingOccurrences(of: "\n", with: " "))

        // A link that comes as text, alone or in a sentence.
        XCTAssertEqual(YapShareIntakePlan.items(for: [.text("https://example.com/a")], ambientWasRunning: true).map(\.transcriptText), [nil])
        let sent = YapShareIntakePlan.items(for: [.text("Look at this: https://example.com/a.")], ambientWasRunning: true)
        XCTAssertEqual(sent.map(\.canonicalURL?.absoluteString), ["https://example.com/a"])

        let text = YapShareIntakePlan.items(for: [.text(" just words ")], ambientWasRunning: true)
        XCTAssertEqual(text.map(\.mediaKind), [.text])
        XCTAssertEqual(text.map(\.transcriptText), ["just words"])
        XCTAssertEqual(YapShareIntakePlan.items(for: [.text(" \n")], ambientWasRunning: true), [])
    }

    func testFilesAreNamedByYapAndTheirNamesLeadNowhere() throws {
        for ext in ["jpg", "HEIC", "../../x", "a/b", "%2e", "exe", "", nil] as [String?] {
            for kind in [YapShareAttachmentKind.image, .pdf] {
                let name = YapShareIntakePlan.mediaFilename(kind: kind, fileExtension: ext)
                XCTAssertEqual(YapShareRelativePath.validated(name), name)
                XCTAssertNotNil(UUID(uuidString: String(name.prefix(36))), name)
                XCTAssertTrue([".jpg", ".heic", ".img", ".pdf"].contains(String(name.dropFirst(36))), name)
            }
        }
        let thumbnail = YapShareIntakePlan.thumbnailFilename()
        XCTAssertEqual(YapShareRelativePath.validated(thumbnail), thumbnail)
        XCTAssertLessThanOrEqual(YapShareIntakePlan.thumbnailEdge, 400)
        XCTAssertTrue(YapShareIntakePlan.decodesForThumbnail(pixelWidth: 4_032, pixelHeight: 3_024, isJPEG: false))
        XCTAssertFalse(YapShareIntakePlan.decodesForThumbnail(pixelWidth: 8_064, pixelHeight: 6_048, isJPEG: false))
        XCTAssertTrue(YapShareIntakePlan.decodesForThumbnail(pixelWidth: 8_064, pixelHeight: 6_048, isJPEG: true))
        XCTAssertFalse(YapShareIntakePlan.decodesForThumbnail(pixelWidth: .max, pixelHeight: 2, isJPEG: true))
    }

    /// The rule as iOS reads it, with the types apps really share.
    func testTheActivationRuleOffersYapForTheseFourKindsAndNoMoreThanTen() throws {
        let info = try XCTUnwrap(NSDictionary(contentsOf: ios.appendingPathComponent("YapShareExtension/Info.plist")))
        let rule = try XCTUnwrap(info.value(forKeyPath: "NSExtension.NSExtensionAttributes.NSExtensionActivationRule") as? String)
        XCTAssertTrue(rule.hasPrefix("SUBQUERY("))
        XCTAssertFalse(rule.contains("TRUEPREDICATE"))
        let predicate = NSPredicate(format: rule)
        func offers(_ attachments: [[String]]) -> Bool {
            predicate.evaluate(with: ["extensionItems": [["attachments": attachments.map { ["registeredTypeIdentifiers": $0] }]]])
        }
        for types in [["public.jpeg"], ["public.heic"], ["public.png"], ["com.adobe.pdf"], ["public.url"], ["public.utf8-plain-text"]] {
            XCTAssertTrue(offers([types]), types[0])
        }
        XCTAssertFalse(offers([["public.zip-archive"]]))
        XCTAssertFalse(offers([["public.mpeg-4"]]))
        XCTAssertFalse(offers([]))
        XCTAssertTrue(offers(Array(repeating: ["public.jpeg"], count: 10)))
        XCTAssertFalse(offers(Array(repeating: ["public.jpeg"], count: 11)))
        XCTAssertEqual(YapShareIntakePlan.attachmentLimit, 10)
    }

    func testTheButtonSaysWhereItGoes() {
        XCTAssertEqual(YapShareIntakePlan.title(isAmbientActive: true), "Save to Ambient")
        XCTAssertEqual(YapShareIntakePlan.title(isAmbientActive: false), "Save to Yap")
        XCTAssertEqual(YapShareIntakePlan.savedTitle(isAmbientActive: true), "Saved to Ambient")
        let photos = YapShareIntakePlan.items(
            for: Array(repeating: .file(YapSharedFile(kind: .image, mediaPath: "a.jpg")), count: 3), ambientWasRunning: true
        )
        XCTAssertEqual(YapShareIntakePlan.summary(of: photos), "3 photos")
        XCTAssertEqual(YapShareIntakePlan.summary(of: Array(photos.prefix(1))), "Photo")
        XCTAssertEqual(YapShareIntakePlan.summary(of: [try! link()]), "example.com")
    }

    // MARK: - Shared Twice

    func testTheSameThingSharedAgainWithinAMinuteIsOneItem() throws {
        let first = try inbox.save(link())
        let again = try inbox.save(link(at: 59))
        XCTAssertTrue(again.wasMerged)
        XCTAssertEqual(again.item.id, first.item.id)
        XCTAssertFalse(try inbox.save(link(at: 59 + 61)).wasMerged)
        XCTAssertEqual(inbox.items().count, 2)
        // The second copy of a photo goes.
        func photo(_ path: String) throws -> YapShareInboxItem {
            try YapShareInboxItem(createdAt: noon, mediaKind: .image, localRelativeMediaPath: path, contentFingerprint: "1-a")
        }
        try inbox.save(photo("a.jpg"))
        XCTAssertEqual(try inbox.save(photo("b.jpg")).pathsToPurge, ["b.jpg"])
    }

    /// The refusal has to be on the item that stays.
    func testSharedAgainUnderPrivacyLockItIsRefusedUnderTheIDItIsKeptUnder() throws {
        let first = try inbox.save(link()).item
        let second = try link(at: 10)
        try inbox.save(second) { try self.rationales.refuse(id: $0) }
        XCTAssertEqual(rationales.load(id: first.id)?.outcome, .refused)
        XCTAssertNil(rationales.load(id: second.id))
        // And when it cannot be written down, nothing is saved.
        let other = try link("https://example.com/b")
        XCTAssertThrowsError(try inbox.save(other) { _ in throw POSIXError(.ENOSPC) })
        XCTAssertNil(inbox.item(id: other.id))
    }

    // MARK: - What Was Being Said

    func testNothingSaidNearbyMakesNoMoments() {
        XCTAssertEqual(YapShareRationaleSource.moments(around: noon, turns: []), [])
        let far = [turn("Long before", at: -120), turn("Long after", at: 61), turn("  ", at: 0)]
        XCTAssertEqual(YapShareRationaleSource.moments(around: noon, turns: far), [])
        // Heard by a Mac, which may be in another room.
        XCTAssertEqual(YapShareRationaleSource.moments(around: noon, turns: [turn("On the Mac", at: 0, origin: .mac)]), [])
    }

    func testAMeetingsWordsAreOnItsRecordingAndAmbientOnesOnTheDays() throws {
        let meeting = UUID()
        let session = YapMeetingSession(id: meeting, title: "Sync", startedAt: noon.addingTimeInterval(-600))
        let moments = YapShareRationaleSource.moments(
            around: noon, turns: [turn("one two three four five six", at: -10, meeting: meeting), turn("seven eight", at: 5)],
            meetings: [session], calendar: utc
        )
        XCTAssertEqual(moments.map(\.recordingID), [meeting.uuidString, "ambient-" + YapVibesDates.dayKey(for: noon, calendar: utc)])
        XCTAssertEqual(moments[0].span.startSeconds, 590, accuracy: 0.001)
        XCTAssertEqual(moments[0].span.durationSeconds, 6 / 2.6, accuracy: 0.001)
        XCTAssertEqual(moments[1].span.startSeconds, noon.addingTimeInterval(5).timeIntervalSince(utc.startOfDay(for: noon)), accuracy: 0.001)
        XCTAssertFalse(moments.contains(where: \.isSuppressed))
    }

    func testWhatWasSaidWhilePrivacyLockWasOnIsNotQuoted() throws {
        let item = try link()
        let turns = [turn("SECRET under the lock", at: -12), turn("After the lock we liked this one", at: -4)]
        let locked = noon.addingTimeInterval(-15)...noon.addingTimeInterval(-6)
        XCTAssertEqual(YapShareRationaleSource.moments(around: noon, turns: turns, lockedSpans: [locked]).map(\.isSuppressed), [true, false])
        XCTAssertTrue(settle(item, after: 40, turns: turns, lockedSpans: [locked]))
        XCTAssertEqual(rationales.load(id: item.id)?.rationale?.text, "After the lock we liked this one")

        // The lock came off just before the save, and Yap was started again since: nobody can say
        // any more when it was on, so nothing from before that is quoted.
        let other = try link("https://example.com/b")
        XCTAssertTrue(settle(other, after: 40, turns: turns, lockedSpans: [.distantPast...noon.addingTimeInterval(20)]))
        XCTAssertEqual(rationales.load(id: other.id)?.outcome, .silent)
    }

    /// The turn before it was estimated to last past the end of the lock, and moves this one there.
    /// It was begun under the lock all the same.
    func testATurnBegunUnderTheLockIsNotQuotedAlsoWhenItIsMovedPastItsEnd() throws {
        let item = try link()
        let turns = [
            turn("one two three four five six seven eight nine ten eleven twelve thirteen", at: -9),
            turn("SECRET words under it", at: -8), turn("Off again and we liked this one", at: -3),
        ]
        let locked = noon.addingTimeInterval(-8.5)...noon.addingTimeInterval(-7.5)
        let moments = YapShareRationaleSource.moments(around: noon, turns: turns, lockedSpans: [locked], calendar: utc)
        XCTAssertGreaterThan(moments[1].startedAt, locked.upperBound, "moved past the end of the lock")
        XCTAssertEqual(moments.map(\.isSuppressed), [true, true, false])
        XCTAssertTrue(settle(item, after: 40, turns: turns, lockedSpans: [locked]))
        XCTAssertEqual(rationales.load(id: item.id)?.rationale?.text, "Off again and we liked this one")
    }

    /// Two turns whose estimated lengths overlap are still quoted one after the other.
    func testTwoTurnsAreNeverQuotedInAmongEachOther() throws {
        let item = try link()
        settle(item, after: 31, turns: [turn("one two three four five six seven eight", at: -3), turn("nine ten", at: -2)])
        XCTAssertEqual(rationales.load(id: item.id)?.rationale?.text, "one two three four five six seven eight nine ten")
    }

    // MARK: - When

    func testAnItemIsLeftAloneForHalfAMinuteAndThenDecidedOnce() throws {
        let item = try link()
        let words = [turn("This is the sofa I meant", at: -4)]
        XCTAssertEqual(YapShareRationaleSource.settleSeconds, 30)
        XCTAssertFalse(settle(item, after: 29.9, turns: words))
        XCTAssertNil(rationales.load(id: item.id))
        XCTAssertTrue(settle(item, after: 30, turns: words))
        XCTAssertEqual(rationales.load(id: item.id)?.rationale?.text, "This is the sofa I meant")
        XCTAssertFalse(settle(item, after: 60, turns: [turn("Something else", at: 0)]))

        // Nothing was said: that is an answer too, and is not asked again.
        let quiet = try link("https://example.com/quiet")
        XCTAssertTrue(settle(quiet, after: 30, turns: []))
        XCTAssertEqual(rationales.load(id: quiet.id)?.outcome, .silent)
        XCTAssertFalse(settle(quiet, after: 90, turns: words))
    }

    func testPrivacyLockComingOnBeforeThatPutsItOff() throws {
        let item = try link()
        let words = [turn("This is the sofa I meant", at: -4)]
        var asked = false
        XCTAssertFalse(YapShareRationaleSettler.settle(
            [item], in: rationales, now: noon.addingTimeInterval(40), unlockedGeneration: { nil }, turns: { asked = true; return words }
        ))
        XCTAssertFalse(asked, "under the lock the turns are not read")
        XCTAssertNil(rationales.load(id: item.id))
        // Nor when it comes on while the words are being picked, and also if it is off again by then.
        for last in [nil, 1] as [UInt64?] {
            var answers: [UInt64?] = [0, 0, last]
            XCTAssertFalse(settle(item, after: 40, turns: words, unlockedGeneration: { answers.removeFirst() }))
            XCTAssertNil(rationales.load(id: item.id))
        }
        // Off again, it never gets them.
        XCTAssertTrue(settle(item, after: 400, turns: words, unlockedGeneration: { 1 }))
        XCTAssertEqual(rationales.load(id: item.id), .refused(id: item.id))
        XCTAssertFalse(settle(item, after: 500, turns: words))
    }

    /// Saved with the lock off, which then goes on, is talked under, and goes off again. Yap is
    /// started anew in between, and has nothing in memory of when that was.
    func testALockThatWasOnSinceTheSaveIsKnownAfterYapWasStartedAgain() throws {
        let before = try startedStore()
        setLock(false, in: before)
        let generation = try XCTUnwrap(before.confirmedUnlockedGeneration)
        let item = YapShareIntakePlan.item(
            try link(), savedAt: noon, index: 0, note: "", privacyLockGeneration: before.confirmedUnlockedGeneration
        )
        let kept = YapShareIntakePlan.item(
            try link("https://example.com/kept"), savedAt: noon, index: 1, note: "", privacyLockGeneration: generation
        )
        try inbox.save(item)
        try inbox.save(kept)
        let words = [turn("This is the sofa I meant", at: -4), turn("SECRET under the lock", at: 8)]

        func settleAsStarted(_ item: YapShareInboxItem) throws -> Bool {
            let store = try startedStore()
            return YapShareRationaleSettler.settle(
                [try XCTUnwrap(inbox.item(id: item.id))], in: rationales, now: noon.addingTimeInterval(600),
                unlockedGeneration: { store.confirmedUnlockedGeneration }, turns: { words }, calendar: utc
            )
        }
        // Other settings that are saved meanwhile change nothing.
        var settings = before.loadSettings()
        settings.autoSyncEnabled.toggle()
        XCTAssertTrue(before.saveSettings(settings))
        XCTAssertTrue(try settleAsStarted(kept))
        XCTAssertNotNil(rationales.load(id: kept.id)?.rationale)

        setLock(true, in: before)
        XCTAssertNil(before.confirmedUnlockedGeneration)
        XCTAssertFalse(try settleAsStarted(item))
        XCTAssertNil(rationales.load(id: item.id))

        setLock(false, in: try startedStore())
        XCTAssertGreaterThan(try XCTUnwrap(try startedStore().confirmedUnlockedGeneration), generation)
        XCTAssertTrue(try settleAsStarted(item))
        XCTAssertEqual(rationales.load(id: item.id), .refused(id: item.id))
    }

    /// One from before this was written down, or that says something else than a number.
    func testAnItemThatDoesNotSayHowTheLockWasIsRefused() throws {
        let words = [turn("This is the sofa I meant", at: -4)]
        let item = try link(generation: nil)
        XCTAssertTrue(settle(item, after: 40, turns: words))
        XCTAssertEqual(rationales.load(id: item.id)?.outcome, .refused)

        let saved = try link("https://example.com/b", generation: 3)
        let data = try JSONEncoder().encode(saved)
        XCTAssertEqual(try JSONDecoder().decode(YapShareInboxItem.self, from: data).privacyLockGeneration, 3)
        let odd = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #""privacyLockGeneration":3"#, with: #""privacyLockGeneration":"x""#)
        XCTAssertNotEqual(Data(odd.utf8), data)
        XCTAssertNil(try JSONDecoder().decode(YapShareInboxItem.self, from: Data(odd.utf8)).privacyLockGeneration)
    }

    /// The lock went on and off between the two, and what was said then is near the second one.
    func testSharedAgainAfterALockItIsNotQuotedFor() throws {
        try inbox.save(link(generation: 4))
        let same = try inbox.save(link(at: 5, generation: 4)).item
        XCTAssertEqual(same.privacyLockGeneration, 4)
        let merged = try inbox.save(link(at: 30, generation: 5)).item
        XCTAssertNil(merged.privacyLockGeneration)
        XCTAssertTrue(settle(merged, after: 90, turns: [turn("SECRET", at: 20)], unlockedGeneration: { 5 }))
        XCTAssertEqual(rationales.load(id: merged.id)?.outcome, .refused)
    }

    func testAnItemSavedUnderPrivacyLockNeverGetsAny() throws {
        let item = try link()
        try inbox.save(item) { try self.rationales.refuse(id: $0) }
        XCTAssertFalse(settle(item, after: 3_600, turns: [turn("SECRET", at: -2)]))
        XCTAssertEqual(rationales.load(id: item.id), .refused(id: item.id))
        // Whoever writes last.
        let quote = try XCTUnwrap(YapSavedItemRationaleAttacher.item(
            savedAt: noon, urls: [], nearby: YapShareRationaleSource.moments(around: noon, turns: [turn("SECRET words", at: -2)]),
            locks: YapTapeLocks(privacyLocked: false, vaultLocked: false), isSensitiveMoment: false
        ).rationale)
        XCTAssertEqual(try rationales.save(YapShareRationaleRecord(id: item.id, rationale: quote)).outcome, .refused)
        XCTAssertNil(rationales.load(id: item.id)?.rationale)
    }

    func testARecordThatCannotBeMadeOutIsARefusal() throws {
        let id = UUID()
        try rationales.refuse(id: id)
        let file = rationales.directory.appendingPathComponent("\(id.uuidString).json")
        try Data("{".utf8).write(to: file)
        XCTAssertEqual(rationales.load(id: id)?.outcome, .refused)
        // A link is neither read nor written through.
        let decoy = root.appendingPathComponent("decoy.json")
        try Data("keep".utf8).write(to: decoy)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: decoy)
        XCTAssertEqual(rationales.load(id: id)?.outcome, .refused)
        XCTAssertThrowsError(try rationales.refuse(id: id))
        try rationales.remove(id: id)
        XCTAssertEqual(try Data(contentsOf: decoy), Data("keep".utf8))
        XCTAssertNil(rationales.load(id: id))
    }

    func testDeletingATurnTakesWhatWasQuotedFromIt() throws {
        let item = try link()
        let said = turn("This is the sofa I meant", at: -4)
        settle(item, after: 31, turns: [said, turn("Far away", at: -45)])
        XCTAssertFalse(try rationales.forget(turns: [UUID()]))
        XCTAssertNotNil(rationales.load(id: item.id)?.rationale)
        XCTAssertTrue(try rationales.forget(turns: [said.id]))
        XCTAssertEqual(rationales.load(id: item.id)?.outcome, .silent)
        XCTAssertFalse(settle(item, after: 90, turns: [said]))
    }

    /// Of a sentence both devices heard, only the Mac's version is on the timeline. The quote is
    /// from the iPhone's, which is hidden behind it and goes with it.
    func testDeletingTheMacsVersionTakesWhatWasQuotedFromTheOneBehindIt() throws {
        let store = try startedStore()
        let heard = turn("we should buy the green sofa on friday", at: -4)
        let mac = turn("We should buy the green sofa on Friday.", at: -4, origin: .mac)
        let other = turn("send the draft to the design team tonight", at: 45)
        store.saveTurns(YapOneRoomDeduplicator.linking([heard, mac, other]))
        XCTAssertEqual(store.loadTurns().first { $0.id == heard.id }?.duplicateOfTurnID, mac.id)
        let item = try link()
        XCTAssertTrue(settle(item, after: 31, turns: store.loadTurns()))
        XCTAssertEqual(rationales.load(id: item.id)?.turnIDs, [heard.id])

        let gone = store.deleteTurn(id: mac.id)
        XCTAssertEqual(Set(gone), [mac.id, heard.id])
        XCTAssertEqual(store.loadTurns().map(\.id), [other.id])
        XCTAssertTrue(try rationales.forget(turns: gone))
        XCTAssertEqual(rationales.load(id: item.id)?.outcome, .silent)
        XCTAssertNil(rationales.load(id: item.id)?.rationale)
        XCTAssertEqual(store.deleteTurns(ids: []), [])
    }

    // MARK: - On the Timeline

    func testUnderPrivacyLockACardHasTheKindAndTheTimeAndNothingElse() throws {
        let item = try YapShareInboxItem(
            createdAt: noon, mediaKind: .image, canonicalURL: URL(string: "https://secret.example"), title: "SECRET",
            optionalNote: "SECRET", localRelativeMediaPath: "SECRET.jpg", localRelativeThumbnailPath: "SECRET-thumb.jpg",
            transcriptText: "SECRET", highlightQuote: "SECRET", ambientWasRunning: true
        )
        let turns = [turn("SECRET", at: 0)]
        func card(_ isLocked: Bool) -> YapShareTimelineCard {
            YapShareTimelineProjector.cards(for: [item], turns: turns, rationales: [item.id: "SECRET said"], isPrivacyLocked: isLocked)[0]
        }
        XCTAssertEqual(card(false).spokenRationale, "SECRET said")
        XCTAssertEqual(card(true), YapShareTimelineCard(id: item.id, savedAt: noon, mediaKind: .image, isRedacted: true))
        XCTAssertEqual(card(false).redacted, card(true))
        XCTAssertNil(card(true).spokenRationale)

        let locked = YapAmbientTimeline.days(turns: [], savedItems: [card(true)], calendar: utc)[0]
        XCTAssertEqual(YapAmbientTimeline.search(locked.items, for: "secret"), [])
        XCTAssertEqual(YapAmbientTimeline.search([.saved(card(false))], for: "secret").count, 1)
    }

    func testSharedItemsSitBetweenTheMomentsOfTheirDay() throws {
        let photo = try YapShareInboxItem(createdAt: noon.addingTimeInterval(60), mediaKind: .image, localRelativeMediaPath: "a.jpg")
        let cards = YapShareTimelineProjector.cards(
            for: [photo, try link(at: 3_600)], turns: [], isPrivacyLocked: false
        )
        let day = YapAmbientTimeline.days(turns: [turn("Hello over there", at: 0)], savedItems: cards, calendar: utc)[0]
        XCTAssertEqual(day.items.map { $0.id.prefix(5) }, ["saved", "quiet", "saved", "episo"])
        XCTAssertEqual(day.visualCount, 1)
        XCTAssertEqual(day.savedCount, 1)
        XCTAssertTrue(day.statsLine.hasSuffix("1 photo · 1 saved"), day.statsLine)
        XCTAssertEqual(YapAmbientTimeline.filtered(day.items, by: .visuals).map(\.id), ["saved-" + photo.id.uuidString])
    }

    // MARK: - Deleting

    func testClearingTheTimelineTakesTheWholeInbox() throws {
        let item = try YapShareInboxItem(
            createdAt: noon, mediaKind: .image, localRelativeMediaPath: "a.jpg", localRelativeThumbnailPath: "a-thumb.jpg"
        )
        try inbox.save(item) { try self.rationales.refuse(id: $0) }
        try inbox.writeMedia(Data("a".utf8), as: "a.jpg")
        try inbox.writeMedia(Data("b".utf8), as: "a-thumb.jpg")
        try inbox.eraseAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], "items, media, thumbnails, rationales and the lock")
        XCTAssertEqual(inbox.items(), [])
        // Twice does no harm, and the next thing shared is kept.
        try inbox.eraseAll()
        try inbox.save(link())
        XCTAssertEqual(inbox.items().count, 1)
    }

    func testErasingALinkLeavesWhatItLeadsTo() throws {
        let decoy = root.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: decoy.appendingPathComponent("a"))
        try FileManager.default.createSymbolicLink(at: inbox.directory, withDestinationURL: decoy)
        try inbox.eraseAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["decoy"])
        XCTAssertEqual(try Data(contentsOf: decoy.appendingPathComponent("a")), Data("keep".utf8))
    }

    /// The share sheet waits for the lock of an inbox that is erased meanwhile.
    func testWhatIsSharedDuringAnEraseIsKept() throws {
        try inbox.save(link())
        let other = YapShareInboxStore(directory: inbox.directory)
        let saved = expectation(description: "saved")
        let next = try link("https://example.com/b")
        let started = DispatchSemaphore(value: 0)
        try inbox.update(id: inbox.items()[0].id) { _ in
            DispatchQueue.global().async {
                started.signal()
                XCTAssertNotNil(try? other.save(next))
                saved.fulfill()
            }
            started.wait()
            Thread.sleep(forTimeInterval: 0.1)
            // As `eraseAll` does, which cannot be called under the lock.
            try FileManager.default.moveItem(at: self.inbox.directory, to: self.root.appendingPathComponent("gone"))
        }
        wait(for: [saved], timeout: 30)
        XCTAssertNotNil(inbox.item(id: next.id))
    }

    func testDeletingOneItemTakesItsFilesAndItsRecord() throws {
        let item = try YapShareInboxItem(createdAt: noon, mediaKind: .image, localRelativeMediaPath: "a.jpg")
        try inbox.save(item) { try self.rationales.refuse(id: $0) }
        try inbox.writeMedia(Data("a".utf8), as: "a.jpg")
        try inbox.deleteCompletely(id: item.id, rationales: rationales)
        XCTAssertNil(rationales.load(id: item.id))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.mediaDirectory.path), [])
    }

    func testTidyingTakesWhatNothingLeadsToAndOnlyWhenEveryItemCanBeRead() throws {
        let item = try YapShareInboxItem(createdAt: noon, mediaKind: .image, localRelativeMediaPath: "kept.jpg")
        try inbox.save(item)
        for name in ["kept.jpg", "left.jpg"] { try inbox.writeMedia(Data("a".utf8), as: name) }
        let nobodys = UUID()
        try rationales.refuse(id: nobodys)
        func media() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: inbox.mediaDirectory.path).sorted() }

        // A share sheet that is open has files here, and no item yet.
        try inbox.tidy(rationales: rationales)
        XCTAssertEqual(try media(), ["kept.jpg", "left.jpg"])
        XCTAssertNil(rationales.load(id: nobodys))

        let later = Date().addingTimeInterval(25 * 3_600)
        let broken = inbox.directory.appendingPathComponent("items/\(UUID().uuidString).json")
        try Data("{".utf8).write(to: broken)
        try inbox.tidy(rationales: rationales, now: later)
        XCTAssertEqual(try media(), ["kept.jpg", "left.jpg"])
        try FileManager.default.removeItem(at: broken)
        try inbox.tidy(rationales: rationales, now: later)
        XCTAssertEqual(try media(), ["kept.jpg"])
    }

    // MARK: - Photos From the Library

    func testWhatIsSaidOfThePhotosThatWerePicked() {
        func message(_ saved: Int, _ tooLarge: Int = 0, _ failed: Int = 0) -> String {
            YapLibraryImport.Outcome(saved: saved, tooLarge: tooLarge, failed: failed).message
        }
        XCTAssertEqual(message(1), "Saved to Ambient")
        XCTAssertEqual(message(3), "Saved 3 photos to Ambient")
        XCTAssertEqual(message(2, 1), "Saved 2 of 3 photos to Ambient")
        XCTAssertEqual(message(0, 1), "Photos over 25 MB can't be added")
        XCTAssertEqual(message(0, 0, 1), "That photo couldn't be added")
        XCTAssertTrue(YapLibraryImport.accepts(byteCount: 25 * 1_024 * 1_024))
        XCTAssertFalse(YapLibraryImport.accepts(byteCount: 25 * 1_024 * 1_024 + 1))
        XCTAssertFalse(YapLibraryImport.accepts(byteCount: 0))
        XCTAssertEqual(YapLibraryImport.selectionLimit, 5)
        XCTAssertNil(YapCaptureLook.unattested.look(under: nil))
    }

    func testAPhotoFromTheLibraryIsNeverCopiedBackAndHasNoLook() throws {
        let service = try source("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertTrue(service.contains("let photoSave = isFromLibrary ? nil : beginPhotoSave()"))
        XCTAssertEqual(service.components(separatedBy: "beginPhotoSave()").count - 1, 2, "asked in one place, and declared")
        let start = try XCTUnwrap(service.range(of: "func importFromLibrary("))
        let body = service[start.lowerBound...].prefix(900)
        XCTAssertTrue(body.contains("YapLibraryImport.accepts(byteCount: photoData.count)"))
        XCTAssertTrue(body.contains("look: .unattested, isFromLibrary: true"))
        // Every way in is that one, through the system's picker, which needs no permission.
        let importer = try source("Yap/Services/YapLibraryImporter.swift")
        XCTAssertTrue(importer.contains("YapVisualCaptureService.shared.importFromLibrary(photoData: data"))
        XCTAssertTrue(importer.contains("matching: .images"))
        XCTAssertFalse(importer.contains("PHPhotoLibrary"))
        XCTAssertFalse(importer.contains("suggestedFilename"))
        for file in ["AmbientTabView.swift", "YapCameraCaptureView.swift"] {
            XCTAssertTrue(try source("Yap/Views/\(file)").contains(".yapLibraryPicker(isPresented: $isPickingPhotos, onPicked: bringIn)"), file)
        }
    }

    // MARK: - The App

    func testTheAppPutsItTogether() throws {
        let model = try source("Yap/Services/YapDictationBridge.swift")
        let clear = try XCTUnwrap(model.range(of: "func clearAmbientTurns() {"))
        XCTAssertTrue(model[clear.upperBound...].prefix(1_200).contains("YapShareInboxCoordinator.shared.eraseAll()"))
        XCTAssertEqual(model.components(separatedBy: "YapShareInboxCoordinator.shared.forget(turns:").count - 1, 2)
        let coordinator = try source("Yap/Services/YapShareInboxCoordinator.swift")
        XCTAssertTrue(coordinator.contains("observe(.shareInboxChanged)"))
        XCTAssertTrue(coordinator.contains("static let tickSeconds: TimeInterval = 10"))
        XCTAssertTrue(coordinator.contains("unlockedGeneration: { mayDecide ? store.confirmedUnlockedGeneration : nil }"))
        XCTAssertTrue(coordinator.contains("private var lockedSince: Date? = .distantPast"))
        // The quotes go with every turn that is gone, and not only with the ones that were asked for.
        for delete in ["store.deleteTurn(id: turn.id)", "store.deleteTurns(ids: removing.map(\\.id))"] {
            let after = try XCTUnwrap(model.range(of: "let gone = " + delete), delete)
            XCTAssertTrue(model[after.upperBound...].prefix(200).contains("YapShareInboxCoordinator.shared.forget(turns: gone)"), delete)
        }
        XCTAssertTrue(try source("Yap/YapApp.swift").contains("YapShareInboxCoordinator.shared.refresh()"))
        let library = try source("Yap/Services/YapEditorialLibraryModel.swift")
        XCTAssertTrue(library.contains("isPrivacyLocked: locks.app || locks.saved"))
        // The refusal is asked for as the item is written, and written before it.
        let intake = try source("YapShareExtension/YapShareIntake.swift")
        XCTAssertTrue(intake.contains("if !store.isPrivacyLockConfirmedOff() { try rationales.refuse(id: id) }"))
        let asked = try XCTUnwrap(intake.range(of: "let generation = store.confirmedUnlockedGeneration"))
        XCTAssertLessThan(asked.lowerBound, try XCTUnwrap(intake.range(of: "try inbox.save(")).lowerBound)
        XCTAssertTrue(intake.contains("privacyLockGeneration: generation"))
        XCTAssertTrue(intake.contains("YapDarwinNotifier.shared.post(.shareInboxChanged)"))
        XCTAssertTrue(YapDarwinNotification.allCases.contains(.shareInboxChanged))
    }

    /// Saved copies of the settings that do not agree are a lock, whatever the app has in memory:
    /// for a photo and its text as for what was shared, everywhere they are shown.
    func testPhotosGoByTheSavedLockAsWellWhereverTheyAreShown() throws {
        let both = "model.settings.privacyLockEnabled || visual.isPrivacyLocked"
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("private var isPrivacyLocked: Bool {\n        \(both)\n    }"))
        XCTAssertEqual(tab.components(separatedBy: "settings.privacyLockEnabled").count - 1, 1, "asked in one place")
        XCTAssertTrue(tab.contains("            isPrivacyLocked: isPrivacyLocked,\n            wash:"), "what a row is given")
        let rows = try source("Yap/Views/AmbientTimelineRows.swift")
        let photo = try XCTUnwrap(rows.range(of: "case .visual(let moment):\n            if isPrivacyLocked {"))
        XCTAssertTrue(rows[photo.upperBound...].prefix(400).contains("visualRow(moment)"))
        XCTAssertFalse(rows.contains("settings.privacyLockEnabled"))
        XCTAssertTrue(try source("Yap/Views/YapAmbientDeckView.swift").contains("let isLocked = \(both)"))
        XCTAssertTrue(try source("Yap/Views/YapVisualMomentViews.swift").contains("let photos = \(both) ? [] :"))
        XCTAssertTrue(try source("Yap/Views/LiveMeetingView.swift").contains("let photos = isPrivacyLocked || visual.isPrivacyLocked ? [] :"))
        // The way out of it: turning it off counts although the app has it off, and only when it was
        // the lock that was switched.
        let model = try source("Yap/Services/YapDictationBridge.swift")
        let toggle = try XCTUnwrap(model.range(of: "func setPrivacyLockEnabled(_ enabled: Bool) {"))
        XCTAssertTrue(model[toggle.upperBound...].prefix(700).contains("if !enabled, YapVisualCaptureService.shared.isPrivacyLocked {"))
        XCTAssertTrue(try source("Yap/Views/YapSettingsComponents.swift")
            .contains("if next.settings.privacyLockEnabled != before.settings.privacyLockEnabled {"))
    }
}
