import Foundation
import os

/// Finds the words somebody may have meant who left the vowels out: `rprt` is "report".
///
/// The words are those of `YapGlideWordList`, which stay where they are in the binary. All that
/// is kept in memory is one number for each: a hash of its consonants, where it begins in the
/// list and how common it is. That is 200 KB for the whole of English, made on first use and off
/// the main thread, with nothing of the user's in it. It is read from several threads at once.
final class YapSkeletonIndex: Sendable {
    struct Match: Equatable, Sendable {
        /// As the list writes it: `I'm`, `Friday`.
        var word: String
        /// 0 for the commonest.
        var rank: Int
        /// How many of its letters were left out.
        var dropped: Int
    }

    static let english = YapSkeletonIndex(source: YapGlideWordList.source)

    /// The longest word that is looked up.
    static let maximumLetters = 24
    private static let offsetBits: UInt64 = 20
    private static let rankBits: UInt64 = 16

    private let source: String
    /// The hash of the consonants, then where the word begins, then its rank. Sorted.
    private let entries: [UInt64]

    init(source: String) {
        var source = source
        source.makeContiguousUTF8()
        self.source = source
        var entries: [UInt64] = []
        entries.reserveCapacity(YapGlideWordList.wordCount)
        Self.withBytes(of: source) { bytes in
            var index = 0, rank = 0, tier = 0
            while index < bytes.count {
                guard !Self.isSpace(bytes[index]) else {
                    index += 1
                    continue
                }
                let start = index
                while index < bytes.count, !Self.isSpace(bytes[index]) { index += 1 }
                let word = bytes[start..<index]
                if word.first == UInt8(ascii: "#") {
                    tier = Int(String(decoding: word.dropFirst(), as: UTF8.self)) ?? tier
                    continue
                }
                let place = tier == 0 ? rank : tier
                rank += 1
                guard start < 1 << Int(Self.offsetBits), let key = Self.key(of: word) else { continue }
                entries.append(
                    key << (Self.offsetBits + Self.rankBits) | UInt64(start) << Self.rankBits
                        | UInt64(min(place, 1 << Int(Self.rankBits) - 1)))
            }
        }
        entries.sort()
        self.entries = entries
    }

    var count: Int { entries.count }
    /// What it takes in memory.
    var byteCount: Int { entries.capacity * MemoryLayout<UInt64>.stride }

    /// The words `typed` is short for: every letter of it is in the word, in order, and what the
    /// word has besides is vowels and the second of two letters. In no order.
    func matches(for typed: String) -> [Match] {
        guard let letters = Self.letters(of: typed) else { return [] }
        return Self.withBytes(of: source) { bytes in
            found(letters[...], in: bytes).compactMap { entry in
                let word = Self.word(at: entry, in: bytes)
                guard let dropped = Self.dropped(from: word, leaving: letters) else { return nil }
                return Match(word: String(decoding: word, as: UTF8.self), rank: Self.rank(of: entry), dropped: dropped)
            }
        }
    }

    /// The word itself, whatever its case. Not "can't" for "cant".
    func entry(for word: String) -> Match? {
        let plain = YapKeyboardEditDistance.normalized(word)
        guard let letters = Self.letters(of: plain) else { return nil }
        return Self.withBytes(of: source) { bytes in
            for entry in found(letters[...], in: bytes) {
                let known = Self.word(at: entry, in: bytes)
                if known.lazy.map(Self.lowered).elementsEqual(plain.utf8) {
                    return Match(word: String(decoding: known, as: UTF8.self), rank: Self.rank(of: entry), dropped: 0)
                }
            }
            return nil
        }
    }

    // MARK: By first letter

    /// How many words one letter may stand for.
    static let wordsPerLetter = 24

