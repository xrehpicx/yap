import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// Draws the production hardware decks off screen: the Ambient timeline in each style, a live
/// meeting, saved-conversation playback, Quick Capture and the Settings picker, in Light and Dark.
///
/// With `YAP_PREVIEW_DIR` set, each picture is also written there as `<name>.png`, to be looked at:
///
///     YAP_PREVIEW_DIR=/tmp/yap-mac-hw-preview swift test --filter HardwareDeckPreviewTests
///
/// Everything drawn is made up, and nothing is read from this Mac's own data.
final class HardwareDeckPreviewTests: XCTestCase {
    private static let window = CGSize(width: 1160, height: 780)

    // MARK: Rendering

    @MainActor
    private func render<V: View>(
        _ view: V, size: CGSize, dark: Bool, name: String, settle: TimeInterval = 0.7
    ) throws -> NSBitmapImageRep {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        if let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty {
            let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("\(name).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (rep.retagging(with: .sRGB) ?? rep).representation(using: .png, properties: [:])?.write(to: url)
        }
        return rep
    }

    /// How many distinct colours a coarse sample of the picture holds: a blank render has one.
    private func variety(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<UInt32>()
        let stepX = max(1, rep.pixelsWide / 48), stepY = max(1, rep.pixelsHigh / 48)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let r = UInt32(c.redComponent * 31), g = UInt32(c.greenComponent * 31), b = UInt32(c.blueComponent * 31)
                seen.insert(r << 10 | g << 5 | b)
            }
        }
        return seen.count
    }

    // MARK: Sample pictures (drawn here, never read from disk)

    private static func picture(_ size: CGSize = CGSize(width: 320, height: 220), _ draw: @escaping (CGRect) -> Void) -> NSImage {
        NSImage(size: size, flipped: true) { rect in
            draw(rect)
            return true
        }
    }

    private static func fill(_ rect: CGRect, _ hex: UInt32, alpha: CGFloat = 1, radius: CGFloat = 0) {
        NSColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha
        ).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    private static func box(_ rect: CGRect, _ hex: UInt32, width: CGFloat = 3) {
        NSColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1
        ).setStroke()
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        path.lineWidth = width
        path.stroke()
    }

    static let whiteboard = picture { r in
        fill(r, 0xE8E9E4)
        for (i, c) in [UInt32(0x2456B8), 0x23262B, 0xC4372F].enumerated() {
            let x = r.width * (0.08 + CGFloat(i) * 0.3)
            box(CGRect(x: x, y: r.height * 0.3, width: r.width * 0.22, height: r.height * 0.3), c)
            fill(CGRect(x: x + 12, y: r.height * 0.4, width: r.width * 0.13, height: 7), c, alpha: 0.85, radius: 2)
        }
        fill(CGRect(x: r.width * 0.08, y: r.height * 0.12, width: r.width * 0.34, height: 11), 0x23262B, radius: 3)
        fill(CGRect(x: r.width * 0.72, y: r.height * 0.68, width: r.width * 0.11, height: r.height * 0.19), 0xF2D34F)
        fill(CGRect(x: r.width * 0.85, y: r.height * 0.72, width: r.width * 0.1, height: r.height * 0.18), 0xF09AA8)
    }

    static let sketch = picture { r in
        fill(r, 0x1A1D23)
        fill(CGRect(x: 0, y: 0, width: r.width, height: r.height * 0.1), 0x2A2F38)
        box(CGRect(x: r.width * 0.08, y: r.height * 0.24, width: r.width * 0.22, height: r.height * 0.2), 0x3FB6A8)
        box(CGRect(x: r.width * 0.39, y: r.height * 0.24, width: r.width * 0.22, height: r.height * 0.2), 0xFF5A1F)
        box(CGRect(x: r.width * 0.7, y: r.height * 0.24, width: r.width * 0.22, height: r.height * 0.2), 0x8C7CF0)
        box(CGRect(x: r.width * 0.39, y: r.height * 0.64, width: r.width * 0.22, height: r.height * 0.22), 0xD0D0D0)
    }

    static let page = picture(CGSize(width: 200, height: 260)) { r in
        fill(r, 0xFFFFFF)
        fill(CGRect(x: 24, y: 24, width: 104, height: 14), 0x1C1C1C, radius: 2)
        fill(CGRect(x: 24, y: 46, width: 60, height: 8), 0xFF5A1F, radius: 2)
        for i in 0..<4 { fill(CGRect(x: 24, y: 70 + CGFloat(i) * 14, width: i == 3 ? 84 : 150, height: 6), 0xB9BAB8, radius: 2) }
        let bars: [CGFloat] = [26, 42, 34, 58, 50, 70]
        for (i, h) in bars.enumerated() {
            fill(CGRect(x: 28 + CGFloat(i) * 25, y: 208 - h, width: 16, height: h), i == 5 ? 0xFF5A1F : 0xC9CAC8, radius: 2)
        }
    }

    static let webcam = picture(CGSize(width: 640, height: 400)) { r in
        NSGradient(
            starting: NSColor(red: 0.3, green: 0.33, blue: 0.4, alpha: 1),
            ending: NSColor(red: 0.13, green: 0.15, blue: 0.19, alpha: 1))?.draw(in: r, angle: 300)
        fill(CGRect(x: -40, y: -40, width: r.width * 0.5, height: r.height * 0.7), 0xF4D9B0, alpha: 0.22, radius: 160)
        fill(CGRect(x: r.width * 0.68, y: r.height * 0.14, width: r.width * 0.26, height: 4), 0xFFFFFF, alpha: 0.2)
        for (i, c) in [UInt32(0xC97B4A), 0x6F8FA8, 0xD8CDB8, 0x7A6A8E, 0x5B8A78].enumerated() {
            fill(CGRect(x: r.width * (0.7 + CGFloat(i) * 0.045), y: r.height * 0.2, width: 16, height: r.height * 0.17), c, alpha: 0.6, radius: 2)
        }
        let cx = r.width * 0.46
        fill(CGRect(x: cx - 52, y: r.height * 0.25, width: 104, height: 122), 0x232A34, radius: 52)
        fill(CGRect(x: cx - 140, y: r.height * 0.6, width: 280, height: r.height * 0.6), 0x1C222B, radius: 80)
    }

    static let slide = picture { r in
        fill(r, 0x121314)
        fill(CGRect(x: r.width * 0.64, y: r.height * 0.26, width: r.height * 0.48, height: r.height * 0.48), 0xFF5A1F, radius: r.height * 0.24)
        fill(CGRect(x: r.width * 0.08, y: r.height * 0.32, width: r.width * 0.42, height: 18), 0xFFFFFF, radius: 3)
        fill(CGRect(x: r.width * 0.08, y: r.height * 0.47, width: r.width * 0.3, height: 18), 0xFFFFFF, radius: 3)
    }

    // MARK: Sample data

    private static let iso = ISO8601DateFormatter()

    private static func at(_ h: Int, _ m: Int, _ s: Int = 0) -> Date {
        Calendar.current.startOfDay(for: Date()).addingTimeInterval(Double(h * 3600 + m * 60 + s))
    }

    private static func record(
        _ id: String, _ title: String, _ start: Date, _ secs: Double, _ preview: String, _ names: [String],
        words: Int, pinned: Bool = false, quotes: Int = 0, ambient: Bool = true, encrypted: Bool = false
    ) -> MeetingSessionRecord {
        var record = MeetingSessionRecord(
            id: id, title: title, createdAt: iso.string(from: start),
            endedAt: iso.string(from: start.addingTimeInterval(secs)), status: .completed,
            captureMode: ambient ? .singleMic : .dualChannel, languageMode: .auto, durationSeconds: secs,
            speakerCount: max(1, names.count), wordCount: words, asrEngine: "", diarizerEngine: "",
            previewText: preview, directoryPath: "/nonexistent/\(id)", speakerNames: names, soundLabels: [],
            searchIndexText: preview, isPinned: pinned, isAmbient: ambient, momentCount: quotes)
        record.isEncrypted = encrypted
        return record
    }

    private static let speakers = [
        MeetingSpeaker(id: "S1", displayName: "Maya", embedding: [0.1, 0.2]),
        MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
        MeetingSpeaker(id: "S2", displayName: "Dev", embedding: [0.2, 0.3]),
    ]

    /// A 43-minute conversation: three voices taking turns, in seconds from its start.
    private static func roadmapDocument(id: String, ambient: Bool) -> MeetingTranscriptDocument {
        let lines: [(String, Double, Double, String)] = [
            ("S1", 2, 190, "If we ship meeting capture first, the timeline carries the rest."),
            ("YOU", 205, 372, "Agreed. Photos and files belong inline, right where they were said."),
            ("S2", 386, 496, "Then the capture panel has to be one keystroke away."),
            ("S1", 508, 712, "Let me put the camera on the whiteboard so everyone can see the lanes."),
            ("YOU", 728, 764, "Lane two is where photos land. They sync from the phone in a second or two."),
            ("S2", 770, 862, "And files dropped on the Mac go in at the playhead, so they sit beside what was being said."),
            ("S1", 880, 1008, "Good. Then the roadmap needs the same treatment."),
            ("YOU", 1026, 1224, "Page six has the dates we committed to."),
            ("S2", 1240, 1466, "I will send the revised Q4 roadmap after this."),
            ("S1", 1484, 1734, "Redlining the contract by Thursday, then."),
            ("YOU", 1748, 1866, "Does Continuity Camera need its own permission prompt?"),
            ("S2", 1884, 2112, "It does, the first time. After that it is just another camera."),
            ("S1", 2126, 2292, "So the timeline carries the rest."),
            ("YOU", 2330, 2440, "Photos and files belong inline."),
            ("S2", 2466, 2538, "Page six has the dates"),
        ]
        var doc = MeetingTranscriptDocument(
            id: id, title: "Roadmap sync with Maya and Dev", createdAt: iso.string(from: at(10, 10)),
            captureMode: .singleMic, speakers: speakers,
            segments: lines.enumerated().map { index, line in
                MeetingSegment(
                    id: "t\(index)", speakerId: line.0, start: line.1, end: line.2, text: line.3, channel: .mic,
                    emotion: "neutral", emotionScore: 0.6)
            },
            isAmbient: ambient)
        doc.ambientClockVersion = MeetingTranscriptDocument.currentAmbientClockVersion
        doc.metrics.durationSeconds = 2540
        doc.endedAt = iso.string(from: at(10, 10).addingTimeInterval(2540))
        return doc
    }

    private static func photo(_ id: String, at date: Date, session: String?, meeting: String? = nil) -> AmbientSyncedPhoto {
        AmbientSyncedPhoto(
            id: id, momentId: nil, capturedAt: date, receivedAt: date, kind: .whiteboard,
            dateKey: PhoneSyncVibes.dayKey(for: date, calendar: .current),
            caption: "Whiteboard: the capture flow in three lanes", ocrText: "Capture · Timeline · Search",
            attachedTo: meeting == nil ? "ambient" : "meeting", sessionId: session,
            imageURL: URL(fileURLWithPath: "/nonexistent/\(id).jpg"), bytes: 240_000, meetingId: meeting)
    }

    private static func attachment(
        _ id: String, _ name: String, _ source: AmbientLocalAttachment.Source, _ media: AmbientLocalAttachment.Media,
        ext: String, bytes: Int, at date: Date, session: String? = nil, meeting: String? = nil, seconds: Double? = nil
    ) -> AmbientLocalAttachment {
        AmbientLocalAttachment(
            id: id, source: source, media: media, displayName: name, fileExtension: ext, bytes: bytes,
            capturedAt: date, sessionId: session, meetingId: meeting, timestampSeconds: seconds,
            fileURL: URL(fileURLWithPath: "/nonexistent/\(id).\(ext)"))
    }

    /// Speech-like levels: bursts with quiet between them, the same every run.
    private static func levels(_ count: Int, seed: Double) -> [Float] {
        // Typed, and a step at a time: Swift 6.2 gives up on it otherwise.
        (0..<count).map { (i: Int) -> Float in
            let x = Double(i)
            let phrase: Double = 0.5 + 0.5 * sin(x * 0.21 + seed)
            let syllable: Double = 0.5 + 0.5 * sin(x * 0.83 + seed * 1.7)
            let noise: Double = sin(x * 12.9898 + seed * 78.233) * 43758.5453
            let grain: Double = abs(noise).truncatingRemainder(dividingBy: 1)
            let level: Double = phrase * (0.35 + 0.65 * syllable) * (0.55 + 0.45 * grain) * 1.25
            return Float(max(0.06, min(1, level)))
        }
    }

    @MainActor
    private static func baseStore() -> AppStore {
        var state = DaemonState()
        state.phase = "ready"
        state.model = ModelID.v2.rawValue
        state.modelReady = true
        state.hotkey = "fn"
        state.hotkeyActive = true
        state.accessibility = true
        state.microphone = "granted"
        var config = Config()
        config.ambientEnabled = true
        config.ambientAlbumArtEnabled = false
        config.meetingAlbumArtEnabled = false
        let store = AppStore(config: config, state: state)
        store.enhancementModels = [.senseVoice: .notDownloaded, .localVqe: .notDownloaded, .campPlus: .ready]
        store.showOnboarding = false
        store.openLoops = []
        store.fnKeyFree = true
        store.phaseLabel = "Ready"
        store.statusColor = .green
        store.setPreviewSpeakerProfiles([])
        return store
    }

    /// The Ambient tab mid-morning: a conversation being heard, an iPhone photo, a camera snap
    /// and two dropped files, with the deck in `style`.
    @MainActor
    private static func ambientStore(
        style: HardwareDeckStyle, dropTargeted: Bool = false, vaultLocked: Bool = false, muted: Bool = false
    ) -> AppStore {
        let store = baseStore()
        let now = at(10, 52, 28)
        let start = at(10, 10)
        let live = record(
            "amb-live", "Roadmap sync with Maya and Dev", start, 2540,
            "If we ship meeting capture first, the timeline carries the rest.", ["Maya", "You", "Dev"],
            words: 612, pinned: false, quotes: 2, encrypted: vaultLocked)
        let earlier = record(
            "amb-early", "Ambient — x", at(9, 12), 136, "The knock detector fired twice during standup.",
            ["Hitesh", "Pooja"], words: 172)
        let standup = MeetingTranscriptDocument(
            id: "amb-early", title: "Ambient — x", createdAt: iso.string(from: at(9, 12)), captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "S1", displayName: "Hitesh")],
            segments: [
                MeetingSegment(id: "e1", speakerId: "S1", start: 1, end: 20, text: "The knock detector fired twice during standup.", channel: .mic)
            ], isAmbient: true)
        let board = photo("PHOTO-1", at: at(10, 47), session: "amb-live")
        let attachments = vaultLocked ? [] : [
            attachment("CAM-1", "Camera snap", .cameraPhoto, .image, ext: "jpg", bytes: 412_000, at: at(10, 22, 4), session: "amb-live"),
            attachment("PDF-1", "Q4-Roadmap.pdf", .droppedFile, .pdf, ext: "pdf", bytes: 2_516_582, at: at(10, 27, 12), session: "amb-live"),
            attachment("PNG-1", "Architecture-Sketch.png", .droppedFile, .image, ext: "png", bytes: 1_153_433, at: at(9, 40)),
        ]
        store.setPreviewAmbient(
            sessions: [live, earlier],
            cues: [],
            loops: [],
            snapshot: AmbientRecordingController.Snapshot(
                isEnabled: true, phase: muted ? .privacyMuted(until: nil) : .capturingEpisode(sessionId: "amb-live"),
                routeReason: "MacBook Pro Microphone", activeEpisodeId: muted ? nil : "amb-live",
                capturingStartedAt: muted ? nil : Date().addingTimeInterval(-24)),
            timeline: AmbientTimelinePreview(
                docs: vaultLocked
                    ? ["amb-early": standup]
                    : ["amb-live": roadmapDocument(id: "amb-live", ambient: true), "amb-early": standup],
                expandedId: nil,
                syncedPhotos: vaultLocked ? [] : [board],
                photoImages: ["PHOTO-1": whiteboard],
                localAttachments: attachments,
                attachmentImages: ["CAM-1": webcam, "PDF-1": page, "PNG-1": sketch],
                withheldAttachments: vaultLocked ? 3 : 0,
                deck: AmbientDeckPreview(
                    now: now, listeningSince: muted ? nil : now.addingTimeInterval(-(42 * 60 + 18)), levels: levels(240, seed: 4),
                    phoneName: "Raj’s iPhone", phoneTimes: [at(10, 31), at(10, 38), at(10, 47), at(10, 51, 40)],
                    isDropTargeted: dropTargeted, style: style))
        )
        store.selectedTab = .ambient
        store.ambientMicPicker = micPicker()
        return store
    }

    // MARK: Ambient, in each style and appearance

    @MainActor
    func testAmbientTimelineIsDrawnInEveryStyleAndAppearance() throws {
        for style in HardwareDeckStyle.allCases {
            for dark in [true, false] {
                let store = Self.ambientStore(style: style)
                let rep = try render(
                    MainWindowView(store: store), size: Self.window, dark: dark,
                    name: "ambient_\(style.rawValue)_\(dark ? "dark" : "light")")
                XCTAssertGreaterThan(variety(rep), 24, "\(style.rawValue) \(dark ? "dark" : "light") drew nothing")
            }
        }
    }

    @MainActor
    func testAmbientDeckWithFilesDraggedOverIt() throws {
        let store = Self.ambientStore(style: .teComposer, dropTargeted: true)
        let rep = try render(MainWindowView(store: store), size: Self.window, dark: true, name: "ambient_teComposer_drop")
        XCTAssertGreaterThan(variety(rep), 24)
    }

    /// With the vault withholding the conversation, the deck shows a lock and not one word of
    /// it, and the timeline shows no attachment of it.
    @MainActor
    func testAmbientDeckWithTheVaultLockedShowsNoWords() throws {
        for style in HardwareDeckStyle.allCases {
            let store = Self.ambientStore(style: style, vaultLocked: true)
            let rep = try render(
                MainWindowView(store: store), size: Self.window, dark: true,
                name: "ambient_\(style.rawValue)_vault_locked")
            XCTAssertGreaterThan(variety(rep), 16)
        }
    }

    /// In a tall window the instruments grow a little and the rest is left as bare chassis.
    @MainActor
    func testDecksInATallWindow() throws {
        let ambient = try render(
            MainWindowView(store: Self.ambientStore(style: .teComposer)), size: CGSize(width: 1160, height: 1060),
            dark: false, name: "ambient_teComposer_tall")
        XCTAssertGreaterThan(variety(ambient), 24)
        let meeting = try render(
            MainWindowView(store: Self.liveMeetingStore(style: .monolith)), size: CGSize(width: 1000, height: 1060),
            dark: true, name: "live_meeting_monolith_tall")
        XCTAssertGreaterThan(variety(meeting), 24)
    }

    /// Muted, no lamp says it is listening and the Mute key is the one that is lit.
    @MainActor
    func testAmbientDeckWhileMuted() throws {
        for style in HardwareDeckStyle.allCases {
            let rep = try render(
                MainWindowView(store: Self.ambientStore(style: style, muted: true)), size: Self.window,
                dark: style != .alabaster, name: "ambient_\(style.rawValue)_muted")
            XCTAssertGreaterThan(variety(rep), 16)
        }
    }

    /// A window too small for the deck folds it to a rail, and the timeline keeps its room.
    @MainActor
    func testAmbientDeckFoldsToARailInASmallWindow() throws {
        let store = Self.ambientStore(style: .monolith)
        let rep = try render(
            MainWindowView(store: store), size: CGSize(width: 680, height: 400), dark: true, name: "ambient_monolith_rail")
        XCTAssertGreaterThan(variety(rep), 16)
    }

    // MARK: Live meeting

    @MainActor
    private static func liveMeetingStore(style: HardwareDeckStyle) -> AppStore {
        let store = baseStore()
        let start = Date().addingTimeInterval(-1122)
        store.setPreviewAmbient(
            sessions: [record("mtg-live", "Roadmap sync", start, 1122, "", ["Maya", "You", "Dev"], words: 900, ambient: false)],
            cues: [], loops: [],
            snapshot: AmbientRecordingController.Snapshot(isEnabled: true, phase: .pausedForManualMeeting))
        store.ambientPreview = nil
        store.isRecordingMeeting = true
        store.viewingLiveMeeting = true
        store.activeMeetingId = "mtg-live"
        store.meetingActiveTitle = "Roadmap sync"
        store.meetingActiveCaptureMode = .dualChannel
        store.meetingElapsedSeconds = 1122
        store.activeMeetingNotes = """
            Decisions
            • Meeting capture ships before timeline search.
            • Photos and files attach inline, at the moment they were shared.

            Action items
            • Dev: send the revised Q4 roadmap
            • Maya: redline the contract by Thursday

            Open questions
            • Does Continuity Camera need its own permission prompt?
            """
        store.activeMeetingMoments = [
            MeetingMoment(id: "m1", timestampSeconds: 250, windowStart: 225, windowEnd: 260, speakerNames: []),
            MeetingMoment(id: "m2", timestampSeconds: 610, windowStart: 585, windowEnd: 620, speakerNames: []),
            MeetingMoment(id: "m3", timestampSeconds: 980, windowStart: 955, windowEnd: 990, speakerNames: []),
        ]
        store.meetingLiveSegments = [
            MeetingSegment(id: "l1", speakerId: "S1", speakerLabel: "Maya", start: 1080, end: 1088, text: "Camera’s on the whiteboard now."),
            MeetingSegment(id: "l2", speakerId: "YOU", speakerLabel: "You", start: 1090, end: 1098, text: "Lane two is where photos land."),
            MeetingSegment(id: "l3", speakerId: "S2", speakerLabel: "Dev", start: 1100, end: 1108, text: "Files go in at the playhead."),
            MeetingSegment(id: "l4", speakerId: "S1", speakerLabel: "Maya", start: 1112, end: 1120, text: "Then the roadmap gets the same"),
        ]
        store.meetingSyncedMedia = [photo("PHOTO-M", at: start.addingTimeInterval(871), session: nil, meeting: "mtg-live")]
        store.meetingPhotoPreviewImages = ["PHOTO-M": whiteboard]
        store.attachments.applyPreview(
            [
                attachment("CAM-M", "Camera snap", .cameraPhoto, .image, ext: "jpg", bytes: 412_000, at: start.addingTimeInterval(724), meeting: "mtg-live", seconds: 724),
                attachment("PDF-M", "Q4-Roadmap.pdf", .droppedFile, .pdf, ext: "pdf", bytes: 2_516_582, at: start.addingTimeInterval(1022), meeting: "mtg-live", seconds: 1022),
            ],
            images: ["CAM-M": webcam, "PDF-M": page])
        store.meetingDeckPreview = MeetingDeckPreview(micLevels: levels(240, seed: 11), callLevels: levels(240, seed: 6), style: style)
        store.meetingMicPicker = micPicker()
        store.selectedTab = .home
        return store
    }

    /// Two microphones, the Mac's own in use.
    @MainActor
    private static func micPicker() -> LiveMicPickerModel {
        let state = LiveMicPickerModel.State(
            inputs: [
                LiveMicInput(id: 1, uid: "mac", name: "MacBook Pro Microphone", kind: .builtIn),
                LiveMicInput(id: 2, uid: "pods", name: "AirPods Pro", kind: .bluetooth),
                LiveMicInput(id: 3, uid: "usb", name: "Shure MV7", kind: .wired),
            ], currentID: 1, pickedID: nil)
        let picker = LiveMicPickerModel(note: "For this recording, which goes on while you switch.", read: { state }, select: { _ in })
        picker.applyPreview(state)
        return picker
    }

    @MainActor
    func testTheListOfMicrophonesIsDrawn() throws {
        for dark in [true, false] {
            let feed = DeckLevelFeed()
            feed.applyPreview([0.2, 0.55])
            let rep = try render(
                LiveMicList(picker: Self.micPicker(), feed: feed).background(dark ? Color(white: 0.16) : .white),
                size: CGSize(width: 290, height: 300), dark: dark, name: "live_mic_list_\(dark ? "dark" : "light")")
            XCTAssertGreaterThan(variety(rep), 12)
        }
    }

    @MainActor
    func testLiveMeetingIsDrawnInEveryStyleAndAppearance() throws {
        for style in HardwareDeckStyle.allCases {
            for dark in [true, false] {
                let store = Self.liveMeetingStore(style: style)
                let rep = try render(
                    MainWindowView(store: store), size: CGSize(width: 900, height: 760), dark: dark,
                    name: "live_meeting_\(style.rawValue)_\(dark ? "dark" : "light")")
                XCTAssertGreaterThan(variety(rep), 24, "\(style.rawValue) live meeting drew nothing")
            }
        }
    }

    /// Paused, and with nothing attached yet.
    @MainActor
    func testLiveMeetingWhilePausedWithNothingAttached() throws {
        for style in HardwareDeckStyle.allCases {
            let store = Self.liveMeetingStore(style: style)
            store.isMeetingPaused = true
            store.meetingSyncedMedia = []
            store.attachments.applyPreview([], images: [:])
            let rep = try render(
                MainWindowView(store: store), size: CGSize(width: 900, height: 700), dark: style == .monolith,
                name: "live_meeting_\(style.rawValue)_paused")
            XCTAssertGreaterThan(variety(rep), 24)
        }
    }

    // MARK: Playback

    @MainActor
    private static func playbackStore(style: HardwareDeckStyle, crowded: Bool = false) -> AppStore {
        let store = baseStore()
        let start = at(10, 10)
        let saved = record(
            "amb-saved", "Roadmap sync with Maya and Dev", start, 2540,
            "If we ship meeting capture first, the timeline carries the rest.", ["Maya", "You", "Dev"],
            words: 612, pinned: true, quotes: 2)
        let quotes = [
            MeetingMoment(
                id: "q1", timestampSeconds: 250, windowStart: 205, windowEnd: 372,
                sourceQuote: "Photos and files belong inline, right where they were said.", speakerNames: ["You"], segmentId: "t1"),
            MeetingMoment(
                id: "q2", timestampSeconds: 1476, windowStart: 1240, windowEnd: 1466,
                sourceQuote: "I will send the revised Q4 roadmap after this.", speakerNames: ["Dev"], segmentId: "t8"),
        ]
        store.setPreviewAmbient(
            sessions: [saved], cues: [], loops: [],
            snapshot: AmbientRecordingController.Snapshot(isEnabled: true, phase: .idleListening),
            timeline: AmbientTimelinePreview(
                docs: ["amb-saved": roadmapDocument(id: "amb-saved", ambient: true)],
                savedItems: [AmbientSavedItem(record: saved, moments: quotes)],
                playback: .init(sessionId: "amb-saved", duration: 2540, currentTime: 767, bins: levels(400, seed: 9)),
                syncedPhotos: [
                    photo("PHOTO-A", at: start.addingTimeInterval(516), session: "amb-saved"),
                    photo("PHOTO-B", at: start.addingTimeInterval(871), session: "amb-saved"),
                ] + (crowded ? (0..<5).map { photo("PHOTO-C\($0)", at: start.addingTimeInterval(880 + Double($0) * 20), session: "amb-saved") } : []),
                photoImages: ["PHOTO-A": slide, "PHOTO-B": whiteboard],
                localAttachments: [
                    attachment("CAM-A", "Camera snap", .cameraPhoto, .image, ext: "jpg", bytes: 412_000, at: start.addingTimeInterval(724), session: "amb-saved"),
                    attachment("PDF-A", "Q4-Roadmap.pdf", .droppedFile, .pdf, ext: "pdf", bytes: 2_516_582, at: start.addingTimeInterval(1022), session: "amb-saved"),
                    attachment("PNG-A", "Architecture-Sketch.png", .droppedFile, .image, ext: "png", bytes: 1_153_433, at: start.addingTimeInterval(1875), session: "amb-saved"),
                ],
                attachmentImages: ["CAM-A": webcam, "PDF-A": page, "PNG-A": sketch])
        )
        store.playbackDeckPreviewStyle = style
        store.openAmbientMoment(id: "amb-saved", at: 770, focused: true)
        return store
    }

    @MainActor
    func testPlaybackPlatterIsDrawnInEveryStyleAndAppearance() throws {
        for style in HardwareDeckStyle.allCases {
            for dark in [false, true] {
                let store = Self.playbackStore(style: style)
                let rep = try render(
                    MainWindowView(store: store), size: Self.window, dark: dark,
                    name: "playback_\(style.rawValue)_\(dark ? "dark" : "light")", settle: 1.0)
                XCTAssertGreaterThan(variety(rep), 24, "\(style.rawValue) playback drew nothing")
            }
        }
    }

    /// Seven things attached inside two minutes: each pin clears its neighbours and their times.
    @MainActor
    func testPlaybackWithPinsCrowdedTogether() throws {
        let rep = try render(
            MainWindowView(store: Self.playbackStore(style: .monolith, crowded: true)), size: Self.window, dark: false,
            name: "playback_monolith_crowded", settle: 1.0)
        XCTAssertGreaterThan(variety(rep), 24)
    }

    /// A saved meeting beside its deck: one title, one player, and the lanes under them.
    @MainActor
    func testSavedMeetingPlaybackIsDrawn() throws {
        for (style, dark) in [(HardwareDeckStyle.monolith, true), (.teComposer, false), (.alabaster, false)] {
            let store = Self.baseStore()
            var doc = Self.roadmapDocument(id: "mtg-saved", ambient: false)
            doc.status = .completed
            store.previewAudioState = (
                duration: 2540, currentTime: 767, micBins: Self.levels(400, seed: 9), sysBins: Self.levels(400, seed: 3))
            store.playbackDeckPreviewStyle = style
            store.setPreviewMeeting(
                doc: doc, notes: "",
                moments: [
                    MeetingMoment(id: "s1", timestampSeconds: 250, windowStart: 205, windowEnd: 372, speakerNames: ["You"], segmentId: "t1"),
                    MeetingMoment(id: "s2", timestampSeconds: 1476, windowStart: 1240, windowEnd: 1466, speakerNames: ["Dev"], segmentId: "t8"),
                ])
            store.selectedTab = .home
            let rep = try render(
                MainWindowView(store: store), size: CGSize(width: 1160, height: 780), dark: dark,
                name: "saved_meeting_\(style.rawValue)_\(dark ? "dark" : "light")", settle: 1.0)
            XCTAssertGreaterThan(variety(rep), 24)
        }
    }

    /// In a window too small for the deck, the slim player bar stands in for it.
    @MainActor
    func testPlaybackInASmallWindowKeepsThePlayerBar() throws {
        let rep = try render(
            MainWindowView(store: Self.playbackStore(style: .monolith)), size: CGSize(width: 680, height: 420), dark: false,
            name: "playback_small_window", settle: 1.0)
        XCTAssertGreaterThan(variety(rep), 16)
    }

    // MARK: Quick Capture

    @MainActor
    func testQuickCapturePanelIsDrawnInBothAppearances() throws {
        for dark in [true, false] {
            let store = Self.ambientStore(style: .monolith)
            let now = Self.at(10, 52, 28)
            store.attachments.applyPreview(
                [
                    Self.attachment("QC-1", "whiteboard.jpg", .droppedFile, .image, ext: "jpg", bytes: 880_000, at: Self.at(10, 50)),
                    Self.attachment("QC-2", "notes.pdf", .droppedFile, .pdf, ext: "pdf", bytes: 1_300_000, at: Self.at(10, 51)),
                    Self.attachment("QC-3", "Camera clip", .cameraVideo, .movie, ext: "mov", bytes: 14_200_000, at: Self.at(10, 52)),
                ],
                images: ["QC-1": Self.whiteboard, "QC-2": Self.page, "QC-3": Self.sketch])
            let view = QuickCapturePanelView(
                store: store, attachments: store.attachments, camera: QuickCaptureCamera(), onClose: {}, onGrabScreen: {},
                previewFrame: Self.webcam, previewNow: now)
            .padding(40)
            .background(Color(white: dark ? 0.32 : 0.62))
            let size = CGSize(
                width: QuickCaptureController.panelSize.width + 80, height: QuickCaptureController.panelSize.height + 80)
            let rep = try render(view, size: size, dark: dark, name: "quick_capture_\(dark ? "dark" : "light")")
            XCTAssertGreaterThan(variety(rep), 24)

            store.attachments.applyPreview([], images: [:])
            let empty = try render(view, size: size, dark: dark, name: "quick_capture_empty_\(dark ? "dark" : "light")")
            XCTAssertGreaterThan(variety(empty), 24)
        }
    }

    // MARK: Settings

    @MainActor
    func testSettingsPickerIsDrawnInBothAppearances() throws {
        for dark in [false, true] {
            let store = Self.baseStore()
            store.selectedTab = .settings
            store.selectedSettingsCategory = .appearance
            let rep = try render(
                MainWindowView(store: store), size: CGSize(width: 900, height: 620), dark: dark,
                name: "settings_hardware_deck_\(dark ? "dark" : "light")")
            XCTAssertGreaterThan(variety(rep), 16)

            let picker = HardwareDeckStylePicker(selection: .constant(.monolith))
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            let close = try render(
                picker, size: CGSize(width: 660, height: 200), dark: dark,
                name: "settings_picker_\(dark ? "dark" : "light")", settle: 0.2)
            XCTAssertGreaterThan(variety(close), 16)
        }
    }
}
