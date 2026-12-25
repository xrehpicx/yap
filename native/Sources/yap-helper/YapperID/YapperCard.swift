import CryptoKit
import Foundation

// A Yapper Contact Card: what one person hands another. Two keys, a name, a line, a colour and a
// monogram, signed by the identity key. About 160 bytes, so it fits in a QR code and in a link.
//
//   version 1 ‖ IK (32) ‖ DK (32) ‖ revision (4) ‖ colour (1)
//   ‖ monogram ‖ name ‖ tagline, each with its length in one byte ‖ signature (64)
//
// There is no photo, no voice greeting and no voiceprint in it, and no room for one: a card is
// passed on by whoever has it.

/// Names as they may be shown: the rules of the Mac's `CollabNames.sanitize`.
public enum YapperName {
    public static let nameLimit = 48
    public static let taglineLimit = 60
    static let nameBytes = 96
    static let taglineBytes = 120
    static let monogramBytes = 16

    /// One line without control characters or invisible marks, such as those that turn text around.
    static func clean(_ raw: String, limit: Int, bytes: Int) -> String {
        let scalars = raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        var text = String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(limit))
        while text.utf8.count > bytes { text.removeLast() }
        // Cutting it may have left a space at the end. Cleaning it twice has to be the same as once.
        return text.trimmingCharacters(in: .whitespaces)
    }

    public static func name(_ raw: String) -> String { clean(raw, limit: nameLimit, bytes: nameBytes) }
    public static func tagline(_ raw: String) -> String { clean(raw, limit: taglineLimit, bytes: taglineBytes) }
    public static func monogram(_ raw: String) -> String { clean(raw, limit: 2, bytes: monogramBytes) }

    /// "RS" for Raj Sharma.
    public static func initials(of name: String) -> String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let letters = parts.count > 1 ? "\(parts[0].prefix(1))\(parts[1].prefix(1))" : String(name.prefix(1))
        return monogram(letters.uppercased())
    }
}

public struct YapperCard: Equatable, Sendable {
    static let version: UInt8 = 1
    static let maxBytes = 400
    /// What `color` stands for, as RGB. The first is the caret's orange.
    public static let palette: [UInt32] = [
        0xFF5A1F, 0xD9A21B, 0x4F9D5B, 0x2F9C95, 0x3B7DD8, 0x6B5BD2, 0xB4539A, 0x6E6A62
    ]
    public static let colorCount = palette.count

    public let identityKey: Data
    public let discoveryKey: Data
    /// Goes up with every change. Of two cards of one person the higher is the one they mean.
    public let revision: UInt32
    public let color: Int
    public let monogram: String
    public let name: String
    public let tagline: String
    /// The card as it was signed. A signature is not the same twice, so it is kept.
    public let data: Data

    public var yapperID: String { YapperID.id(of: identityKey) }
    public var badge: YapperBadge { YapperBadge(identityKey: identityKey) }

    init(
        root: YapperRoot, name: String, tagline: String = "", color: Int = 0, monogram: String? = nil, revision: UInt32
    ) throws {
        let clean = YapperName.name(name)
        guard !clean.isEmpty, (0..<Self.colorCount).contains(color) else { throw YapperID.Failure.malformed }
        let mark = YapperName.monogram(monogram ?? "")
        let key = try root.identityKey()
        var writer = YapperWriter()
        writer.byte(Self.version)
        writer.raw(key.publicKey.rawRepresentation)
        writer.raw(try root.discoveryPublicKey())
        writer.number(revision)
        writer.byte(UInt8(color))
        writer.short(mark.isEmpty ? YapperName.initials(of: clean) : mark)
        writer.short(clean)
        writer.short(YapperName.tagline(tagline))
        try self.init(data: writer.data + YapperID.sign(writer.data, with: key, for: "card"))
    }