    /// The commonest words by their first letter, for First-Letter Taps. Only made for that.
    var commonest: [Character: [Match]] {
        initials.withLock { made in
            if let made { return made }
            var found: [Character: [Match]] = [:]
            Self.withBytes(of: source) { bytes in
                let ranked = entries.sorted { Self.rank(of: $0) < Self.rank(of: $1) }
                for entry in ranked.prefix(4_000) {
                    let word = Self.word(at: entry, in: bytes)
                    guard let first = word.first, word.count > 1 else { continue }
                    let letter = Character(UnicodeScalar(Self.lowered(first)))
                    guard found[letter, default: []].count < Self.wordsPerLetter else { continue }
                    found[letter, default: []].append(Match(
                        word: String(decoding: word, as: UTF8.self), rank: Self.rank(of: entry), dropped: word.count - 1))
                }
            }
            made = found
            return found
        }
    }
    private let initials = OSAllocatedUnfairLock<[Character: [Match]]?>(initialState: nil)

    // MARK: Bytes

    private static func withBytes<Result>(of text: String, _ body: (UnsafeBufferPointer<UInt8>) -> Result) -> Result {
        // Contiguous since `init`: nothing is copied.
        text.utf8.withContiguousStorageIfAvailable(body) ?? Array(text.utf8).withUnsafeBufferPointer(body)
    }

    private func found(_ letters: ArraySlice<UInt8>, in bytes: UnsafeBufferPointer<UInt8>) -> ArraySlice<UInt64> {
        guard let key = Self.key(of: letters) else { return [] }
        let shift = Self.offsetBits + Self.rankBits
        func firstPlace(notBefore value: UInt64) -> Int {
            var low = 0, high = entries.count
            while low < high {
                let middle = (low + high) / 2
                if entries[middle] < value { low = middle + 1 } else { high = middle }
            }
            return low
        }
        return entries[firstPlace(notBefore: key << shift)..<firstPlace(notBefore: (key + 1) << shift)]
    }

    private static func rank(of entry: UInt64) -> Int { Int(entry & (1 << rankBits - 1)) }

    private static func word(at entry: UInt64, in bytes: UnsafeBufferPointer<UInt8>) -> Slice<UnsafeBufferPointer<UInt8>> {
        let start = Int(entry >> rankBits & (1 << offsetBits - 1))
        var end = start
        while end < bytes.count, !isSpace(bytes[end]) { end += 1 }
        return bytes[start..<end]
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A }
    private static func lowered(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
    private static func isLetter(_ byte: UInt8) -> Bool { byte >= 97 && byte <= 122 }

    static func isVowel(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a"), UInt8(ascii: "e"), UInt8(ascii: "i"), UInt8(ascii: "o"), UInt8(ascii: "u"): return true
        default: return false
        }
    }

    /// Its letters in lowercase, without an apostrophe. `nil` for anything but a word in English.
    static func letters(of word: String) -> [UInt8]? {
        var letters: [UInt8] = []
        for byte in word.utf8 {
            let byte = lowered(byte)
            if isLetter(byte) { letters.append(byte) } else if byte != UInt8(ascii: "'") { return nil }
            if letters.count > maximumLetters { return nil }
        }
        return letters.isEmpty ? nil : letters
    }

    /// The consonants, and a vowel only where the word begins with it; one letter twice in a row
    /// counts once. The same for a word and for every short form of it that is understood.
    private static func key<Bytes: Sequence>(of word: Bytes) -> UInt64? where Bytes.Element == UInt8 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        var last: UInt8 = 0, isFirst = true
        for byte in word {
            let byte = lowered(byte)
            guard isLetter(byte) else { continue }
            if !isFirst, isVowel(byte) || byte == last { continue }
            value = (value ^ UInt64(byte)) &* 0x100_0000_01B3
            last = byte
            isFirst = false
        }
        // 28 bits: with the rest of the entry, one number.
        return isFirst ? nil : (value ^ value >> 32) & 0xFFF_FFFF
    }

    /// How many letters of `word` are missing from `typed`, or `nil` when it is not short for it.
    static func dropped<Bytes: Sequence>(from word: Bytes, leaving typed: [UInt8]) -> Int? where Bytes.Element == UInt8 {
        var next = 0, dropped = 0
        var last: UInt8 = 0
        for byte in word {
            let byte = lowered(byte)
            guard isLetter(byte) else { continue }
            if next < typed.count, typed[next] == byte {
                next += 1
            } else if isVowel(byte) || byte == last {
                dropped += 1
            } else {
                return nil
            }
            last = byte
        }
        return next == typed.count ? dropped : nil
    }
}
