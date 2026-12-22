import Foundation

/// Tells whether JSON can be read in only one way.
///
/// `JSONDecoder` takes the first of two values with the same key and says nothing, where
/// `JSONSerialization` and JavaScript may take the last. Where a switch decides what may be
/// written down, a file that names it twice does not say which of the two it means.
struct YapStrictJSON {
    /// How many objects and arrays may be inside one another, the outermost included. Deeper than
    /// any file Yap writes, and shallow enough for the stack of any thread.
    static let maximumDepth = 100

    /// Whether this is one JSON value as RFC 8259 has it, in UTF-8 and with nothing after it, in
    /// which no object has the same key twice. Keys are compared once their escapes are decoded.
    static func hasOneReading(_ data: Data) -> Bool {
        // From here on the bytes in a string are known to be sound UTF-8.
        guard String(data: data, encoding: .utf8) != nil else { return false }
        var scanner = YapStrictJSON(bytes: [UInt8](data))
        guard scanner.skipValue(depth: 0) else { return false }
        scanner.skipSpace()
        return scanner.position == scanner.bytes.count
    }

    private let bytes: [UInt8]
    private var position = 0

    private init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    private var next: UInt8? { position < bytes.count ? bytes[position] : nil }

    /// Steps over `byte` if it is next.
    private mutating func skip(_ byte: Character) -> Bool {
        guard let next, next == byte.asciiValue else { return false }
        position += 1
        return true
    }

    private mutating func skipSpace() {
        while let next, next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D { position += 1 }
    }

    /// `depth` is how many objects and arrays this value is inside.
    private mutating func skipValue(depth: Int) -> Bool {
        skipSpace()
        switch next {
        case UInt8(ascii: "{"): return skipObject(depth: depth)
        case UInt8(ascii: "["): return skipArray(depth: depth)
        case UInt8(ascii: "\""): return readString() != nil
        case UInt8(ascii: "t"): return skipWord("true")
        case UInt8(ascii: "f"): return skipWord("false")
        case UInt8(ascii: "n"): return skipWord("null")
        default: return skipNumber()
        }
    }

    private mutating func skipObject(depth: Int) -> Bool {
        guard depth < Self.maximumDepth, skip("{") else { return false }
        skipSpace()
        if skip("}") { return true }
        // As `String`, which is how the decoders tell keys apart.
        var keys: Set<String> = []
        repeat {
            skipSpace()
            guard let key = readString(), keys.insert(key).inserted else { return false }
            skipSpace()
            guard skip(":"), skipValue(depth: depth + 1) else { return false }
            skipSpace()
        } while skip(",")
        return skip("}")
    }

    private mutating func skipArray(depth: Int) -> Bool {
        guard depth < Self.maximumDepth, skip("[") else { return false }
        skipSpace()
        if skip("]") { return true }
        repeat {
            guard skipValue(depth: depth + 1) else { return false }
            skipSpace()
        } while skip(",")
        return skip("]")
    }

    private mutating func skipWord(_ word: String) -> Bool {
        guard bytes[position...].starts(with: word.utf8) else { return false }
        position += word.utf8.count
        return true
    }

    private mutating func skipNumber() -> Bool {
        _ = skip("-")
        if !skip("0") {
            guard skipDigits() else { return false }
        }
        if skip("."), !skipDigits() { return false }
        if skip("e") || skip("E") {
            if !skip("+") { _ = skip("-") }
            return skipDigits()
        }
        return true
    }

    private mutating func skipDigits() -> Bool {
        let start = position
        while let next, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(next) { position += 1 }
        return position > start
    }

    /// The string that is next, its escapes decoded. `nil` when it is not a sound one.
    private mutating func readString() -> String? {
        guard skip("\"") else { return nil }
        var decoded: [UInt8] = []
        while let byte = next {
            position += 1
            switch byte {
            case UInt8(ascii: "\""):
                return String(decoding: decoded, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard let scalar = readEscape() else { return nil }
                decoded.append(contentsOf: String(scalar).utf8)
            case 0..<0x20:
                return nil
            default:
                decoded.append(byte)
            }
        }
        return nil
    }

    /// What the escape stands for, from after its backslash.
    private mutating func readEscape() -> Unicode.Scalar? {
        guard let byte = next else { return nil }
        position += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return Unicode.Scalar(byte)
        case UInt8(ascii: "b"): return "\u{8}"
        case UInt8(ascii: "f"): return "\u{C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"): break
        default: return nil
        }
        guard let first = readHexUnit() else { return nil }
        guard (0xD800...0xDBFF).contains(first) else {
            // `nil` for the second half of a pair on its own.
            return Unicode.Scalar(first)
        }
        guard skip("\\"), skip("u"), let second = readHexUnit(), (0xDC00...0xDFFF).contains(second)
        else { return nil }
        return Unicode.Scalar(0x10000 + (first - 0xD800) << 10 + (second - 0xDC00))
    }

    /// The four hex digits after `\u`.
    private mutating func readHexUnit() -> UInt32? {
        var unit: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = next, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { return nil }
            unit = unit << 4 | UInt32(digit)
            position += 1
        }
        return unit
    }
}
