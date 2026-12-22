import Foundation

/// The small text helpers the Living Memory modules share.
enum YapLivingMemoryText {
    private static let posix = Locale(identifier: "en_US_POSIX")

    /// One character can carry millions of accents, so text is limited in bytes as well. This
    /// is plenty for every script, and makes 480 bytes of a 40 character label.
    static let bytesPerCharacter = 12

    /// The most that is read of any text to make a line of it. Far more than the longest line.
    static let rawByteLimit = 4_096
    /// The longest thing that is taken for a name, or for the id of a recording.
    static let nameByteLimit = 1_024

    /// Whether `text` is at most `limit` bytes. Looks no further than that, however long it is.
    static func fits(_ text: String, bytes limit: Int) -> Bool {
        text.utf8.prefix(limit + 1).count <= limit
    }

    /// The start of `text`, at most `rawByteLimit` bytes of it, in whole characters. This has
    /// to come before anything that goes over the text, which takes long for a huge one.
    static func head(_ text: String) -> String {
        var bytes = Array(text.utf8.prefix(rawByteLimit + 1))
        guard bytes.count > rawByteLimit else { return text }
        // Back to where a scalar starts.
        while let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() }
        bytes.removeLast()
        // The last character may go on after the cut.
        return String(String(decoding: bytes, as: UTF8.self).dropLast())
    }

    /// One trimmed line, cut at a word when it is longer than `limit`. `nil` when nothing
    /// is left of it.
    static func line(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let flat = head(text)
            .components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        var short = YapVisualOCRText.shortened(flat, limit: limit)
        // Whole characters, so an accent is never left without its letter.
        while short.utf8.count > limit * bytesPerCharacter { short.removeLast() }
        while short.last?.isWhitespace == true { short.removeLast() }
        return short.isEmpty ? nil : short
    }

    /// What two spellings of the same words have in common: no case, no accents, single spaces.
    /// Reads all of `text`, so that has to be a `line` already, or to have been found to fit.
    static func key(_ text: String) -> String {
        text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posix)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Dates are spoken and shown in English, in the calendar's own time zone.
    static func dateFormatter(_ format: String, calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = posix
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return formatter
    }
}
