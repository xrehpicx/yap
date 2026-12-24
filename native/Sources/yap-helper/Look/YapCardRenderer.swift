import CoreGraphics
import CoreText
import Foundation
import ImageIO
#if canImport(YapCore)
import YapCore
#endif
#if canImport(UIKit)
import UIKit
private typealias CardFont = UIFont
#else
import AppKit
private typealias CardFont = NSFont
#endif

// Draws the day cards (`YapDayCards`) on paper: a Glimpse, the two sides of a Postcard, and a Day Sheet
// as a picture or as a PDF. Always in ink on paper, whatever the device looks like: what is given to
// somebody looks the same to them.
//
// It is given pictures that are in their look already, and never sees a file. What it makes is drawn
// anew, so nothing that was in a photo's file, where it was taken or with what, can be in it.
//
// Like the drawing of a look this is in the app and in no extension. The file is the same in Yap for
// iPhone and Yap for Mac, byte for byte, and tests on both sides hold it to that.

public enum YapCardRenderer {
    /// How large a card is drawn. Its layout is the same at every scale.
    public enum Scale: Equatable, Sendable {
        /// For the screen.
        case preview
        /// 300 dots to the inch at the size it is meant to be printed.
        case print

        var factor: CGFloat { self == .preview ? 1 : 2 }
    }

    // MARK: - Cards

    /// The photo, and under it one line of words with the date, the time and the place.
    public static func glimpse(_ card: YapPhotoCard, photo: CGImage, scale: Scale = .print) -> CGImage? {
        let width: CGFloat = 1080, margin: CGFloat = 56, inner = width - 2 * margin
        // A photo keeps its shape, short of a panorama or a strip.
        let shape = min(1.78, max(0.75, aspect(photo)))
        let picture = CGRect(x: margin, y: margin, width: inner, height: (inner / shape).rounded())
        let words = card.words.map { block($0.printed, font: serif(length: $0.text.count, large: 46), color: ink, lineHeight: 1.26, lines: 4) }
        let speaker = card.words?.speaker.map { block($0, font: sans(25, .regular), color: ink2) }
        let day = block(card.date.weekday, font: sans(30, .semibold), color: ink)
        let date = block(card.date.full, font: sans(30, .regular), color: ink2)
        let wordsWidth = inner - 40

        var y = picture.maxY + 46
        let wordsTop = y
        if let words {
            y += words.height(wordsWidth) + (speaker == nil ? 34 : 12)
            if let speaker { y += speaker.height(wordsWidth) + 34 }
        }
        let foot = y
        let height = (foot + 78 + margin - 10).rounded()
        return image(width: width, height: height, scale: scale, like: [photo]) { page in
            page.fill(paper, CGRect(x: 0, y: 0, width: width, height: height))
            page.picture(photo, in: picture, radius: 6)
            if let words {
                page.caret(x: margin, y: wordsTop + 9, height: 40)
                var top = wordsTop
                top += words.draw(on: page, x: margin + 28, y: top, width: wordsWidth) + 12
                speaker?.draw(on: page, x: margin + 28, y: top, width: wordsWidth)
            }
            page.rule(x: margin, y: foot, width: inner)
            let line = foot + 28
            if words == nil { page.caret(x: margin, y: line + 3, height: 32) }
            let left = words == nil ? margin + 22 : margin
            let dayWidth = day.width
            day.draw(on: page, x: left, y: line, width: inner)
            let end = block(card.timeAndPlace, font: sans(26, .regular), color: ink2, alignment: .right)
            let endWidth = min(end.width + 1, inner * 0.46)
            date.draw(on: page, x: left + dayWidth + 12, y: line, width: margin + inner - endWidth - 24 - left - dayWidth - 12)
            end.draw(on: page, x: margin + inner - endWidth, y: line + 3, width: endWidth)
        }
    }

    public enum Side: String, CaseIterable, Equatable, Hashable, Sendable {
        case front
        case back
    }

