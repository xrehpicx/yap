import Foundation

/// The small text helpers the Living Memory modules share.
enum YapLivingMemoryText {
    private static let posix = Locale(identifier: "en_US_POSIX")

    /// One trimmed line, cut at a word when it is longer than `limit`. `nil` when nothing
    /// is left of it.
    static func line(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let flat = text
            .components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return flat.isEmpty ? nil : YapVisualOCRText.shortened(flat, limit: limit)
    }

    /// What two spellings of the same words have in common: no case, no accents, single spaces.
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
