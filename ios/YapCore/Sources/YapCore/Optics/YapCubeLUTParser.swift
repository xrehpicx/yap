import Foundation

// Colour tables from `.cube` files, which come from anywhere. What is read here is bytes and never a
// path, once from front to back, and whatever is not exactly a 3D table is refused.
//
// A table is kept as Yap's own small file (`YapCubeLUT.stored`), of 33 colours a side at most: about
// 430 KB, whatever the size of the file it was read from.

/// A 3D colour table, red fastest, as `.cube` has it and `CIColorCubeWithColorSpace` wants it.
public struct YapCubeLUT: Equatable, Sendable {
    /// The most colours a side that are kept.
    public static let storedSide = 33

    /// How many colours there are a side.
    public let side: Int
    /// Red, green and blue of each, within `0...1`.
    public let values: [Float]

    /// `nil` when there are not exactly `side`³ colours, or one of them is no number.
    public init?(side: Int, values: [Float]) {
        guard (2...YapCubeLUTParser.maxSide).contains(side), values.count == side * side * side * 3,
              values.allSatisfy(\.isFinite) else { return nil }
        self.side = side
        self.values = values.map { min(1, max(0, $0)) }
    }

    /// The same table with fewer colours a side, each from the eight round it.
    public func resampled(to newSide: Int) -> YapCubeLUT {
        guard newSide >= 2, newSide != side else { return self }
        // Where each new colour lies between two old ones, the same along all three sides.
        let steps = (0..<newSide).map { index -> (low: Int, part: Float) in
            let place = Double(index) * Double(side - 1) / Double(newSide - 1)
            let low = min(side - 2, Int(place))
            return (low, Float(place - Double(low)))
        }
        var table = [Float](repeating: 0, count: newSide * newSide * newSide * 3)
        values.withUnsafeBufferPointer { old in
            table.withUnsafeMutableBufferPointer { new in
                var at = 0
                for blue in steps {
                    for green in steps {
                        for red in steps {
                            let corner = (red.low + (green.low + blue.low * side) * side) * 3
                            for channel in 0..<3 {
                                func between(_ start: Int) -> Float {
                                    old[start] + (old[start + 3] - old[start]) * red.part
                                }
                                let first = corner + channel, row = side * 3, layer = side * side * 3
                                let front = between(first) + (between(first + row) - between(first)) * green.part
                                let behind = first + layer
                                let back = between(behind) + (between(behind + row) - between(behind)) * green.part
                                new[at] = front + (back - front) * blue.part
                                at += 1
                            }
                        }
                    }
                }
            }
        }
        return YapCubeLUT(side: newSide, values: table) ?? self
    }

    // MARK: Yap's Own File

    private static let mark = Data("YAPCUBE1".utf8)