    /// Six inches by four, on its side or upright as the photo is.
    public static func postcard(_ card: YapPhotoCard, photo: CGImage, side: Side, scale: Scale = .print) -> CGImage? {
        let isWide = aspect(photo) >= 1
        let size = isWide ? CGSize(width: 1080, height: 720) : CGSize(width: 720, height: 1080)
        return image(width: size.width, height: size.height, scale: scale, like: [photo]) { page in
            page.fill(matte, CGRect(origin: .zero, size: size))
            switch side {
            case .front: front(card, photo, size, page)
            case .back: back(card, photo, size, isWide, page)
            }
        }
    }

    private static func front(_ card: YapPhotoCard, _ photo: CGImage, _ size: CGSize, _ page: Page) {
        let margin: CGFloat = 36, foot: CGFloat = 78
        page.picture(photo, in: CGRect(x: margin, y: margin, width: size.width - 2 * margin, height: size.height - margin - foot), radius: 3)
        let y = size.height - foot + 24, inner = size.width - 2 * margin
        page.caret(x: margin, y: y + 2, height: 26)
        let title = block(card.place ?? card.date.weekday, font: sans(24, .semibold), color: ink)
        let date = block(card.date.full, font: sans(22, .regular), color: ink2, alignment: .right)
        let dateWidth = min(date.width + 1, inner * 0.6)
        title.draw(on: page, x: margin + 18, y: y, width: inner - 18 - dateWidth - 20)
        date.draw(on: page, x: margin + inner - dateWidth, y: y + 1, width: dateWidth)
    }

    private static func back(_ card: YapPhotoCard, _ photo: CGImage, _ size: CGSize, _ isWide: Bool, _ page: Page) {
        let margin: CGFloat = 52
        let message: CGRect, address: CGRect
        if isWide {
            let middle = size.width * 0.56
            page.fill(hairline, CGRect(x: middle, y: margin, width: 1.5, height: size.height - 2 * margin))
            message = CGRect(x: margin, y: margin, width: middle - 2 * margin, height: size.height - 2 * margin)
            address = CGRect(x: middle + margin, y: margin, width: size.width - middle - 2 * margin, height: size.height - 2 * margin)
        } else {
            let middle = size.height * 0.52
            page.fill(hairline, CGRect(x: margin, y: middle, width: size.width - 2 * margin, height: 1.5))
            message = CGRect(x: margin, y: margin, width: size.width - 2 * margin, height: middle - 2 * margin)
            address = CGRect(x: margin, y: middle + margin, width: size.width - 2 * margin, height: size.height - middle - 2 * margin)
        }

        // The words, or room to write some.
        if let words = card.words {
            let length = words.text.count
            let text = block(words.printed, font: serif(length: length, large: 36), color: ink, lineHeight: 1.36, lines: 9)
            page.caret(x: message.minX, y: message.minY + 7, height: 32)
            let used = text.draw(on: page, x: message.minX + 22, y: message.minY, width: message.width - 22)
            if let speaker = words.speaker {
                block(speaker, font: sans(20, .regular), color: ink2)
                    .draw(on: page, x: message.minX + 22, y: message.minY + used + 12, width: message.width - 22)
            }
        } else {
            page.caret(x: message.minX, y: message.minY + 7, height: 32)
            for line in 0..<5 {
                page.rule(x: message.minX, y: message.minY + 84 + CGFloat(line) * 58, width: message.width)
            }
        }
        let when = block([card.date.weekday, card.date.monthDay].joined(separator: ", "), font: sans(20, .semibold), color: ink)
        let detail = block(card.timeAndPlace, font: sans(18, .regular), color: ink2)
        detail.draw(on: page, x: message.minX, y: message.maxY - 24, width: message.width)
        when.draw(on: page, x: message.minX, y: message.maxY - 54, width: message.width)

        // A stamp of the photo, cancelled with its date.
        let stamp = CGRect(x: address.maxX - 150, y: address.minY, width: 150, height: 180)
        page.stamp(photo, in: stamp)
        page.postmark(
            card.date, place: card.place, center: CGPoint(x: stamp.minX - 34, y: stamp.midY + 18), radius: 66, isWide: isWide)
        for line in 0..<3 {
            page.rule(x: address.minX, y: address.maxY - 4 - CGFloat(2 - line) * 62, width: line == 2 ? address.width * 0.62 : address.width)
        }
    }

