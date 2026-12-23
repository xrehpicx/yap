import CoreGraphics
import Foundation

/// How a frame looks, in a bit for each of 32 by 32 patches that has something on it, and one for each
/// of 16 by 15 pairs of larger ones that gets darker to the right. The first follows writing, which
/// is too thin to change how light a patch is, and the second pictures. Two frames of the same slide
/// are a few bits apart. It holds nothing of what the slide says.
struct SlideHash: Equatable, Sendable {
    private static let side = 32
    private static let patch = 8
    /// How far the lightest and the darkest of a patch are apart when there is something on it.
    private static let ink = 48
    /// Grey levels below which two patches count as equal, so that noise on a plain background
    /// decides no bit.
    private static let margin = 3

    private var words = [UInt64](repeating: 0, count: 20)

    init?(_ image: CGImage) {
        let width = Self.side * Self.patch
        var grey = [UInt8](repeating: 0, count: width * width)
        let drawn = grey.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: width, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: width))
            return true
        }
        guard drawn else { return nil }
        let half = Self.side / 2
        var blocks = [Int](repeating: 0, count: half * half)
        var bit = 0
        for row in 0..<Self.side {
            for column in 0..<Self.side {
                var lightest = 0, darkest = 255, sum = 0
                for y in (row * Self.patch)..<((row + 1) * Self.patch) {
                    for x in (column * Self.patch)..<((column + 1) * Self.patch) {
                        let value = Int(grey[y * width + x])
                        lightest = max(lightest, value)
                        darkest = min(darkest, value)
                        sum += value
                    }
                }
                blocks[(row / 2) * half + column / 2] += sum
                if lightest - darkest > Self.ink { words[bit / 64] |= 1 << UInt64(bit % 64) }
                bit += 1
            }
        }
        let area = 4 * Self.patch * Self.patch
        for row in 0..<half {
            for column in 0..<(half - 1) {
                let left = blocks[row * half + column] / area
                let right = blocks[row * half + column + 1] / area
                if left > right + Self.margin { words[bit / 64] |= 1 << UInt64(bit % 64) }
                bit += 1
            }
        }
    }

    func distance(to other: SlideHash) -> Int {
        zip(words, other.words).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }
}

/// Decides which frames of a window are a new slide. One is kept only when it looks different from
/// the last one judged, looks the same for two frames in a row, and says something no kept one says.
struct SlideDetector {
    /// Bits that have to differ before a frame is another slide at all. One more short line is 8 or
    /// more, and a pointer or a video codec's noise is 5 at most. Too few costs reading a frame in
    /// memory once more than needed, and too many loses a slide.
    static let changed = 7
    /// Bits two frames in a row may differ by and still be the same picture standing still.
    static let steady = 5

    private var before: SlideHash?
    private var judged: SlideHash?
    /// A picture without a word on it says nothing new.
    private var said: Set<String> = [""]

    /// Whether this frame is worth reading: a new look that held since the frame before.
    mutating func isWorthReading(_ look: SlideHash) -> Bool {
        let previous = before
        before = look
        if let judged, judged.distance(to: look) < Self.changed { return false }
        guard let previous else { return false }
        return previous.distance(to: look) <= Self.steady
    }

    /// Whether the frame that was read is to be kept. Asked once for each: it is not read again
    /// while it stands there.
    mutating func isNew(_ look: SlideHash, text: String) -> Bool {
        judged = look
        return said.insert(Self.words(text)).inserted
    }

    /// What a slide says, without case, accents, spacing and marks: what reading it twice may vary in.
    static func words(_ text: String) -> String {
        let plain = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let parts = plain.split { !$0.isLetter && !$0.isNumber }
        return parts.joined(separator: " ")
    }
}
