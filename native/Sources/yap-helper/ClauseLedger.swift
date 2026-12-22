import Foundation

/// Splits formatted dictation into clauses that can be polished on their own.
///
/// It runs on the output of the deterministic formatter over the WHOLE take, never on raw
/// recognizer fragments. Spoken corrections ("scratch that"), lists and paragraphs reach across
/// clauses, and by then they are already resolved.
enum ClauseSplitter {
    struct Clause: Equatable, Sendable {
        let text: String
        /// Whitespace between this clause and the next, exactly as written.
        let separator: String
        /// False for list items: the formatter laid them out, and a model would renumber them.
        let polishable: Bool
    }

    /// Sentences shorter than this are never divided at a comma.
    static let minimumWordsToDivide = 14
    static let minimumWordsBeforeComma = 6
    static let minimumWordsAfterComma = 5

    private static let abbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "no.", "inc.", "ltd.",
        "jr.", "sr.", "approx.", "fig.", "a.m.", "p.m.", "u.s.", "u.k.",
    ]
    private static let listLine = try! NSRegularExpression(pattern: #"^\s*(?:\d{1,2}[.)]|[-•*])\s"#)
    /// A comma that opens an independent clause, never one between list items.
    private static let clauseComma = try! NSRegularExpression(
        pattern: #",\s+(?=(?:and then|and (?:i|we|you|it|they|he|she|that|this|also)|but|so|because|then)\b)"#,
        options: [.caseInsensitive])

    /// Joining every `text + separator` gives back `text` unchanged.
    static func split(_ text: String) -> [Clause] {
        var clauses: [Clause] = []
        var index = text.startIndex
        while index < text.endIndex {
            let lineEnd = text[index...].firstIndex(of: "\n") ?? text.endIndex
            var next = lineEnd
            while next < text.endIndex, text[next].isWhitespace { next = text.index(after: next) }
            let line = String(text[index..<lineEnd])
            let gap = String(text[lineEnd..<next])
            if listLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                clauses.append(Clause(text: line, separator: gap, polishable: false))
            } else {
                var pieces = sentences(in: line).flatMap(divideAtCommas)
                if let last = pieces.popLast() {
                    pieces.append(Clause(text: last.text, separator: last.separator + gap, polishable: last.polishable))
                } else if !gap.isEmpty {
                    pieces.append(Clause(text: "", separator: gap, polishable: false))
                }
                clauses.append(contentsOf: pieces)
            }
            index = next
        }
        return clauses
    }

    private static func sentences(in line: String) -> [Clause] {
        var out: [Clause] = []
        var start = line.startIndex
        var index = line.startIndex
        while index < line.endIndex {
            guard ".!?".contains(line[index]) else {
                index = line.index(after: index)
                continue
            }
            var end = line.index(after: index)
            while end < line.endIndex, ".!?\"')]”’".contains(line[end]) { end = line.index(after: end) }
            guard end < line.endIndex, line[end].isWhitespace else {
                index = end
                continue
            }
            var next = end
            while next < line.endIndex, line[next].isWhitespace { next = line.index(after: next) }
            let token = line[start..<end].split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
            let isInitial = token.count == 2 && token.first?.isLetter == true && token != "i."
            guard next < line.endIndex, !line[next].isLowercase, !abbreviations.contains(token), !isInitial else {
                index = end
                continue
            }
            out.append(Clause(text: String(line[start..<end]), separator: String(line[end..<next]), polishable: true))
            start = next
            index = next
        }
        if start < line.endIndex {
            out.append(Clause(text: String(line[start...]), separator: "", polishable: true))
        }
        return out
    }

    private static func divideAtCommas(_ sentence: Clause) -> [Clause] {
        let text = sentence.text
        guard wordCount(text) >= minimumWordsToDivide, !text.contains(where: { "\"“”`".contains($0) }) else {
            return [sentence]
        }
        var out: [Clause] = []
        var start = text.startIndex
        for match in clauseComma.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let afterComma = text.index(after: range.lowerBound)
            guard wordCount(text[start..<afterComma]) >= minimumWordsBeforeComma,
                  wordCount(text[range.upperBound...]) >= minimumWordsAfterComma else { continue }
            out.append(Clause(
                text: String(text[start..<afterComma]),
                separator: String(text[afterComma..<range.upperBound]), polishable: true))
            start = range.upperBound
        }
        out.append(Clause(text: String(text[start...]), separator: sentence.separator, polishable: true))
        return out
    }

    private static func wordCount<S: StringProtocol>(_ text: S) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// Fits a polished clause back where it came from. A model handed half a sentence writes a
    /// whole one, with a capital and a full stop that do not belong in the middle.
    static func restoringEdges(of source: String, in polished: String) -> String {
        var out = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = source.last, !out.isEmpty else { return source }
        if !".!?\"')]”’`".contains(last) {
            while let end = out.last, ".!?,;:".contains(end) { out.removeLast() }
            if ",;:".contains(last) { out.append(last) }
        }
        if let first = source.first, first.isLowercase, let opened = out.first, opened.isUppercase,
           opened.lowercased() == String(first)
        {
            out = String(first) + out.dropFirst()
        }
        return out.isEmpty ? source : out
    }
}