    // MARK: - Day Sheet

    /// The page, and what is where on it.
    private struct SheetPlan {
        var size: CGSize
        var pictures: [CGRect]
        var quoteTop: CGFloat
        var chordTop: CGFloat
    }

    private static let sheetWidth: CGFloat = 1200
    private static let sheetMargin: CGFloat = 80
    private static let sheetGap: CGFloat = 12
    private static let sheetPictureTop: CGFloat = 248

    /// The page as a picture, 8 inches wide in print.
    public static func daySheet(_ sheet: YapDaySheet, photos: [CGImage], scale: Scale = .print) -> CGImage? {
        let plan = plan(sheet, photos)
        return image(width: plan.size.width, height: plan.size.height, scale: scale, like: photos) { draw(sheet, photos, plan, on: $0) }
    }

    /// The page as a PDF: its words are words, and stay sharp at any size.
    public static func daySheetPDF(_ sheet: YapDaySheet, photos: [CGImage]) -> Data? {
        let plan = plan(sheet, photos)
        // 72 points to the inch, 8 inches wide.
        let points = 576 / plan.size.width
        var box = CGRect(x: 0, y: 0, width: 576, height: (plan.size.height * points).rounded())
        let data = NSMutableData()
        // A title and nothing else: no author, and no name of this device.
        let about = [kCGPDFContextTitle as String: "Day Sheet \(sheet.date.day)"] as CFDictionary
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, about) else { return nil }
        // A picture that came from a file goes into a PDF as that very file, with where it was taken in
        // it. So none does: each is drawn anew first, as large as it is on the page at 300 dots.
        let clean = zip(photos, plan.pictures).compactMap { redrawn($0, for: CGSize(width: $1.width * 2, height: $1.height * 2)) }
        guard clean.count == plan.pictures.count else { return nil }
        context.beginPDFPage(nil)
        context.scaleBy(x: points, y: box.height / plan.size.height)
        draw(sheet, clean, plan, on: Page(context: context, height: plan.size.height))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// `photo` as a new JPEG of its own, no larger than it takes to fill `size`.
    private static func redrawn(_ photo: CGImage, for size: CGSize) -> CGImage? {
        let zoom = min(1, max(size.width / CGFloat(max(1, photo.width)), size.height / CGFloat(max(1, photo.height))))
        let width = max(1, Int((CGFloat(photo.width) * zoom).rounded(.up))), height = max(1, Int((CGFloat(photo.height) * zoom).rounded(.up)))
        guard let drawn = image(width: CGFloat(width), height: CGFloat(height), scale: .preview, like: [photo], { page in
            page.fill(color(0xFFFFFF), CGRect(x: 0, y: 0, width: width, height: height))
            page.context.draw(photo, in: CGRect(x: 0, y: 0, width: width, height: height))
        }) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, drawn, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination), let source = CGImageSourceCreateWithData(data, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func quoteBlock(_ words: YapCardWords) -> Block {
        block(words.printed, font: serif(length: words.text.count, large: 40), color: ink, lineHeight: 1.3, lines: 6)
    }

    private static func plan(_ sheet: YapDaySheet, _ photos: [CGImage]) -> SheetPlan {
        let inner = sheetWidth - 2 * sheetMargin
        let columns = columns(sheet, inner)
        var words: CGFloat = 0
        if let quote = sheet.quote {
            words = quoteBlock(quote).height(columns.quote) + (quote.speaker == nil ? 0 : 42)
        }
        if !sheet.marks.isEmpty { words = max(words, marksHeight(sheet.marks, columns.marks)) }
        let chord: CGFloat = sheet.chord == nil ? 0 : 218
        let foot: CGFloat = (words > 0 ? words + 56 : 0) + chord + 74
        // Three to four, as long as there are photos to fill it. Without any the page ends with its words.
        let room = sheetWidth * 4 / 3 - sheetPictureTop - foot
        let pictures = YapCardGrid.frames(photos.map { Double(aspect($0)) }, width: Double(inner), height: Double(max(360, room)), gap: Double(sheetGap))
            .map { $0.offsetBy(dx: sheetMargin, dy: sheetPictureTop) }
        let end = pictures.map(\.maxY).max() ?? sheetPictureTop - 28
        let quoteTop = end + 56
        let chordTop = words > 0 ? quoteTop + words + 56 : end + 56
        let last = sheet.chord != nil ? chordTop + chord - 56 : words > 0 ? quoteTop + words : end
        return SheetPlan(
            size: CGSize(width: sheetWidth, height: (last + 74).rounded()), pictures: pictures, quoteTop: quoteTop, chordTop: chordTop)
    }

    private static func columns(_ sheet: YapDaySheet, _ inner: CGFloat) -> (quote: CGFloat, marks: CGFloat, marksX: CGFloat) {
        guard sheet.quote != nil, !sheet.marks.isEmpty else { return (inner, inner, sheetMargin) }
        let quote = (inner * 0.54).rounded()
        return (quote, inner - quote - 64, sheetMargin + quote + 64)
    }

    private static func markBlock(_ mark: YapDaySheet.Mark) -> Block {
        block(mark.text, font: sans(23, .regular), color: ink, lineHeight: 1.3, lines: 2)
    }

    private static let markTimeWidth: CGFloat = 124

    private static func marksHeight(_ marks: [YapDaySheet.Mark], _ width: CGFloat) -> CGFloat {
        marks.reduce(0) { $0 + markBlock($1).height(width - markTimeWidth) } + CGFloat(marks.count - 1) * 22
    }

    private static func draw(_ sheet: YapDaySheet, _ photos: [CGImage], _ plan: SheetPlan, on page: Page) {
        let inner = sheetWidth - 2 * sheetMargin
        page.fill(paper, CGRect(origin: .zero, size: plan.size))

        // The day, as the journal has it: its name strong, its date beside it.
        page.caret(x: sheetMargin, y: 90, height: 62)
        let weekday = block(sheet.date.weekday, font: sans(68, .bold), color: ink)
        let dayX = sheetMargin + 26
        weekday.draw(on: page, x: dayX, y: 78, width: inner - 26)
        let room = inner - 26 - weekday.width - 20
        let date = block(sheet.date.monthDay, font: sans(68, .regular), color: ink2)
        let short = block(sheet.date.monthDay, font: sans(44, .regular), color: ink2)
        if date.width <= room {
            date.draw(on: page, x: dayX + weekday.width + 20, y: 78, width: room)
        } else {
            short.draw(on: page, x: dayX + weekday.width + 20, y: 101, width: room)
        }
        let year = block(sheet.date.year, font: sans(26, .regular), color: ink2, alignment: .right)
        year.draw(on: page, x: sheetMargin + inner - 120, y: 183, width: 120)
        block(sheet.summary, font: sans(26, .regular), color: ink2).draw(on: page, x: sheetMargin, y: 183, width: inner - 140)

        for (photo, frame) in zip(photos, plan.pictures) { page.picture(photo, in: frame, radius: 5) }

        let columns = columns(sheet, inner)
        if let quote = sheet.quote {
            let used = quoteBlock(quote).draw(on: page, x: sheetMargin, y: plan.quoteTop, width: columns.quote)
            if let speaker = quote.speaker {
                block(speaker, font: sans(23, .regular), color: ink2)
                    .draw(on: page, x: sheetMargin, y: plan.quoteTop + used + 12, width: columns.quote)
            }
        }
        var y = plan.quoteTop + 4
        for mark in sheet.marks {
            block(mark.time, font: sans(21, .regular), color: ink2).draw(on: page, x: columns.marksX, y: y + 2, width: markTimeWidth - 14)
            y += markBlock(mark).draw(on: page, x: columns.marksX + markTimeWidth, y: y, width: columns.marks - markTimeWidth) + 22
        }
        if let chord = sheet.chord {
            page.rule(x: sheetMargin, y: plan.chordTop, width: inner)
            page.chord(chord, in: CGRect(x: sheetMargin, y: plan.chordTop + 30, width: inner, height: 132))
        }
    }

    // MARK: - Files

    /// The picture as a PNG with its size in print, and nothing about where it is from.
    public static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        let about = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300] as CFDictionary
        CGImageDestinationAddImage(destination, image, about)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A few pixels of a photo, for `YapDayChord`: red, green, blue and alpha, in sRGB.
    public static func samples(_ photo: CGImage, side: Int = 24) -> [UInt8] {
        guard side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(photo, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return isDrawn ? pixels : []
    }

    // MARK: - Ink and Paper

    fileprivate static let paper = color(0xF7F3EA)
    fileprivate static let matte = color(0xFDFBF6)
    fileprivate static let ink = color(0x121212)
    fileprivate static let ink2 = color(0x121212, 0.66)
    fileprivate static let hairline = color(0x121212, 0.14)
    fileprivate static let accent = color(0xFF5A1F)

    fileprivate static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// The tones a mood has on paper, as Vibes and the timeline draw them. Ink for one nobody knows.
    fileprivate static func tone(_ mood: String?) -> CGColor {
        switch mood {
        case "neutral": return color(0x4F7A94)
        case "happy": return color(0x5E7F4A)
        case "surprised": return color(0x9A7130)
        case "sad": return color(0x6C5E98)
        case "angry": return color(0xA2493A)
        default: return color(0x121212, 0.42)
        }
    }

    private static func aspect(_ image: CGImage) -> CGFloat { CGFloat(max(1, image.width)) / CGFloat(max(1, image.height)) }

    // MARK: - Type

    private static func sans(_ size: CGFloat, _ weight: CardFont.Weight) -> CTFont {
        CardFont.systemFont(ofSize: size, weight: weight) as CTFont
    }

    /// The face quotes are set in, in Vibes as well. Smaller the more there is to say.
    private static func serif(length: Int, large: CGFloat) -> CTFont {
        let size = (length <= 60 ? large : length <= 110 ? large * 0.87 : large * 0.76).rounded()
        let plain = CardFont.systemFont(ofSize: size, weight: .regular)
        guard let descriptor = plain.fontDescriptor.withDesign(.serif) else { return plain as CTFont }
        #if canImport(UIKit)
        return CardFont(descriptor: descriptor, size: size) as CTFont
        #else
        return (CardFont(descriptor: descriptor, size: size) ?? plain) as CTFont
        #endif
    }

    private static func block(
        _ text: String, font: CTFont, color: CGColor, lineHeight: CGFloat = 1.2, lines: Int = 1, alignment: Block.Alignment = .leading
    ) -> Block {
        Block(text: text, font: font, color: color, lineHeight: lineHeight, lines: lines, alignment: alignment)
    }

    /// A few lines of one kind of text. The last one there is room for says that there was more.
    fileprivate struct Block {
        enum Alignment { case leading, center, right }

        let font: CTFont
        let lines: Int
        let alignment: Alignment
        private let step: CGFloat
        private let ascent: CGFloat
        private let string: NSAttributedString
        private let typesetter: CTTypesetter

        init(text: String, font: CTFont, color: CGColor, lineHeight: CGFloat, lines: Int, alignment: Alignment) {
            self.font = font
            self.lines = max(1, lines)
            self.alignment = alignment
            step = (CTFontGetSize(font) * lineHeight).rounded()
            ascent = CTFontGetAscent(font)
            string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            typesetter = CTTypesetterCreateWithAttributedString(string)
        }

        /// Of all of it on one line.
        var width: CGFloat { CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil)).rounded(.up) }

