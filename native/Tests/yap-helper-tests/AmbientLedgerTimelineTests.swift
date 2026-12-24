import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// The Ambient timeline laid out as a ledger with a contact sheet in the middle: how it divides a
/// window, how it cuts a day into rows, that nothing in it wraps or is cut short, and that a locked
/// moment gives nothing away.
///
/// With `YAP_PREVIEW_DIR` set, each picture is also written there, to be looked at:
///
///     YAP_PREVIEW_DIR=/tmp/yap-ledger-qa swift test --filter AmbientLedgerTimelineTests
@MainActor
final class AmbientLedgerTimelineTests: XCTestCase {
    // MARK: Columns

    func testColumnsFillEveryWindowAndTheRailLeavesFirst() {
        for width in stride(from: CGFloat(580), through: 1440, by: 4) {
            for folded in [false, true] {
                let m = AmbientLedgerMetrics.resolve(width: width, railFolded: folded)
                XCTAssertEqual(m.railWidth + m.canvasWidth + m.inspectorWidth, width, accuracy: 0.01)
                XCTAssertEqual(m.showsRail, width >= AmbientLedgerMetrics.railThreshold && !folded, "\(width)")
                if m.showsRail { XCTAssertTrue((185...205).contains(m.railWidth), "\(m.railWidth) at \(width)") }
                XCTAssertTrue((250...275).contains(m.inspectorWidth), "\(m.inspectorWidth) at \(width)")
                XCTAssertGreaterThanOrEqual(m.canvasWidth, 320, "\(width)")
            }
        }
    }

    // MARK: Contact sheet

    private func bases(_ height: CGFloat) -> [AmbientSheetBasis] {
        let words = AmbientSheetBasis(width: 256, stretches: true), picture = AmbientSheetBasis(width: height * 1.5)
        let page = AmbientSheetBasis(width: height * 1.12), wide = AmbientSheetBasis(width: 256 + 3 * 130, stretches: true)
        return [picture, page, words, picture, picture, wide, page, words, words, picture]
    }

