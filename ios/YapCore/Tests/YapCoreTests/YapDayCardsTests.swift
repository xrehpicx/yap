import CoreGraphics
import CryptoKit
import ImageIO
import PDFKit
import XCTest
@testable import YapCards
@testable import YapCore

/// What is on a Glimpse, a Postcard and a Day Sheet, and how they are drawn. `DayCardsTests` in
/// `native/` has the Mac's side.
///
/// With `YAP_CARDS_DIR` set the cards are written there, to be looked at. `YAP_CARDS_PHOTOS` names a
/// folder of photos to draw them with:
///
///     YAP_CARDS_DIR=/tmp/cards swift test --package-path ios/YapCore --filter YapGlimpsePostcardDaySheetTests
final class YapGlimpsePostcardDaySheetTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }
    /// Tuesday, December 22, 2026, at `hour`:`minute` in Lisbon.
    private func at(_ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: hour, minute: minute))!
    }
    private func date(_ hour: Int = 14, _ minute: Int = 14) -> YapCardDate {
        YapCardDate(at(hour, minute), hasTime: true, calendar: calendar, locale: locale)
    }

    // MARK: - Words

    func testWordsAreOneCleanLine() throws {
        XCTAssertNil(YapCardWords(caption: nil))
        XCTAssertNil(YapCardWords(caption: " \n\t "))
        XCTAssertEqual(YapCardWords(caption: "  The new\n\nsign\u{0007} is up ")?.printed, "The new sign is up")
        let quote = try XCTUnwrap(YapCardWords(quote: "“Then we ship it Friday.”", speaker: "Priya"))
        XCTAssertEqual(quote.printed, "“Then we ship it Friday.”")
        XCTAssertEqual(quote.speaker, "Priya")
        // An emoji of several people stays one, and a word is not cut in the middle.
        XCTAssertEqual(YapCardWords(caption: "Home 👩‍👩‍👧")?.text, "Home 👩‍👩‍👧")
        let long = try XCTUnwrap(YapCardWords(caption: String(repeating: "word ", count: 90)))
        XCTAssertLessThanOrEqual(long.text.count, YapCardWords.limit)
        XCTAssertTrue(long.text.hasSuffix("word…"), long.text)
    }

    func testOnlyANameSomebodyGaveIsPrinted() {
        for nobody in ["You", "me", "Speaker", "Speaker 2", "speaker_12", "SPEAKER-A", "S", nil, " "] where nobody != "S" {
            XCTAssertNil(YapCardWords(quote: "Hello", speaker: nobody)?.speaker, nobody ?? "nil")
        }
        for name in ["Priya", "Guestavo", "Remoulade", "Voicu", "José"] {
            XCTAssertEqual(YapCardWords(quote: "Hello", speaker: name)?.speaker, name)
        }
    }

    func testTheDateIsSaidInTheDaysOwnTimeZone() throws {
        let date = date()
        XCTAssertEqual(date.day, "2026-12-22")
        XCTAssertEqual([date.weekday, date.monthDay, date.full, date.stamp, date.year], ["Tuesday", "December 22", "December 22, 2026", "DEC 22", "2026"])
        XCTAssertEqual(date.time?.filter { !$0.isWhitespace }, "2:14PM")
        let day = try XCTUnwrap(YapCardDate(day: "2026-12-22", calendar: calendar, locale: locale))
        XCTAssertEqual(day.weekday, "Tuesday")
        XCTAssertNil(day.time)
        XCTAssertNil(YapCardDate(day: "../../etc"))
        XCTAssertEqual(YapPhotoCard(date: day, place: "  ").timeAndPlace, "")
        XCTAssertEqual(YapPhotoCard(date: day, place: "Lisbon").timeAndPlace, "Lisbon")
    }

    func testAFileIsCalledByItsDayAndNothingThatIsOnIt() {
        XCTAssertEqual(YapCardFile.glimpse.name(day: "2026-12-22"), "Glimpse-2026-12-22")
        XCTAssertEqual(YapCardFile.daySheet.name(day: "2026-12-22"), "Day-Sheet-2026-12-22")
        XCTAssertEqual(YapCardFile.postcard.name(day: "../x"), "Postcard")
    }

    // MARK: - Picking

    func testPhotosComeFromAllOverTheDayWithTheCover() {
        let photos = (0..<40).map { YapCardPhoto(id: "\($0)", at: at(8, $0 * 10), isDocument: $0 % 4 == 0, isCover: $0 == 17) }
        let picked = YapDaySheet.pick(photos.shuffled())
        XCTAssertEqual(picked.count, YapDaySheet.photoLimit)
        XCTAssertEqual(picked.map(\.at), picked.map(\.at).sorted())
        XCTAssertTrue(picked.contains { $0.id == "17" })
        XCTAssertFalse(picked.contains(where: \.isDocument), "there are pictures enough")
        XCTAssertEqual(picked.first?.id, "1")
        XCTAssertEqual(picked.last?.id, "39")
        XCTAssertEqual(Set(picked).count, picked.count)
        // A day of whiteboards still has a page, though not one full of them.
        XCTAssertEqual(YapDaySheet.pick(photos.map { YapCardPhoto(id: $0.id, at: $0.at, isDocument: true) }).count, 4)
        XCTAssertEqual(YapDaySheet.pick(Array(photos[1...3])).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(YapDaySheet.pick([]), [])
    }

    func testTheQuoteIsSomethingTheUserSingledOut() throws {
        let lines = [
            YapCardLine(id: "a", text: "Can you put the lens ring back on the deck?", speaker: "Priya", at: at(10, 0)),
            YapCardLine(id: "b", text: "Yes.", speaker: "You", at: at(10, 1)),
            YapCardLine(id: "c", text: "Then we ship the keyboard first and the deck on Friday.", speaker: "Alex", at: at(10, 2), isDecision: true),
            YapCardLine(id: "d", text: "The lighthouse closes at six, so we should leave now.", speaker: "Priya", at: at(17, 0))
        ]
        XCTAssertNil(YapDaySheet.keyQuote(from: [lines[0], lines[1], lines[3]], marks: []), "nobody singled anything out")
        XCTAssertEqual(YapDaySheet.keyQuote(from: lines, marks: [])?.speaker, "Alex")
        let marked = try XCTUnwrap(YapDaySheet.keyQuote(from: lines, marks: [at(17, 0).addingTimeInterval(6)]))
        XCTAssertEqual(marked.speaker, "Priya")
        XCTAssertNil(YapDaySheet.line(at: at(17, 2), in: lines), "a mark that long after was of something else")
        XCTAssertNil(YapDaySheet.line(at: at(16, 59), in: lines))
    }

    func testASheetDoesNotSayItsQuoteTwiceAndCountsWhatThereWas() throws {
        let quote = try XCTUnwrap(YapCardWords(quote: "The lighthouse closes at six.", speaker: nil))
        let marks = ["The lighthouse closes at six", "Tickets are in the blue bag", "Call the harbour", "Buy film", "Ask Maya"]
            .compactMap { YapDaySheet.Mark(time: "5:00 PM", text: $0) }
        let sheet = YapDaySheet(date: date(), quote: quote, marks: marks, momentCount: 1, markCount: 5, meetingCount: 2)
        XCTAssertEqual(sheet.marks.map(\.text), ["Tickets are in the blue bag", "Call the harbour", "Buy film"])
        XCTAssertEqual(sheet.summary, "1 moment · 5 marks · 2 meetings")
        XCTAssertFalse(sheet.isEmpty)
        XCTAssertTrue(YapDaySheet(date: date()).isEmpty)
    }

    /// Without a letter in it a text is the beginning of every other one.
    func testWordsWithoutALetterAreOnlyTheSameAsThemselves() throws {
        func marks(beside quote: String, _ texts: [String]) throws -> [String] {
            let words = try XCTUnwrap(YapCardWords(quote: quote, speaker: nil))
            return YapDaySheet(date: date(), quote: words, marks: texts.compactMap { YapDaySheet.Mark(time: "5:00 PM", text: $0) }).marks.map(\.text)
        }
        XCTAssertEqual(try marks(beside: "🎉🎉", ["Call the harbour", "🎉🎉", "!!"]), ["Call the harbour", "!!"])
        XCTAssertEqual(try marks(beside: "The lighthouse closes at six.", ["🎉", "the lighthouse closes"]), ["🎉"])
    }

    // MARK: - Layout

    func testPicturesFillThePageWithoutOverlappingWhateverTheirShapes() {
        var seed: UInt64 = 7
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 40) / Double(1 << 24)
        }
        for count in 0...12 {
            for _ in 0..<12 {
                let shapes = (0..<count).map { _ in 0.4 + next() * 2.4 }
                let frames = YapCardGrid.frames(shapes, width: 1040, height: 900, gap: 12)
                XCTAssertEqual(frames.count, count)
                for (place, frame) in frames.enumerated() {
                    XCTAssertGreaterThan(frame.width, 50)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.01)
                    XCTAssertLessThanOrEqual(frame.maxX, 1040.01)
                    XCTAssertLessThanOrEqual(frame.maxY, 900.01)
                    let shape = min(2.4, max(0.6, shapes[place]))
                    XCTAssertLessThan(abs(log(Double(frame.width / frame.height) / shape)), 1.1, "\(count) pictures")
                    for other in frames[(place + 1)...] {
                        XCTAssertFalse(frame.insetBy(dx: 0.1, dy: 0.1).intersects(other.insetBy(dx: 0.1, dy: 0.1)))
                    }
                }
                for row in Dictionary(grouping: frames, by: { $0.minY.rounded() }).values {
                    XCTAssertEqual(row.map(\.maxX).max() ?? 0, 1040, accuracy: 0.5)
                }
            }
        }
        XCTAssertEqual(YapCardGrid.frames([1, .nan, -3], width: 100, height: 100, gap: 4).count, 3)
        let shares = YapCardGrid.shares([0.97, 0.02, 0.01])
        XCTAssertEqual(shares.reduce(0) { $0 + $1.width }, 1, accuracy: 1e-9)
        XCTAssertGreaterThan(shares[2].width, 0.06)
    }

    // MARK: - Drawing

    private func photo(_ width: Int, _ height: Int, hue: Double, space: CFString = CGColorSpace.sRGB) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: space)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for band in 0..<8 {
            let light = 0.25 + Double(band) * 0.09
            context.setFillColor(CGColor(srgbRed: light, green: light * (0.4 + hue * 0.6), blue: light * (1 - hue * 0.7), alpha: 1))
            context.fill(CGRect(x: 0, y: height * band / 8, width: width, height: height / 8 + 1))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// Real photos to look at, when a folder of them is named.
    private func photos(_ count: Int) throws -> [CGImage] {
        if let folder = ProcessInfo.processInfo.environment["YAP_CARDS_PHOTOS"] {
            let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
                .filter { ["jpg", "jpeg", "png", "heic"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
            let found = files.prefix(count).compactMap { file in (try? Data(contentsOf: file)).flatMap { YapVisualImageProcessor.decode($0) } }
            if !found.isEmpty { return found }
        }
        return try (0..<count).map { try photo([1600, 1200, 1500][$0 % 3], [1200, 1600, 1500][$0 % 3], hue: Double($0) / Double(count)) }
    }

    private func keep(_ data: Data?, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["YAP_CARDS_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try XCTUnwrap(data).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        let cut = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        return Array(YapCardRenderer.samples(cut, side: 1).prefix(3))
    }

    /// To a step: a wider colour space rounds its own way.
    private func isPaper(_ pixel: [UInt8], _ expected: [Int]) -> Bool {
        zip(pixel, expected).allSatisfy { abs(Int($0) - $1) <= 1 }
    }

    func testAGlimpseIsDrawnOnPaperAtPrintSize() throws {
        let photos = try photos(3)
        let words = YapCardWords(caption: "The light over the harbour, a minute before it went")
        for (place, photo) in photos.enumerated() {
            for (name, card) in [
                ("words", YapPhotoCard(date: date(), place: "Lisbon", words: words)),
                ("quote", YapPhotoCard(date: date(), words: YapCardWords(quote: "Then we ship the keyboard first and the deck on Friday.", speaker: "Priya"))),
                ("plain", YapPhotoCard(date: date(), place: "Lisbon"))
            ] {
                let card = try XCTUnwrap(YapCardRenderer.glimpse(card, photo: photo))
                XCTAssertEqual(card.width, 2160, "seven inches at 300 dots")
                XCTAssertTrue(try isPaper(pixel(card, 8, 8), [0xF7, 0xF3, 0xEA]))
                try keep(YapCardRenderer.png(card), "glimpse-\(name)-\(place).png")
            }
        }
        let preview = try XCTUnwrap(YapCardRenderer.glimpse(YapPhotoCard(date: date()), photo: photos[0], scale: .preview))
        XCTAssertEqual(preview.width, 1080)
    }

    func testAPostcardHasTwoSidesOfOneSizeTheWayThePhotoIs() throws {
        let photos = try photos(3)
        for (place, photo) in photos.enumerated() {
            let isWide = photo.width >= photo.height
            for words in [YapCardWords(caption: "Wish you were here. The boats came back late, and somebody had brought oranges for everyone."), nil] {
                let card = YapPhotoCard(date: date(), place: words == nil ? nil : "Lisbon", words: words)
                for side in YapCardRenderer.Side.allCases {
                    let drawn = try XCTUnwrap(YapCardRenderer.postcard(card, photo: photo, side: side))
                    XCTAssertEqual([drawn.width, drawn.height], isWide ? [2160, 1440] : [1440, 2160])
                    XCTAssertTrue(try isPaper(pixel(drawn, 6, 6), [0xFD, 0xFB, 0xF6]))
                    try keep(YapCardRenderer.png(drawn), "postcard-\(place)-\(side.rawValue)\(words == nil ? "-empty" : "").png")
                }
            }
        }
    }

    private func sheet(_ kind: String) throws -> YapDaySheet {
        let events = [
            YapDayChord.Event(start: at(8, 10), end: at(8, 40), mood: "neutral"), .init(start: at(10), end: at(11, 15), mood: "happy"),
            .init(start: at(13, 5), end: at(13, 20), mood: "sad"), .init(start: at(14, 14), end: at(14, 14)),
            .init(start: at(17), end: at(18, 30), mood: "surprised"), .init(start: at(21), end: at(21, 10), mood: "neutral")
        ]
        let chord = YapDayChord(samples: try photos(6).map { YapCardRenderer.samples($0) }, events: events, on: at(12), calendar: calendar)
        let marks = [
            YapDaySheet.Mark(time: "10:42 AM", text: "Lens ring back on the deck before the freeze"),
            .init(time: "5:12 PM", text: "Tickets are in the blue bag, with the spare film and the small tripod that nobody uses"),
            .init(time: "9:04 PM", text: "Call the harbour")
        ].compactMap { $0 }
        let quote = YapCardWords(quote: "The lighthouse closes at six, so we should leave now.", speaker: "Priya")
        switch kind {
        case "quiet": return YapDaySheet(date: date(), chord: chord, photoCount: 2)
        case "words": return YapDaySheet(date: date(), quote: quote, marks: marks, chord: chord, momentCount: 6, markCount: 3, meetingCount: 2)
        case "marks": return YapDaySheet(date: date(), marks: marks, momentCount: 6, markCount: 3, photoCount: 5)
        default: return YapDaySheet(date: date(), quote: quote, marks: marks, chord: chord, momentCount: 6, markCount: 3, meetingCount: 2, photoCount: 14)
        }
    }

    func testADaySheetIsAPageWhateverTheDayHeld() throws {
        for (kind, count) in [("full", 9), ("full", 1), ("marks", 5), ("quiet", 2), ("words", 0)] {
            let sheet = try sheet(kind), photos = try photos(max(1, count)).prefix(count)
            let page = try XCTUnwrap(YapCardRenderer.daySheet(sheet, photos: Array(photos)))
            XCTAssertEqual(page.width, 2400, "eight inches at 300 dots")
            XCTAssertGreaterThan(page.height, 1000)
            XCTAssertLessThan(Double(page.height) / Double(page.width), 1.75)
            XCTAssertTrue(try isPaper(pixel(page, 8, page.height - 8), [0xF7, 0xF3, 0xEA]))
            try keep(YapCardRenderer.png(page), "day-sheet-\(kind)-\(count).png")
        }
    }

    func testThePDFHasItsWordsAsWordsAndNothingAboutThisDevice() throws {
        let data = try XCTUnwrap(YapCardRenderer.daySheetPDF(try sheet("full"), photos: try photos(4)))
        try keep(data, "day-sheet.pdf")
        let document = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(document.pageCount, 1)
        let text = try XCTUnwrap(document.string).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for words in ["Tuesday", "December 22", "The lighthouse closes at six", "Priya", "Call the harbour", "2 meetings"] {
            XCTAssertTrue(text.contains(words), "\(words) in \(text)")
        }
        XCTAssertEqual(document.page(at: 0)?.bounds(for: .mediaBox).width, 576)
        let about = document.documentAttributes ?? [:]
        XCTAssertNil(about[PDFDocumentAttribute.authorAttribute])
        XCTAssertEqual(about[PDFDocumentAttribute.titleAttribute] as? String, "Day Sheet 2026-12-22")
        for name in [NSUserName(), NSFullUserName(), ProcessInfo.processInfo.hostName] where name.count > 3 {
            XCTAssertNil(data.range(of: Data(name.utf8)), name)
        }
    }

    /// Where a photo was taken, with what and by whom is in its file, and in no card made from it.
    func testNothingOfThePhotosFileIsInACard() throws {
        let tagged = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(tagged, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try photo(800, 600, hue: 0.5), [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 38.7, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SecretCam", kCGImagePropertyTIFFArtist: "SecretName"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SecretNote"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(tagged, nil))
        XCTAssertNotNil((CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary])
        let photo = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        let card = YapPhotoCard(date: date())
        let files = [
            YapCardRenderer.glimpse(card, photo: photo), YapCardRenderer.postcard(card, photo: photo, side: .front),
            YapCardRenderer.postcard(card, photo: photo, side: .back), YapCardRenderer.daySheet(try sheet("quiet"), photos: [photo])
        ].map { $0.flatMap(YapCardRenderer.png) } + [YapCardRenderer.daySheetPDF(try sheet("quiet"), photos: [photo])]
        for file in files {
            let file = try XCTUnwrap(file)
            for secret in ["SecretCam", "SecretName", "SecretNote", "GPS"] { XCTAssertNil(file.range(of: Data(secret.utf8)), secret) }
            guard let made = CGImageSourceCreateWithData(file as CFData, nil),
                  let about = CGImageSourceCopyPropertiesAtIndex(made, 0, nil) as? [CFString: Any] else { continue }
            XCTAssertNil(about[kCGImagePropertyGPSDictionary])
            XCTAssertNil((about[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFMake])
        }
    }

    /// Words of any length and script, or none, never take a card down.
    func testOddWordsAndShapesAreDrawnToo() throws {
        let odd = ["ش", "مرحبا بكم في المدينة القديمة", String(repeating: "W", count: 400), "नमस्ते दुनिया", "👩‍👩‍👧‍👦🏳️‍🌈", "你好，世界", "a\u{0301}\u{0301}\u{0301}"]
        for text in odd {
            let card = YapPhotoCard(date: date(), place: text, words: YapCardWords(quote: text, speaker: text))
            for photo in [try photo(40, 4_000, hue: 0.2), try photo(4_000, 40, hue: 0.8), try photo(1, 1, hue: 0)] {
                XCTAssertNotNil(YapCardRenderer.glimpse(card, photo: photo, scale: .preview))
                XCTAssertNotNil(YapCardRenderer.postcard(card, photo: photo, side: .back, scale: .preview))
                XCTAssertNotNil(YapCardRenderer.postcard(card, photo: photo, side: .front, scale: .preview))
            }
        }
    }

    func testAnIPhonesWiderColoursAreKept() throws {
        let wide = try photo(300, 200, hue: 0.4, space: CGColorSpace.displayP3)
        XCTAssertEqual(YapCardRenderer.glimpse(YapPhotoCard(date: date()), photo: wide)?.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(YapCardRenderer.glimpse(YapPhotoCard(date: date()), photo: try photo(300, 200, hue: 0.4))?.colorSpace?.name, CGColorSpace.sRGB)
    }
}

final class YapDayChordTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }
    private func at(_ hour: Int, _ minute: Int = 0, month: Int = 12, day: Int = 22) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }
    private func patch(_ colors: [(UInt8, UInt8, UInt8, Int)]) -> [UInt8] {
        colors.flatMap { color in (0..<color.3).flatMap { _ in [color.0, color.1, color.2, 255] } }
    }

    func testTheColoursOfADayAreTheOnesItsPhotosHave() throws {
        let sea = patch([(20, 60, 140, 60), (24, 64, 144, 20), (240, 235, 225, 20)])
        let dusk = patch([(230, 110, 40, 50), (30, 24, 34, 50)])
        let tones = YapDayChord.tones(from: [sea, dusk])
        XCTAssertEqual(tones.count, 4)
        XCTAssertEqual(tones.map(\.luminance), tones.map(\.luminance).sorted(), "from dark to light")
        XCTAssertEqual(tones.reduce(0) { $0 + $1.weight }, 1, accuracy: 1e-9)
        let blue = try XCTUnwrap(tones.first { $0.blue > 120 && $0.red < 60 })
        XCTAssertEqual(blue.weight, 0.4, accuracy: 0.01, "two blues that look alike are one")
        XCTAssertEqual(YapDayChord.tones(from: [dusk, sea]), YapDayChord.tones(from: [dusk, sea]))
        XCTAssertEqual(YapDayChord.tones(from: []), [])
        XCTAssertEqual(YapDayChord.tones(from: [[], [1, 2, 3], [9, 9, 9, 0]]), [], "nothing there can be seen")
    }

    func testAPhotoCountsTheSameHoweverManyPixelsOfItThereAre() throws {
        let tones = YapDayChord.tones(from: [patch([(200, 30, 30, 4)]), patch([(30, 30, 200, 4_000)])])
        for tone in tones { XCTAssertEqual(tone.weight, 0.5, accuracy: 1e-6) }
        XCTAssertEqual(tones.count, 2)
    }

    func testNeverMoreThanFiveAndNoTwoAlike() {
        let busy = (0..<12).map { (step: Int) -> [UInt8] in
            let red = UInt8(step * 20), green = UInt8(250 - step * 20), blue = UInt8(step * 97 % 250)
            return patch([(red, green, blue, 30)])
        }
        let tones = YapDayChord.tones(from: busy)
        XCTAssertLessThanOrEqual(tones.count, YapDayChord.toneLimit)
        XCTAssertGreaterThan(tones.count, 2)
    }

    func testTheRhythmIsWhenThereWasSomething() throws {
        let chord = try XCTUnwrap(YapDayChord(
            samples: [], events: [
                .init(start: at(9), end: at(10), mood: "happy"), .init(start: at(9, 50), end: at(9, 55), mood: "sad"),
                .init(start: at(14, 40), end: at(14, 40)), .init(start: at(16), end: at(16, 10), mood: "neutral")
            ], on: at(12), calendar: calendar))
        XCTAssertEqual(chord.beats.count % 2, 0)
        XCTAssertGreaterThanOrEqual(chord.beats.count, 16)
        func beat(_ hour: Int, _ half: Int) -> YapDayChord.Beat { chord.beats[hour * 2 + half - chord.firstBeat] }
        XCTAssertEqual(beat(9, 1).level, 1, "two at once is the busiest")
        XCTAssertEqual(beat(9, 1).mood, "happy")
        XCTAssertEqual(beat(9, 0).mood, "happy")
        XCTAssertEqual(beat(11, 0).level, 0)
        XCTAssertNil(beat(14, 1).mood, "a photo has none")
        XCTAssertGreaterThan(beat(14, 1).level, 0)
        XCTAssertLessThan(beat(14, 1).level, beat(16, 0).level)
        XCTAssertTrue(chord.spoken(calendar: calendar, locale: Locale(identifier: "en_US")).hasPrefix("busiest around 9"))
        XCTAssertNil(YapDayChord(samples: [], events: [], on: at(12), calendar: calendar))
    }

    func testOnlyWhatWasOnThatDayAndTheHoursTheClocksChange() throws {
        // Began the night before and went on after midnight: each day has its own part.
        let party = YapDayChord.Event(start: at(23, 0, day: 21), end: at(1, 0), mood: "happy")
        let next = YapDayChord.rhythm([party], on: at(12), calendar: calendar)
        XCTAssertEqual(next.first, 0)
        XCTAssertEqual(next.beats.prefix(3).map { $0.level > 0 }, [true, true, false])
        XCTAssertEqual(YapDayChord.rhythm([party], on: at(12, day: 23), calendar: calendar).beats, [])
        XCTAssertEqual(YapDayChord.rhythm([party], on: at(12, day: 21), calendar: calendar).beats.suffix(3).map { $0.level > 0 }, [false, true, true])
        for (month, day) in [(3, 8), (11, 1)] {
            let whole = YapDayChord.rhythm(
                [.init(start: at(0, 0, month: month, day: day), end: at(23, 59, month: month, day: day))], on: at(12, 0, month: month, day: day),
                calendar: calendar)
            XCTAssertEqual(whole.beats.count, YapDayChord.beatsInDay)
        }
        // A clock that was wrong ends before it began.
        XCTAssertEqual(YapDayChord.Event(start: at(10), end: at(9)).end, at(10))
    }
}
