import Foundation

// Covers rendered by a Mac. This iPhone sends a mood, a palette and a motif, never a prompt and
// never a word of the meeting. The picture is kept in Yap's own folder and never in Apple Photos.

public enum YapMacCoverKind: String, Codable, CaseIterable, Sendable {
    case meetingCover, dayCover
}

public struct YapMacCoverRequest: Encodable, Equatable, Sendable {
    public var kind: YapMacCoverKind
    public var mood: String?
    public var paletteHint: String?
    /// A thing without anybody in it: "folded copper ribbons".
    public var abstractMotif: String?
    public var seed: UInt64

    public init(
        kind: YapMacCoverKind, mood: String? = nil, paletteHint: String? = nil, abstractMotif: String? = nil, seed: UInt64
    ) {
        self.kind = kind
        self.mood = Self.cue(mood)
        self.paletteHint = Self.cue(paletteHint)
        self.abstractMotif = Self.cue(abstractMotif)
        self.seed = seed
    }

    /// A few plain ASCII words, or nil. The Mac checks again, and for people too.
    static func cue(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw.count <= 80,
              raw.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0 == " " || $0 == "-") })
        else { return nil }
        return raw
    }
}

struct YapMacCoverResponse: Decodable {
    var kind: YapMacCoverKind
    var pngBase64: String
    var savedToPhotos: Bool
}

public enum YapMacCoverPNG {
    public static let maxBytes = 6 * 1024 * 1024
    public static let maxPixelsPerSide = 2_048
    static let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The signature, a header that comes first and makes sense, and no more bytes than allowed.
    public static func isValid(_ data: Data) -> Bool {
        guard data.count > 33, data.count <= maxBytes else { return false }
        let head = [UInt8](data.prefix(24))
        guard Array(head[0..<8]) == magic, head[12..<16].elementsEqual("IHDR".utf8) else { return false }
        func number(_ at: Int) -> Int { head[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        return (1...maxPixelsPerSide).contains(number(16)) && (1...maxPixelsPerSide).contains(number(20))
    }
}

public struct YapMacCover: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case mac(name: String)
        /// Drawn on this iPhone.
        case procedural
    }

    public var image: Data
    public var source: Source
    /// Where it is in the private store. Nil for one that was drawn here and is not kept.
    public var path: String?
    /// Always false.
    public var savedToPhotos: Bool { YapParityPrivateStore.savedToPhotos }
}

public extension YapMacParityClient {
    /// Where the cover of a meeting or a day is kept, or nil for an identifier that could name
    /// anything else.
    static func coverPath(id: String, kind: YapMacCoverKind) -> String? {
        guard let id = YapParityText.id(id), !id.hasPrefix("."), !id.contains(":"), !id.contains("#") else { return nil }
        return "mac-covers/\(kind.rawValue)-\(id).png"
    }

    /// Has `mac` render a cover, and keeps it.
    func renderCover(
        _ request: YapMacCoverRequest, id: String, on mac: YapPairedMac, store: YapParityPrivateStore
    ) async throws -> YapMacCover {
        guard let path = Self.coverPath(id: id, kind: request.kind) else { throw YapMacParityExtraFailure.invalid }
        let answer: YapMacCoverResponse = try await post(.coverArt, request, to: mac)
        guard answer.kind == request.kind, !answer.savedToPhotos,
              answer.pngBase64.utf8.count <= (YapMacCoverPNG.maxBytes + 2) / 3 * 4,
              let png = Data(base64Encoded: answer.pngBase64), YapMacCoverPNG.isValid(png)
        else { throw YapMacParityExtraFailure.badResponse }
        try store.write(png, to: path)
        return YapMacCover(image: png, source: .mac(name: mac.macName), path: path)
    }

    /// The same, or the cover this iPhone draws itself whenever there is no Mac or it did not
    /// manage. Nil only when that cannot be drawn either. Throws only `CancellationError`.
    func coverOrFallBack(
        _ request: YapMacCoverRequest, id: String, on mac: YapPairedMac?, store: YapParityPrivateStore,
        procedural: @Sendable () async -> Data?
    ) async throws -> YapMacCover? {
        if let mac {
            do {
                return try await renderCover(request, id: id, on: mac, store: store)
            } catch {
                if error is CancellationError { throw error }
            }
        }
        try Task.checkCancellation()
        return await procedural().map { YapMacCover(image: $0, source: .procedural, path: nil) }
    }
}
