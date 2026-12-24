import Foundation

/// Text on its way into the index and out of it.
enum YapSearchText {
    /// What a match is between in a snippet. Nobody says these, and `indexed` lets none in.
    static let matchStart = "\u{2}"
    static let matchEnd = "\u{3}"
    /// Put between the characters of scripts that are written without spaces, which the index would
    /// otherwise take for one long word: `会议` could not be found in `今天的会议`.
    static let seam: Unicode.Scalar = "\u{200B}"
    /// A long PDF is not worth more than this.
    static let limit = 60_000

    /// Text as it is indexed: on one line, with seams.
    static func indexed(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var before: Unicode.Scalar?
        var wantsSpace = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars.prefix(limit) {
            if scalar == seam { continue }
            if scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7f {
                wantsSpace = !out.isEmpty
                before = nil
                continue
            }
            if wantsSpace {
                out.append(" ")
                wantsSpace = false
            }
            if let before, isSeam(between: before, and: scalar) { out.append(seam) }
            out.append(scalar)
            before = scalar
        }
        return String(out)
    }

    static func shown(_ text: String) -> String {
        guard text.unicodeScalars.contains(seam) else { return text }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: text.unicodeScalars.lazy.filter { $0 != seam })
        return String(out)
    }

    private static func isSeam(between before: Unicode.Scalar, and next: Unicode.Scalar) -> Bool {
        guard isUnspaced(before) || isUnspaced(next) else { return false }
        return !isMark(next) && isWord(before) && isWord(next)
    }

    static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return false
        }
    }

    static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil || isMark(scalar)
    }

    /// Chinese, Japanese, Thai, Lao, Khmer and Burmese.
    private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case ..<0x0E00: return false
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3005...0x3007, 0x3040...0x30FF, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9D, 0x20000...0x3FFFF: return true
        default: return false
        }
    }
}

/// Turns what was typed into a query FTS5 can take, whatever was typed.
///
/// Every word is searched for as the beginning of one, and all of them have to be there. Words in
/// quotes are searched for exactly as they are. Nothing typed is ever read as FTS5's own syntax:
/// all of it goes in quotes.
public enum YapFTSQueryBuilder {
    /// So many words say what is looked for. A page pasted into the field would be a query deeper than
    /// SQLite takes.
    static let wordLimit = 32

    /// `nil` when there is nothing to look for.
    public static func match(for text: String) -> String? {
        var clauses: [(text: String, isExact: Bool)] = []
        var word = ""
        var isQuoted = false
        func flush() {
            let clause = YapSearchText.indexed(word)
            if clause.unicodeScalars.contains(where: isSearchable) { clauses.append((clause, isQuoted)) }
            word = ""
        }
        for character in text {
            guard clauses.count < wordLimit else { break }
            // The iPhone's keyboard types the curly ones.
            if "\"“”„«»".contains(character) {
                flush()
                isQuoted.toggle()
            } else if character.isWhitespace, !isQuoted {
                flush()
            } else {
                word.append(character)
            }
        }
        // A quote nobody has closed yet is still being typed.
        if isQuoted {
            isQuoted = false
            let open = word
            word = ""
            for part in open.split(whereSeparator: \.isWhitespace).prefix(wordLimit) {
                word = String(part)
                flush()
            }
        } else {
            flush()
        }
        guard !clauses.isEmpty else { return nil }
        clauses = Array(clauses.prefix(wordLimit))
        // One letter begins too many words to go through all that was said.
        if clauses.count == 1, !clauses[0].isExact, clauses[0].text.utf8.count == 1 {
            return "{title speaker} : \(quoted(clauses[0].text))*"
        }
        return clauses.map { quoted($0.text) + ($0.isExact ? "" : "*") }.joined(separator: " AND ")
    }

    /// Whether one of a few lines has every word of `text`, without the index: for telling what is
    /// only about the same from what says so.
    public static func isMet(by lines: [String], for text: String) -> Bool {
        let words = text.components(separatedBy: CharacterSet.alphanumerics.union(.nonBaseCharacters).inverted).filter { !$0.isEmpty }.prefix(wordLimit)
        guard !words.isEmpty else { return false }
        return lines.contains { line in
            words.allSatisfy { line.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    private static func isSearchable(_ scalar: Unicode.Scalar) -> Bool {
        YapSearchText.isWord(scalar) && !YapSearchText.isMark(scalar)
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

public enum YapSnippetParser {
    /// Reads a snippet as `snippet()` marks it.
    public static func parse(_ marked: String) -> YapSearchSnippet {
        var runs: [YapSearchSnippet.Run] = []
        var text = String.UnicodeScalarView()
        func flush(_ isMatch: Bool) {
            guard !text.isEmpty else { return }
            runs.append(YapSearchSnippet.Run(text: String(text), isMatch: isMatch))
            text = String.UnicodeScalarView()
        }
        for scalar in marked.unicodeScalars {
            switch scalar {
            case "\u{2}": flush(false)
            case "\u{3}": flush(true)
            case YapSearchText.seam: break
            default: text.append(scalar)
            }
        }
        flush(false)
        return YapSearchSnippet(runs: runs)
    }
}
