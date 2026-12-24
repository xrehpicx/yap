import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

// The photo of a Yapper ID, and those the user gave to contacts. Never in a card, a link or a QR code:
// a card is passed on by whoever has it. A photo goes from one device of this person to another of
// theirs (`YapperHandoff`), and to nobody else.
//
//   what is kept   a square JPEG of at most 512 by 512 and 250 KB, with nothing in it but the picture
//   what it is     `YapperAvatar`: the SHA-256 of that JPEG, and when it was chosen
//   where          a sealed file of its own beside that of `YapperVault`, named by the hash

/// Which photo somebody has, without the photo. Small enough to be sent every time, so that another
/// device can tell whether it needs the photo as well.
public struct YapperAvatar: Codable, Equatable, Sendable {
    /// The SHA-256 of the JPEG. Nil once it was removed, which the other devices have to hear of too.
    public let hash: Data?
    /// Milliseconds since 1970, or one more than the last. Of two the higher is the one that is meant.
    public let revision: UInt64

    init(hash: Data?, after last: YapperAvatar?, now: Date) {
        self.hash = hash
        let next = last.map { $0.revision == .max ? .max : $0.revision + 1 } ?? 0
        revision = max(YapperID.milliseconds(now), next)
    }

    private var isValid: Bool { hash.map { $0.count == SHA256.byteCount } ?? true }

    /// The one that is meant. The same whichever is asked about first.
    static func later(_ one: YapperAvatar?, _ other: YapperAvatar?) -> YapperAvatar? {
        [one, other].compactMap { $0 }.filter(\.isValid).max {
            ($0.revision, $0.hash.map(YapperPhoto.name) ?? "") < ($1.revision, $1.hash.map(YapperPhoto.name) ?? "")
        }
    }
}

/// What is to become of a photo.
public enum YapperPhotoChange: Equatable, Sendable {
    case keep
    /// A JPEG that `YapperPhoto.make` made.
    case set(Data)
    case remove
}

public enum YapperPhoto {
    public enum Failure: Error, Equatable, Sendable, LocalizedError {
        case notAPicture
        case tooLarge

        public var errorDescription: String? {
            switch self {
            case .notAPicture: return "That picture can’t be read. Choose another one."
            case .tooLarge: return "That picture is too large. Choose a smaller one."
            }
        }
    }

    public static let side = 512
    public static let maxBytes = 250_000
    /// Of what is picked, before anything of it is decoded.
    public static let maxSourceBytes = 60 * 1024 * 1024
    static let maxSourcePixels = 200_000_000
    private static let qualities = [0.82, 0.7, 0.55, 0.4, 0.25]

    static func hash(_ jpeg: Data) -> Data { Data(SHA256.hash(data: jpeg)) }
    static func name(_ hash: Data) -> String { hash.map { String(format: "%02x", $0) }.joined() }

    /// The middle of a picture as a square JPEG, and nothing else of it: not where or when it was
    /// taken, with what, or by whom. Takes a moment: not on the main thread.
    public static func make(from data: Data) throws -> Data {
        guard data.count <= maxSourceBytes else { throw Failure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = size(of: source) else { throw Failure.notAPicture }
        guard size.width <= maxSourcePixels / size.height else { throw Failure.tooLarge }
        let short = min(size.width, size.height), long = max(size.width, size.height)
        let target = min(side, short)
        // Of a very long strip the short side comes out smaller, and is drawn larger again.
        let needed = min(Int((Double(long) * Double(target) / Double(short)).rounded(.up)), 8_192)
        guard let image = thumbnail(source, side: needed), let square = square(image, side: target) else { throw Failure.notAPicture }
        for quality in qualities {
            guard let jpeg = jpeg(square, quality: quality).flatMap(bare) else { throw Failure.notAPicture }
            if jpeg.count <= maxBytes { return jpeg }
        }
        throw Failure.tooLarge
    }

    /// Whether `make` could have made it. What another device sends is held to the same.
    static func isAcceptable(_ jpeg: Data) -> Bool {
        guard jpeg.count <= maxBytes, bare(jpeg) == jpeg,
              let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = size(of: source) else { return false }
        return size.width == size.height && size.width <= side
    }

    /// To be shown, no larger than `side` pixels.
    static func image(_ jpeg: Data, side: Int) -> CGImage? {
        CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail($0, side: side) }
    }

    private static func size(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// The right way up, whichever way the camera was held.
    private static func thumbnail(_ source: CGImageSource, side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// Drawn anew: what is see-through becomes white, and any other colours become sRGB.
    private static func square(_ image: CGImage, side: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let length = CGFloat(side), width = CGFloat(image.width), height = CGFloat(image.height)
        let scale = max(length / width, length / height)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: length, height: length))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (length - width * scale) / 2, y: (length - height * scale) / 2, width: width * scale, height: height * scale))
        return context.makeImage()
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A JPEG with only what is needed to draw it. Every other segment (EXIF and GPS, XMP, IPTC, colour
    /// profiles, previews, comments) and whatever comes after its end is left out. Nil when it is not one.
    static func bare(_ jpeg: Data) -> Data? {
        let bytes = [UInt8](jpeg)
        guard bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        var kept = Data([0xFF, 0xD8]), next = 2
        while next + 1 < bytes.count {
            guard bytes[next] == 0xFF else { return nil }
            let marker = bytes[next + 1]
            if marker == 0xD9 { return kept + [0xFF, 0xD9] }
            guard next + 3 < bytes.count else { return nil }
            let end = next + 2 + Int(bytes[next + 2]) << 8 + Int(bytes[next + 3])
            guard end >= next + 4, end <= bytes.count else { return nil }
            if isNeeded(marker, bytes[next..<end]) { kept.append(contentsOf: bytes[next..<end]) }
            next = end
            guard marker == 0xDA else { continue }
            // The picture itself: up to a marker that is neither a stuffed zero nor a restart.
            let start = next
            while next + 1 < bytes.count, bytes[next] != 0xFF || bytes[next + 1] == 0 || (0xD0...0xD7).contains(bytes[next + 1]) {
                next += 1
            }
            kept.append(contentsOf: bytes[start..<next])
        }
        return nil
    }

    private static func isNeeded(_ marker: UInt8, _ segment: ArraySlice<UInt8>) -> Bool {
        switch marker {
        // Frames, the tables of Huffman and arithmetic coding, scans, quantization and restarts.
        case 0xC0...0xCF, 0xDA, 0xDB, 0xDD: return true
        // JFIF, which has a place for a preview: only the one without.
        case 0xE0: return segment.count == 18 && segment.dropFirst(4).starts(with: Array("JFIF\0".utf8))
        default: return false
        }
    }
}

// MARK: - Files

/// The photos, each in a sealed file. Each platform has its own way of keeping a private one.
public protocol YapperPhotoStoring: Sendable {
    func photo(_ name: String) throws -> Data?
    /// In one piece, or not at all.
    func writePhoto(_ data: Data, _ name: String) throws
    func removePhoto(_ name: String) throws
    /// Of all there are, and of what writes that were cut short left behind.
    func photoNames() throws -> [String]
}
