import CoreGraphics
import Foundation
import Vision

// MARK: - Redaction: where, how it is drawn, and which words go with it

/// The rectangles the user covered in one photo. Kept beside the untouched original, so a
/// redaction can be changed or taken away. Holds no word of what was covered.
struct MediaRedactionRecipe: Codable, Equatable, Sendable {
    var version = 1
    /// `0...1` of the upright picture, from its top left corner.
    var rects: [CGRect]
    /// The extension the original had, when the redacted copy has another.
    var originalExtension: String
    /// What every version of an edited iPhone photo shares, so that a new version of a redacted
    /// photo is redacted as well.
    var momentId: String?
}

enum MediaRedactionGeometry {
    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Smaller than this and it was a click, not a rectangle.
    static let minimumSide: CGFloat = 0.004

    /// A rectangle in a view of `size` (from its top left corner) as a part of the picture that
    /// fills it, held inside the picture.
    static func normalized(_ rect: CGRect, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let standard = rect.standardized
        return clamped(CGRect(
            x: standard.minX / size.width, y: standard.minY / size.height,
            width: standard.width / size.width, height: standard.height / size.height))
    }

    static func clamped(_ rect: CGRect) -> CGRect {
        let inside = rect.standardized.intersection(unit)
        return inside.isNull ? .zero : inside
    }

    static func isDrawable(_ rect: CGRect) -> Bool {
        rect.width >= minimumSide && rect.height >= minimumSide
    }

    /// The whole pixels `rect` touches, from the top left corner. Rounded outwards: a pixel
    /// that is partly covered is covered.
    static func pixels(_ rect: CGRect, width: Int, height: Int) -> CGRect {
        let inside = clamped(rect)
        guard inside.width > 0, inside.height > 0, width > 0, height > 0 else { return .zero }
        // A millionth of a pixel is arithmetic, not something drawn.
        let noise: CGFloat = 1e-6
        let left = (inside.minX * CGFloat(width) + noise).rounded(.down)
        let top = (inside.minY * CGFloat(height) + noise).rounded(.down)
        let right = min(CGFloat(width), (inside.maxX * CGFloat(width) - noise).rounded(.up))
        let bottom = min(CGFloat(height), (inside.maxY * CGFloat(height) - noise).rounded(.up))
        return CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
    }

    /// Vision measures from the bottom left corner; the viewer from the top left.
    static func fromVision(_ box: CGRect) -> CGRect {
        clamped(CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
    }

    /// `rect` with each edge pulled to the edge of a nearby text line or face, and grown over
    /// one it already covers most of, so no strip of a letter is left showing. Never smaller
    /// than what was drawn by more than `tolerance`.
    static func snapped(_ rect: CGRect, to candidates: [CGRect], tolerance: CGFloat = 0.012) -> CGRect {
        var left = rect.minX, right = rect.maxX, top = rect.minY, bottom = rect.maxY
        func pull(_ edge: CGFloat, to target: CGFloat) -> CGFloat? { abs(edge - target) <= tolerance ? target : nil }
        for candidate in candidates {
            let overlap = rect.intersection(candidate)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let covered = (overlap.width * overlap.height) / max(candidate.width * candidate.height, .ulpOfOne)
            if covered >= 0.6 {
                left = min(left, candidate.minX)
                right = max(right, candidate.maxX)
                top = min(top, candidate.minY)
                bottom = max(bottom, candidate.maxY)
                continue
            }
            // A few words of a line: the whole height of it, and only the words drawn over.
            if overlap.height >= candidate.height * 0.4 {
                top = min(top, candidate.minY)
                bottom = max(bottom, candidate.maxY)
            }
            if let snap = pull(rect.minX, to: candidate.minX) { left = min(left, snap) }
            if let snap = pull(rect.maxX, to: candidate.maxX) { right = max(right, snap) }
            if let snap = pull(rect.minY, to: candidate.minY) { top = min(top, snap) }
            if let snap = pull(rect.maxY, to: candidate.maxY) { bottom = max(bottom, snap) }
        }
        return clamped(CGRect(x: left, y: top, width: right - left, height: bottom - top))
    }
}

enum MediaRedactionRenderer {
    /// `image` with every rectangle filled solid black. The pixels underneath are replaced, not
    /// blurred, dimmed or layered over: nothing of them is in what comes back. Nil when it could
    /// not be drawn, and then nothing may be shared in its place.
    static func flatten(_ image: CGImage, rects: [CGRect]) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.interpolationQuality = .none
        context.draw(image, in: bounds)
        context.setBlendMode(.copy)
        context.setShouldAntialias(false)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in rects {
            let pixels = MediaRedactionGeometry.pixels(rect, width: image.width, height: image.height)
            guard pixels.width > 0 else { continue }
            context.fill(CGRect(
                x: pixels.minX, y: CGFloat(image.height) - pixels.maxY, width: pixels.width, height: pixels.height))
        }
        return context.makeImage()
    }

    /// A coarse picture of `image`, for the mosaic drawn while redacting. Only ever on screen:
    /// what is kept, copied, shared or exported is `flatten`.
    static func mosaic(_ image: CGImage, cells: Int = 48) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = min(1, Double(cells) / Double(longest))
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

// MARK: - Words

/// A word read in a picture and where it is.
struct MediaRecognizedWord: Equatable, Sendable {
    var text: String
    /// `0...1` of the picture, from its top left corner.
    var box: CGRect
    /// Which line of the picture it is in.
    var line: Int
}

enum MediaRedactionText {
    /// Less than this of the picture is arithmetic, not an overlap: edges that only meet.
    private static let noise: CGFloat = 1e-6