        func height(_ width: CGFloat) -> CGFloat { CGFloat(set(width).count) * step }

        /// In as few lines as it takes, and those about as long as each other: no word sits alone on the
        /// last one.
        private func set(_ width: CGFloat) -> [CTLine] {
            let widest = broken(width)
            // One that is cut short has none to spare.
            guard widest.isWhole, (2...4).contains(widest.lines.count) else { return widest.lines }
            var narrow = width * 0.5, wide = width, best = widest.lines
            for _ in 0..<7 {
                let middle = (narrow + wide) / 2, tried = broken(middle)
                let fits = tried.lines.allSatisfy { CTLineGetTypographicBounds($0, nil, nil, nil) <= Double(middle) + 0.5 }
                if tried.isWhole, fits, tried.lines.count == widest.lines.count {
                    wide = middle
                    best = tried.lines
                } else {
                    narrow = middle
                }
            }
            return best
        }

        private func broken(_ width: CGFloat) -> (lines: [CTLine], isWhole: Bool) {
            let length = string.length, width = Double(max(1, width))
            var set: [CTLine] = [], start = 0, isWhole = true
            while start < length, set.count < lines {
                if set.count == lines - 1 {
                    let rest = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length - start))
                    let more = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: string.attributes(at: start, effectiveRange: nil)))
                    let fits = CTLineGetTypographicBounds(rest, nil, nil, nil) <= width
                    set.append(fits ? rest : CTLineCreateTruncatedLine(rest, width, .end, more) ?? more)
                    isWhole = fits
                    break
                }
                let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, width))
                set.append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: min(count, length - start))))
                start += count
            }
            return (set, isWhole)
        }

        /// Returns how tall it was.
        @discardableResult
        func draw(on page: Page, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
            let lines = set(width)
            for (place, line) in lines.enumerated() {
                let flush: CGFloat
                switch alignment {
                // Arabic and Hebrew begin at the other edge.
                case .leading: flush = Self.isRightToLeft(line) ? 1 : 0
                case .center: flush = 0.5
                case .right: flush = 1
                }
                let shift = CGFloat(CTLineGetPenOffsetForFlush(line, flush, Double(width)))
                page.line(line, x: x + shift, baseline: y + CGFloat(place) * step + (step - CTFontGetSize(font)) / 2 + ascent * 0.97)
            }
            return CGFloat(lines.count) * step
        }

        private static func isRightToLeft(_ line: CTLine) -> Bool {
            let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            let turned = runs.filter { CTRunGetStatus($0).contains(.rightToLeft) }.reduce(0) { $0 + CTRunGetGlyphCount($1) }
            return turned * 2 > CTLineGetGlyphCount(line)
        }
    }

    // MARK: - Drawing

    private static func image(
        width: CGFloat, height: CGFloat, scale: Scale, like photos: [CGImage], _ draw: (Page) -> Void
    ) -> CGImage? {
        // The wider colours of an iPhone's photo are kept, when there are any.
        let isWide = photos.contains { $0.colorSpace?.name == CGColorSpace.displayP3 }
        guard let space = CGColorSpace(name: isWide ? CGColorSpace.displayP3 : CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: Int(width * scale.factor), height: Int(height * scale.factor), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.scaleBy(x: scale.factor, y: scale.factor)
        context.interpolationQuality = .high
        draw(Page(context: context, height: height))
        return context.makeImage()
    }

    /// A page measured from its top left corner.
    fileprivate struct Page {
        let context: CGContext
        let height: CGFloat

        private func turned(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        }

        func fill(_ color: CGColor, _ rect: CGRect, radius: CGFloat = 0) {
            context.setFillColor(color)
            guard radius > 0 else { return context.fill(turned(rect)) }
            let corner = min(radius, rect.width / 2, rect.height / 2)
            context.addPath(CGPath(roundedRect: turned(rect), cornerWidth: corner, cornerHeight: corner, transform: nil))
            context.fillPath()
        }

        func rule(x: CGFloat, y: CGFloat, width: CGFloat) { fill(hairline, CGRect(x: x, y: y, width: width, height: 1.5)) }

        /// The one orange thing on a card.
        func caret(x: CGFloat, y: CGFloat, height: CGFloat) { fill(accent, CGRect(x: x, y: y, width: 5, height: height), radius: 2.5) }

        func line(_ line: CTLine, x: CGFloat, baseline: CGFloat) {
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: x, y: height - baseline)
            CTLineDraw(line, context)
        }

        /// Fills `frame` with the middle of the photo. Of an upright one a little more is kept at the
        /// top, where faces are.
        func picture(_ photo: CGImage, in frame: CGRect, radius: CGFloat) {
            guard frame.width > 0, frame.height > 0 else { return }
            let size = CGSize(width: max(1, photo.width), height: max(1, photo.height))
            let zoom = max(frame.width / size.width, frame.height / size.height)
            let drawn = CGSize(width: size.width * zoom, height: size.height * zoom)
            let place = CGRect(
                x: frame.midX - drawn.width / 2, y: frame.minY - (drawn.height - frame.height) * 0.42, width: drawn.width, height: drawn.height)
            context.saveGState()
            context.addPath(CGPath(roundedRect: turned(frame), cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
            context.draw(photo, in: turned(place))
            context.restoreGState()
        }

        /// Perforated, with the photo inside a white rim.
        func stamp(_ photo: CGImage, in frame: CGRect) {
            let bite: CGFloat = 4.5
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 5, color: color(0x121212, 0.28))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            fill(color(0xFFFFFF), frame)
            context.setBlendMode(.destinationOut)
            context.setFillColor(color(0))
            func bites(_ length: CGFloat) -> [CGFloat] {
                let count = Int((length / (bite * 2.9)).rounded())
                return (0...count).map { CGFloat($0) * length / CGFloat(count) }
            }
            func punch(_ x: CGFloat, _ y: CGFloat) {
                context.fillEllipse(in: turned(CGRect(x: x - bite, y: y - bite, width: 2 * bite, height: 2 * bite)))
            }
            for x in bites(frame.width) {
                punch(frame.minX + x, frame.minY)
                punch(frame.minX + x, frame.maxY)
            }
            for y in bites(frame.height) {
                punch(frame.minX, frame.minY + y)
                punch(frame.maxX, frame.minY + y)
            }
            context.endTransparencyLayer()
            context.restoreGState()
            picture(photo, in: frame.insetBy(dx: 14, dy: 14), radius: 0)
        }

        /// A ring with the date in it, and three waves running over the stamp.
        func postmark(_ date: YapCardDate, place: String?, center: CGPoint, radius: CGFloat, isWide: Bool) {
            context.saveGState()
            context.setBlendMode(.multiply)
            context.setStrokeColor(color(0x121212, 0.62))
            context.setLineCap(.round)
            context.setLineWidth(2.5)
            let ring = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
            context.strokeEllipse(in: turned(ring))
            context.setLineWidth(1.25)
            context.strokeEllipse(in: turned(ring.insetBy(dx: 7, dy: 7)))
            context.setLineWidth(2.25)
            for wave in 0..<4 {
                let y = center.y - 24 + CGFloat(wave) * 16, start = center.x + radius + 6
                let path = CGMutablePath()
                for step in 0...44 {
                    let x = start + CGFloat(step) * 3
                    let point = CGPoint(x: x, y: height - (y + 4 * sin(CGFloat(step) * 0.42)))
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.addPath(path)
                context.strokePath()
            }
            context.restoreGState()
            let width = 2 * radius - 30, mark = color(0x121212, 0.74)
            let day = block(date.stamp, font: sans(22, .bold), color: mark, alignment: .center)
            day.draw(on: self, x: center.x - width / 2, y: center.y - 14, width: width)
            block(date.year, font: sans(16, .semibold), color: mark, alignment: .center)
                .draw(on: self, x: center.x - width / 2, y: center.y + 15, width: width)
            if let time = date.time {
                block(time, font: sans(14, .semibold), color: mark, alignment: .center)
                    .draw(on: self, x: center.x - width / 2, y: center.y - 36, width: width)
            }
        }

        /// The rhythm as bars, the hours under its ends, and the colours as one band.
        func chord(_ chord: YapDayChord, in frame: CGRect) {
            let band: CGFloat = 22, label: CGFloat = 34
            var top = frame.minY
            if !chord.beats.isEmpty {
                let bars = CGRect(x: frame.minX, y: top, width: frame.width, height: frame.height - band - label - 12)
                let step = bars.width / CGFloat(chord.beats.count), thick = min(12, step * 0.5)
                for (place, beat) in chord.beats.enumerated() {
                    let tall = beat.level > 0 ? max(thick, bars.height * CGFloat(beat.level)) : 4
                    let wide = beat.level > 0 ? thick : 4
                    let x = bars.minX + (CGFloat(place) + 0.5) * step - wide / 2
                    let color = beat.level > 0 ? tone(beat.mood) : YapCardRenderer.color(0x121212, 0.2)
                    fill(color, CGRect(x: x, y: bars.maxY - tall, width: wide, height: tall), radius: wide / 2)
                }
                top = bars.maxY + 8
                if let hours = chord.hours() {
                    let font = sans(19, .regular)
                    block(hours.from, font: font, color: ink2).draw(on: self, x: frame.minX, y: top, width: frame.width / 2)
                    block(hours.to, font: font, color: ink2, alignment: .right).draw(on: self, x: frame.midX, y: top, width: frame.width / 2)
                }
            }
            guard !chord.tones.isEmpty else { return }
            let strip = CGRect(x: frame.minX, y: frame.maxY - band, width: frame.width, height: band)
            context.saveGState()
            context.addPath(CGPath(roundedRect: turned(strip), cornerWidth: band / 2, cornerHeight: band / 2, transform: nil))
            context.clip()
            var x = strip.minX
            for share in YapCardGrid.shares(chord.tones.map(\.weight)) {
                let tone = chord.tones[share.offset]
                let width = strip.width * CGFloat(share.width)
                let hex = UInt32(tone.red) << 16 | UInt32(tone.green) << 8 | UInt32(tone.blue)
                // A hair wider than it is, so that no paper shows between two.
                fill(YapCardRenderer.color(hex), CGRect(x: x, y: strip.minY, width: width + 1, height: band))
                x += width
            }
            context.restoreGState()
        }
    }
}

// MARK: - Layout

public enum YapCardGrid {
    /// Pictures in rows that all end at the same edges, in the order they come, as near to `height` as
    /// can be had without cutting much off any of them.
    public static func frames(_ aspects: [Double], width: Double, height: Double, gap: Double) -> [CGRect] {
        // More than this no page has.
        let shapes = aspects.prefix(12).map { min(2.4, max(0.6, $0.isFinite && $0 > 0 ? $0 : 1)) }
        guard !shapes.isEmpty, width > 0, height > 0 else { return [] }
        var best: (rows: [Range<Int>], cost: Double, heights: [Double])?
        // Every way to cut them into rows: a bit says whether one begins after a picture.
        for cuts in 0..<(1 << (shapes.count - 1)) {
            var rows: [Range<Int>] = [], start = 0
            for place in 0..<shapes.count where place == shapes.count - 1 || cuts & (1 << place) != 0 {
                rows.append(start..<(place + 1))
                start = place + 1
            }
            let heights = rows.map { row in (width - gap * Double(row.count - 1)) / shapes[row].reduce(0, +) }
            let room = height - gap * Double(rows.count - 1)
            guard room > 0 else { continue }
            let total = heights.reduce(0, +), tallest = heights.max() ?? 1, lowest = heights.min() ?? 1
            // Nothing cut off is worth the most. Then rows that are not too different.
            let cost = abs(log(total / room)) + 0.4 * log(tallest / lowest)
            if best.map({ cost < $0.cost - 1e-9 }) ?? true { best = (rows, cost, heights) }
        }
        guard let best else { return [] }
        let room = height - gap * Double(best.rows.count - 1)
        // Rather a shorter page than a photo that is mostly cut away.
        let stretch = min(1.12, room / best.heights.reduce(0, +))
        var frames: [CGRect] = [], y = 0.0
        for (row, tall) in zip(best.rows, best.heights) {
            var x = 0.0
            for place in row {
                let wide = place == row.upperBound - 1 ? width - x : shapes[place] * tall
                frames.append(CGRect(x: x, y: y, width: wide, height: tall * stretch))
                x += wide + gap
            }
            y += tall * stretch + gap
        }
        return frames
    }

    /// How wide each colour is in a band: by its share, and never too narrow to be seen.
    public static func shares(_ weights: [Double], least: Double = 0.08) -> [(offset: Int, width: Double)] {
        guard !weights.isEmpty else { return [] }
        let kept = weights.map { max(least, $0.isFinite ? $0 : 0) }
        let sum = kept.reduce(0, +)
        return kept.enumerated().map { ($0.offset, $0.element / sum) }
    }
}
