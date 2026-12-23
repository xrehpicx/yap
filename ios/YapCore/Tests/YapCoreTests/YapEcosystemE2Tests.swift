import XCTest
@testable import YapCore

/// What is shared into Yap and where it lands on the Ambient timeline, the Watch remote, the
/// "Catch me up" whisper, and driving mode.
final class YapEcosystemE2Tests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_790_000_000)
    private var directory: URL!
    private var store: YapShareInboxStore!
    private var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("e2-\(UUID().uuidString)", isDirectory: true)
        store = YapShareInboxStore(directory: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func turn(
        _ text: String, by speaker: String = "Maya", at offset: TimeInterval = 0, session: UUID? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: noon.addingTimeInterval(offset),
            source: session == nil ? .ambient : .meeting, sessionId: session
        )
    }

    private func link(_ string: String, at offset: TimeInterval = 0, note: String? = nil) throws -> YapShareInboxItem {
        try YapShareInboxItem(
            createdAt: noon.addingTimeInterval(offset), mediaKind: .link,
            canonicalURL: XCTUnwrap(URL(string: string)), optionalNote: note
        )
    }

    // MARK: - Links

    func testLinksAreRecognizedAndKeptExactlyAsShared() throws {
        let expected: [(String, YapShareSourcePlatform, YapSharedMediaKind)] = [
            ("https://www.instagram.com/reel/C8abc/?igsh=MzRlODBiNWFlZA==&utm_source=ig", .instagram, .reel),
            ("https://instagram.com/maya/reel/C8abc/", .instagram, .reel),
            ("https://www.instagram.com/p/C8abc/?img_index=2", .instagram, .image),
            ("https://youtube.com/shorts/dQw4w9WgXcQ?feature=share", .youtube, .short),
            ("https://youtu.be/dQw4w9WgXcQ?si=abc&t=1m30s", .youtube, .video),
            ("https://m.youtube.com/watch?v=dQw4w9WgXcQ&t=90", .youtube, .video),
            ("https://music.youtube.com/watch?v=abc", .youtube, .audio),
            ("https://www.youtube.com/@yap", .youtube, .link),
            ("https://www.tiktok.com/@yap/video/7350?_r=1&_t=8k", .tiktok, .short),
            ("https://vm.tiktok.com/ZMabc/", .tiktok, .short),
            ("https://x.com/yap/status/1?s=20", .x, .link),
            ("https://twitter.com/yap/status/1/video/1", .x, .video),
            ("https://www.reddit.com/r/swift/comments/1/", .reddit, .link),
            ("https://open.spotify.com/episode/1?si=2", .spotify, .audio),
            ("https://podcasts.apple.com/us/podcast/yap/id1?i=2", .applePodcasts, .audio),
            ("https://maps.apple.com/?q=Blue+Bottle", .appleMaps, .place),
            ("https://maps.google.com/?q=Blue+Bottle", .googleMaps, .place),
            ("https://www.google.co.in/maps/place/Blue+Bottle", .googleMaps, .place),
            ("https://maps.app.goo.gl/abc", .googleMaps, .place),
            ("https://wa.me/123", .whatsapp, .link),
            ("https://example.com/?s=cats&utm_medium=mail#part", .other, .link),
            ("HTTPS://Example.com/menu.PDF", .other, .document),
        ]
        for (string, platform, kind) in expected {
            let result = try YapShareURLNormalizer.normalize(string).get()
            XCTAssertEqual(result.url.absoluteString, string)
            XCTAssertEqual(result.platform, platform, string)
            XCTAssertEqual(result.mediaKind, kind, string)
        }
    }

    func testLookalikeHostsAreNotTheSite() throws {
        for string in [
            "https://notinstagram.com/reel/1", "https://instagram.com.example.org/reel/1",
            "https://instagram.com@example.org/reel/1", "https://google.example.com/maps", "https://google.com/search?q=maps",
        ] {
            XCTAssertEqual(try YapShareURLNormalizer.normalize(string).get().platform, .other, string)
        }
        XCTAssertEqual(
            try YapShareURLNormalizer.normalize("https://example.com", fallbackPlatform: .safari).get().platform, .safari
        )
    }

    func testOnlyWebLinksAreTaken() {
        for string in [
            "javascript:alert(1)", " JavaScript:alert(1)", "data:text/html,<b>hi</b>", "file:///etc/passwd", "ftp://example.com",
        ] {
            XCTAssertEqual(YapShareURLNormalizer.normalize(string), .failure(.unsafeScheme), string)
        }
        XCTAssertEqual(YapShareURLNormalizer.normalize("not a link"), .failure(.notAURL))
        XCTAssertEqual(YapShareURLNormalizer.normalize(""), .failure(.notAURL))
        XCTAssertEqual(YapShareURLNormalizer.normalize("https:///reel"), .failure(.missingHost))
        XCTAssertThrowsError(try YapShareInboxItem(mediaKind: .link, canonicalURL: URL(string: "file:///etc/passwd"))) {
            XCTAssertEqual($0 as? YapShareInboxError, .unsafeURL(.unsafeScheme))
        }
    }

    // MARK: - The Item

    func testPathsThatLeadOutOfTheMediaFolderAreRefused() throws {
        for path in [
            "", "/etc/passwd", "../a.mp4", "a/../../b", "a/..", "./a", "a//b", "a/", "~/a", "a\\..\\b", "file:a",
            "%2e%2e/a", "%252e%252e/a", "a%2f..%2fb", "a\0b", "a/\u{301}/../b", String(repeating: "a", count: 600),
            // What cannot be decoded is not let through undecoded.
            "%00%z", "%2e%2e/foo%zz", "%2e%2e%zz", "%25252e%25252e", "100%.png", "%",
            "sub/a.mp4", "a..b", "..", ".", "ü.jpg", "a\u{202E}.jpg", "\u{FF0E}\u{FF0E}", "a\u{2215}b", "a\nb", "a\u{7F}",
        ] {
            XCTAssertNil(YapShareRelativePath.validated(path), path)
            XCTAssertThrowsError(try YapShareInboxItem(mediaKind: .video, localRelativeMediaPath: path), path)
            XCTAssertThrowsError(try YapShareInboxItem(mediaKind: .video, localRelativeThumbnailPath: path), path)
            XCTAssertThrowsError(try YapShareInboxItem(mediaKind: .video, voiceCaptionRelativeAudioPath: path), path)
        }
        for path in ["a.mp4", "reel.final.mp4", "a b.jpg", "\(UUID().uuidString).m4a"] {
            XCTAssertEqual(YapShareRelativePath.validated(path), path)
        }
    }

    func testNothingGoesToPhotosWhateverTheDiskSays() throws {
        XCTAssertFalse(YapShareStoragePolicy.saveToPhotosLibraryByDefault)
        XCTAssertFalse(YapShareInboxStore.saveToPhotosByDefault)
        let item = try YapShareInboxItem(mediaKind: .reel, localRelativeMediaPath: "a.mp4")
        XCTAssertFalse(item.savedToPhotos)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        XCTAssertEqual(json["savedToPhotos"] as? Bool, false)
        XCTAssertEqual(json["storage"] as? [String: String], [
            "container": "appGroupPrivate", "protection": "completeUntilFirstUserAuthentication",
        ])
        XCTAssertEqual(item.storage.protection.fileProtectionType, .completeUntilFirstUserAuthentication)

        json["savedToPhotos"] = true
        json["localRelativeMediaPath"] = "../../a.mp4"
        json["canonicalURL"] = "javascript:alert(1)"
        json["mediaKind"] = "hologram"
        let read = try JSONDecoder().decode(YapShareInboxItem.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(read.savedToPhotos)
        XCTAssertNil(read.localRelativeMediaPath)
        XCTAssertNil(read.canonicalURL)
        XCTAssertEqual(read.mediaKind, .link)
    }

    func testAnItemSurvivesTheDiskWhole() throws {
        let item = try YapShareInboxItem(
            createdAt: noon, mediaKind: .audio, platform: .whatsapp, canonicalURL: URL(string: "https://wa.me/1?s=2"),
            title: "Voice note", optionalNote: "For Maya", localRelativeMediaPath: "a.opus",
            localRelativeThumbnailPath: "a.jpg", ocrText: "Menu", transcriptText: "Caption", audioTranscriptText: "Hi there",
            highlightQuote: "Hi there.",
            voiceNoteTurns: [YapSharedVoiceNoteTurn(speakerLabel: "Maya", startSeconds: 0, endSeconds: 2, text: "Hi there")],
            voiceCaptionRelativeAudioPath: "why.m4a", voiceCaptionTranscript: "Try this", voiceCaptionDurationSeconds: 1.5,
            ambientSessionID: UUID(), enrichmentState: .ready, heardTerms: ["Maya"], contentFingerprint: "1-a"
        )
        XCTAssertTrue(item.ambientWasRunning)
        XCTAssertEqual(try JSONDecoder().decode(YapShareInboxItem.self, from: JSONEncoder().encode(item)), item)
    }

    func testWhatStillHasToBeListenedToOrRead() throws {
        var reel = try YapShareInboxItem(mediaKind: .reel, localRelativeMediaPath: "a.mp4")
        XCTAssertTrue(reel.needsOnDeviceAudioTranscription)
        XCTAssertFalse(reel.needsOnDeviceOCR)
        reel.finishAudioTranscription("Hey guys, welcome back. The key is to rest the dough for a whole day.")
        XCTAssertFalse(reel.needsOnDeviceAudioTranscription)
        XCTAssertEqual(reel.highlightQuote, "The key is to rest the dough for a whole day.")
        XCTAssertEqual(reel.enrichmentState, .ready)

        var flyer = try YapShareInboxItem(mediaKind: .screenshot)
        XCTAssertFalse(flyer.needsOnDeviceOCR, "there is no file yet")
        try flyer.setLocalFiles(media: "a.png", thumbnail: nil)
        XCTAssertTrue(flyer.needsOnDeviceOCR)
        flyer.finishOCR(nil)
        XCTAssertFalse(flyer.needsOnDeviceOCR, "a picture with nothing to read is not read again")
    }

    func testTheQuoteIsWhatWasSaidWithoutTheHousekeeping() {
        XCTAssertEqual(
            YapShareQuoteExtractor.quote(from: """
            [00:01] What's up everyone, don't forget to subscribe!
            [00:04] Um, you should never salt the water before it boils because it pits the pan.
            [00:09] Cool.
            """),
            "you should never salt the water before it boils because it pits the pan."
        )
        XCTAssertNil(YapShareQuoteExtractor.quote(from: "[music] Like and subscribe!"))
        XCTAssertNil(YapShareQuoteExtractor.quote(from: ""))
        let long = YapShareQuoteExtractor.quote(from: Array(repeating: "alpha beta", count: 40).joined(separator: " "))
        XCTAssertLessThanOrEqual(YapSpokenText.wordCount(long ?? ""), 28)
        XCTAssertEqual(long?.last, "…")
    }

    // MARK: - The Store

    func testItIsSavedWhetherOrNotAmbientIsRunning() throws {
        let session = UUID()
        let off = try YapShareInboxItem(createdAt: noon, mediaKind: .text, transcriptText: "off", ambientWasRunning: false)
        let on = try YapShareInboxItem(
            createdAt: noon.addingTimeInterval(1), mediaKind: .text, transcriptText: "on", ambientSessionID: session
        )
        try store.save(off)
        try store.save(on)
        // Another process has its own store on the same folder.
        XCTAssertEqual(YapShareInboxStore(directory: directory).items(), [on, off])
        XCTAssertNil(off.ambientSessionID)
        XCTAssertEqual(store.item(id: on.id)?.ambientSessionID, session)
        XCTAssertTrue(store.items().allSatisfy { !$0.savedToPhotos })
    }

    func testTheSameLinkWithinAMinuteIsOneItem() throws {
        let first = try link("https://example.com/a", note: "first")
        try store.save(first)
        let again = try store.save(link("https://example.com/a", at: 60, note: "second"))
        XCTAssertTrue(again.wasMerged)
        XCTAssertEqual(again.item.id, first.id)
        XCTAssertEqual(again.item.optionalNote, "second")
        XCTAssertEqual(again.item.createdAt, noon.addingTimeInterval(60))
        // Without a note, the one that is there stays.
        XCTAssertEqual(try store.save(link("https://example.com/a", at: 61)).item.optionalNote, "second")
        XCTAssertFalse(try store.save(link("https://example.com/b", at: 61)).wasMerged)
        XCTAssertFalse(try store.save(link("https://example.com/a", at: 122)).wasMerged)
        XCTAssertEqual(store.items().count, 3)
    }

    func testASecondCopyOfAFileIsPurgedAndADifferentFileIsKept() throws {
        func picture(_ path: String, _ bytes: String) throws -> YapShareInboxItem {
            try YapShareInboxItem(
                createdAt: noon, mediaKind: .image, localRelativeMediaPath: path,
                contentFingerprint: YapShareInboxStore.fingerprint(of: Data(bytes.utf8))
            )
        }
        try store.save(picture("a.jpg", "cat"))
        let copy = try store.save(picture("b.jpg", "cat"))
        XCTAssertTrue(copy.wasMerged)
        XCTAssertEqual(copy.item.localRelativeMediaPath, "a.jpg")
        XCTAssertEqual(copy.pathsToPurge, ["b.jpg"])
        XCTAssertFalse(try store.save(picture("c.jpg", "dog")).wasMerged)
        // Not named by content, two files are two items.
        try store.save(YapShareInboxItem(createdAt: noon, mediaKind: .image, localRelativeMediaPath: "d.jpg"))
        try store.save(YapShareInboxItem(createdAt: noon, mediaKind: .image, localRelativeMediaPath: "e.jpg"))
        XCTAssertEqual(store.items().count, 4)
    }

    func testTheOldestMakeRoomAndTheirFilesAreNamed() throws {
        let small = YapShareInboxStore(directory: directory, itemLimit: 2)
        for (index, name) in ["a", "b"].enumerated() {
            try small.save(YapShareInboxItem(
                createdAt: noon.addingTimeInterval(Double(index)), mediaKind: .video, localRelativeMediaPath: name
            ))
        }
        // Even dated before the others, the one just shared is kept.
        let late = try YapShareInboxItem(createdAt: noon.addingTimeInterval(-500), mediaKind: .video, localRelativeMediaPath: "c")
        XCTAssertEqual(try small.save(late).pathsToPurge, ["a"])
        XCTAssertEqual(small.items().compactMap(\.localRelativeMediaPath), ["b", "c"])
    }

    func testDeletingNamesTheFilesAndNothingBringsTheItemBack() throws {
        let item = try YapShareInboxItem(
            mediaKind: .video, localRelativeMediaPath: "a.mp4", localRelativeThumbnailPath: "a.jpg",
            voiceCaptionRelativeAudioPath: "a.m4a"
        )
        try store.save(item)
        let file = try XCTUnwrap(store.mediaURL(forRelativePath: "a.mp4"))
        try Data("x".utf8).write(to: file)
        let paths = try store.delete(id: item.id)
        XCTAssertEqual(paths, ["a.mp4", "a.jpg", "a.m4a"])
        store.purgeFiles(paths + ["../items"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("items").path))
        XCTAssertNil(try store.update(id: item.id) { $0.finishAudioTranscription("late") })
        XCTAssertEqual(store.items(), [])
        XCTAssertEqual(try store.delete(id: item.id), [])
    }

    /// The share sheet and Yap each have a store of their own on the folder.
    func testDeletingWaitsForAChangeSoTheItemStaysDeleted() throws {
        let item = try link("https://example.com/a")
        try store.save(item)
        let other = YapShareInboxStore(directory: directory)
        let deleted = DispatchSemaphore(value: 0)
        try store.update(id: item.id) {
            DispatchQueue.global().async {
                _ = try? other.delete(id: item.id)
                deleted.signal()
            }
            // Read already and not written yet: this is when a delete used to be undone.
            XCTAssertEqual(deleted.wait(timeout: .now() + 0.5), .timedOut)
            $0.optionalNote = "late"
        }
        XCTAssertEqual(deleted.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(store.items(), [])
        XCTAssertNil(try store.update(id: item.id) { $0.optionalNote = "later" })
        XCTAssertEqual(other.items(), [])
    }

    #if os(macOS)
    func testAnotherProcessWithTheLockIsWaitedFor() throws {
        let item = try link("https://example.com/a")
        try store.save(item)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = [
            "-e", "$| = 1; open(F, '+<', $ARGV[0]) or die; flock(F, 2) or die; print 'locked'; <STDIN>; unlink $ARGV[1];",
            directory.appendingPathComponent(".lock").path,
            directory.appendingPathComponent("items/\(item.id.uuidString).json").path,
        ]
        let input = Pipe(), output = Pipe()
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        defer { holder.terminate() }
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "locked")

        let store = try XCTUnwrap(store)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? store.update(id: item.id) { $0.optionalNote = "late" }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 0.5), .timedOut)
        // It deletes the item, then ends, which is what frees the lock.
        try input.fileHandleForWriting.close()
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(store.items(), [])
    }
    #endif

    func testALinkOnDiskDoesNotLeadOutOfTheMediaFolder() throws {
        try store.prepareDirectories()
        try FileManager.default.createSymbolicLink(
            at: store.mediaDirectory.appendingPathComponent("out"), withDestinationURL: directory
        )
        XCTAssertNil(store.mediaURL(forRelativePath: "out/items"))
        XCTAssertNil(store.mediaURL(forRelativePath: "out"))
        XCTAssertNotNil(store.mediaURL(forRelativePath: "a.mp4"))
    }

    /// A folder that is a link would have files outside the inbox deleted and written.
    func testNothingIsDoneThroughAFolderThatIsALink() throws {
        let files = FileManager.default
        let item = try YapShareInboxItem(mediaKind: .video, localRelativeMediaPath: "a.mp4")
        for name in ["media", "items", ""] {
            try? files.removeItem(at: directory)
            try store.save(item)
            let folder = name.isEmpty ? directory! : directory.appendingPathComponent(name)
            let decoy = files.temporaryDirectory.appendingPathComponent("e2-decoy-\(UUID().uuidString)", isDirectory: true)
            defer { try? files.removeItem(at: decoy) }
            // What was there, moved outside, with a link left in its place.
            try files.moveItem(at: folder, to: decoy)
            try files.createSymbolicLink(at: folder, withDestinationURL: decoy)
            let media = name.isEmpty ? decoy.appendingPathComponent("media") : decoy
            try Data("keep".utf8).write(to: media.appendingPathComponent("a.mp4"))
            let before = try files.subpathsOfDirectory(atPath: decoy.path).sorted()

            if name != "items" {
                XCTAssertNil(store.mediaURL(forRelativePath: "a.mp4"), name)
                XCTAssertNil(store.mediaURL(forRelativePath: "new.mp4"), name)
                store.purgeFiles(["a.mp4"])
            }
            if name != "media" {
                XCTAssertEqual(store.items(), [], name)
                XCTAssertNil(store.item(id: item.id), name)
            }
            XCTAssertThrowsError(try store.prepareDirectories(), name)
            XCTAssertThrowsError(try store.save(link("https://example.com/a")), name)
            XCTAssertThrowsError(try store.update(id: item.id) { $0.optionalNote = "x" }, name)
            XCTAssertThrowsError(try store.delete(id: item.id), name)
            XCTAssertEqual(try files.subpathsOfDirectory(atPath: decoy.path).sorted(), before, name)
            XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent("a.mp4")), Data("keep".utf8), name)
        }
    }

    func testAnItemOrAFileThatIsALinkIsLeftAlone() throws {
        let files = FileManager.default
        let item = try link("https://example.com/a")
        try store.save(item)
        let decoy = files.temporaryDirectory.appendingPathComponent("e2-decoy-\(UUID().uuidString).json")
        defer { try? files.removeItem(at: decoy) }
        let entry = directory.appendingPathComponent("items/\(item.id.uuidString).json")
        try files.moveItem(at: entry, to: decoy)
        try files.createSymbolicLink(at: entry, withDestinationURL: decoy)
        try files.createSymbolicLink(at: store.mediaDirectory.appendingPathComponent("a.mp4"), withDestinationURL: decoy)
        let before = try Data(contentsOf: decoy)

        XCTAssertEqual(store.items(), [])
        XCTAssertNil(try store.update(id: item.id) { $0.optionalNote = "x" })
        XCTAssertThrowsError(try store.save(item))
        store.purgeFiles(["a.mp4"])
        XCTAssertEqual(try Data(contentsOf: decoy), before)
    }

    func testAFileThatCannotBeReadCostsOneItem() throws {
        try store.save(link("https://example.com/a"))
        let broken = directory.appendingPathComponent("items/\(UUID().uuidString).json")
        try Data("{".utf8).write(to: broken)
        XCTAssertEqual(store.items().count, 1)
        try store.save(link("https://example.com/b"))
        XCTAssertEqual(store.items().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
    }

    // MARK: - The Timeline

    func testAmbientOffIsACardOfItsOwnAndAmbientOnIsBesideWhatWasSaid() throws {
        let said = turn("Try the ramen place")
        let off = try YapShareInboxItem(createdAt: noon.addingTimeInterval(120), mediaKind: .reel, ambientWasRunning: false)
        let on = try YapShareInboxItem(createdAt: noon.addingTimeInterval(120), mediaKind: .reel, ambientWasRunning: true)
        func card(_ item: YapShareInboxItem, _ turns: [YapTranscriptTurn]) -> YapShareTimelineCard {
            YapShareTimelineProjector.cards(for: [item], turns: turns, isPrivacyLocked: false)[0]
        }
        XCTAssertEqual(card(off, [said]).placement, .standalone)
        XCTAssertEqual(card(off, [said]).title, "Saved Moment")
        XCTAssertEqual(card(off, [said]).nearby?.label, "Saved 2m after talking with Maya")
        XCTAssertEqual(card(on, [said]).placement, .anchored(utteranceID: said.id))
        XCTAssertEqual(card(on, []).placement, .standalone)
        XCTAssertNil(card(on, []).nearby)
    }

    func testNearbyIsTenMinutesEitherWay() throws {
        let item = try YapShareInboxItem(createdAt: noon, mediaKind: .link)
        func nearby(_ turns: [YapTranscriptTurn], _ item: YapShareInboxItem) -> YapShareNearbyContext? {
            YapShareTimelineProjector.cards(for: [item], turns: turns, isPrivacyLocked: false)[0].nearby
        }
        XCTAssertEqual(nearby([turn("Hi", at: -600)], item)?.nearbyOffsetSeconds, 600)
        XCTAssertEqual(nearby([turn("Hi", at: 600)], item)?.label, "Saved 10m before talking with Maya")
        XCTAssertNil(nearby([turn("Hi", at: -601), turn("Hi", at: 601), turn("  ", at: 0)], item))

        // The closest turn is the user's own, and the name is who they were talking to.
        let mine = turn("Sure", by: "You", at: -30)
        let context = nearby([turn("Lunch?", at: -40), mine], item)
        XCTAssertEqual(context?.nearbyUtteranceID, mine.id)
        XCTAssertEqual(context?.label, "Saved while talking with Maya")
        XCTAssertEqual(nearby([turn("Hi", by: "Speaker 2", at: -180)], item)?.label, "Saved 3m after a conversation")

        // In a meeting, the meeting's turn, though another is closer.
        let session = UUID()
        let inMeeting = try YapShareInboxItem(createdAt: noon, mediaKind: .link, ambientSessionID: session)
        let meetingTurn = turn("Agenda", at: -60, session: session)
        XCTAssertEqual(nearby([turn("Hi", at: -1), meetingTurn], inMeeting)?.nearbyUtteranceID, meetingTurn.id)
    }

    func testPrivacyLockLeavesOnlyTheKindAndTheTime() throws {
        let item = try YapShareInboxItem(
            createdAt: noon, mediaKind: .audio, platform: .whatsapp, canonicalURL: URL(string: "https://secret.example/x"),
            title: "SECRET", optionalNote: "SECRET", localRelativeMediaPath: "SECRET.m4a",
            localRelativeThumbnailPath: "SECRET.jpg", ocrText: "SECRET", transcriptText: "SECRET",
            audioTranscriptText: "SECRET words are said here", highlightQuote: "SECRET",
            voiceNoteTurns: [YapSharedVoiceNoteTurn(speakerLabel: "SECRET", startSeconds: 0, endSeconds: 1, text: "SECRET")],
            voiceCaptionRelativeAudioPath: "SECRET2.m4a", voiceCaptionTranscript: "SECRET", voiceCaptionDurationSeconds: 3,
            ambientWasRunning: true, heardTerms: ["SECRET"]
        )
        let turns = [turn("SECRET")]
        let card = YapShareTimelineProjector.cards(for: [item], turns: turns, isPrivacyLocked: true)[0]
        XCTAssertEqual(
            card, YapShareTimelineCard(id: item.id, savedAt: noon, mediaKind: .audio, isRedacted: true)
        )
        XCTAssertNil(card.url)
        XCTAssertNil(card.nearby)

        let days = YapAmbientTimeline.days(turns: turns, calendar: utc)
        let locked = YapShareTimelineProjector.timeline(
            days: days, items: [item], turns: turns, isPrivacyLocked: true, calendar: utc
        )
        XCTAssertEqual(locked.flatMap(\.entries), [.saved(card)])
        XCTAssertEqual(YapShareTimelineProjector.search([item], for: "secret", isPrivacyLocked: true), [])
        XCTAssertEqual(YapShareTimelineProjector.transcriptTurns(ofVoiceNoteIn: item, isPrivacyLocked: true), [])
        XCTAssertEqual(
            YapShareTimelineProjector.heardTerms(in: item, isPrivacyLocked: true, heardIndexingEnabled: true), []
        )
    }

    func testPrintingAnItemSaysNothingThatIsInIt() throws {
        let item = try YapShareInboxItem(mediaKind: .link, canonicalURL: URL(string: "https://secret.example"), title: "SECRET")
        let card = YapShareTimelineProjector.cards(for: [item], turns: [], isPrivacyLocked: false)[0]
        var dumped = ""
        dump(item, to: &dumped)
        dump([card], to: &dumped)
        let whisper = YapCatchUpWhisperDecision.speak(text: "SECRET", maxDurationSeconds: 1, duckOthers: true)
        for text in [dumped, "\(item)", String(reflecting: card), "\([item])", "\(whisper)"] {
            XCTAssertFalse(text.lowercased().contains("secret"), text)
        }
    }

    func testADayWithNothingSaidStillHasWhatWasSaved() throws {
        let item = try link("https://example.com/a", at: 86_400)
        let turns = [turn("We talked about the trip for a while")]
        let days = YapAmbientTimeline.days(turns: turns, calendar: utc)
        let timeline = YapShareTimelineProjector.timeline(
            days: days, items: [item], turns: turns, isPrivacyLocked: false, calendar: utc
        )
        XCTAssertEqual(timeline.map(\.entries.count), [1, 1])
        guard case .saved(let card)? = timeline.first?.entries.first else { return XCTFail("no card") }
        XCTAssertEqual(card.placement, .standalone)
        XCTAssertEqual(YapShareTimelineProjector.timeline(
            days: [], items: [item], turns: [], isPrivacyLocked: false, calendar: utc
        ).count, 1)
    }

    func testAnItemInAQuietStretchBreaksItUp() throws {
        let turns = [turn("Good morning to you all"), turn("Back from lunch now then", at: 3_600)]
        let days = YapAmbientTimeline.days(turns: turns, calendar: utc)
        XCTAssertEqual(days.flatMap(\.items).filter(\.isQuiet).count, 1)
        let entries = YapShareTimelineProjector.timeline(
            days: days, items: [try link("https://example.com", at: 1_800)], turns: turns, isPrivacyLocked: false, calendar: utc
        ).flatMap(\.entries)
        let kinds = entries.map { entry -> String in
            switch entry {
            case .saved: return "saved"
            case .ambient(.quiet): return "quiet"
            case .ambient: return "spoken"
            }
        }
        XCTAssertEqual(kinds, ["spoken", "quiet", "saved", "quiet", "spoken"])
    }

    func testTheFilterPill() throws {
        XCTAssertEqual(YapAmbientTimelineFilter.allCases.map(\.label), ["All", "Spoken", "Saved"])
        let turns = [turn("Good morning to you all")]
        let days = YapAmbientTimeline.days(turns: turns, calendar: utc)
        let item = try link("https://example.com", at: 7_200)
        func count(_ filter: YapAmbientTimelineFilter, items: [YapShareInboxItem]) -> Int {
            YapShareTimelineProjector.timeline(
                days: days, items: items, turns: turns, filter: filter, isPrivacyLocked: false, calendar: utc
            ).flatMap(\.entries).count
        }
        XCTAssertEqual(count(.all, items: [item]), 3, "with the quiet between them")
        XCTAssertEqual(count(.spoken, items: [item]), 1)
        XCTAssertEqual(count(.saved, items: [item]), 1)
        XCTAssertEqual(count(.saved, items: []), 0)
    }

    func testAVoiceNoteBecomesTurnsAndAReelIsFoundByWhatIsSaidInIt() throws {
        let note = try YapShareInboxItem(
            createdAt: noon, mediaKind: .audio, platform: .whatsapp,
            voiceNoteTurns: [
                YapSharedVoiceNoteTurn(speakerLabel: "Maya", startSeconds: 0, endSeconds: 4, text: "Are you coming?"),
                YapSharedVoiceNoteTurn(speakerLabel: "Sam", startSeconds: 4, endSeconds: 2, text: "She is"),
            ]
        )
        XCTAssertEqual(note.voiceNoteTurns[1].endSeconds, 4, "it does not end before it starts")
        let turns = YapShareTimelineProjector.transcriptTurns(ofVoiceNoteIn: note, isPrivacyLocked: false)
        XCTAssertEqual(turns.map(\.speaker), ["Maya", "Sam"])
        XCTAssertEqual(turns.map(\.timestamp), [noon, noon.addingTimeInterval(4)])

        let reel = try YapShareInboxItem(mediaKind: .reel, audioTranscriptText: "Always rest the sourdough overnight.")
        let found = YapShareTimelineProjector.search([note, reel], for: "SOURDOUGH", isPrivacyLocked: false)
        XCTAssertEqual(found, [reel])
        XCTAssertEqual(
            YapShareTimelineProjector.cards(for: [reel], turns: [], isPrivacyLocked: false)[0].quote,
            "Always rest the sourdough overnight."
        )
    }

    func testAVoiceCaptionIsPartOfTheSameCard() throws {
        let item = try link("https://example.com/a")
        try store.save(item)
        try store.update(id: item.id) {
            try $0.setVoiceCaption(audioPath: "why.m4a", transcript: "For the\nkitchen", durationSeconds: 2)
        }
        let cards = YapShareTimelineProjector.cards(for: store.items(), turns: [], isPrivacyLocked: false)
        XCTAssertEqual(cards.map(\.note), ["For the kitchen"])
        XCTAssertEqual(cards.first?.voiceCaptionPath, "why.m4a")
        XCTAssertEqual(cards.first?.voiceCaptionDurationSeconds, 2)
    }

    func testHeardTermsAreNamesAndOnlyWhenAllowed() throws {
        let item = try YapShareInboxItem(
            mediaKind: .screenshot, title: "How to cook with Claire Saffitz",
            optionalNote: "Ask Priya", ocrText: "Fermentation Festival\nDoors open at 7\nCode 829143\n@handle\nFREE ENTRY"
        )
        let terms = YapShareTimelineProjector.heardTerms(in: item, isPrivacyLocked: false, heardIndexingEnabled: true)
        XCTAssertTrue(terms.contains("Claire Saffitz"))
        XCTAssertTrue(terms.contains("Fermentation Festival"))
        XCTAssertFalse(terms.contains { $0.contains("Priya") || $0.contains("829143") || $0.contains("@") || $0 == "Doors" })
        XCTAssertEqual(
            YapShareTimelineProjector.heardTerms(in: item, isPrivacyLocked: false, heardIndexingEnabled: false), []
        )
        let place = try YapShareInboxItem(mediaKind: .place, title: "Bar des Amis")
        XCTAssertEqual(
            YapShareTimelineProjector.heardTerms(in: place, isPrivacyLocked: false, heardIndexingEnabled: true), ["Bar des Amis"]
        )
    }

    // MARK: - The Share Sheet

    func testTheSheetClosesByItselfUnlessTheUserHasSomethingToSay() {
        var sheet = YapShareSheetPresentationPolicy()
        XCTAssertNil(sheet.dismissAt)
        XCTAssertEqual(sheet.handle(.saved, at: noon, soundPack: .detent), .tick(for: .detent))
        XCTAssertEqual(sheet.dismissAt, noon.addingTimeInterval(0.4))
        XCTAssertNil(sheet.handle(.saved, at: noon.addingTimeInterval(0.1), soundPack: .detent), "one tick")
        XCTAssertEqual(sheet.dismissAt, noon.addingTimeInterval(0.4))

        _ = sheet.handle(.micPillTapped, at: noon, soundPack: .classic)
        XCTAssertNil(sheet.dismissAt)
        _ = sheet.handle(.noteFocused, at: noon, soundPack: .classic)
        _ = sheet.handle(.voiceCaptionEnded, at: noon, soundPack: .classic)
        XCTAssertNil(sheet.dismissAt, "the note is still being written")
        _ = sheet.handle(.noteEnded, at: noon.addingTimeInterval(9), soundPack: .classic)
        XCTAssertEqual(sheet.dismissAt, noon.addingTimeInterval(9.4))
        _ = sheet.handle(.saveFailed, at: noon, soundPack: .classic)
        XCTAssertNil(sheet.dismissAt)

        var quiet = YapShareSheetPresentationPolicy()
        XCTAssertNil(quiet.handle(.saved, at: noon, soundPack: .classic, hapticsEnabled: false))
        XCTAssertTrue(YapSoundPack.allCases.allSatisfy { (0.1...1).contains(YapShareHapticTick.tick(for: $0).intensity) })
    }

    // MARK: - The Watch

    private func envelope(_ command: YapWatchRemoteCommand, at offset: TimeInterval = 0) -> YapWatchRemoteEnvelope {
        YapWatchRemoteEnvelope(command: command, issuedAt: noon.addingTimeInterval(offset))
    }

    func testWatchCommandsSurviveTheWire() throws {
        let commands: [YapWatchRemoteCommand] = [
            .markMoment(commandID: UUID(), tappedAt: noon, snapToThoughtStart: true),
            .snoozeAmbient(commandID: UUID(), durationSeconds: 900), .resumeAmbient(commandID: UUID()),
            .requestSnapshot(commandID: UUID()),
        ]
        for command in commands {
            let sent = envelope(command)
            XCTAssertEqual(try JSONDecoder().decode(YapWatchRemoteEnvelope.self, from: JSONEncoder().encode(sent)), sent)
        }
        XCTAssertEqual(Set(commands.map(\.commandID)).count, 4)
    }

    func testACommandIsCarriedOutOnce() throws {
        var router = YapWatchRemoteRouter()
        let resume = envelope(.resumeAmbient(commandID: UUID()))
        XCTAssertEqual(router.route(resume, now: noon), .perform(.resumeAmbient))
        XCTAssertEqual(router.route(resume, now: noon.addingTimeInterval(1)), .duplicate)
        XCTAssertEqual(router.route(resume, now: noon.addingTimeInterval(600)), .duplicate)
        // Yap was quit and opened again.
        var restored = try JSONDecoder().decode(YapWatchRemoteRouter.self, from: JSONEncoder().encode(router))
        XCTAssertEqual(restored.route(resume, now: noon), .duplicate)
        // The memory is bounded.
        for _ in 0..<YapWatchRemoteRouter.rememberedCommands {
            _ = restored.route(envelope(.requestSnapshot(commandID: UUID())), now: noon)
        }
        XCTAssertEqual(restored.route(resume, now: noon), .perform(.resumeAmbient))
    }

    func testAnOldCommandIsNotCarriedOut() {
        var router = YapWatchRemoteRouter()
        func outcome(at offset: TimeInterval) -> YapWatchRemoteOutcome {
            router.route(envelope(.resumeAmbient(commandID: UUID()), at: offset), now: noon)
        }
        XCTAssertEqual(outcome(at: -60), .perform(.resumeAmbient))
        XCTAssertEqual(outcome(at: -61), .stale)
        XCTAssertEqual(outcome(at: 60), .perform(.resumeAmbient), "the Watch's clock is a little ahead")
        XCTAssertEqual(outcome(at: 61), .stale)
        // A mark goes by its tap, whatever the envelope says.
        let mark = YapWatchRemoteCommand.markMoment(
            commandID: UUID(), tappedAt: noon.addingTimeInterval(-300), snapToThoughtStart: false
        )
        XCTAssertEqual(router.route(envelope(mark), now: noon), .stale)
    }

    func testBothTimesOfAMarkHaveToBeCurrent() {
        var router = YapWatchRemoteRouter()
        func isStale(issued: TimeInterval, tapped: TimeInterval) -> Bool {
            let mark = YapWatchRemoteCommand.markMoment(
                commandID: UUID(), tappedAt: noon.addingTimeInterval(tapped), snapToThoughtStart: false
            )
            return router.route(envelope(mark, at: issued), now: noon) == .stale
        }
        for good in [-60.0, 0, 60] {
            XCTAssertFalse(isStale(issued: good, tapped: -good))
            for bad in [-86_400.0, -61, 61, 86_400, .infinity] {
                XCTAssertTrue(isStale(issued: bad, tapped: good), "issued \(bad), tapped \(good)")
                XCTAssertTrue(isStale(issued: good, tapped: bad), "issued \(good), tapped \(bad)")
            }
        }
    }

    func testAMarkGoesToTheStartOfTheThoughtWhenAsked() {
        var router = YapWatchRemoteRouter()
        let starts = [-200, -40, -12, 5].map { noon.addingTimeInterval($0) }
        func mark(snap: Bool, tapped: TimeInterval = 0, starts: [Date]) -> YapWatchRemoteOutcome {
            let tap = noon.addingTimeInterval(tapped)
            return router.route(
                envelope(.markMoment(commandID: UUID(), tappedAt: tap, snapToThoughtStart: snap), at: tapped),
                now: noon, thoughtStarts: starts
            )
        }
        XCTAssertEqual(mark(snap: true, starts: starts), .perform(.markMoment(
            markedAt: noon.addingTimeInterval(-12), tappedAt: noon, snappedToThoughtStart: true
        )))
        let atTheTap = YapWatchRemoteOutcome.perform(.markMoment(markedAt: noon, tappedAt: noon, snappedToThoughtStart: false))
        XCTAssertEqual(mark(snap: false, starts: starts), atTheTap)
        XCTAssertEqual(mark(snap: true, starts: [noon.addingTimeInterval(-200)]), atTheTap)
        XCTAssertEqual(mark(snap: true, tapped: 20, starts: []), atTheTap, "not in the future")
    }

    func testSnoozeIsBroughtIntoRange() {
        let expected: [(TimeInterval, TimeInterval)] = [
            (0, 900), (-5, 900), (.nan, 900), (.infinity, 900), (5, 60), (1_800, 1_800), (100_000, 14_400),
        ]
        for (asked, given) in expected {
            XCTAssertEqual(YapWatchRemoteRouter.clampedSnooze(asked), given, "\(asked)")
        }
        var router = YapWatchRemoteRouter()
        XCTAssertEqual(
            router.route(envelope(.snoozeAmbient(commandID: UUID(), durationSeconds: 1e9)), now: noon),
            .perform(.snoozeAmbient(until: noon.addingTimeInterval(14_400)))
        )
    }

    func testTheWatchNeverGetsATitleUnderPrivacyLock() throws {
        func label(_ mode: YapWatchLiveMode, locked: Bool) -> String {
            YapWatchSessionSnapshot(mode: mode, displayLabel: "Layoffs", isPrivacyLocked: locked).displayLabel
        }
        XCTAssertEqual(label(.meeting, locked: false), "Layoffs")
        XCTAssertEqual(YapWatchLiveMode.allCases.map { label($0, locked: true) }, ["Ambient", "Ambient", "Recording", "Ambient"])

        let snapshot = YapWatchSessionSnapshot(
            mode: .meeting, startedAt: noon, snoozeEndsAt: noon, markCount: -1, displayLabel: "Layoffs", isPrivacyLocked: true
        )
        XCTAssertNil(snapshot.snoozeEndsAt)
        XCTAssertEqual(snapshot.markCount, 0)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Layoffs"))
        XCTAssertEqual(try JSONDecoder().decode(YapWatchSessionSnapshot.self, from: data), snapshot)
        let forged = Data(#"{"mode":"meeting","markCount":0,"displayLabel":"Layoffs","isPrivacyLocked":true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(YapWatchSessionSnapshot.self, from: forged).displayLabel, "Recording")
    }

    // MARK: - The Whisper

    private func whisper(
        _ route: YapAudioOutputRoute, _ turns: [YapTranscriptTurn], window: TimeInterval = 300,
        locked: Bool = false, call: Bool = false, driving: Bool = false, car: Bool = false
    ) -> YapCatchUpWhisperDecision {
        YapCatchUpWhisperPolicy.decide(
            route: route, turns: turns, now: noon, window: window, isPrivacyLocked: locked, isPhoneCallActive: call,
            isDrivingActive: driving, allowsCarHandsFree: car
        )
    }

    private func spoken(_ texts: [String]) -> String? {
        let turns = texts.enumerated().map { turn($1, at: Double($0 - texts.count)) }
        guard case .speak(let text, let seconds, let duck) = whisper(.airPods, turns) else { return nil }
        XCTAssertLessThanOrEqual(YapSpokenText.wordCount(text), 28, text)
        XCTAssertEqual(YapSpokenText.sentences(in: text).count, 1, text)
        XCTAssertEqual(text.last, ".")
        XCTAssertTrue((1...15).contains(seconds))
        XCTAssertTrue(duck)
        return text
    }

    func testItWhispersOnlyIntoHeadphones() {
        let turns = [turn("We decided to ship on Friday", at: -10)]
        for route in YapAudioOutputRoute.allCases {
            let isPrivate = [.airPods, .bluetoothHeadphones, .wiredHeadphones].contains(route)
            if isPrivate {
                guard case .speak = whisper(route, turns) else { XCTFail(route.rawValue); continue }
            } else {
                XCTAssertEqual(whisper(route, turns), .refuse(.requiresPrivateHeadphones), route.rawValue)
            }
            XCTAssertEqual(whisper(route, turns, locked: true, driving: true, car: true), .refuse(.privacyLocked))
            XCTAssertEqual(whisper(route, turns, call: true, driving: true, car: true), .refuse(.activePhoneCall))
        }
        XCTAssertEqual(whisper(.carAudio, turns, driving: true), .refuse(.requiresPrivateHeadphones))
        XCTAssertEqual(whisper(.carAudio, turns, car: true), .refuse(.requiresPrivateHeadphones))
        guard case .speak = whisper(.carAudio, turns, driving: true, car: true) else { return XCTFail("car") }
        XCTAssertEqual(whisper(.builtInSpeaker, turns, driving: true, car: true), .refuse(.requiresPrivateHeadphones))
    }

    func testOnlyTheLastMinutesCount() {
        XCTAssertEqual(whisper(.airPods, []), .refuse(.nothingRecent))
        XCTAssertEqual(whisper(.airPods, [turn("We decided to ship on Friday", at: -301)], window: 9_000), .refuse(.nothingRecent))
        XCTAssertEqual(whisper(.airPods, [turn("[laughter] Um, okay.", at: -5)]), .refuse(.nothingRecent))
        guard case .speak = whisper(.airPods, [turn("We decided to ship on Friday", at: -119)], window: 1) else { return XCTFail("window") }
    }

    func testTheWhisperIsOneShortCleanSentence() {
        XCTAssertEqual(spoken(["We decided to ship on Friday."]), "Just now, we decided to ship on Friday.")
        XCTAssertEqual(
            spoken(["[00:12] Speaker 2: Um, we decided to ship, you know, on Friday. See https://example.com/a?b=1."]),
            "Just now, we decided to ship, on Friday."
        )
        XCTAssertEqual(spoken(["12:04 Maya: Lunch is at 3:30 tomorrow."]), "Just now, Lunch is tomorrow.")
        XCTAssertEqual(
            spoken(["Can you book the room?", "We'll go with the blue one."]),
            "Just now, someone asked, can you book the room, and we'll go with the blue one."
        )
        let rambling = Array(repeating: "and then the thing about the other thing was", count: 9).joined(separator: " ")
        XCTAssertNotNil(spoken([rambling]))
        XCTAssertNotNil(spoken([rambling, "Dr. Smith said version 2.5 works! Really? Yes. We should follow up on it."]))
        XCTAssertLessThanOrEqual(spoken([String(repeating: "会議", count: 400)])?.count ?? .max, 240)
    }

    func testNoLinkIsReadOutLoud() {
        for link in [
            "https://example.com/a?b=1", "http://example.museum", "HTTPS://EXAMPLE.COM/A", "www.example.photography/x", "t.me/maya",
            "example.io", "example.ai/x", "g.co", "my-site.app", "a.b.example.dev/x?y=1#z", "example.com:8080/x", "example.com?id=7",
            "example.technology", "example.xn--p1ai", "münchen.de/plan", "пример.рф", "192.168.1.1/admin", "yap://open/secret",
            "https%3A%2F%2Fexample.com%2Fsecret", "https%253A%252F%252Fexample.com", "example%2Ecom%2Fsecret", "example.com/%zz%41",
            "maya@example.com", "例え.jp/plan", "example.com:8/private", "例え.jp", "例え.jp:8/plan", "例え.テスト", "例え.co.jp/plan",
            "shop.例え.jp?id=7", "a.example.例え/x", "例え.jp/%E3%81%82", "उदाहरण.भारत/x", "مثال.إختبار", "mu\u{308}nchen.de/plan",
            "192.168.1.1:8/admin",
        ] {
            for text in ["We decided to ship \(link) on Friday.", "We decided to ship (\(link)) on Friday."] {
                XCTAssertEqual(spoken([text]), "Just now, we decided to ship on Friday.", text)
            }
            XCTAssertEqual(spoken(["We decided to ship on Friday \(link)."]), "Just now, we decided to ship on Friday.", link)
        }
        XCTAssertEqual(spoken(["会議の資料はexample.meにありますので見てください"])?.contains("example"), false)
        XCTAssertEqual(spoken(["会議の資料は例え.jp/planにあります"])?.contains("例え"), nil)
        XCTAssertEqual(spoken(["新しいバージョン2.5は速いです"])?.contains("2.5は速い"), true)
        XCTAssertEqual(spoken(["Version 2.5 is 50% faster than before."]), "Just now, Version 2.5 is 50% faster than before.")
        XCTAssertEqual(
            YapShareQuoteExtractor.quote(from: "The best one is at example.me/x because it never closes."),
            "The best one is at because it never closes."
        )
    }

    /// These take a few hundredths of a second, and minutes when a pattern tries every way to
    /// split them. The time is this thread's own, so a busy Mac does not count.
    func testALongRunOfDotsOrLettersIsCleanedQuickly() {
        func seconds() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        for part in ["a.", "例.", "例.1", "a.例.", "a.%", "a..", "x", "会"] {
            let start = seconds()
            _ = YapSpokenText.cleaned(String(repeating: part, count: 4_000))
            XCTAssertLessThan(seconds() - start, 2, part)
        }
    }

    func testNoTimestampIsReadOutLoud() {
        for time in [
            "0:12", "00:12", "00:12.5", "00:12.500", "1:02:03", "01:02:03.250", "01:02:03,250", "[00:12.500]", "[01:02:03]",
            "(00:12.500)", "00:12.500 --> 00:14.000", "at 3:30", "at 3:30pm", "at 3:30 p.m.",
        ] {
            XCTAssertEqual(
                spoken(["We decided to ship \(time) on Friday."]), "Just now, we decided to ship on Friday.", time
            )
        }
        for start in ["00:12.500 ", "[00:12.500] ", "00:12.500 - ", "00:12.500 Maya: ", "[00:12.500] Speaker 2: "] {
            XCTAssertEqual(spoken([start + "We decided to ship on Friday."]), "Just now, we decided to ship on Friday.", start)
        }
    }

    // MARK: - Driving

    func testDrivingMode() {
        func profile(
            _ context: YapDrivingContext, _ route: YapAudioOutputRoute = .airPods, locked: Bool = false, speaker: Bool = false
        ) -> YapDrivingModeProfile {
            YapDrivingModePolicy.profile(
                for: context, route: route, isPrivacyLocked: locked, allowCarSpeakerConfirmation: speaker
            )
        }
        for context in [
            YapDrivingContext(isCarPlayConnected: true), YapDrivingContext(isAutomotiveBluetooth: true),
            YapDrivingContext(manualDrivingOverride: true),
        ] {
            XCTAssertEqual(profile(context), YapDrivingModeProfile(
                isDrivingActive: true, voiceTargetScale: 1.35, dictationEndpointingMultiplier: 1.4,
                preferVoiceOverTyping: true, suppressSwipeNudges: true, spokenConfirmationAllowed: true
            ))
        }
        for context in [YapDrivingContext(), YapDrivingContext(isCarPlayConnected: true, manualDrivingOverride: false)] {
            XCTAssertEqual(profile(context), YapDrivingModeProfile(
                isDrivingActive: false, voiceTargetScale: 1, dictationEndpointingMultiplier: 1,
                preferVoiceOverTyping: false, suppressSwipeNudges: false, spokenConfirmationAllowed: false
            ))
        }
        let car = YapDrivingContext(isCarPlayConnected: true)
        XCTAssertFalse(profile(car, locked: true).spokenConfirmationAllowed)
        XCTAssertTrue(profile(car, locked: true).isDrivingActive)
        // Passengers hear the car's speakers.
        XCTAssertFalse(YapDrivingModePolicy.profile(for: car, route: .carAudio, isPrivacyLocked: false).spokenConfirmationAllowed)
        for route in YapAudioOutputRoute.allCases {
            XCTAssertEqual(profile(car, route).spokenConfirmationAllowed, route.isPrivateHeadphones, route.rawValue)
            XCTAssertEqual(
                profile(car, route, speaker: true).spokenConfirmationAllowed,
                route.isPrivateHeadphones || route == .carAudio, route.rawValue
            )
            XCTAssertFalse(profile(car, route, locked: true, speaker: true).spokenConfirmationAllowed)
            XCTAssertFalse(profile(YapDrivingContext(), route, speaker: true).spokenConfirmationAllowed)
        }
    }

    // MARK: - The Folder

    /// YapCore is linked by the keyboard, and what is shared must not end up in a log.
    func testTheFolderImportsFoundationOnlyAndLogsNothing() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/EcosystemE2", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 12)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let imports = source.split(separator: "\n").filter { $0.contains("import ") && !$0.contains("//") }
            XCTAssertEqual(imports.map(String.init), ["import Foundation"], file.lastPathComponent)
            for token in ["YapDiagnosticLog", "print", "debugPrint", "NSLog", "os_log", "Logger", "PHPhotoLibrary"] {
                XCTAssertNil(
                    source.range(of: "\\b\(token)\\b", options: .regularExpression), "\(file.lastPathComponent) mentions \(token)"
                )
            }
        }
    }
}