    func testRowsNeverOverlapOrRunOut() {
        for width in stride(from: CGFloat(300), through: 1000, by: 7) {
            for count in 0...10 {
                let cards = Array(bases(128).prefix(count))
                let frames = AmbientSheetArrangement.frames(cards, width: width, height: 128)
                XCTAssertEqual(frames.count, count)
                for (i, frame) in frames.enumerated() {
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.01)
                    XCTAssertLessThanOrEqual(frame.maxX, width + 0.01, "card \(i) of \(count) at \(width)")
                    XCTAssertEqual(frame.height, 128)
                    XCTAssertGreaterThanOrEqual(
                        frame.width, min(width, cards[i].width) * AmbientSheetArrangement.squeeze - 0.01, "squeezed at \(width)")
                    if !cards[i].stretches {
                        XCTAssertLessThanOrEqual(frame.width, cards[i].width * AmbientSheetArrangement.pictureStretch + 0.01)
                    }
                    for other in frames[(i + 1)...] {
                        XCTAssertFalse(frame.insetBy(dx: 0.1, dy: 0.1).intersects(other.insetBy(dx: 0.1, dy: 0.1)))
                    }
                }
                // A row with words in it is always filled to its edge.
                for row in Dictionary(grouping: frames.indices, by: { frames[$0].minY }).values
                where row.contains(where: { cards[$0].stretches }) {
                    XCTAssertEqual(row.map { frames[$0].maxX }.max() ?? 0, width, accuracy: 0.5)
                }
            }
        }
    }

    func testWordsNeverTakeTheLastRowAloneWhenTheRowAboveCanSpareACard() {
        let words = AmbientSheetBasis(width: 236, stretches: true), picture = AmbientSheetBasis(width: 200)
        let frames = AmbientSheetArrangement.frames([words, picture, picture, picture, words], width: 900, height: 128)
        XCTAssertEqual(frames.map(\.minY), [0, 0, 0, 136, 136])
        XCTAssertEqual(frames.last?.maxX ?? 0, 900, accuracy: 0.5)
    }

    // MARK: Sections

    private static let calendar = Calendar.current
    private static func at(_ h: Int, _ m: Int, day: Int = 0) -> Date {
        let start = calendar.date(byAdding: .day, value: day, to: calendar.startOfDay(for: Date()))!
        return calendar.date(bySettingHour: h, minute: m, second: 0, of: start)!
    }

    private static let iso = ISO8601DateFormatter()

    private static func record(
        _ id: String, _ title: String, _ start: Date, minutes: Double, _ preview: String, _ names: [String],
        pinned: Bool = false, quotes: Int = 0, ambient: Bool = true, encrypted: Bool = false
    ) -> MeetingSessionRecord {
        var record = MeetingSessionRecord(
            id: id, title: title, createdAt: iso.string(from: start),
            endedAt: iso.string(from: start.addingTimeInterval(minutes * 60)), status: .completed,
            captureMode: ambient ? .singleMic : .dualChannel, languageMode: .auto, durationSeconds: minutes * 60,
            speakerCount: max(1, names.count), wordCount: 240, asrEngine: "", diarizerEngine: "", previewText: preview,
            directoryPath: "/nonexistent/\(id)", speakerNames: names, soundLabels: [], searchIndexText: preview,
            isPinned: pinned, isAmbient: ambient, momentCount: quotes)
        record.isEncrypted = encrypted
        return record
    }

    private static func photo(
        _ id: String, _ kind: PhoneSyncMediaKind, _ date: Date, _ caption: String, session: String? = nil
    ) -> AmbientSyncedPhoto {
        AmbientSyncedPhoto(
            id: id, momentId: nil, capturedAt: date, receivedAt: date, kind: kind,
            dateKey: PhoneSyncVibes.dayKey(for: date, calendar: .current), caption: caption,
            ocrText: kind == .whiteboard ? "Capture\nTimeline\nSearch" : nil, attachedTo: "ambient", sessionId: session,
            imageURL: URL(fileURLWithPath: "/nonexistent/\(id).jpg"), bytes: 240_000)
    }

    private static func file(
        _ id: String, _ name: String, _ source: AmbientLocalAttachment.Source, _ media: AmbientLocalAttachment.Media,
        _ date: Date, session: String? = nil
    ) -> AmbientLocalAttachment {
        AmbientLocalAttachment(
            id: id, source: source, media: media, displayName: name, fileExtension: media == .pdf ? "pdf" : "png",
            bytes: 2_516_582, capturedAt: date, sessionId: session, meetingId: nil, timestampSeconds: nil,
            fileURL: URL(fileURLWithPath: "/nonexistent/\(id)"))
    }

    private static func moment(_ record: MeetingSessionRecord) -> AmbientTimelineMoment {
        AmbientTimelineStore.moments(from: [record]).first!
    }

    func testADayIsCutIntoHoursAndStaysCutTheSameWayAsItGoesOn() {
        func card(_ i: Int, _ h: Int, _ m: Int) -> AmbientLedgerCard {
            .visual(.photo(Self.photo("P\(i)", .ambientPhoto, Self.at(h, m), "")), owner: nil)
        }
        let morning = [card(0, 9, 5), card(1, 9, 20), card(2, 9, 50), card(3, 10, 10), card(4, 11, 2)]
        let sections = AmbientLedgerSections.sections(morning)
        XCTAssertEqual(sections.map(\.label), ["10 – 11 AM", "9 AM"])
        XCTAssertEqual(sections.flatMap(\.cards).map(\.id), morning.reversed().map(\.id), "newest first, each once")

        let later = AmbientLedgerSections.sections(morning + [card(5, 11, 30), card(6, 13, 5)])
        XCTAssertEqual(later.map(\.label), ["1 PM", "10 – 11 AM", "9 AM"])
        XCTAssertEqual(later.suffix(2).map(\.id), sections.map(\.id), "what was laid out stays put")

        let long = AmbientQuietGap(start: Self.at(9, 5), end: Self.at(13, 0))
        let split = AmbientLedgerSections.sections([card(0, 9, 5), card(1, 13, 0)], quiet: [long])
        XCTAssertEqual(split.map(\.label), ["1 PM", "9 AM"], "a long silence parts even two cards")
        XCTAssertEqual(split.last?.quietAfter ?? 0, long.durationSeconds, accuracy: 1)
        XCTAssertNil(split.first?.quietAfter)
        XCTAssertEqual(AmbientLedgerSections.hours(from: Self.at(11, 0), to: Self.at(13, 0)), "11 AM – 1 PM")
        XCTAssertTrue(AmbientLedgerSections.sections([]).isEmpty)
    }

    func testEachKindShowsItsOwnCards() {
        let m = Self.moment(Self.record("amb", "Standup", Self.at(9, 0), minutes: 10, "Hello", ["Pooja"]))
        let inside = DeckVisual.photo(Self.photo("IN", .whiteboard, Self.at(9, 4), "Plan", session: "amb"))
        let items: [AmbientTimelineItem] = [
            .moment(m), .photo(Self.photo("OUT", .ambientPhoto, Self.at(10, 0), "")),
            .meeting(Self.record("mtg", "Review", Self.at(11, 0), minutes: 30, "", [], ambient: false)),
            .cue(AmbientTimelineCue(
                id: "knock", kind: "knock", symbol: "door.left.hand.closed", title: "Door knock", detail: "", at: Self.at(12, 0),
                sessionId: nil, confidence: 0.8)),
        ]
        func ids(_ kind: AmbientLedgerKind, folded: Set<String> = [], shown: [DeckVisual]) -> [String] {
            AmbientLedgerSections.cards(items: items, kind: kind, foldedCues: folded) { _ in shown }.map(\.id)
        }
        XCTAssertEqual(ids(.all, shown: [inside]), ["m-amb", "p-OUT", "mtg-mtg", "c-knock"])
        XCTAssertEqual(ids(.all, folded: ["knock"], shown: [inside]), ["m-amb", "p-OUT", "mtg-mtg"])
        XCTAssertEqual(ids(.visuals, shown: [inside]), ["p-IN", "p-OUT"])
        XCTAssertEqual(ids(.visuals, shown: []), ["p-OUT"], "a locked moment hands over none")
        XCTAssertEqual(ids(.meetings, shown: [inside]), ["mtg-mtg"])
    }

    func testALockedCardSaysOnlyWhenAndHowLong() {
        let secret = Self.moment(Self.record(
            "amb", "Salary talk", Self.at(9, 0), minutes: 10, "Do not tell anyone", ["Pooja"], pinned: true, quotes: 3, encrypted: true))
        let face = AmbientLedgerMomentFace.locked(secret)
        XCTAssertEqual(
            face, AmbientLedgerMomentFace(time: "9:00 AM", duration: "10m", isLocked: true, title: "Locked moment"))
        XCTAssertTrue(face.snippet.isEmpty && face.people.isEmpty && face.quotes == 0 && face.mood == nil)
    }

    // MARK: Days

    func testAMonthIsAlwaysSixWeeks() throws {
        var monday = Calendar(identifier: .gregorian)
        monday.firstWeekday = 2
        for month in 1...12 {
            let date = try XCTUnwrap(monday.date(from: DateComponents(year: 2026, month: month, day: 15)))
            let days = AmbientMonthGrid.days(of: date, calendar: monday)
            XCTAssertEqual(days.count, 42)
            XCTAssertEqual(days.compactMap { $0 }.count, monday.range(of: .day, in: .month, for: date)?.count)
        }
        // 1 December 2026 is a Tuesday: one empty cell before it in a week that starts on Monday.
        let december = try XCTUnwrap(monday.date(from: DateComponents(year: 2026, month: 12, day: 22)))
        XCTAssertEqual(AmbientMonthGrid.days(of: december, calendar: monday).firstIndex { $0 != nil }, 1)
        XCTAssertEqual(AmbientMonthGrid.weekdays(calendar: monday).count, 7)
    }

    func testTheDaysLineGivesWayInSteps() {
        let stats = AmbientDayStats(moments: 12, speechSeconds: 3840, photos: 6, attachments: 3)
        XCTAssertEqual(AmbientLedgerDays.summary(stats), "12 moments · 1h 4m speech · 9 visuals")
        XCTAssertEqual(AmbientLedgerDays.summary(stats, parts: 1), "12 moments")
        XCTAssertEqual(AmbientLedgerDays.summary(AmbientDayStats(moments: 1)), "1 moment")
    }

    /// `Today` and `All` count the same things, so the rail never gives two numbers for one day.
    func testTheRailCountsADayOnce() {
        let day = Self.at(9, 0)
        let sessions = [
            Self.record("amb", "Standup", day, minutes: 10, "", []),
            Self.record("mtg", "Review", Self.at(11, 0), minutes: 30, "", [], ambient: false),
        ]
        let moments = AmbientTimelineStore.moments(from: sessions)
        let photos = [
            Self.photo("IN", .whiteboard, Self.at(9, 4), "", session: "amb"), Self.photo("OUT", .ambientPhoto, Self.at(10, 0), ""),
        ]
        let files = [Self.file("F", "a.pdf", .droppedFile, .pdf, Self.at(12, 0))]
        let items = AmbientTimelineStore.dayItems(
            for: day, moments: moments, cues: [], meetings: sessions, photos: photos, attachments: files)
        let stats = AmbientTimelineStore.stats(
            for: items, photosByMoment: AmbientTimelineStore.photoIndex(photos: photos, moments: moments).byMoment)
        XCTAssertEqual(AmbientLedgerDays.total(stats), 5)
        XCTAssertEqual(
            AmbientLedgerDays.counts(moments: moments, meetings: sessions, photos: photos, attachments: files),
            [Self.calendar.startOfDay(for: day): 5])
    }

    // MARK: Catch-Up

    func testAPickedCatchUpLengthLastsOnlyWhileItOpens() {
        // Through the hotkey's own path, which may refuse: then nothing is left for the next press.
        var ran = 0
        QuickRecapController.open(.fifteen) { ran += 1 }
        XCTAssertEqual(ran, 1)
        QuickRecapController.open(.ten, through: nil)
    }

    // MARK: One line

    private func size<V: View>(_ view: V, width: CGFloat) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1000))
    }

    func testSmallControlsAreNeverSqueezed() {
        func assertOneLine<V: View>(_ view: V, _ name: String) {
            let natural = size(view, width: 1000), squeezed = size(view, width: 6)
            XCTAssertGreaterThan(natural.width, 0, name)
            XCTAssertEqual(squeezed.height, natural.height, accuracy: 0.5, "\(name) wrapped")
            XCTAssertEqual(squeezed.width, natural.width, accuracy: 0.5, "\(name) was cut short")
        }
        assertOneLine(AmbientLayoutToggle(mode: .constant(.timeline)), "Layout toggle")
        assertOneLine(AmbientLedgerIconButton(symbol: "magnifyingglass", label: "Search") {}, "Icon button")
    }

    func testRailRowsFitTheNarrowestRailWithTheirCounts() {
        for kind in AmbientLedgerKind.allCases {
            for count in [0, 9, 128, 9_999] {
                let row = AmbientLedgerRailRow(title: kind.title, symbol: kind.symbol, count: count, selected: true) {}
                let fitted = size(row, width: 186 - 16)
                XCTAssertLessThanOrEqual(fitted.width, 170.5, "\(kind.title) \(count)")
                XCTAssertEqual(fitted.height, 25, accuracy: 0.5)
            }
        }
    }

    func testKeysFitTheNarrowestInspector() {
        // 250 pt, less the margins around the card and inside it.
        let row = HStack(spacing: 5) {
            AmbientLedgerKey(key: AmbientDeckContent().snapKey(AmbientDeckActions()))
            AmbientLedgerKey(key: AmbientDeckContent().regionKey(AmbientDeckActions()))
            AmbientLedgerKey(key: AmbientDeckContent().markKey(AmbientDeckActions()))
            AmbientLedgerKey(key: AmbientDeckContent().meetingKey(AmbientDeckActions()), primary: true)
        }
        XCTAssertLessThanOrEqual(size(row, width: 250 - 24 - 22).width, 204.5)
    }

    func testTheHeaderFitsEveryWindowWithoutWrapping() {
        let days: [(String, String, String)] = [
            ("Today", "Tue, Dec 22", "Today"), ("Yesterday", "Mon, Dec 21", "Yesterday"),
            ("Wednesday", "Dec 16, 2025", "Dec 16"), ("Saved", "", "Saved"),
        ]
        let stats = AmbientDayStats(moments: 128, speechSeconds: 45_840, photos: 60, attachments: 139)
        for window in stride(from: CGFloat(580), through: 1440, by: 20) {
            for folded in [false, true] {
                let metrics = AmbientLedgerMetrics.resolve(width: window, railFolded: folded)
                let width = metrics.canvasWidth - metrics.margin * 2
                for (title, date, short) in days {
                    let header = AmbientLedgerHeader(
                        title: title, date: date, shortTitle: short,
                        summaries: [3, 2, 1].map { AmbientLedgerDays.summary(stats, parts: $0) }, railVisible: metrics.showsRail,
                        showsDayArrows: !metrics.showsRail, isSearching: false, actions: .init(), mode: .constant(.timeline)
                    ) {
                        if metrics.canvasWidth >= 420 { Color.gray.frame(width: 30, height: 30) }
                    } search: { EmptyView() }
                    let fitted = size(header, width: width)
                    XCTAssertLessThanOrEqual(fitted.width, width + 0.5, "\(title) in a \(window) pt window, folded \(folded)")
                    XCTAssertEqual(fitted.height, 58, accuracy: 0.5, "\(title) wrapped at \(window)")
                }
            }
        }
    }

    // MARK: Rendering

    private static func levels(_ count: Int) -> [Float] {
        (0..<count).map { i in
            let x = Double(i)
            let phrase: Double = 0.5 + 0.5 * sin(x * 0.21)
            let syllable: Double = 0.5 + 0.5 * sin(x * 0.83)
            return Float(max(0.06, phrase * (0.35 + 0.65 * syllable)))
        }
    }

    private static func document(_ id: String, title: String, _ start: Date) -> MeetingTranscriptDocument {
        let lines: [(String, Double, Double, String)] = [
            ("S1", 2, 190, "The stream works for today. It falls apart when you want last Thursday."),
            ("YOU", 205, 372, "So time needs its own place. Not a header, a column you can travel."),
            ("S2", 386, 496, "Left for when, middle for what, right for the one thing you opened."),
            ("S1", 508, 712, "And the photos stay in the stream, at the minute they were taken."),
            ("YOU", 728, 964, "Good. Nothing in the window competes with the day."),
        ]
        var doc = MeetingTranscriptDocument(
            id: id, title: title, createdAt: iso.string(from: start), captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "S1", displayName: "Mira", embedding: [0.1, 0.2]),
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S2", displayName: "Shyam", embedding: [0.2, 0.3]),
            ],
            segments: lines.enumerated().map { i, line in
                MeetingSegment(id: "t\(i)", speakerId: line.0, start: line.1, end: line.2, text: line.3, channel: .mic)
            }, isAmbient: true)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        doc.metrics.durationSeconds = 1080
        return doc
    }

    private static func coverURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ledger-cover-\(ProcessInfo.processInfo.processIdentifier).png")
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 768, pixelsHigh: 384, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(colors: [
            NSColor(red: 0.55, green: 0.42, blue: 0.3, alpha: 1), NSColor(red: 0.28, green: 0.36, blue: 0.42, alpha: 1),
        ])?.draw(in: NSRect(x: 0, y: 0, width: 768, height: 384), angle: 20)
        NSColor(red: 0.93, green: 0.72, blue: 0.46, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 470, y: 120, width: 170, height: 170)).fill()
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    private static func store(
        open: String? = nil, pick: String? = nil, kind: AmbientLedgerKind = .all, saved: Bool = false, search: String? = nil,
        locked: Bool = false, secret: String? = nil, drop: Bool = false, muted: Bool = false, cover: Bool = true, layout: AmbientLayoutMode = .timeline
    ) throws -> AppStore {
        var state = DaemonState()
        state.phase = "ready"
        state.modelReady = true
        state.accessibility = true
        state.microphone = "granted"
        var config = Config()
        config.ambientEnabled = true
        config.ambientAlbumArtEnabled = cover
        let store = AppStore(config: config, state: state)
        store.showOnboarding = false
        store.setPreviewSpeakerProfiles([])

        let review = at(9, 32)
        var sessions = [
            record("amb-price", "Pricing, with Shyam", at(12, 36), minutes: 14, "One price. Ambient is the product, not an add-on.", ["Shyam", "You"], pinned: true, quotes: 2),
            record("mtg-sync", "Build 13 release sync", at(11, 0), minutes: 50, "Thirteen is green except one file test, and that one fails on main too.", ["Dev", "Shyam", "You"], ambient: false),
            record("amb-call", "Call with Shyam", at(10, 20), minutes: 12, "I can hear you on my Mac as well. Both of us are listening.", ["Shyam", "You"], encrypted: locked),
            record("amb-review", "Timeline review", review, minutes: 18, "The stream works for today. It falls apart when you want last Thursday.", ["Mira", "You", "Shyam"], quotes: 1, encrypted: locked),
            record("amb-walk", "Ambient — x", at(8, 42), minutes: 6, "Pairing fix goes out first. The keyboard work waits until build 13 is live.", ["You"]),
            record("amb-y1", "Storage budget", at(16, 20, day: -1), minutes: 9, "The retro went long but we agreed on the storage budget.", ["Pooja"], pinned: true),
            record("amb-y2", "Standup", at(9, 5, day: -1), minutes: 9, "Sync is stable overnight. Nothing dropped.", ["Dev", "Mira"]),
            record("amb-w", "End of day recap", at(17, 25, day: -4), minutes: 8, "Shipped the pairing fix.", ["You"]),
        ]
        if let secret {
            sessions = sessions.map { sealed in
                guard sealed.isEncrypted else { return sealed }
                var told = record(
                    sealed.id, secret, sealed.id == "amb-call" ? at(10, 20) : review, minutes: 12, secret, [secret], pinned: false,
                    quotes: 0, encrypted: true)
                told.searchIndexText = secret
                return told
            }
        }
        let photos = [
            photo("BOARD", .whiteboard, review.addingTimeInterval(520), "Zoom levels: week, day, hour", session: "amb-review"),
            photo("SLIDE", .slide, review.addingTimeInterval(700), "Three columns, decided", session: "amb-review"),
            photo("DESK", .ambientPhoto, at(9, 15), "Desk, first light"),
            photo("HALL", .ambientPhoto, at(12, 5), "Corridor, noon"),
            photo("OLD", .whiteboard, at(14, 0, day: -1), "Pairing flow"),
        ].filter { !locked || $0.sessionId == nil }
        let files = [
            file("GRAB", "Screen grab", .screenGrab, .image, at(10, 44)),
            file("PDF", "QA checklist for build 13.pdf", .droppedFile, .pdf, at(10, 51)),
            file("SNAP", "Camera snap", .cameraPhoto, .image, at(12, 14)),
        ]
        let savedItems = [
            AmbientSavedItem(record: sessions[0], moments: [
                MeetingMoment(id: "q1", timestampSeconds: 60, sourceQuote: "The covers sell it. People will keep it for the covers.", speakerNames: ["Shyam"], segmentId: "t0"),
                MeetingMoment(id: "q2", timestampSeconds: 200, sourceQuote: "Then the timeline has to deserve them.", speakerNames: ["You"], segmentId: "t1"),
            ]),
            AmbientSavedItem(record: sessions[5], moments: []),
        ]
        var docs = [
            "amb-price": document("amb-price", title: "Pricing, with Shyam", at(12, 36)),
            "amb-review": document("amb-review", title: "Timeline review", review),
        ]
        if locked { docs["amb-review"] = nil }
        store.setPreviewAmbient(
            sessions: sessions,
            cues: [AmbientTimelineCue(
                id: "knock", kind: "doorKnock", symbol: "door.left.hand.closed", title: "Door knock", detail: "", at: at(12, 20),
                sessionId: nil, confidence: 0.82)],
            loops: [AmbientOpenLoop(
                id: "l1", text: secret ?? "Ask Shyam for last night’s sync numbers", withSpeaker: "Shyam", sessionId: "amb-review", sessionTitle: "",
                timestampSeconds: 40, createdAt: iso.string(from: review), completed: false)],
            snapshot: AmbientRecordingController.Snapshot(
                isEnabled: true, phase: muted ? .privacyMuted(until: nil) : .capturingEpisode(sessionId: "amb-price"),
                routeReason: "MacBook Pro Microphone", activeEpisodeId: muted ? nil : "amb-price", isPrivacyMuted: muted),
            timeline: AmbientTimelinePreview(
                docs: docs, savedItems: savedItems, expandedId: open, showsSaved: saved, searchQuery: search,
                coverImageURL: cover ? try coverURL() : nil, coverCaptionLine: "Soft, and a little late.", syncedPhotos: photos,
                photoImages: [
                    "BOARD": HardwareDeckPreviewTests.whiteboard, "SLIDE": HardwareDeckPreviewTests.slide,
                    "DESK": HardwareDeckPreviewTests.webcam, "HALL": HardwareDeckPreviewTests.webcam,
                    "OLD": HardwareDeckPreviewTests.whiteboard,
                ],
                localAttachments: files,
                attachmentImages: [
                    "GRAB": HardwareDeckPreviewTests.sketch, "PDF": HardwareDeckPreviewTests.page,
                    "SNAP": HardwareDeckPreviewTests.whiteboard,
                ],
                withheldAttachments: locked ? 2 : 0,
                deck: AmbientDeckPreview(
                    now: at(12, 52), listeningSince: muted ? nil : at(12, 9), levels: levels(240), phoneName: "Raj’s iPhone",
                    phoneTimes: [at(12, 48)], isDropTargeted: drop),
                layout: layout, ledgerKind: kind, ledgerPick: pick))
        store.nearbyAmbientListeners = [NearbyAmbientListener(peerId: "p1", displayName: "shyam", sessionToken: "t", lastSeenAt: Date())]
        store.nearbyAmbientRailHidden = true
        store.selectedTab = .ambient
        return store
    }

    /// `settled` waits until two pictures in a row are the same, however busy the Mac is.
    @discardableResult
    private func render(_ store: AppStore, _ size: CGSize, dark: Bool, _ name: String, settled: Bool = false) throws -> NSBitmapImageRep {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: MainWindowView(store: store).frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        var last = settled ? rep.tiffRepresentation : nil
        for _ in 0..<20 where settled {
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            host.cacheDisplay(in: host.bounds, to: rep)
            let next = rep.tiffRepresentation
            if next == last { break }
            last = next
        }
        if let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty {
            let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("\(name).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (rep.retagging(with: .sRGB) ?? rep).representation(using: .png, properties: [:])?.write(to: url)
        }
        XCTAssertGreaterThan(variety(rep), 24, "\(name) drew nothing")
        return rep
    }

    /// How many distinct colours a coarse sample of the picture holds: a blank render has one.
    private func variety(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 48)) {
            for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 48)) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                seen.insert(UInt32(c.redComponent * 31) << 10 | UInt32(c.greenComponent * 31) << 5 | UInt32(c.blueComponent * 31))
            }
        }
        return seen.count
    }

    /// Over the cards, in the colours of the day's photos; and nothing of it is left once Ambient is muted
    /// or there is no leave for it.
    func testTheDayChordIsOverTheCardsAndGoesWithTheLock() throws {
        let desk = DayCardDesk.shared, before = desk.pass
        defer { desk.pass = before }
        let size = CGSize(width: 1160, height: 780)
        desk.pass = { nil }
        let none = try render(Self.store(cover: false), size, dark: false, "day_chord_no_leave", settled: true)
        desk.pass = { MacPrivacyPass(privacy: { .open }, epoch: { 0 }) }
        let shown = try render(Self.store(cover: false), size, dark: false, "day_chord_light", settled: true)
        try render(Self.store(cover: false), size, dark: true, "day_chord_dark", settled: true)
        try render(Self.store(cover: false), CGSize(width: 580, height: 700), dark: false, "day_chord_narrow", settled: true)
        XCTAssertNotEqual(shown.tiffRepresentation, none.tiffRepresentation)
        try render(Self.store(muted: true, cover: false), size, dark: false, "day_chord_muted", settled: true)
    }

    func testTheTimelineIsDrawnInBothAppearances() throws {
        for dark in [true, false] {
            let look = dark ? "dark" : "light"
            try render(Self.store(open: "amb-review"), CGSize(width: 1160, height: 780), dark: dark, look)
            try render(Self.store(cover: false), CGSize(width: 1160, height: 780), dark: dark, "idle_\(look)")
        }
    }

    func testTheTimelineIsDrawnAtEveryWidth() throws {
        for width in [580, 680, 760, 900, 1440] {
            try render(Self.store(), CGSize(width: CGFloat(width), height: 720), dark: width != 900, "width_\(width)")
        }
        try render(Self.store(open: "amb-review"), CGSize(width: 680, height: 400), dark: true, "small")
    }

    func testEveryKindAndEveryDetailIsDrawn() throws {
        let size = CGSize(width: 1080, height: 720)
        try render(Self.store(kind: .visuals), size, dark: true, "visuals")
        try render(Self.store(kind: .meetings), size, dark: false, "meetings")
        try render(Self.store(saved: true), size, dark: true, "saved")
        try render(Self.store(search: "sync"), size, dark: false, "search")
        try render(Self.store(pick: "a-PDF"), size, dark: false, "detail_file")
        try render(Self.store(pick: "p-DESK"), size, dark: true, "detail_photo")
        try render(Self.store(pick: "mtg-mtg-sync"), size, dark: true, "detail_meeting")
        try render(Self.store(drop: true), size, dark: true, "drop")
        try render(Self.store(muted: true), size, dark: false, "muted")
        try render(Self.store(layout: .deck), size, dark: true, "deck")
    }

    // MARK: Ambient Trace

    private static func traced(
        pick: String? = nil, kind: AmbientLedgerKind = .activity, inAll: Bool = false, vault: Bool = false
    ) throws -> AppStore {
        let store = try store(pick: pick, kind: kind, cover: false)
        store.config.traceEnabled = true
        store.config.traceShowInAll = inAll
        func event(
            _ n: Int, _ from: Date, _ to: Date?, _ device: AmbientTraceEvent.DeviceClass = .mac, work: AmbientTraceEvent.Work? = nil,
            place: AmbientTraceEvent.Place? = nil, made: AmbientTraceEvent.DeviceEvent? = nil
        ) -> AmbientTraceEvent {
            AmbientTraceEvent(
                id: String(format: "00000000-0000-4000-8000-%012d", n), kind: work != nil ? .work : place != nil ? .place : .device,
                start: from.timeIntervalSince1970, end: to?.timeIntervalSince1970, rev: from.timeIntervalSince1970,
                expires: from.timeIntervalSince1970 + 7 * 86_400, deviceId: device.isMac ? "mac" : "phone",
                deviceName: device.isMac ? "Mac Studio" : "Raj’s iPhone", deviceClass: device, work: work, place: place, device: made)
        }
        let events = vault ? [] : [
            event(1, at(8, 10), at(8, 40), .iphone, place: .init(label: "Blue Bottle", precision: .named, devices: ["phone"])),
            event(2, at(9, 14), nil, .iphone, place: .init(label: "Office", precision: .named, devices: ["phone", "mac"])),
            event(3, at(9, 20), at(10, 14), work: .init(
                appId: "com.apple.dt.Xcode", app: "Xcode", title: "AmbientLedgerTimelineView.swift", topic: "AVPlayer, HDR", depth: .topic, switches: 4)),
            event(4, at(10, 14), at(10, 23), work: .init(appId: "com.apple.Safari", app: "Safari", host: "github.com")),
            event(5, at(10, 44), at(10, 44), .iphone, made: .init(type: .snap)),
            event(6, at(10, 50), at(12, 4), work: .init(appId: "com.apple.Terminal", app: "Terminal", title: "swift test")),
            event(7, at(12, 10), at(12, 11), .iphone, made: .init(type: .dictation, count: 2, words: 57)),
            event(8, at(12, 30), at(12, 52), work: .init(appId: "com.apple.dt.Xcode", app: "Xcode", title: "Pricing.md")),
        ]
        let day = calendar.dateComponents([.year, .month, .day], from: Date())
        let name = String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        store.trace.showPreview(
            .init(events: events, locked: vault ? [name: 23] : [:]), currentApp: "Xcode",
            identity: .init(id: "mac", name: "Mac Studio", deviceClass: .mac))
        return store
    }

    func testActivityIsDrawnAsAList() throws {
        let size = CGSize(width: 1080, height: 720)
        try render(Self.traced(), size, dark: true, "activity_dark")
        try render(Self.traced(pick: "t-00000000-0000-4000-8000-000000000003"), size, dark: false, "activity_detail")
        try render(Self.traced(vault: true), size, dark: true, "activity_locked")
        try render(Self.traced(), CGSize(width: 580, height: 620), dark: false, "activity_narrow")
        try render(Self.traced(pick: "mtg-mtg-sync", kind: .all, inAll: true), size, dark: true, "activity_in_all")
    }

    func testTheActivityPillIsOnlyThereForTrace() throws {
        let store = try Self.store()
        XCTAssertFalse(store.config.traceEnabled)
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper/Meeting/AmbientLedgerTimelineView.swift"),
            encoding: .utf8)
        XCTAssertTrue(source.contains("$0 != .activity || content.showsActivity"))
    }

    /// Two locked days that differ only in what was said draw the very same picture, even when the
    /// record in memory still carries its words.
    func testALockedMomentDrawsNothingOfWhatWasSaid() throws {
        let size = CGSize(width: 1080, height: 1040)
        func picture(_ secret: String) throws -> Data {
            let store = try Self.store(open: "amb-review", locked: true, secret: secret, cover: false)
            return try XCTUnwrap(render(store, size, dark: true, "locked_tall", settled: true).tiffRepresentation)
        }
        // The clock on the scrubber may turn over between two renders: once more, then.
        var same = false
        for _ in 0..<3 where !same {
            same = try picture("Salary talk with Pooja") == picture("W")
        }
        XCTAssertTrue(same)
        XCTAssertNotEqual(
            try picture("W"), try XCTUnwrap(render(Self.store(open: "amb-review", cover: false), size, dark: true, "open_tall", settled: true).tiffRepresentation))
    }

    /// Asked to open a locked moment, the timeline opens nothing, and draws its card as a lock.
    func testALockedMomentIsDrawnAsALock() throws {
        try render(Self.store(open: "amb-review", locked: true), CGSize(width: 1080, height: 720), dark: true, "locked_dark")
        try render(Self.store(locked: true), CGSize(width: 1080, height: 720), dark: false, "locked_light")
    }

    func testLockedMomentWithholdsCuesOpenLoopsAndSearchMatches() {
        let start = Self.at(10, 0)
        let rec = Self.record("amb-secret", "Confidential review", start, minutes: 15, "Top secret salary figures", ["Priya"], encrypted: true)
        let loop = AmbientOpenLoop(
            id: "l-secret", text: "Send confidential offer letter", withSpeaker: "Priya",
            sessionId: "amb-secret", sessionTitle: "Confidential review", timestampSeconds: 30,
            createdAt: Self.iso.string(from: start), completed: false)
        let moment = AmbientTimelineStore.moments(from: [rec], loops: [loop]).first!
        let tiedCue = AmbientTimelineCue(
            id: "c-tied", kind: "applause", symbol: "hands.clap", title: "Applause",
            detail: "Secret celebration detail", at: start.addingTimeInterval(60),
            sessionId: "amb-secret", confidence: 0.9)
        let spanCue = AmbientTimelineCue(
            id: "c-span", kind: "doorKnock", symbol: "door.left.hand.closed", title: "Knock",
            detail: "Room knock during secret talk", at: start.addingTimeInterval(120),
            sessionId: nil, confidence: 0.8)
        let outsideCue = AmbientTimelineCue(
            id: "c-outside", kind: "doorKnock", symbol: "door.left.hand.closed", title: "Delivery",
            detail: "Lobby bell", at: Self.at(14, 0), sessionId: nil, confidence: 0.85)
        let cues = [tiedCue, spanCue, outsideCue]

        // Locked: cues tied to or during the locked moment are withheld, search matches nothing from it,
        // and stats do not expose its open loops.
        let lockedCues = AmbientTimelineStore.visibleCues(cues, moments: [moment], unlockedSessionId: nil)
        XCTAssertEqual(lockedCues.map(\.id), ["c-outside"])
        XCTAssertTrue(AmbientTimelineView.search("confidential", moments: [moment], cues: cues, calendar: Self.calendar, unlockedSessionId: nil).isEmpty)
        XCTAssertTrue(AmbientTimelineView.search("celebration", moments: [moment], cues: cues, calendar: Self.calendar, unlockedSessionId: nil).isEmpty)
        XCTAssertTrue(AmbientTimelineView.search("Room knock", moments: [moment], cues: cues, calendar: Self.calendar, unlockedSessionId: nil).isEmpty)
        XCTAssertEqual(AmbientTimelineView.search("Lobby", moments: [moment], cues: cues, calendar: Self.calendar, unlockedSessionId: nil).count, 1)
        let lockedStats = AmbientTimelineStore.stats(for: [.moment(moment)], unlockedSessionId: nil)
        XCTAssertEqual(lockedStats.openLoops, 0)

        // Unlocked: cues, search and open loop count become visible for that session.
        let unlockedCues = AmbientTimelineStore.visibleCues(cues, moments: [moment], unlockedSessionId: "amb-secret")
        XCTAssertEqual(unlockedCues.map(\.id), ["c-tied", "c-span", "c-outside"])
        XCTAssertEqual(AmbientTimelineView.search("confidential", moments: [moment], cues: cues, calendar: Self.calendar, unlockedSessionId: "amb-secret").count, 1)
        let unlockedStats = AmbientTimelineStore.stats(for: [.moment(moment)], unlockedSessionId: "amb-secret")
        XCTAssertEqual(unlockedStats.openLoops, 1)
    }

    func testDayCoverExcludesEncryptedAndSealingMoments() {
        let start = Self.at(11, 0)
        let pub = Self.moment(Self.record("amb-open", "Coffee walk", start, minutes: 10, "Walked to the park", ["You"], encrypted: false))
        let locked = Self.moment(Self.record("amb-locked", "Private diagnosis", Self.at(12, 0), minutes: 20, "Medical details", ["Doctor"], encrypted: true))

        XCTAssertTrue(AmbientTimelineView.dayHasLockedOrSealingMoment([pub, locked]))
        XCTAssertTrue(AmbientTimelineView.dayHasLockedOrSealingMoment([pub], sealing: ["amb-open"]))
        XCTAssertFalse(AmbientTimelineView.dayHasLockedOrSealingMoment([pub]))
        XCTAssertEqual(AmbientTimelineView.dayMomentsPermittedForCover([pub, locked]).map(\.id), ["amb-open"])
        XCTAssertTrue(AmbientTimelineView.dayMomentsPermittedForCover([pub], sealing: ["amb-open"]).isEmpty)

        let input = AmbientTimelineView.dayArtInput(
            selectedDay: start, calendar: Self.calendar, rowInfo: [:],
            dayMoments: [locked, pub], previousBrief: nil)
        XCTAssertEqual(input.topics, ["Coffee walk"])
        XCTAssertEqual(input.words, 240)
        XCTAssertEqual(input.speakers, 1)
    }
}
