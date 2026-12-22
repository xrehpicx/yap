import Foundation

/// A text's UTF-16 units, to look at what is next to a place without copying the text.
///
/// Places are counted as `NSRange` does. Anything before the beginning or after the end reads
/// as a character that is nothing in particular, so there is no need to check for either.
struct YapTextUnits {
    private let text: NSString
    private let units: [UInt16]

    init(_ text: String) {
        self.text = text as NSString
        units = Array(text.utf16)
    }

    var count: Int { units.count }

    /// The character there. Half of one that takes two units reads as nothing in particular.
    subscript(index: Int) -> Unicode.Scalar {
        guard index >= 0, index < units.count else { return "\0" }
        return Unicode.Scalar(units[index]) ?? "\0"
    }

    /// Whether any of `characters` is anywhere in the text.
    func contains(anyOf characters: String) -> Bool {
        text.rangeOfCharacter(from: CharacterSet(charactersIn: characters)).location != NSNotFound
    }

    /// Whether a line ends there.
    func isLineBreak(_ index: Int) -> Bool {
        switch self[index].value {
        case 0x0A...0x0D, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    func isLineStart(_ index: Int) -> Bool {
        index <= 0 || isLineBreak(index - 1)
    }

    /// A space or a tab.
    func isBlank(_ index: Int) -> Bool {
        let character = self[index]
        return character == " " || character == "\t"
    }

    /// Any space, a line break among them.
    func isSpace(_ index: Int) -> Bool {
        self[index].properties.isWhitespace
    }

    func skippingBlanks(from index: Int) -> Int {
        var index = index
        while isBlank(index) { index += 1 }
        return index
    }

    func skippingBlanks(before index: Int) -> Int {
        var index = index
        while isBlank(index - 1) { index -= 1 }
        return index
    }

    /// Past any spaces, and never into the next line.
    func skippingSpaces(from index: Int) -> Int {
        var index = index
        while isSpace(index), !isLineBreak(index) { index += 1 }
        return index
    }

    func isLetter(at index: Int) -> Bool {
        scalar(at: index).map(Self.isLetter) ?? false
    }

    func isDigit(at index: Int) -> Bool {
        self[index].properties.generalCategory == .decimalNumber
    }

    /// Whether a letter, a number or an underscore ends right before `index`.
    func isNamePart(before index: Int) -> Bool {
        let previous = self[index - 1]
        if previous == "_" { return true }
        let isPair = index >= 2 && UTF16.isTrailSurrogate(units[index - 1])
        guard let scalar = scalar(at: isPair ? index - 2 : index - 1) else { return false }
        return Self.isLetter(scalar) || Self.isNumber(scalar)
    }

    /// The end of the character at `index` when it can be part of a name, a number or a file's
    /// name, and `nil` when it cannot.
    func listCharacter(at index: Int) -> Int? {
        guard let scalar = scalar(at: index) else { return nil }
        let isPart = "_$.-".unicodeScalars.contains(scalar) || Self.isLetter(scalar) || Self.isNumber(scalar)
        return isPart ? index + UTF16.width(scalar) : nil
    }

    /// The small letters from a to z that end right before `index`.
    func smallWord(before index: Int) -> (word: String, start: Int)? {
        // Longer than any word that is looked for, so there is no need to read on.
        let limit = 16
        var start = index
        while index - start < limit, ("a"..."z").contains(self[start - 1]) { start -= 1 }
        guard start < index else { return nil }
        return (String(decoding: units[start..<index], as: UTF16.self), start)
    }

    private func scalar(at index: Int) -> Unicode.Scalar? {
        guard index >= 0, index < units.count else { return nil }
        if let scalar = Unicode.Scalar(units[index]) { return scalar }
        guard index + 1 < units.count, UTF16.isLeadSurrogate(units[index]),
              UTF16.isTrailSurrogate(units[index + 1]) else { return nil }
        return UTF16.decode(UTF16.EncodedScalar([units[index], units[index + 1]]))
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    private static func isNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
}

/// Places in a text, put in order once and joined where they touch, so that asking about one
/// takes a handful of steps however many there are.
struct YapTextRanges {
    private let ranges: [NSRange]

    init(_ ranges: [NSRange]) {
        var joined: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) where range.length > 0 {
            if let last = joined.last, range.location <= NSMaxRange(last) {
                joined[joined.count - 1] = NSUnionRange(last, range)
            } else {
                joined.append(range)
            }
        }
        self.ranges = joined
    }

    func intersects(_ range: NSRange) -> Bool {
        let index = ranges.partitionPoint(where: { NSMaxRange($0) > range.location })
        return index < ranges.count && ranges[index].location < NSMaxRange(range)
    }
}

extension Array {
    /// The first element it is true of, or `count`, when it is true of all that follow too.
    func partitionPoint(where isTrue: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if isTrue(self[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}