    /// A face in a list for what is no person: Makima. There is no key in it and nobody signed it, so nothing that
    /// checks a card takes it for one, and no contact can be mistaken for it.
    public init(faceOf name: String, monogram: String, color: Int) {
        (identityKey, discoveryKey, data) = (Data(), Data(), Data())
        (revision, self.color, self.monogram, self.name, tagline) = (0, color, monogram, name, "")
    }

    /// Throws unless the holder of the key in it signed exactly these bytes, and they are written the
    /// one way there is to write them.
    public init(data raw: Data) throws {
        let data = Data(raw)
        guard let version = data.first else { throw YapperID.Failure.malformed }
        guard version == Self.version else { throw YapperID.Failure.unsupportedVersion }
        guard data.count > YapperID.signatureBytes, data.count <= Self.maxBytes else { throw YapperID.Failure.malformed }
        let body = Data(data.dropLast(YapperID.signatureBytes))
        var reader = YapperReader(body.dropFirst())
        identityKey = try reader.take(YapperID.keyBytes)
        discoveryKey = try reader.take(YapperID.keyBytes)
        revision = try reader.number()
        color = Int(try reader.byte())
        monogram = try reader.short()
        name = try reader.short()
        tagline = try reader.short()
        self.data = data
        // By their bytes: to Swift two ways of writing an accent are the same text.
        func isClean(_ text: String, _ clean: String) -> Bool { text.utf8.elementsEqual(clean.utf8) }
        guard reader.isAtEnd, color < Self.colorCount, !name.isEmpty, !monogram.isEmpty,
              isClean(name, YapperName.name(name)), isClean(tagline, YapperName.tagline(tagline)),
              isClean(monogram, YapperName.monogram(monogram))
        else { throw YapperID.Failure.malformed }
        guard YapperID.isSigned(body, Data(data.suffix(YapperID.signatureBytes)), by: identityKey, for: "card")
        else { throw YapperID.Failure.notAuthentic }
    }

    /// The one of two cards of one person that they mean. Edited on two devices at about the same time both
    /// may have the same revision: any rule will do then, as long as both devices follow the same one.
    static func later(_ a: YapperCard, _ b: YapperCard) -> YapperCard {
        guard a.revision == b.revision else { return a.revision > b.revision ? a : b }
        return a.data.lexicographicallyPrecedes(b.data) ? b : a
    }

    /// Whether this is the card of the person who holds `root`.
    func isOf(_ root: YapperRoot) -> Bool {
        (try? root.identityPublicKey()) == identityKey && (try? root.discoveryPublicKey()) == discoveryKey
    }
}

/// As its bytes, and checked again whenever it is read.
extension YapperCard: Codable {
    public init(from decoder: Decoder) throws { try self.init(data: decoder.singleValueContainer().decode(Data.self)) }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }
}

/// The picture of a key: a five by five pattern, the same left and right, and two hues. Worked out
/// from the identity key, so it takes no room in a card. It helps to tell people apart, and proves nothing:
/// somebody who tries for long enough finds a key with nearly the same one.
public struct YapperBadge: Equatable, Sendable {
    public static let side = 5
    /// Row by row.
    public let cells: [Bool]
    /// 0 to 1.
    public let hue: Double
    public let secondHue: Double

    public init(identityKey: Data) {
        let bytes = [UInt8](YapperID.hash("badge", identityKey))
        let bits = UInt32(bytes[0]) << 8 | UInt32(bytes[1])
        cells = (0..<Self.side * Self.side).map { cell in
            let row = cell / Self.side, column = cell % Self.side
            return bits >> UInt32(row * 3 + min(column, Self.side - 1 - column)) & 1 == 1
        }
        hue = Double(bytes[2]) / 256
        secondHue = (hue + 0.25 + Double(bytes[3]) / 512).truncatingRemainder(dividingBy: 1)
    }
}