    /// The bytes of the file it is kept in: the mark, the side, and every number in four bytes.
    public var stored: Data {
        var data = Self.mark
        data.reserveCapacity(Self.mark.count + 4 + values.count * 4)
        withUnsafeBytes(of: UInt32(side).littleEndian) { data.append(contentsOf: $0) }
        for value in values {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// The most bytes `stored` can have.
    public static let maxStoredBytes = 12 + storedSide * storedSide * storedSide * 12

    /// From `stored`. `nil` for anything else.
    public init?(stored data: Data) {
        guard data.count > 12, data.count <= Self.maxStoredBytes, data.prefix(8) == Self.mark else { return nil }
        let numbers = data.dropFirst(8).withUnsafeBytes { bytes in
            (0..<bytes.count / 4).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        guard let side = numbers.first.map(Int.init), side <= Self.storedSide, data.count == 12 + side * side * side * 12 else { return nil }
        self.init(side: side, values: numbers.dropFirst().map(Float.init(bitPattern:)))
    }
}

public enum YapCubeLUTParser {
    /// The largest file that is read. A table of 65 colours a side is about 7.4 MB.
    public static let maxBytes = 10 * 1_024 * 1_024
    public static let maxSide = 65
    public static let maxRowBytes = 256

    public enum Failure: Error, Equatable, Sendable {
        case empty
        case tooLarge
        case rowTooLong
        /// A byte that is no plain text: NUL, a control character, or anything past ASCII.
        case notText
        case oneDimensional
        case unknownKeyword
        /// No size, two of them, or one that is not `2...65`.
        case badSize
        /// Colours that go in from something else than 0 to 1.
        case unsupportedDomain
        case badNumber
        /// Not three numbers to a row, or not as many rows as the size says.
        case wrongCount
    }

    /// The table in `data`, with `YapCubeLUT.storedSide` colours a side at most.
    public static func parse(_ data: Data) throws -> YapCubeLUT {
        guard !data.isEmpty else { throw Failure.empty }
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        let table = try data.withUnsafeBytes { try read($0.bindMemory(to: UInt8.self)) }
        return table.side > YapCubeLUT.storedSide ? table.resampled(to: YapCubeLUT.storedSide) : table
    }

    private static func read(_ bytes: UnsafeBufferPointer<UInt8>) throws -> YapCubeLUT {
        var at = 0
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { at = 3 }
        var side = 0, expected = 0
        var values: [Float] = []
        while at < bytes.count {
            // To the end of the row, looking at each of its bytes.
            let start = at
            while at < bytes.count, bytes[at] != 0x0A, bytes[at] != 0x0D {
                let byte = bytes[at]
                guard byte == 0x09 || (0x20...0x7E).contains(byte) else { throw Failure.notText }
                at += 1
                guard at - start <= maxRowBytes else { throw Failure.rowTooLong }
            }
            var row = Row(bytes: bytes, at: start, end: at)
            at += 1
            guard let first = row.peek(), first != UInt8(ascii: "#") else { continue }

            guard !isLetter(first) else {
                let keyword = row.word()
                if keyword == "TITLE" { continue }
                switch keyword {
                case "LUT_3D_SIZE":
                    guard side == 0, let size = row.integer(), row.peek() == nil, (2...maxSide).contains(size) else { throw Failure.badSize }
                    side = size
                    expected = size * size * size * 3
                    values.reserveCapacity(expected)
                case "DOMAIN_MIN", "DOMAIN_MAX":
                    let bound = keyword == "DOMAIN_MIN" ? 0.0 : 1.0
                    for _ in 0..<3 where try row.number() != bound { throw Failure.unsupportedDomain }
                    guard row.peek() == nil else { throw Failure.wrongCount }
                case "LUT_3D_INPUT_RANGE":
                    guard try row.number() == 0, try row.number() == 1 else { throw Failure.unsupportedDomain }
                    guard row.peek() == nil else { throw Failure.wrongCount }
                case "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE":
                    throw Failure.oneDimensional
                default:
                    // Also what `nan` and `inf` at the start of a row come to.
                    throw Failure.unknownKeyword
                }
                continue
            }

            guard side > 0 else { throw Failure.badSize }
            guard values.count < expected else { throw Failure.wrongCount }
            for _ in 0..<3 {
                let value = Float(try row.number())
                guard value.isFinite else { throw Failure.badNumber }
                values.append(value)
            }
            guard row.peek() == nil else { throw Failure.wrongCount }
        }
        guard side > 0 else { throw Failure.badSize }
        guard values.count == expected, let table = YapCubeLUT(side: side, values: values) else { throw Failure.wrongCount }
        return table
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    /// One row, and how far it has been read.
    private struct Row {
        let bytes: UnsafeBufferPointer<UInt8>
        var at: Int
        let end: Int

        /// The next byte that is no blank, or `nil` at the end of the row.
        mutating func peek() -> UInt8? {
            while at < end, isBlank(bytes[at]) { at += 1 }
            return at < end ? bytes[at] : nil
        }

        mutating func word() -> String {
            _ = peek()
            let start = at
            while at < end, !isBlank(bytes[at]) { at += 1 }
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self)
        }

        private mutating func digit() -> Int? {
            guard at < end, (0x30...0x39).contains(bytes[at]) else { return nil }
            at += 1
            return Int(bytes[at - 1]) - 0x30
        }

        /// A few digits and nothing else.
        mutating func integer() -> Int? {
            _ = peek()
            var value = 0, count = 0
            while let next = digit() {
                value = value * 10 + next
                count += 1
                guard count <= 4 else { return nil }
            }
            return count > 0 && (at == end || isBlank(bytes[at])) ? value : nil
        }

        /// `-0.5`, `.5`, `1`, `1.2e-05`. Not `nan`, `inf`, `0x1p3` or `0,5`.
        mutating func number() throws -> Double {
            guard let first = peek() else { throw Failure.wrongCount }
            let isNegative = first == UInt8(ascii: "-")
            if isNegative || first == UInt8(ascii: "+") { at += 1 }
            var value = 0.0, digits = 0, exponent = 0
            while let next = digit() {
                value = value * 10 + Double(next)
                digits += 1
            }
            if at < end, bytes[at] == UInt8(ascii: ".") {
                at += 1
                while let next = digit() {
                    value = value * 10 + Double(next)
                    digits += 1
                    exponent -= 1
                }
            }
            guard digits > 0 else { throw Failure.badNumber }
            if at < end, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
                at += 1
                let isDown = at < end && bytes[at] == UInt8(ascii: "-")
                if isDown || (at < end && bytes[at] == UInt8(ascii: "+")) { at += 1 }
                var power = 0, count = 0
                while let next = digit() {
                    power = min(9_999, power * 10 + next)
                    count += 1
                }
                guard count > 0 else { throw Failure.badNumber }
                exponent += isDown ? -power : power
            }
            guard at == end || isBlank(bytes[at]) else { throw Failure.badNumber }
            if exponent != 0, value != 0 {
                value = exponent < 0 ? value / pow(10, Double(-exponent)) : value * pow(10, Double(exponent))
            }
            guard value.isFinite else { throw Failure.badNumber }
            return isNegative ? -value : value
        }
    }
}