/// Clauses polished during one take. Each is written once and never again, so speech that
/// arrives later cannot restyle a thought that has already settled.
///
/// Only the wording releases a clause: if the recognizer changes its mind about what was said,
/// or the speaker takes it back, the clause is no longer in the text and is not looked up.
struct ClauseLedger: Sendable {
    struct Key: Hashable, Sendable {
        /// Everything except the words that shaped the polish (app, settings, screen).
        let scope: Int
        let words: [String]
        let ending: String
    }

    private(set) var takeID: UInt64 = 0
    private var polished: [Key: String] = [:]

    var count: Int { polished.count }

    mutating func reset(takeID: UInt64) {
        self.takeID = takeID
        polished.removeAll(keepingCapacity: true)
    }

    /// Locks `text` for `key`. The first write wins; returns whether this was it.
    @discardableResult
    mutating func lock(_ text: String, for key: Key, takeID: UInt64) -> Bool {
        if takeID > self.takeID { reset(takeID: takeID) }
        guard takeID == self.takeID, polished[key] == nil else { return false }
        polished[key] = text
        return true
    }

    func text(for key: Key, takeID: UInt64) -> String? {
        takeID == self.takeID ? polished[key] : nil
    }

    /// The recognizer often moves a comma or a sentence capital when it hears more. Neither
    /// changes what was said, so neither unlocks a clause. Its ending does: "?" is not ".".
    static func key(for clause: String, scope: Int) -> Key {
        var words = clause.split(whereSeparator: \.isWhitespace).map { word -> String in
            var word = String(word)
            while let last = word.last, ",;:".contains(last) { word.removeLast() }
            return word
        }.filter { !$0.isEmpty }
        if let first = words.first, let initial = first.first {
            words[0] = initial.lowercased() + first.dropFirst()
        }
        let ending = clause.last.map { $0.isLetter || $0.isNumber ? "" : String($0) } ?? ""
        return Key(scope: scope, words: words, ending: ending)
    }
}

/// Keeps text that has settled on screen as it stands when the finished take arrives.
enum SettledPrefix {
    /// Words the final text may leave out without saying anything different. A missing content
    /// word is a correction, and the text on screen has to follow it.
    private static let cleanedUp: Set<String> = [
        "um", "uh", "uhm", "erm", "hmm", "like", "you", "know", "so", "well", "just", "basically", "the", "a", "an",
    ]

    /// `final`, with its opening replaced by the first `lockedCount` characters already on
    /// screen. nil when the two say different things: then the words matter more than the calm.
    static func reconcile(typed: String, lockedCount: Int, final: String) -> String? {
        guard lockedCount > 0, lockedCount <= typed.count else { return nil }
        var locked = String(typed.prefix(lockedCount))
        while locked.last?.isWhitespace == true { locked.removeLast() }
        let lockedWords = words(in: locked)
        guard !lockedWords.isEmpty else { return nil }

        let finalSpans = KeyUpSuffixDiff.wordSpans(in: final)
        let finalWords = finalSpans.map { $0.normalized.replacingOccurrences(of: "’", with: "'") }
        // The formatter writes numbers and names its own way at key-up. Comparing with the
        // formatted form too keeps "twenty five" from counting as different words from "25".
        let formatted = words(in: InverseTextNormalization.apply(Formatter.format(locked)))
        guard let end = [lockedWords, formatted].lazy.compactMap({ consumed($0, in: finalWords) }).first else {
            return nil
        }

        let lastToken = final[finalSpans[end - 1].startIndex..<finalSpans[end - 1].endIndex]
        var rest = String(final[finalSpans[end - 1].endIndex...])
        // Closing the sentence appends to what is on screen; it restyles nothing.
        if locked.last.map({ $0.isLetter || $0.isNumber }) == true {
            let closing = lastToken.reversed().prefix(while: { ".,!?;:".contains($0) })
            locked += String(closing.reversed())
        } else if let last = locked.last, ".!?".contains(last),
                  let letter = rest.firstIndex(where: { !$0.isWhitespace }), rest[letter].isLowercase
        {
            let token = rest[letter...].prefix(while: { !$0.isWhitespace })
            let isPlainWord = token.allSatisfy { $0.isLowercase || ".,!?;:'’".contains($0) }
            if isPlainWord { rest.replaceSubrange(letter...letter, with: rest[letter].uppercased()) }
        }
        return locked + rest
    }

    private static func words(in text: String) -> [String] {
        KeyUpSuffixDiff.wordSpans(in: text).map { $0.normalized.replacingOccurrences(of: "’", with: "'") }
    }

    /// How many final words `locked` accounts for, when the only difference is a few small words
    /// that were cleaned out of it.
    private static func consumed(_ locked: [String], in final: [String]) -> Int? {
        guard !locked.isEmpty else { return nil }
        let allowance = max(1, locked.count / 6)
        var dropped = 0
        var position = 0
        for word in locked {
            if position < final.count, final[position] == word {
                position += 1
                continue
            }
            dropped += 1
            guard dropped <= allowance, cleanedUp.contains(word) else { return nil }
        }
        return position > 0 ? position : nil
    }
}