/// Two people read this out to each other: it is only the same on both sides when each has the
/// other's real key.
public enum YapperSafetyCode {
    public static func code(_ one: Data, _ other: Data) -> String {
        let keys = [one, other].sorted { $0.lexicographicallyPrecedes($1) }
        let bytes = YapperID.hash("safety-code", keys[0], keys[1])
        return (0..<4).map { group in
            let number = bytes.dropFirst(group * 8).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return String(format: "%05d", Int(number % 100_000))
        }.joined(separator: " ")
    }
}

// MARK: - Moving to another ID

/// "I was that one, and now I am this one", signed by both. 201 bytes: version, old IK (32), new IK
/// (32), when (8), the old key's signature and the new key's (64 each).
///
/// Whoever has the old key as a contact takes over the new one without asking. The new key signs as
/// well: nobody can claim to have become somebody else.
public struct YapperMovedToCert: Equatable, Sendable {
    static let version: UInt8 = 1
    static let bytes = 201

    public let oldKey: Data
    public let newKey: Data
    public let movedAt: UInt64
    public let data: Data

    init(from old: YapperRoot, to new: YapperRoot, now: Date = Date()) throws {
        let oldKey = try old.identityKey(), newKey = try new.identityKey()
        var writer = YapperWriter()
        writer.byte(Self.version)
        writer.raw(oldKey.publicKey.rawRepresentation)
        writer.raw(newKey.publicKey.rawRepresentation)
        writer.number(YapperID.seconds(now))
        let body = writer.data
        try self.init(data: body + YapperID.sign(body, with: oldKey, for: "moved-from")
            + YapperID.sign(body, with: newKey, for: "moved-to"))
    }

    public init(data raw: Data) throws {
        let data = Data(raw)
        guard let version = data.first else { throw YapperID.Failure.malformed }
        guard version == Self.version else { throw YapperID.Failure.unsupportedVersion }
        guard data.count == Self.bytes else { throw YapperID.Failure.malformed }
        var reader = YapperReader(data.dropFirst())
        oldKey = try reader.take(YapperID.keyBytes)
        newKey = try reader.take(YapperID.keyBytes)
        movedAt = try reader.number()
        let byOld = try reader.take(YapperID.signatureBytes), byNew = try reader.take(YapperID.signatureBytes)
        self.data = data
        let body = Data(data.prefix(Self.bytes - 2 * YapperID.signatureBytes))
        guard oldKey != newKey else { throw YapperID.Failure.malformed }
        guard YapperID.isSigned(body, byOld, by: oldKey, for: "moved-from"),
              YapperID.isSigned(body, byNew, by: newKey, for: "moved-to")
        else { throw YapperID.Failure.notAuthentic }
    }
}

extension YapperMovedToCert: Codable {
    public init(from decoder: Decoder) throws { try self.init(data: decoder.singleValueContainer().decode(Data.self)) }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }
}

// MARK: - Links and files

/// What a QR code, a link or a `.yapper` file holds: a card, and where its owner moved from, if they did.
///
///   the card, or "M" ‖ how many (1) ‖ the statements ‖ the card
public struct YapperShare: Equatable, Sendable {
    public static let webHost = "yap.raj.how"
    public static let fileExtension = "yapper"
    public static let typeIdentifier = "com.yap-dictate.yapper"
    /// Somebody who has moved more often than this is found by those who heard of the last three.
    static let maxMoves = 3
    static let maxBytes = 2 + maxMoves * YapperMovedToCert.bytes + YapperCard.maxBytes
    static let maxLinkLength = 1_500
    private static let movedMark = UInt8(ascii: "M")
    private static let fileMark = Data("YAPPER1\n".utf8)

    public let card: YapperCard
    /// Every one of them leads to the card, by itself or by way of another.
    public let moves: [YapperMovedToCert]

    init(card: YapperCard, moves: [YapperMovedToCert] = []) {
        self.card = card
        self.moves = Self.leading(to: card.identityKey, moves)
    }