    /// Whether a rectangle covers any of `word`, which then must not be told anywhere: the rest of
    /// a long number would give away most of it. A word with no size of its own is covered by
    /// whatever reaches it.
    static func isCovered(_ word: MediaRecognizedWord, by rects: [CGRect]) -> Bool {
        let hasSize = word.box.width > noise && word.box.height > noise
        return rects.contains { rect in
            let overlap = rect.intersection(word.box)
            return !overlap.isNull && (!hasSize || (overlap.width > noise && overlap.height > noise))
        }
    }

    /// The runs of letters and digits in `text`, in one form: `Total:` and `TOTAL` are the same.
    static func parts(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// `stored` with every word that was covered taken out, wherever it stands in it.
    ///
    /// It fails closed. A word is kept only when this Mac read it in the part of the picture
    /// that still shows, and did not read it in a part that is covered: a word the iPhone read
    /// and this Mac did not could be the covered one, misread. With nothing read at all
    /// (`words` nil or empty) nothing is kept.
    static func stripped(_ stored: String?, words: [MediaRecognizedWord]?, rects: [CGRect]) -> String? {
        guard let stored else { return nil }
        guard !rects.isEmpty else { return stored }
        guard let words, !words.isEmpty else { return nil }
        var covered = Set<String>(), visible = Set<String>()
        for word in words {
            if isCovered(word, by: rects) {
                covered.formUnion(parts(word.text))
            } else {
                visible.formUnion(parts(word.text))
            }
        }
        let lines = stored.components(separatedBy: .newlines).compactMap { line -> String? in
            let kept = line.split(whereSeparator: \.isWhitespace).filter { token in
                parts(String(token)).allSatisfy { visible.contains($0) && !covered.contains($0) }
            }
            // A line of nothing but punctuation says nothing.
            guard kept.contains(where: { !parts(String($0)).isEmpty }) else { return nil }
            return kept.joined(separator: " ")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The words of a picture as text, one line of it per line.
    static func text(_ words: [MediaRecognizedWord]) -> String? {
        var lines: [(line: Int, words: [String])] = []
        for word in words {
            if lines.last?.line == word.line { lines[lines.count - 1].words.append(word.text) } else {
                lines.append((word.line, [word.text]))
            }
        }
        let joined = lines.map { $0.words.joined(separator: " ") }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

/// Reads and finds things in a picture with Vision, on this Mac. Never on the main thread.
enum MediaVision {
    /// Every word in `image` with its place. Nil when Vision could not read it at all: its accurate
    /// reader needs disk space and a free Neural Engine, so its other one is asked when it fails.
    static func words(in image: CGImage) -> [MediaRecognizedWord]? {
        words(in: image, level: .accurate) ?? words(in: image, level: .fast)
    }

    private static func words(in image: CGImage, level: VNRequestTextRecognitionLevel) -> [MediaRecognizedWord]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        var words: [MediaRecognizedWord] = []
        for (line, observation) in (request.results ?? []).enumerated() {
            guard let read = observation.topCandidates(1).first else { continue }
            let whole = MediaRedactionGeometry.fromVision(observation.boundingBox)
            for token in read.string.split(whereSeparator: \.isWhitespace) {
                let box = (try? read.boundingBox(for: token.startIndex..<token.endIndex))
                    .flatMap { $0 }.map { MediaRedactionGeometry.fromVision($0.boundingBox) }
                words.append(MediaRecognizedWord(text: String(token), box: box ?? whole, line: line))
            }
        }
        return words
    }

    /// The lines of text and the faces in `image`: what a rectangle snaps to, and what a double
    /// click zooms to. Finds where text is without reading it.
    static func regions(in image: CGImage) -> (text: [CGRect], faces: [CGRect]) {
        let text = VNDetectTextRectanglesRequest()
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([text, faces])
        return (
            (text.results ?? []).map { MediaRedactionGeometry.fromVision($0.boundingBox) },
            (faces.results ?? []).map { MediaRedactionGeometry.fromVision($0.boundingBox) })
    }
}

// MARK: - Redacting, while it is being done

/// The rectangles being drawn. Nothing is kept until the user is done.
struct MediaRedactionDraft: Equatable {
    private(set) var rects: [CGRect]
    var selected: Int?
    /// What a rectangle snaps to.
    var regions: [CGRect] = []
    private var history: [[CGRect]] = []
    private let saved: [CGRect]

    init(rects: [CGRect] = []) {
        self.rects = rects
        saved = rects
    }

    var hasChanges: Bool { rects != saved }
    var canUndo: Bool { !history.isEmpty }

    /// Adds a rectangle, snapped. False when it was too small to be meant.
    @discardableResult
    mutating func add(_ rect: CGRect) -> Bool {
        let clamped = MediaRedactionGeometry.clamped(rect)
        guard MediaRedactionGeometry.isDrawable(clamped) else { return false }
        history.append(rects)
        rects.append(MediaRedactionGeometry.snapped(clamped, to: regions))
        selected = rects.count - 1
        return true
    }

    @discardableResult
    mutating func removeSelected() -> Bool {
        guard let selected, rects.indices.contains(selected) else { return false }
        history.append(rects)
        rects.remove(at: selected)
        self.selected = nil
        return true
    }

    mutating func undo() {
        guard let last = history.popLast() else { return }
        rects = last
        selected = nil
    }

    /// Selects the topmost rectangle at `point`, or none.
    mutating func select(at point: CGPoint) { selected = rects.lastIndex { $0.contains(point) } }
}
