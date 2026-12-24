import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// Glimpse, Postcard, Day Sheet and Day Chord on the Mac: that they are the iPhone's own drawing, that nothing
/// sealed is on one, and that the first lock takes the window, its pictures and its files.
/// `YapDayCardsTests` and `YapDayCardGateTests` have the iPhone's side.
///
/// With `YAP_PREVIEW_DIR` set the windows are written there, to be looked at.
@MainActor
final class GlimpsePostcardDaySheetTests: XCTestCase {
    private var tmp: URL!
    private let start = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22))!
    private static let iso = ISO8601DateFormatter()

    /// The Mac's locks, as a test turns them.
    private final class Locks: @unchecked Sendable {
        private let lock = NSLock()
        private var state = MacSystemPrivacy.open
        let epoch = MacPrivacyEpoch()
        var now: MacSystemPrivacy {
            get { lock.withLock { state } }
            set { lock.withLock { state = newValue } }
        }
        func pass() -> MacPrivacyPass? { MacPrivacyPass(privacy: { self.now }, epoch: { self.epoch.count }) }
    }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-day-cards-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
        DayCardStaging.removeAll()
    }

    private func at(_ hour: Int, _ minute: Int = 0) -> Date { start.addingTimeInterval(Double(hour * 3_600 + minute * 60)) }

    private func moment(_ id: String, _ from: Date, minutes: Double, encrypted: Bool = false) throws -> AmbientTimelineMoment {
        var record = MeetingSessionRecord(
            id: id, title: "Talk \(id)", createdAt: Self.iso.string(from: from), endedAt: Self.iso.string(from: from.addingTimeInterval(minutes * 60)),
            status: .completed, captureMode: .singleMic, languageMode: .auto, durationSeconds: minutes * 60, speakerCount: 2, wordCount: 90,
            asrEngine: "", diarizerEngine: "", previewText: "", directoryPath: "/nonexistent/\(id)", speakerNames: ["Priya"], soundLabels: [],
            searchIndexText: "", isPinned: false, isAmbient: true, momentCount: 0)
        record.isEncrypted = encrypted
        return try XCTUnwrap(AmbientTimelineStore.moments(from: [record]).first)
    }

    private func picture(_ hue: CGFloat, _ size: CGSize = CGSize(width: 1_200, height: 900)) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let colors = [NSColor(hue: hue, saturation: 0.35, brightness: 0.95, alpha: 1).cgColor, NSColor(hue: hue, saturation: 0.8, brightness: 0.35, alpha: 1).cgColor]
        let sky = try XCTUnwrap(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1]))
        context.drawLinearGradient(sky, start: CGPoint(x: 0, y: size.height), end: .zero, options: [])
        return try XCTUnwrap(context.makeImage())
    }

    private func photo(_ id: String, _ date: Date, hue: CGFloat = 0.6, session: String? = nil, caption: String? = nil) throws -> AmbientSyncedPhoto {
        let url = tmp.appendingPathComponent("\(id).jpg")
        try XCTUnwrap(MediaImages.encode(picture(hue), as: "jpg")).data.write(to: url)
        return AmbientSyncedPhoto(
            id: id, momentId: nil, capturedAt: date, receivedAt: date, kind: .ambientPhoto, dateKey: "2026-12-22", caption: caption,
            ocrText: nil, attachedTo: "ambient", sessionId: session, imageURL: url, bytes: 1)
    }

    private func attachment(_ id: String, _ date: Date) throws -> AmbientLocalAttachment {
        let url = tmp.appendingPathComponent("\(id).jpg")
        try XCTUnwrap(MediaImages.encode(picture(0.3), as: "jpg")).data.write(to: url)
        return AmbientLocalAttachment(
            id: id, source: .droppedFile, media: .image, displayName: "Harbour", fileExtension: "jpg", bytes: 1, capturedAt: date, sessionId: nil,
            meetingId: nil, timestampSeconds: nil, fileURL: url)
    }

    private func quote(_ text: String, _ seconds: Double, note: String? = nil) -> MeetingMoment {
        MeetingMoment(id: text, timestampSeconds: seconds, windowStart: 0, windowEnd: 0, userNote: note, sourceQuote: text, speakerNames: ["Priya"])
    }

    private func wait(_ model: DayCardModel, until isDone: (DayCardModel) -> Bool) {
        let end = Date().addingTimeInterval(60)
        while !isDone(model), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(isDone(model))
    }

    // MARK: -

    func testTheCardsAreTheOnesTheIPhoneDraws() throws {
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        for (mac, phone) in [
            ("YapDayCards", "YapCore/Look/YapDayCards"), ("YapCardRenderer", "YapCards/YapCardRenderer"),
            ("YapDayChordStrip", "YapCards/YapDayChordStrip")
        ] {
            XCTAssertEqual(
                try Data(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/Look/\(mac).swift")),
                try Data(contentsOf: root.appendingPathComponent("ios/YapCore/Sources/\(phone).swift")), "\(mac): one file, twice")
        }
    }

    func testASealedMomentIsOnNoSheetAndNoChord() throws {
        let open = try moment("open", at(9), minutes: 20), sealed = try moment("sealed", at(15), minutes: 60, encrypted: true)
        let closing = try moment("closing", at(18), minutes: 10)
        let secret = "We sell the boat to Hitesh."
        let source = DayCardSource(
            day: start, items: [.moment(open), .moment(sealed), .moment(closing), .photo(try photo("ALONE", at(12)))],
            photos: ["open": [try photo("IN", at(9, 5))], "sealed": [try photo("SEALED", at(15, 5))]],
            quotes: ["open": [quote("The lighthouse closes at six.", 30)], "sealed": [quote(secret, 30)], "closing": [quote(secret, 30)]],
            sealing: ["closing"])
        XCTAssertEqual(source.pictures.map(\.id), ["IN", "ALONE"])
        XCTAssertEqual(source.sessionIDs, ["open"])
        XCTAssertFalse(source.events.contains { $0.start >= at(14) }, "not even that there was one")
        let sheet = source.sheet(chord: nil, hasQuote: true)
        XCTAssertEqual([sheet.momentCount, sheet.photoCount, sheet.markCount], [1, 2, 1])
        XCTAssertEqual(sheet.quote?.text, "The lighthouse closes at six.")
        XCTAssertFalse("\(source) \(sheet)".contains("Hitesh"))
        let quiet = source.sheet(chord: nil, hasQuote: false)
        XCTAssertNil(quiet.quote)
        XCTAssertEqual(quiet.marks, [])
        XCTAssertTrue(DayCardSource(day: start, items: [.moment(sealed)]).isEmpty)
    }

    func testAPhotoWithALockOfItsOwnIsNotReadAndGivesNoColour() throws {
        let photo = try photo("LOCKED", at(12)), picture = DayCardSource.Picture(photo)
        let attached = try attachment("LOCKED-TOO", at(13)), open = try self.photo("BESIDE", at(9))
        let items: [AmbientTimelineItem] = [.photo(photo), .attachment(attached)]
        let previews = [photo.id: YapCardImage(image: try self.picture(0.1)), attached.id: YapCardImage(image: try self.picture(0.1))]
        XCTAssertNotNil(picture.read(maxPixels: 64))
        let before = DayCardSource(day: start, items: items)
        XCTAssertEqual(before.pictures.map(\.id), ["LOCKED", "LOCKED-TOO"])
        for (id, file) in [(photo.id, photo.imageURL), (attached.id, attached.fileURL)] {
            try Data("{}".utf8).write(to: MediaMomentFiles(id: id, media: file).vault)
        }
        XCTAssertNil(picture.read(maxPixels: 64))
        let source = DayCardSource(day: start, items: items)
        XCTAssertTrue(source.isEmpty, "a day with nothing else has no chord and no sheet")
        XCTAssertNil(source.chord(previews: previews) { true })
        let mixed = DayCardSource(day: start, items: items + [.photo(open)])
        XCTAssertEqual(mixed.picked.map(\.id), ["BESIDE"])
        XCTAssertEqual(mixed.events.map(\.start), [at(9)], "not even that there was one")
        XCTAssertEqual(mixed.sheet(chord: nil, hasQuote: true).photoCount, 1)
        // Locked after the day was read: what is decoded of it already is no way round.
        XCTAssertEqual(before.chord(previews: previews) { true }?.tones, [])
        let model = DayCardModel(.photo(picture, as: .glimpse, place: nil), pass: try XCTUnwrap(Locks().pass()), previews: previews)
        wait(model) { $0.isFailed }
        XCTAssertEqual(model.faces, [])
        XCTAssertNil(DayCardSource(day: start, items: [.photo(try self.photo("OPEN", at(12)))]).chord { false }, "nothing once it is locked")
    }

    func testThereIsNoLeaveToMakeACardWhileAnythingIsLocked() throws {
        let desk = DayCardDesk.shared, before = desk.pass
        defer { desk.pass = before }
        XCTAssertNil(before(), "none until the app has said how to ask")
        let picture = DayCardSource.Picture(try photo("P", at(12)))
        let locks = Locks()
        desk.pass = locks.pass
        for closed in [
            MacSystemPrivacy(privacyLocked: true, vaultLocked: false, macLocked: false), .init(privacyLocked: false, vaultLocked: true, macLocked: false),
            .init(privacyLocked: false, vaultLocked: false, macLocked: true)
        ] {
            locks.now = closed
            desk.open(.photo(picture, as: .glimpse, place: nil), store: nil)
            XCTAssertFalse(desk.isOpen)
            XCTAssertNil(desk.model)
        }
    }

    func testTheFirstLockTakesTheCardItsPicturesAndItsFiles() throws {
        let locks = Locks()
        let picture = DayCardSource.Picture(try photo("P", at(12), caption: "The light over the harbour"))
        for how in ["mute", "epoch", "withdrawn"] {
            locks.now = .open
            let model = DayCardModel(.photo(picture, as: .postcard, place: ("Lisbon", true)), pass: try XCTUnwrap(locks.pass()))
            var isClosed = false
            model.onEnd = { isClosed = true }
            XCTAssertEqual([model.words, model.place], ["The light over the harbour", "Lisbon"])
            wait(model) { $0.faces.count == 2 }
            switch how {
            case "mute": locks.now.privacyLocked = true
            // On and off again before anybody looked.
            case "epoch": locks.epoch.advance()
            default: NotificationCenter.default.post(name: AmbientPhotoImageCache.withdrawn, object: Set(["P"]))
            }
            NSPasteboard.general.clearContents()
            model.copy()
            wait(model) { $0.isOver }
            XCTAssertTrue(isClosed, how)
            XCTAssertEqual(model.faces, [], how)
            XCTAssertEqual(model.words + model.place + (model.knownPlace ?? ""), "", how)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertNil(NSPasteboard.general.data(forType: .png), how)
        }
        let urls = try XCTUnwrap(DayCardStaging.stage([Data("a".utf8), Data("b".utf8)], name: "Postcard-2026-12-22", ext: "png"))
        XCTAssertEqual(urls.map(\.lastPathComponent), ["Postcard-2026-12-22-1.png", "Postcard-2026-12-22-2.png"])
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: DayCardStaging.root.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o077, 0)
        let count = DayCardDesk.shared.closings
        DayCardDesk.shared.privacyClosed()
        XCTAssertEqual(DayCardDesk.shared.closings, count + 1)
        for url in urls { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    /// Locked, redacted or removed: a picture attached on this Mac is told of under another name than a photo,
    /// and either may be told of on any thread.
    func testAWithdrawnPictureTakesItsCardAndItsDayWhicheverThreadSaysSo() throws {
        let attached = try attachment("A", at(12)), picture = try XCTUnwrap(DayCardSource.Picture(attached))
        let day = DayCardSource(day: start, items: [.attachment(attached), .photo(try photo("P", at(9)))])
        let pass = try XCTUnwrap(Locks().pass())
        for (name, id) in [(AmbientAttachmentThumbnailCache.withdrawn, "A"), (AmbientPhotoImageCache.withdrawn, "P")] {
            for isOnMain in [true, false] {
                let subjects: [DayCardModel.Subject] = id == "A" ? [.photo(picture, as: .glimpse, place: nil), .day(day)] : [.day(day)]
                for subject in subjects {
                    let model = DayCardModel(subject, pass: pass)
                    wait(model) { !$0.faces.isEmpty }
                    NotificationCenter.default.post(name: name, object: Set(["SOMETHING-ELSE"]))
                    XCTAssertFalse(model.isOver)
                    if isOnMain {
                        NotificationCenter.default.post(name: name, object: Set([id]))
                        XCTAssertTrue(model.isOver, "before anything else is drawn")
                    } else {
                        DispatchQueue.global().async { NotificationCenter.default.post(name: name, object: Set([id])) }
                        wait(model) { $0.isOver }
                    }
                    XCTAssertEqual(model.faces, [])
                }
            }
        }
    }

    func testWhatACrashLeftGoesWhenYapStartsAndNothingOfAYapThatRuns() throws {
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        let left = FileManager.default.temporaryDirectory.appendingPathComponent("yap-cards-\(ended.processIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: left) }
        let mine = try XCTUnwrap(DayCardStaging.stage([Data("a".utf8)], name: "Glimpse-2026-12-22", ext: "png")?.first)
        DayCardStaging.removeLeftovers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path))
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let app = try String(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/App.swift"), encoding: .utf8)
        let launch = app.components(separatedBy: "func applicationDidFinishLaunching(").last?.components(separatedBy: "\n    }\n").first
        XCTAssertTrue(try XCTUnwrap(launch).contains("DayCardStaging.removeLeftovers()"))
    }

    func testTheAppAsksTheRealLocksAndTellsTheDeskOfEveryOne() throws {
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let app = try String(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/App.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("DayCardDesk.shared.pass = pass"))
        let closing = try XCTUnwrap(app.components(separatedBy: "private func systemPrivacyClosed() {").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(closing.contains("DayCardDesk.shared.privacyClosed()"))
        for file in ["DayCardDesk", "DayCardSource", "YapCardRenderer", "YapDayCards", "YapDayChordStrip"] {
            let source = try String(contentsOf: root.appendingPathComponent("native/Sources/yap-helper/Look/\(file).swift"), encoding: .utf8)
            for word in ["URLSession", "URLRequest", "import Network", "http", "Log."] { XCTAssertFalse(source.contains(word), "\(word) in \(file)") }
        }
    }

    // MARK: - To Look At

    private func render(_ model: DayCardModel, _ size: CGSize, dark: Bool, _ name: String) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: DayCardView(model: model).frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let folder = ProcessInfo.processInfo.environment["YAP_PREVIEW_DIR"], !folder.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    func testTheWindowsAreDrawnInBothAppearances() throws {
        let locks = Locks(), pass = try XCTUnwrap(locks.pass())
        var previews: [String: YapCardImage] = [:]
        let named = ProcessInfo.processInfo.environment["YAP_CARDS_PHOTOS"].map { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".jpg") }.sorted().map { "\(folder)/\($0)" }
        } ?? []
        let photos = try (0..<8).map { try photo("P\($0)", at(8 + $0, 20), hue: CGFloat($0) / 8, caption: $0 == 0 ? "The light over the harbour, a minute before it went" : nil) }
        for (photo, file) in zip(photos, named) {
            previews[photo.id] = MediaImages.read(URL(fileURLWithPath: file)).flatMap { MediaImages.decode($0, maxPixels: 1_600) }.map(YapCardImage.init(image:))
        }
        for (kind, place) in [(DayCardModel.Kind.glimpse, ("Lisbon", true)), (.postcard, ("Home", false))] {
            let model = DayCardModel(.photo(.init(photos[0]), as: kind, place: place), pass: pass, previews: previews)
            wait(model) { !$0.faces.isEmpty }
            XCTAssertEqual(model.place, place.1 ? "Lisbon" : "", "only a town is there by itself")
            for dark in [false, true] { try render(model, CGSize(width: 600, height: 720), dark: dark, "mac-\(kind.rawValue)-\(dark ? "dark" : "light")") }
        }
        let day = DayCardSource(
            day: start, items: photos.map(AmbientTimelineItem.photo) + [.moment(try moment("a", at(9), minutes: 40)), .moment(try moment("b", at(17), minutes: 80))],
            quotes: ["a": [quote("Lens ring back on the deck before the freeze", 200, note: "Lens ring, before the freeze")], "b": [quote("The lighthouse closes at six, so we should leave now.", 60)]])
        let model = DayCardModel(.day(day), pass: pass, previews: previews)
        wait(model) { !$0.faces.isEmpty }
        for dark in [false, true] { try render(model, CGSize(width: 620, height: 860), dark: dark, "mac-day-sheet-\(dark ? "dark" : "light")") }
        try render(model, CGSize(width: 480, height: 520), dark: false, "mac-day-sheet-smallest")
        // Locked while it is up: what is left of it is an empty window, for the moment before it goes.
        locks.now.privacyLocked = true
        model.showsWords = false
        XCTAssertTrue(model.isOver)
        try render(model, CGSize(width: 620, height: 860), dark: false, "mac-day-sheet-locked")
    }
}