    /// Those of `moves` that end at `key`, the latest first.
    static func leading(to key: Data, _ moves: [YapperMovedToCert]) -> [YapperMovedToCert] {
        var reached: Set<Data> = [key], kept: [YapperMovedToCert] = []
        var rest = moves.sorted { ($0.movedAt, $0.oldKey.base64EncodedString()) > ($1.movedAt, $1.oldKey.base64EncodedString()) }
        while kept.count < maxMoves, let next = rest.firstIndex(where: { reached.contains($0.newKey) && !reached.contains($0.oldKey) }) {
            let move = rest.remove(at: next)
            reached.insert(move.oldKey)
            kept.append(move)
        }
        return kept
    }

    /// Who the owner of the card used to be.
    var formerKeys: [Data] { moves.map(\.oldKey) }

    public var data: Data {
        guard !moves.isEmpty else { return card.data }
        return moves.reduce(Data([Self.movedMark, UInt8(moves.count)])) { $0 + $1.data } + card.data
    }

    public init(data raw: Data) throws {
        let data = Data(raw)
        guard data.count <= Self.maxBytes else { throw YapperID.Failure.malformed }
        guard data.first == Self.movedMark else {
            self.init(card: try YapperCard(data: data))
            return
        }
        var reader = YapperReader(data.dropFirst())
        let count = Int(try reader.byte())
        guard (1...Self.maxMoves).contains(count) else { throw YapperID.Failure.malformed }
        let moves = try (0..<count).map { _ in try YapperMovedToCert(data: reader.take(YapperMovedToCert.bytes)) }
        let card = try YapperCard(data: reader.remaining())
        self.init(card: card, moves: moves)
        guard self.moves.count == count else { throw YapperID.Failure.notAuthentic }
    }

    /// `yap://id/…`: opens Yap, and is what a QR code holds.
    public var link: URL { URL(string: "yap://id/\(YapperBase64.encode(data))")! }
    /// `https://yap.raj.how/id#…`: can be tapped in any messenger. What is after the `#` is not sent to
    /// the site.
    public var webLink: URL { URL(string: "https://\(Self.webHost)/id#\(YapperBase64.encode(data))")! }

    /// Whether a link is one of the two, whatever is in it: such a link is for nobody else to open.
    public static func isLink(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "yap": return url.host?.lowercased() == "id"
        case "https": return url.host?.lowercased() == webHost && ["/id", "/id/"].contains(url.path)
        default: return false
        }
    }

    public init(url: URL) throws {
        guard url.absoluteString.utf8.count <= Self.maxLinkLength, Self.isLink(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil
        else { throw YapperID.Failure.malformed }
        let text: String
        if parts.scheme?.lowercased() == "yap" {
            guard parts.fragment == nil, parts.percentEncodedPath.hasPrefix("/") else { throw YapperID.Failure.malformed }
            text = String(parts.percentEncodedPath.dropFirst())
        } else {
            text = parts.percentEncodedFragment ?? ""
        }
        guard let data = YapperBase64.decode(text) else { throw YapperID.Failure.malformed }
        try self.init(data: data)
    }

    /// From a QR code, or pasted.
    public init(text: String) throws {
        guard text.utf8.count <= Self.maxLinkLength + 64,
              let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw YapperID.Failure.malformed }
        try self.init(url: url)
    }

    /// What a `.yapper` file holds.
    public var file: Data { Self.fileMark + data }
    public static var maxFileBytes: Int { fileMark.count + maxBytes }

    public init(file raw: Data) throws {
        let file = Data(raw)
        guard file.count <= Self.maxFileBytes, file.starts(with: Self.fileMark) else { throw YapperID.Failure.malformed }
        try self.init(data: file.dropFirst(Self.fileMark.count))
    }

    /// "Raj Sharma", as a file may be called.
    public var fileName: String {
        let safe = card.name.map { "/:\\?%*|\"<>.".contains($0) ? "-" : String($0) }.joined()
        return "\(safe).\(Self.fileExtension)"
    }
}
