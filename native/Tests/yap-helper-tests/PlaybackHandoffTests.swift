import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// Same Place: what an iPhone hands over, and what opens here for it. The iPhone's half is
/// `ios/YapCore/Tests/YapCoreTests/YapPlaybackHandoffTests.swift`.
final class PlaybackHandoffTests: XCTestCase {
    private static let id = UUID(uuidString: "8F14E45F-CEEA-467F-A0E6-3B1C2D4E5F60")!
    private static let name = "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60"

    /// What crosses between the devices, as a property list: the same text as in the iPhone's tests.
    private static let golden = #"<plist version="1.0"><dict><key>meetingID</key><string>8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60</string><key>offsetSeconds</key><real>754.25</real><key>v</key><integer>1</integer></dict></plist>"#

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-handoff-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func decode(_ info: [AnyHashable: Any]?, type: String = PlaybackHandoff.activityType) -> PlaybackHandoff? {
        PlaybackHandoff(activityType: type, userInfo: info)
    }

    private func info(_ changes: [String: Any] = [:]) -> [AnyHashable: Any] {
        PlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25).userInfo.merging(changes) { $1 }
    }

    private func repositoryFile(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path)
    }

    // MARK: Contract

    func testTheGoldenPayloadIsWrittenAndRead() throws {
        let golden = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(Self.golden.utf8), format: nil) as? [String: Any])
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 754.25)
        XCTAssertEqual(handoff.userInfo as NSDictionary, golden as NSDictionary)
        XCTAssertEqual(decode(golden), handoff)
        XCTAssertEqual(Set(handoff.userInfo.keys), ["meetingID", "offsetSeconds", "v"])
    }

    func testTheIPhoneHoldsTheSameContract() throws {
        let tests = repositoryFile("ios/YapCore/Tests/YapCoreTests/YapPlaybackHandoffTests.swift")
        // The npm package ships these tests without the iPhone app.
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tests.path), "no iPhone sources here")
        XCTAssertTrue(try String(contentsOf: tests, encoding: .utf8).contains(Self.golden))
        let codec = repositoryFile("ios/YapCore/Sources/YapCore/YapPlaybackHandoff.swift")
        XCTAssertTrue(try String(contentsOf: codec, encoding: .utf8)
            .contains("activityType = \"\(PlaybackHandoff.activityType)\""))
        XCTAssertEqual(PlaybackHandoff.maxOffsetSeconds, 86_400)
        XCTAssertTrue(try String(contentsOf: codec, encoding: .utf8).contains("maxOffsetSeconds: Double = 86_400"))
    }

    func testTheAppBundleDeclaresTheActivity() throws {
        let script = try String(contentsOf: repositoryFile("scripts/build-native.mjs"), encoding: .utf8)
        XCTAssertTrue(script.contains(
            "<key>NSUserActivityTypes</key><array><string>\(PlaybackHandoff.activityType)</string></array>"))
        XCTAssertEqual(Updater.officialTeamID, "R9QFK9NM3Y")
    }

    func testARoundTripThroughAPropertyListKeepsThePlace() throws {
        for offset in [0, 0.05, 61.5, 3599.999, 86_400] {
            let sent = PlaybackHandoff(meetingID: UUID(), offsetSeconds: offset)
            let data = try PropertyListSerialization.data(fromPropertyList: sent.userInfo, format: .binary, options: 0)
            let received = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            XCTAssertEqual(decode(received), sent)
        }
    }

    func testAnythingMalformedIsRefused() {
        XCTAssertNotNil(decode(info()))
        XCTAssertNil(decode(info(), type: "com.yap-dictate.activity.other"))
        XCTAssertNil(decode(nil))
        XCTAssertNil(decode([:]))
        for id in ["", "not-a-uuid", "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f6", "../8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60",
                   "8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60/..", "iphone-8f14e45f-ceea-467f-a0e6-3b1c2d4e5f60"] {
            XCTAssertNil(decode(info(["meetingID": id])), id)
        }
        XCTAssertNil(decode(info(["meetingID": 7])))
        for offset in [-0.001, -.infinity, .infinity, .nan] as [Double] {
            XCTAssertNil(decode(info(["offsetSeconds": offset])), "\(offset)")
        }
        XCTAssertNil(decode(info(["offsetSeconds": "12"])))
        XCTAssertNil(decode(info(["offsetSeconds": true])))
        for version in [0, 2, "1", true] as [Any] {
            XCTAssertNil(decode(info(["v": version])), "\(version)")
        }
        for key in ["meetingID", "offsetSeconds", "v"] {
            var missing = info()
            missing[key] = nil
            XCTAssertNil(decode(missing), key)
        }
    }

    /// A payload is the three keys and nothing beside them, however well-formed those are.
    func testAPayloadThatCarriesAnythingMoreIsRefused() {
        let extras: [String: Any] = [
            "title": "Board meeting", "transcript": String(repeating: "a", count: 1 << 20),
            "speakers": ["Ana", "Bo"], "summary": "", "V": 1, "": 0,
        ]
        for (key, value) in extras {
            XCTAssertNil(decode(info([key: value])), key)
        }
        XCTAssertNil(decode(info(extras)))
        // One in place of another is no better than one more.
        var swapped = info(["title": "Board meeting"])
        swapped["v"] = nil
        XCTAssertNil(decode(swapped))
        var numbered = info()
        numbered[7] = "seven"
        XCTAssertNil(decode(numbered))
    }

    func testAnOversizedIdIsRefused() {
        let id = Self.id.uuidString.lowercased()
        for oversized in [id + id, id + String(repeating: "0", count: 1 << 20), id + " ", " " + id, id + "\0",
                          String(repeating: "a", count: 1 << 20)] {
            XCTAssertNil(decode(info(["meetingID": oversized])), "\(oversized.utf8.count) bytes")
        }
    }

    func testAnOffsetPastTheLongestMeetingIsRefused() {
        XCTAssertEqual(decode(info(["offsetSeconds": 86_400.0]))?.offsetSeconds, 86_400)
        for offset in [86_400.001, 1e9, 1e100, .greatestFiniteMagnitude] as [Double] {
            XCTAssertNil(decode(info(["offsetSeconds": offset])), "\(offset)")
            // It is never sent either.
            XCTAssertEqual(PlaybackHandoff(meetingID: Self.id, offsetSeconds: offset).offsetSeconds, 86_400)
        }
    }

    // MARK: Where it leads

    private func session(duration: Double = 600, ambient: Bool = false, encrypted: Bool = false) -> PlaybackHandoff.Session {
        PlaybackHandoff.Session(id: Self.name, durationSeconds: duration, isAmbient: ambient, isEncrypted: encrypted)
    }

    func testThePlaceIsHeldToTheMeetingsLength() {
        let late = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 1e300)
        XCTAssertEqual(late.destination(for: session(), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 600))
        XCTAssertEqual(
            late.destination(for: session(duration: .nan), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 0))
        let inside = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 93.5)
        XCTAssertEqual(inside.destination(for: session(), ambientVaultLocked: false), .meeting(id: Self.name, seconds: 93.5))
        XCTAssertEqual(
            inside.destination(for: session(ambient: true), ambientVaultLocked: false),
            .ambient(id: Self.name, seconds: 93.5))
    }

    func testTheVaultKeepsAmbientMomentsAndOnlyThose() {
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 5)
        XCTAssertEqual(handoff.destination(for: session(ambient: true), ambientVaultLocked: true), .lockedAmbient)
        XCTAssertEqual(
            handoff.destination(for: session(ambient: true, encrypted: true), ambientVaultLocked: false), .lockedAmbient)
        XCTAssertEqual(handoff.destination(for: session(), ambientVaultLocked: true), .meeting(id: Self.name, seconds: 5))
        XCTAssertEqual(handoff.destination(for: nil, ambientVaultLocked: true), .unavailable)
    }

    func testASessionIsFoundOnDisk() throws {
        let handoff = PlaybackHandoff(meetingID: Self.id, offsetSeconds: 5)
        XCTAssertNil(handoff.findSession(root: root))

        let directory = root.appendingPathComponent(Self.name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertNil(handoff.findSession(root: root), "nothing saved in it yet")

        try MeetingStore.saveSummary(record(Self.name), in: directory)
        XCTAssertEqual(handoff.findSession(root: root), session(duration: 2580))

        // Sealed by the vault: known by its envelope, whatever the summary beside it says.
        try Data("{}".utf8).write(to: AmbientVault.envelopeURL(in: directory))
        let sealed = try XCTUnwrap(handoff.findSession(root: root))
        XCTAssertTrue(sealed.isEncrypted)
        XCTAssertEqual(handoff.destination(for: sealed, ambientVaultLocked: false), .lockedAmbient)
    }

    // MARK: Opening it

    private func record(_ id: String) -> MeetingSessionRecord {
        MeetingSessionRecord(
            id: id, title: "t", createdAt: "2026-12-09T12:00:00Z", endedAt: "2026-12-09T12:43:00Z",
            status: .completed, captureMode: .singleMic, languageMode: .auto, durationSeconds: 2580,
            speakerCount: 2, wordCount: 100, asrEngine: "", diarizerEngine: "", previewText: "",
            directoryPath: "/nonexistent/\(id)")
    }

    private func document(_ id: String) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id, title: "t", createdAt: "", captureMode: .singleMic, speakers: [], segments: [])
    }

    @MainActor
    private func store() -> AppStore {
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(
            sessions: [record("handoff-test")], cues: [], loops: [], snapshot: AmbientRecordingController.Snapshot())
        return store
    }

    @MainActor
    func testTheMeetingOpensAtThePlaceWithoutPlaying() {
        let store = store()
        store.selectedTab = .settings
        store.openHandoff(.meeting(id: "handoff-test", seconds: 93.5))
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertEqual(store.selectedMeetingId, "handoff-test")
        XCTAssertEqual(store.pendingMeetingJump?.timestampSeconds, 93.5)
        XCTAssertEqual(store.pendingMeetingJump?.autoplay, false)
    }

    @MainActor
    func testAMeetingAlreadyOpenIsMovedAndStillWaitsForItsAudio() {
        let store = store()
        store.selectedMeetingId = "handoff-test"
        store.applyEarlyFinalizedTranscript(document("handoff-test"))
        store.openHandoff(.meeting(id: "handoff-test", seconds: 93.5))
        XCTAssertEqual(store.meetingMomentJump?.timestampSeconds, 93.5)
        XCTAssertEqual(store.meetingMomentJump?.autoplay, false)
        XCTAssertEqual(store.pendingMeetingJump, store.meetingMomentJump)

        // Every other jump plays, as before, and leaves nothing pending.
        store.prepareMeetingJump(id: "handoff-test", at: 12)
        XCTAssertEqual(store.meetingMomentJump?.autoplay, true)
        XCTAssertNil(store.pendingMeetingJump)
    }

    @MainActor
    func testTheVeryStartMovesNothing() {
        let store = store()
        store.openHandoff(.meeting(id: "handoff-test", seconds: 0))
        XCTAssertEqual(store.selectedMeetingId, "handoff-test")
        XCTAssertNil(store.pendingMeetingJump)
        XCTAssertNil(store.meetingMomentJump)
    }

    // MARK: Never playing

    /// A meeting folder with `seconds` of silence in it, so nothing is heard while the tests run.
    private func silentMeeting(_ id: String, seconds: Int = 30) throws -> URL {
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try AmbientVoiceSamples.encodePCM16WAV(samples: [Float](repeating: 0, count: 16_000 * seconds), sampleRate: 16_000)
            .write(to: directory.appendingPathComponent("audio.wav"))
        return directory
    }

    @MainActor
    private func wait(_ seconds: Double = 20, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return done()
    }

    @MainActor
    private func playingPlayer(_ id: String) throws -> MeetingAudioPlayer {
        let player = MeetingAudioPlayer()
        player.load(sessionId: id, directory: try silentMeeting(id), fallbackDuration: 30)
        XCTAssertTrue(wait { player.isAvailable })
        player.play(from: 2)
        try XCTSkipUnless(player.isPlaying, "no audio output on this Mac")
        return player
    }

    @MainActor
    func testAMeetingThatIsPlayingIsPausedAtThePlace() throws {
        let player = try playingPlayer("playing")
        player.go(to: 12.5, autoplay: false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, 12.5, accuracy: 0.001)
        _ = wait(0.3) { false }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentTime, 12.5, accuracy: 0.001, "the audio itself stands still")

        // Every other jump plays, as before.
        player.go(to: 20, autoplay: true)
        XCTAssertTrue(player.isPlaying)
        player.stop()
    }

    /// Whatever it leads to, even the very start of a meeting or nothing at all.
    @MainActor
    func testEveryHandoffPausesWhatIsPlaying() throws {
        let player = try playingPlayer("playing")
        let store = store()
        for destination in [
            .meeting(id: "handoff-test", seconds: 0), .meeting(id: "handoff-test", seconds: 9),
            .ambient(id: "handoff-test", seconds: 0), .ambient(id: "handoff-test", seconds: 9),
            .lockedAmbient, .unavailable,
        ] as [PlaybackHandoff.Destination] {
            player.play(from: 3)
            XCTAssertTrue(player.isPlaying)
            store.openHandoff(destination)
            XCTAssertFalse(player.isPlaying, "\(destination)")
        }
        player.stop()
    }

    /// The same without audio hardware, and for a clip: it is let go of, not left to resume.
    @MainActor
    func testAClipThatIsPlayingIsPaused() {
        let player = MeetingAudioPlayer()
        player.applyPreviewState(sessionId: "a", duration: 60, currentTime: 0, micBins: [], sysBins: [])
        player.beginBoundedClipForTesting(clipId: "c", range: 5...9)
        XCTAssertTrue(player.isPlaying)
        store().openHandoff(.unavailable)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.activeClipId)
    }

    @MainActor
    func testAJumpStillWaitingToPlayIsDropped() {
        let store = store()
        store.prepareMeetingJump(id: "handoff-test", at: 40)
        XCTAssertEqual(store.pendingMeetingJump?.autoplay, true)
        store.openHandoff(.meeting(id: "handoff-test", seconds: 0))
        XCTAssertNil(store.pendingMeetingJump)

        store.openAmbientMoment(id: "handoff-test", at: 40, focused: true)
        XCTAssertEqual(store.pendingAmbientJump?.autoplay, true)
        store.openHandoff(.lockedAmbient)
        XCTAssertNil(store.pendingAmbientJump)
        store.openHandoff(.ambient(id: "handoff-test", seconds: 93.5))
        XCTAssertEqual(store.selectedTab, .ambient)
        XCTAssertEqual(store.pendingAmbientJump?.timestampSeconds, 93.5)
        XCTAssertEqual(store.pendingAmbientJump?.openFocusedView, true)
        XCTAssertEqual(store.pendingAmbientJump?.autoplay, false)
    }

    /// The Ambient reader itself, with real (silent) audio to load.
    @MainActor
    private func openReader(
        player: MeetingAudioPlayer, directory: URL, autoplay: Bool, at seconds: Double
    ) throws -> NSWindow {
        try openReader(
            player: player, directory: directory,
            focus: AmbientConversationFocus(sessionId: "amb", timestampSeconds: seconds, autoplay: autoplay))
    }

    @MainActor
    private func openReader(
        player: MeetingAudioPlayer, directory: URL, focus: AmbientConversationFocus
    ) throws -> NSWindow {
        var session = record("amb")
        session.directoryPath = directory.path
        session.isAmbient = true
        session.durationSeconds = 30
        var doc = MeetingTranscriptDocument(
            id: "amb", title: "t", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Ana")],
            segments: [
                MeetingSegment(id: "s1", speakerId: "S1", start: 1, end: 6, text: "One"),
                MeetingSegment(id: "s2", speakerId: "S1", start: 8, end: 20, text: "Two"),
            ], soundEvents: [], isAmbient: true)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        let store = AppStore(config: Config(), state: DaemonState())
        let view = AmbientConversationView(
            moment: try XCTUnwrap(AmbientTimelineStore.moments(from: [session]).first), doc: doc, isMissing: false,
            revision: 1, quotes: [], cues: [], allCues: [], profiles: [], store: store, player: player,
            playhead: player.clock,
            focus: focus, previewPlayback: nil, unlockedSession: nil, onBack: {}, onForget: {})
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 760, height: 560), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: 760, height: 560))
        window.orderBack(nil)
        return window
    }

    @MainActor
    func testAnAmbientMomentOpensAtTheVerySecondPaused() throws {
        let directory = try silentMeeting("amb")
        let player = MeetingAudioPlayer()
        // 13.5 is inside a turn that starts at 8. The audio is loaded first, and is there already
        // the second time.
        for seconds in [13.5, 4.25] {
            let window = try openReader(player: player, directory: directory, autoplay: false, at: seconds)
            var played = false
            XCTAssertTrue(wait {
                played = played || player.isPlaying
                return player.isAvailable && abs(player.currentTime - seconds) < 0.001
            }, "at \(player.currentTime)")
            _ = wait(0.3) { played = played || player.isPlaying; return false }
            XCTAssertFalse(played)
            XCTAssertEqual(player.currentTime, seconds, accuracy: 0.001)
            window.close()
        }

        // Opened from inside Yap it plays from the start of the turn, as before.
        let window = try openReader(player: player, directory: directory, autoplay: true, at: 13.5)
        let started = wait(5) { player.isPlaying }
        window.close()
        defer { player.stop() }
        try XCTSkipUnless(started, "no audio output on this Mac")
        XCTAssertEqual(player.currentTime, 8, accuracy: 3)
    }

    // MARK: Asked for before the handoff, ready after it

    private func ambientDocument(_ id: String) -> MeetingTranscriptDocument {
        var doc = MeetingTranscriptDocument(
            id: id, title: "t", createdAt: "2026-12-09T12:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Ana")],
            segments: [
                MeetingSegment(id: "s1", speakerId: "S1", start: 1, end: 6, text: "The first thing Ana said here"),
                MeetingSegment(id: "s2", speakerId: "S1", start: 8, end: 20, text: "The second thing Ana said here"),
            ], soundEvents: [], isAmbient: true)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        return doc
    }

    @MainActor
    private func show(_ view: some View, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .topLeading))
        window.orderBack(nil)
        return window
    }

    @MainActor
    private func click(_ window: NSWindow, x: CGFloat, fromTop y: CGFloat) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: window.frame.height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            else { return XCTFail("no event") }
            window.sendEvent(event)
        }
    }

    /// "Hear this voice" in a moment that is still being recorded: the clip is cut from the spool
    /// off the main thread. The handoff arrives before it is ready.
    @MainActor
    func testAVoiceClipStillBeingCutDoesNotPlayAfterAHandoff() throws {
        let directory = root.appendingPathComponent("live", isDirectory: true)
        let mic = directory.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: mic, withIntermediateDirectories: true)
        try AmbientVoiceSamples.encodePCM16WAV(samples: [Float](repeating: 0, count: 16_000 * 30), sampleRate: 16_000)
            .write(to: mic.appendingPathComponent("chunk_0000.wav"))
        // Being recorded: no playback file is made from the spool.
        let lock = MeetingStore.acquireSessionLock(in: directory)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { MeetingStore.releaseSessionLock(fd: lock, in: directory) }

        var started = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .yapVoiceSampleWillPlay, object: nil, queue: nil) { _ in started += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        func popover() -> NSWindow {
            let window = show(
                AmbientSpeakerRenamePopover(
                    speaker: AmbientSpeakerInfo(
                        id: "S1", name: "Speaker 1", isUnnamed: true, isYou: false, seconds: 17, index: 0,
                        hasEmbedding: false),
                    directory: directory, profiles: [], voiceprintOverride: false, onCommit: { _, _, _ in },
                    onCancel: {}, unlockedDoc: ambientDocument("live")),
                width: 294, height: 420)
            _ = wait(1.5) { false }
            return window
        }

        // Where the first clip's row is: the first place down the popover that plays one.
        let first = popover()
        var row: CGFloat?
        for y in stride(from: CGFloat(30), to: 130, by: 8) where row == nil {
            click(first, x: 120, fromTop: y)
            if wait(1, until: { started > 0 }) { row = y }
        }
        first.close()
        let y = try XCTUnwrap(row, "no clip played without a handoff")

        // Cutting it ends on the main thread, which this test holds until the handoff is over.
        let second = popover()
        started = 0
        click(second, x: 120, fromTop: y)
        store().openHandoff(.unavailable)
        XCTAssertFalse(wait(2) { started > 0 }, "the clip played over the handoff")

        // Asked for again, it plays.
        click(second, x: 120, fromTop: y)
        XCTAssertTrue(wait { started > 0 })
        second.close()
    }

    /// The ticket behind it: only the clip asked for last plays, and only while its popover is open.
    @MainActor
    func testAClipTicketIsVoidOnceThePlayerIsStopped() {
        let clips = AmbientClipPlayer()
        let ticket = clips.takeTicket()
        XCTAssertTrue(clips.honours(ticket))
        store().openHandoff(.unavailable)
        XCTAssertFalse(clips.honours(ticket))

        let closed = clips.takeTicket()
        clips.reset()
        XCTAssertFalse(clips.honours(closed))

        let earlier = clips.takeTicket(), later = clips.takeTicket()
        XCTAssertFalse(clips.honours(earlier))
        XCTAssertTrue(clips.honours(later))
    }

    /// Opens a sealed moment to play from 13.5 s, and holds its Touch ID prompt open for `during`.
    @MainActor
    private func unlockSealedMoment(during: (AppStore) -> Void) throws -> (AmbientPlayback, NSWindow) {
        let id = "sealed-\(UUID().uuidString)"
        let directory = try silentMeeting(id)
        let doc = ambientDocument(id)
        let asked = DispatchSemaphore(value: 0), answered = DispatchSemaphore(value: 0)
        let backend = SoftwareVaultBackend(onAuthorize: { _, _ in
            asked.signal()
            answered.wait()
        })
        try AmbientVault.sealSession(in: directory, doc: doc, backend: backend)
        var session = record(id)
        session.directoryPath = directory.path
        session.isAmbient = true
        session.isEncrypted = true
        session.durationSeconds = 30

        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewAmbient(sessions: [session], cues: [], loops: [], snapshot: .init())
        store.openAmbientMoment(id: id, at: 13.5, focused: true)
        let playback = AmbientPlayback()
        let window = show(
            AmbientTimelineView(store: store, playback: playback, vaultBackend: backend), width: 760, height: 560)
        var prompted = false
        XCTAssertTrue(wait {
            prompted = prompted || asked.wait(timeout: .now()) == .success
            return prompted
        }, "never asked to unlock")
        during(store)
        answered.signal()
        return (playback, window)
    }

    @MainActor
    func testAMomentUnlockedAfterAHandoffDoesNotPlay() throws {
        // Without a handoff it opens and plays, so what follows is not silent for another reason.
        let (heard, first) = try unlockSealedMoment { _ in }
        let played = wait { heard.player.isPlaying }
        let loaded = heard.player.isAvailable
        first.close()
        heard.player.stop()
        XCTAssertTrue(loaded, "the unlocked moment never loaded its audio")
        try XCTSkipUnless(played, "no audio output on this Mac")

        for destination in [.unavailable, .lockedAmbient] as [PlaybackHandoff.Destination] {
            let (playback, window) = try unlockSealedMoment { $0.openHandoff(destination) }
            XCTAssertFalse(wait(3) { playback.player.isPlaying }, "\(destination)")
            XCTAssertNil(playback.player.sessionId, "it stays locked, and nothing of it is loaded")
            window.close()
            playback.player.stop()
        }
    }

    /// A reader that opens only after the handoff was never there to hear of it.
    @MainActor
    func testAReaderAskedForBeforeAHandoffOpensPaused() throws {
        let directory = try silentMeeting("amb")
        let player = MeetingAudioPlayer()
        let focus = AmbientConversationFocus(sessionId: "amb", timestampSeconds: 13.5)
        XCTAssertTrue(focus.plays)
        store().openHandoff(.unavailable)
        XCTAssertFalse(focus.plays)
        let window = try openReader(player: player, directory: directory, focus: focus)
        var played = false
        XCTAssertTrue(wait {
            played = played || player.isPlaying
            return player.isAvailable && abs(player.currentTime - 13.5) < 0.001
        }, "at \(player.currentTime)")
        _ = wait(0.3) { played = played || player.isPlaying; return false }
        XCTAssertFalse(played)
        window.close()
        XCTAssertTrue(AmbientConversationFocus(sessionId: "amb", timestampSeconds: 1).plays, "asked for since")
    }
}
