import CoreGraphics
import Foundation
import XCTest

@testable import yap_helper

final class MeetingMomentsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-moments-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Model & storage

    func testMomentCodableRoundTripAndDisplayPriority() throws {
        let moment = MeetingMoment(
            id: "a", timestampSeconds: 862, userNote: nil, autoDraft: "Live draft line",
            finalSummary: "Final summary line", sourceQuote: "Raj: something", speakerNames: ["Raj"],
            segmentId: "seg-1", createdAt: "2026-12-07T10:00:00Z")
        XCTAssertEqual(moment.windowStart, 837)
        XCTAssertEqual(moment.windowEnd, 872)
        XCTAssertEqual(moment.clockLabel, "14:22")
        XCTAssertTrue(moment.isBookmarkOnly)
        XCTAssertEqual(moment.displayNote, "Final summary line")

        let data = try JSONEncoder().encode(moment)
        XCTAssertEqual(try JSONDecoder().decode(MeetingMoment.self, from: data), moment)

        var noted = moment
        noted.userNote = "  Check billing impact  "
        XCTAssertFalse(noted.isBookmarkOnly)
        XCTAssertEqual(noted.displayNote, "Check billing impact")

        var blankNote = moment
        blankNote.userNote = "   \n"
        XCTAssertTrue(blankNote.isBookmarkOnly)

        let bare = MeetingMoment(timestampSeconds: 5)
        XCTAssertEqual(bare.windowStart, 0, "window never goes below zero")
        XCTAssertEqual(bare.displayNote, MeetingMoment.fallbackNote)
        XCTAssertEqual(MeetingMoment(timestampSeconds: 5, autoDraft: "Draft").displayNote, "Draft")
        XCTAssertEqual(MeetingMoment(timestampSeconds: 5, sourceQuote: "Quote\nline").displayNote, "Quote line")

        // Older/hand-edited files with only a timestamp still decode.
        let minimal = try JSONDecoder().decode(MeetingMoment.self, from: Data(#"{"timestampSeconds": 30}"#.utf8))
        XCTAssertEqual(minimal.windowStart, 5)
        XCTAssertEqual(minimal.windowEnd, 40)
        XCTAssertEqual(minimal.speakerNames, [])
    }

    func testMomentsPersistAtomicallyWithOwnerOnlyPermissions() throws {
        XCTAssertEqual(MeetingStore.loadMoments(in: tempDir), [])
        let moments = [
            MeetingMoment(id: "b", timestampSeconds: 90, userNote: "Second"),
            MeetingMoment(id: "a", timestampSeconds: 10),
        ]
        MeetingStore.saveMoments(moments, in: tempDir)
        let url = MeetingStore.momentsURL(for: tempDir)
        XCTAssertEqual(url.lastPathComponent, "moments.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let loaded = MeetingStore.loadMoments(in: tempDir)
        XCTAssertEqual(loaded.map(\.id), ["a", "b"], "sorted by time")
        XCTAssertEqual(loaded[1].userNote, "Second")

        // No temp files left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])

        MeetingStore.saveMoments([], in: tempDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRapidBookmarkTapsMergeInsteadOfDuplicating() {
        var moments: [MeetingMoment] = []
        let first = MeetingStore.mergeOrAppendMoment(timestamp: 100, userNote: nil, into: &moments)
        XCTAssertFalse(first.merged)
        XCTAssertEqual(moments.count, 1)
        XCTAssertEqual(moments[0].windowStart, 75)
        XCTAssertEqual(moments[0].windowEnd, 110)

        // Within 15 s: extends the window.
        let second = MeetingStore.mergeOrAppendMoment(timestamp: 112, userNote: nil, into: &moments)
        XCTAssertTrue(second.merged)
        XCTAssertEqual(moments.count, 1)
        XCTAssertEqual(moments[0].timestampSeconds, 100)
        XCTAssertEqual(moments[0].windowEnd, 122)

        // Measured from the last tap, so a chain of taps keeps extending.
        XCTAssertTrue(MeetingStore.mergeOrAppendMoment(timestamp: 125, userNote: nil, into: &moments).merged)
        XCTAssertEqual(moments[0].windowEnd, 135)

        // More than 15 s after the last tap: a new moment.
        let far = MeetingStore.mergeOrAppendMoment(timestamp: 141, userNote: nil, into: &moments)
        XCTAssertFalse(far.merged)
        XCTAssertEqual(moments.count, 2)

        // A note always creates its own moment, even right after a bookmark.
        let noted = MeetingStore.mergeOrAppendMoment(timestamp: 143, userNote: "check billing", into: &moments)
        XCTAssertFalse(noted.merged)
        XCTAssertEqual(moments.count, 3)
        XCTAssertEqual(noted.moment.userNote, "check billing")

        // A whitespace-only note counts as a pure bookmark and merges.
        XCTAssertTrue(MeetingStore.mergeOrAppendMoment(timestamp: 150, userNote: "  ", into: &moments).merged)
        XCTAssertEqual(moments.count, 3)
    }

    func testExtractContextWindowSlicesAroundTimestamp() {
        let segments: [MeetingStore.MomentContextSegment] = [
            (id: "s0", start: 0, end: 20, speaker: "Raj", text: "Way before the window."),
            (id: "s1", start: 70, end: 80, speaker: "Priya", text: "We should ship Nearby behind a setting."),
            (id: "s2", start: 82, end: 98, speaker: "Raj (live)", text: "Agreed, and check the billing impact."),
            (id: "s3", start: 104, end: 109, speaker: "Priya", text: "I'll write it up."),
            (id: "s4", start: 120, end: 130, speaker: "Sam", text: "Way after the window."),
        ]
        let ctx = MeetingStore.extractContextWindow(timestamp: 95, from: segments)
        XCTAssertEqual(ctx.segmentId, "s2", "segment containing the timestamp wins")
        XCTAssertEqual(ctx.speakers, ["Priya", "Raj"], "speakers in order, (live) suffix dropped, deduped")
        XCTAssertTrue(ctx.quote.contains("Priya: We should ship Nearby"))
        XCTAssertTrue(ctx.quote.contains("Raj: Agreed"))
        XCTAssertTrue(ctx.quote.contains("I'll write it up"))
        XCTAssertFalse(ctx.quote.contains("Way before"))
        XCTAssertFalse(ctx.quote.contains("Way after"))

        // Between segments: the closest one is chosen.
        XCTAssertEqual(MeetingStore.extractContextWindow(timestamp: 101, from: segments).segmentId, "s2")
        XCTAssertEqual(MeetingStore.extractContextWindow(timestamp: 103.5, from: segments).segmentId, "s3")

        // Nothing in range.
        let empty = MeetingStore.extractContextWindow(timestamp: 300, from: segments)
        XCTAssertEqual(empty.quote, "")
        XCTAssertNil(empty.segmentId)

        // Long context stays bounded and keeps the segment nearest the timestamp.
        let long: [MeetingStore.MomentContextSegment] = (0..<12).map { i in
            (id: "l\(i)", start: Double(i * 3), end: Double(i * 3 + 3), speaker: "S\(i)",
             text: String(repeating: "word\(i) ", count: 12))
        }
        let bounded = MeetingStore.extractContextWindow(timestamp: 19.5, from: long, maxChars: 200)
        XCTAssertLessThanOrEqual(bounded.quote.count, 200)
        XCTAssertTrue(bounded.quote.contains("word6"))
        XCTAssertEqual(bounded.segmentId, "l6")
    }

    // MARK: - notes.md sync

    func testSyncPreservesFreeformNotesAndOrdersStampedLines() {
        let existing = "Agenda for today\n\n- [05:00] Kickoff\nRandom thought\n"
        let moments = [
            MeetingMoment(id: "a", timestampSeconds: 2, autoDraft: "Intro chatter"),
            MeetingMoment(id: "b", timestampSeconds: 400, userNote: "Check billing impact"),
        ]
        let synced = MeetingStore.syncMomentsToNotesMarkdown(moments: moments, existingNotes: existing)
        XCTAssertEqual(
            synced,
            "Agenda for today\n\n- [00:02] Intro chatter\n- [05:00] Kickoff\n- [06:40] Check billing impact\nRandom thought\n")
        // Idempotent.
        XCTAssertEqual(MeetingStore.syncMomentsToNotesMarkdown(moments: moments, existingNotes: synced), synced)

        // Plain prose with no stamps gets a blank line before the first bullet.
        XCTAssertEqual(
            MeetingStore.syncMomentsToNotesMarkdown(moments: [moments[1]], existingNotes: "Just prose"),
            "Just prose\n\n- [06:40] Check billing impact")
        XCTAssertEqual(
            MeetingStore.syncMomentsToNotesMarkdown(moments: [moments[1]], existingNotes: ""),
            "- [06:40] Check billing impact\n")
    }

    func testFinalUpgradeRefreshesBookmarkLinesButNeverUserText() async {
        var bookmark = MeetingMoment(id: "a", timestampSeconds: 862)
        var noted = MeetingMoment(id: "b", timestampSeconds: 900, userNote: "My own thought")
        var notes = MeetingStore.syncMomentsToNotesMarkdown(moments: [bookmark, noted], existingNotes: "Intro\n")
        XCTAssertEqual(notes, "Intro\n\n- [14:22] Bookmarked moment\n- [15:00] My own thought\n")

        // Stage 1 live draft replaces the placeholder.
        bookmark.autoDraft = "Raj: we should ship it"
        notes = MeetingStore.syncMomentsToNotesMarkdown(moments: [bookmark, noted], existingNotes: notes, insertingIds: [])
        XCTAssertTrue(notes.contains("- [14:22] Raj: we should ship it\n"))

        // Stage 2 upgrade from the diarized transcript.
        let doc = MeetingTranscriptDocument(
            id: "m", title: "T", createdAt: "2026-12-07T10:00:00Z", status: .completed,
            captureMode: .dualChannel, languageMode: .auto,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Priya")],
            segments: [
                MeetingSegment(id: "seg-a", speakerId: "S1", speakerLabel: "S1", start: 850, end: 866, text: "Let's ship Nearby behind an opt-in setting."),
                MeetingSegment(id: "seg-b", speakerId: "S1", speakerLabel: "S1", start: 895, end: 905, text: "Billing might change seat limits."),
            ],
            metrics: MeetingQualityMetadata())
        let upgraded = await MeetingMomentSummarizer.upgradeFromFinalTranscript([bookmark, noted], doc: doc) { _ in
            "Ship Nearby behind an opt-in setting"
        }
        bookmark = upgraded[0]
        noted = upgraded[1]
        XCTAssertEqual(bookmark.finalSummary, "Ship Nearby behind an opt-in setting")
        XCTAssertEqual(bookmark.segmentId, "seg-a")
        XCTAssertEqual(bookmark.speakerNames, ["Priya"])
        XCTAssertEqual(noted.userNote, "My own thought", "userNote is never overwritten")
        XCTAssertNil(noted.finalSummary, "annotated moments keep the user's words")
        XCTAssertEqual(noted.segmentId, "seg-b")

        notes = MeetingStore.syncMomentsToNotesMarkdown(moments: [bookmark, noted], existingNotes: notes, insertingIds: [])
        XCTAssertEqual(notes, "Intro\n\n- [14:22] Ship Nearby behind an opt-in setting\n- [15:00] My own thought\n")

        // A line the user rewrote is left alone on later upgrades.
        let edited = notes.replacingOccurrences(of: "Ship Nearby behind an opt-in setting", with: "Nearby: opt-in only!")
        bookmark.finalSummary = "Something else entirely"
        let resynced = MeetingStore.syncMomentsToNotesMarkdown(moments: [bookmark, noted], existingNotes: edited, insertingIds: [])
        XCTAssertTrue(resynced.contains("- [14:22] Nearby: opt-in only!"))
        XCTAssertFalse(resynced.contains("Something else entirely"))

        // A deleted line is not resurrected by an update-only sync.
        let deleted = "Intro\n\n- [15:00] My own thought\n"
        XCTAssertEqual(
            MeetingStore.syncMomentsToNotesMarkdown(moments: [bookmark, noted], existingNotes: deleted, insertingIds: []),
            deleted)

        // Fallback without LLM: the speaker-attributed quote.
        let fallback = await MeetingMomentSummarizer.upgradeFromFinalTranscript(
            [MeetingMoment(id: "c", timestampSeconds: 860)], doc: doc) { _ in nil }
        XCTAssertEqual(fallback[0].finalSummary, "Priya: Let's ship Nearby behind an opt-in setting.")
    }

    func testComposerNoteReplacesPlaceholderLine() {
        var moment = MeetingMoment(id: "a", timestampSeconds: 61)
        let notes = MeetingStore.syncMomentsToNotesMarkdown(moments: [moment], existingNotes: "")
        XCTAssertEqual(notes, "- [01:01] Bookmarked moment\n")
        moment.userNote = "Follow up with legal"
        XCTAssertEqual(
            MeetingStore.syncMomentsToNotesMarkdown(moments: [moment], existingNotes: notes, insertingIds: [moment.id]),
            "- [01:01] Follow up with legal\n")
    }

    func testTimestampLinesAndReviewMoments() {
        XCTAssertEqual(MeetingStore.appendingTimestampLine(clock: "14:22", to: ""), "- [14:22] ")
        XCTAssertEqual(MeetingStore.appendingTimestampLine(clock: "14:22", to: "Intro"), "Intro\n- [14:22] ")
        XCTAssertEqual(
            MeetingStore.appendingTimestampLine(clock: "14:30", to: "Intro\n- [14:22] "), "Intro\n- [14:30] ",
            "an empty stamp is reused")
        XCTAssertEqual(MeetingStore.parseClock("1:02:03"), 3723)
        XCTAssertNil(MeetingStore.parseClock("12:3a"))
        XCTAssertNil(MeetingStore.parseMomentLine("- [see] link"))

        let moments = [MeetingMoment(id: "a", timestampSeconds: 862, autoDraft: "Draft")]
        let notes = "- [14:22] Draft\n- [02:00] Typed by hand\n- [03:00] \nprose"
        let review = MeetingStore.reviewMoments(moments: moments, notes: notes)
        XCTAssertEqual(review.map(\.clockLabel), ["02:00", "14:22"])
        XCTAssertEqual(review[0].userNote, "Typed by hand")
        XCTAssertEqual(review[1].id, "a")
    }

    func testSummarizerSanitizesModelOutput() {
        XCTAssertEqual(MeetingMomentSummarizer.sanitize("- \"Ship Nearby behind opt-in\"\nextra"), "Ship Nearby behind opt-in")
        XCTAssertEqual(MeetingMomentSummarizer.sanitize("Summary: Raj owns the billing check"), "Raj owns the billing check")
        XCTAssertNil(MeetingMomentSummarizer.sanitize("   "))
        XCTAssertNil(MeetingMomentSummarizer.sanitize("Ok"))
    }

    // MARK: - Hotkeys

    private let cmd = CGEventFlags.maskCommand.rawValue
    private let rightCommand: UInt64 = 0x10

    @discardableResult
    private func flagsChanged(_ monitor: HotkeyMonitor, _ flags: UInt64, keyCode: CGKeyCode = 54) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
        event.type = .flagsChanged
        event.flags = CGEventFlags(rawValue: flags)
        return monitor.handle(type: .flagsChanged, event: event)
    }

    @discardableResult
    private func key(_ monitor: HotkeyMonitor, _ code: CGKeyCode, down: Bool, flags: UInt64) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = CGEventFlags(rawValue: flags)
        return monitor.handle(type: down ? .keyDown : .keyUp, event: event)
    }

    func testBookmarkAndNoteShareRightCommandOnlyDuringMeetings() throws {
        let monitor = HotkeyMonitor(
            specs: [try HotkeySpec.parse("fn")],
            meetingSpec: try HotkeySpec.parse("ctrl+opt+m"),
            meetingBookmarkSpec: try HotkeySpec.parse("right_command"),
            meetingNoteSpec: try HotkeySpec.parse("double:right_command"))
        XCTAssertNotNil(monitor.meetingBookmarkSpec)
        XCTAssertNotNil(monitor.meetingNoteSpec)
        XCTAssertEqual(monitor.meetingNoteSpec?.displayName, "2× Right ⌘")

        var clock = 100.0
        monitor.now = { clock }
        var scheduled: [DispatchWorkItem] = []
        monitor.scheduleDelayed = { _, item in scheduled.append(item) }
        var meetingActive = false
        monitor.isMeetingActive = { meetingActive }
        var bookmarks = 0
        var notes = 0
        monitor.onMeetingBookmark = { bookmarks += 1 }
        monitor.onMeetingNote = { notes += 1 }

        // No meeting: taps (and ⌘-shortcuts) pass straight through, nothing fires or is queued.
        XCTAssertFalse(flagsChanged(monitor, cmd | rightCommand))
        XCTAssertFalse(flagsChanged(monitor, 0))
        clock += 0.1
        XCTAssertFalse(flagsChanged(monitor, cmd | rightCommand))
        XCTAssertFalse(flagsChanged(monitor, 0))
        XCTAssertFalse(key(monitor, 8, down: true, flags: cmd | rightCommand))
        XCTAssertEqual(bookmarks + notes, 0)
        XCTAssertTrue(scheduled.isEmpty)

        meetingActive = true

        // Single tap -> bookmark, after the double-tap window.
        clock += 2
        flagsChanged(monitor, cmd | rightCommand)
        flagsChanged(monitor, 0)
        XCTAssertEqual(bookmarks, 0)
        XCTAssertEqual(scheduled.count, 1)
        scheduled.removeLast().perform()
        XCTAssertEqual(bookmarks, 1)
        XCTAssertEqual(notes, 0)

        // Double tap -> note only; the queued single-tap bookmark is cancelled.
        clock += 2
        flagsChanged(monitor, cmd | rightCommand)
        flagsChanged(monitor, 0)
        let firstTap = try XCTUnwrap(scheduled.last)
        clock += 0.15
        flagsChanged(monitor, cmd | rightCommand)
        flagsChanged(monitor, 0)
        XCTAssertEqual(notes, 1)
        XCTAssertTrue(firstTap.isCancelled)
        for item in scheduled where !item.isCancelled { item.perform() }
        XCTAssertEqual(bookmarks, 1)

        // ⌘C while holding Right ⌘ cancels the pending tap: copying never bookmarks.
        clock += 2
        scheduled.removeAll()
        flagsChanged(monitor, cmd | rightCommand)
        XCTAssertFalse(key(monitor, 8, down: true, flags: cmd | rightCommand))
        flagsChanged(monitor, 0)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(bookmarks, 1)

        // Meeting ends: back to pass-through.
        meetingActive = false
        clock += 2
        flagsChanged(monitor, cmd | rightCommand)
        flagsChanged(monitor, 0)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertEqual(bookmarks, 1)
        XCTAssertEqual(notes, 1)
    }

    func testKeyComboBookmarkIsSwallowedOnlyDuringMeetings() throws {
        let monitor = HotkeyMonitor(
            specs: [try HotkeySpec.parse("fn")],
            meetingBookmarkSpec: try HotkeySpec.parse("f18"))
        var active = false
        monitor.isMeetingActive = { active }
        var bookmarks = 0
        monitor.onMeetingBookmark = { bookmarks += 1 }

        // F18 is keyCode 79.
        XCTAssertFalse(key(monitor, 79, down: true, flags: 0), "passes through when no meeting")
        XCTAssertFalse(key(monitor, 79, down: false, flags: 0))
        XCTAssertEqual(bookmarks, 0)

        active = true
        XCTAssertTrue(key(monitor, 79, down: true, flags: 0))
        XCTAssertTrue(key(monitor, 79, down: false, flags: 0))
        XCTAssertEqual(bookmarks, 1)
    }

    func testMomentHotkeysNeverDuplicateOtherShortcuts() throws {
        let fn = try HotkeySpec.parse("fn")
        let meeting = try HotkeySpec.parse("ctrl+opt+m")
        let dupDictation = HotkeyMonitor(specs: [fn], meetingBookmarkSpec: try HotkeySpec.parse("fn"))
        XCTAssertNil(dupDictation.meetingBookmarkSpec)
        let dupMeeting = HotkeyMonitor(
            specs: [fn], meetingSpec: meeting, meetingNoteSpec: try HotkeySpec.parse("ctrl+opt+m"))
        XCTAssertNil(dupMeeting.meetingNoteSpec)
        let dupEachOther = HotkeyMonitor(
            specs: [fn], meetingBookmarkSpec: try HotkeySpec.parse("f18"), meetingNoteSpec: try HotkeySpec.parse("f18"))
        XCTAssertNotNil(dupEachOther.meetingBookmarkSpec)
        XCTAssertNil(dupEachOther.meetingNoteSpec)
    }
}
