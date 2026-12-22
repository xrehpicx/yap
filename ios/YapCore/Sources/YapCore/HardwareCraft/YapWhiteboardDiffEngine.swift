import Foundation

// What changed on a whiteboard between two photos of it in one meeting: minute 10 against
// minute 50. It works on the lines read off each photo, and is not misled by the reader: a
// comma, a bullet or a space seen in one photo and not in the other is no change. A digit,
// a sign or a decimal point is.

// MARK: - Diff

/// A line that was reworded, or added to.
public struct YapWhiteboardModification: Codable, Equatable, Sendable {
    public var before: String
    public var after: String

    public init(before: String, after: String) {
        self.before = before
        self.after = after
    }
}

public struct YapWhiteboardDiff: Codable, Equatable, Sendable {
    /// In the order they stand on the later board.
    public var addedLines: [String]
    /// In the order they stood on the earlier board.
    public var removedLines: [String]
    /// In the order they stand on the later board.
    public var modifiedPairs: [YapWhiteboardModification]
    /// Names and technical terms that were not on the board before, for Heard.
    public var newHeardTerms: [String]

    public init(
        addedLines: [String] = [],
        removedLines: [String] = [],
        modifiedPairs: [YapWhiteboardModification] = [],
        newHeardTerms: [String] = []
    ) {
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.modifiedPairs = modifiedPairs
        self.newHeardTerms = newHeardTerms
    }

    public var isEmpty: Bool {
        addedLines.isEmpty && removedLines.isEmpty && modifiedPairs.isEmpty
    }

    /// The line in the meeting's brief: "+4 additions, 1 updated".
    public var summary: String {
        var parts: [String] = []
        if !addedLines.isEmpty { parts.append("+" + YapEditorialFormat.count(addedLines.count, "addition")) }
        if !modifiedPairs.isEmpty { parts.append("\(modifiedPairs.count) updated") }
        if !removedLines.isEmpty { parts.append("\(removedLines.count) removed") }
        return parts.isEmpty ? "No changes" : parts.joined(separator: ", ")
    }
}

// MARK: - Engine

public enum YapWhiteboardDiffEngine {
    /// Two lines at least this alike are one line that was changed.
    static let modifiedSimilarity = 0.6
    /// With more text than this on the two boards together, in bytes and one more for every
    /// line, it is no whiteboard: a full page of print is about 4,000. Its lines are then
    /// compared just as they were read, none are paired, and nothing on it is taken for Heard.
    static let boardLimit = 100_000
    /// How much of the older photos is read for terms that are not new, counted the same way
    /// and from the latest back: some hundred boards of a few words a line. A term that was
    /// only there before that counts as new again.
    static let historyLimit = 50_000
    /// And how many of their lines are looked at, those too long to be read among them.
    static let historyLineLimit = 5_000
    /// With more unmatched pairs than this to compare, none are: a page of dense text is
    /// not a whiteboard, and its lines are reported as added and removed.
    static let pairLimit = 20_000
    /// Comparing letters takes the product of two lengths. A line with a longer key than
    /// this, in bytes, is compared by its words only.
    static let spellingLimit = 256
    /// The same for a whole board: with more letters against letters than this, every line
    /// is compared by its words only. About 2,800 changed letters on each photo.
    static let spellingWorkLimit = 8_000_000
    /// With more words to look up than this, lines are not paired, as with `pairLimit`. A
    /// word is a number by then, so a long one costs no more than a short one.
    static let wordWorkLimit = 500_000
    /// Anything longer, in bytes, is not a word anyone says.
    static let termLimit = 64
    /// How many letters against letters are spent on telling a new term from a known one
    /// misread. After that no more are taken: Heard is better without a term than with a
    /// misread one.
    static let termWorkLimit = 4_000_000
    /// No more terms than this are taken from one diff.
    static let termCountLimit = 200

    /// - Parameters:
    ///   - earlierLines: what was on the board before `beforeLines`, in older photos, the
    ///     oldest first. A term found there is not a new one. Only the latest are read, up
    ///     to `historyLimit`.
    ///   - isEveryday: whether a word is ordinary English. `nil` without a word list: then
    ///     only words that look technical ("gRPC", "K8s"), and names inside a sentence, are
    ///     taken for Heard.
    public static func diff(
        beforeLines: [String],
        afterLines: [String],
        earlierLines: [String] = [],
        isEveryday: ((String) -> Bool)? = YapWhiteboardDiffEngine.wordList
    ) -> YapWhiteboardDiff {
        let size = beforeLines.reduce(0) { $0 + cost($1) } + afterLines.reduce(0) { $0 + cost($1) }
        let isBoard = size <= boardLimit
        let before = beforeLines.compactMap { isBoard ? Line($0) : Line(asRead: $0) }
        let after = afterLines.compactMap { isBoard ? Line($0) : Line(asRead: $0) }

        // The same line is the same wherever it stands, and as many times as it is there.
        var unclaimed: [String: [Int]] = [:]
        for (index, line) in before.enumerated().reversed() {
            unclaimed[line.key, default: []].append(index)
        }
        var gone = Set(before.indices)
        var fresh: [Int] = []
        for (index, line) in after.enumerated() {
            if let match = unclaimed[line.key]?.popLast() {
                gone.remove(match)
            } else {
                fresh.append(index)
            }
        }

        let pairs = isBoard
            ? modifiedPairs(before: before, gone: gone.sorted(), after: after, fresh: fresh) : [:]
        let changedBefore = Set(pairs.values)
        let changed = fresh.filter { pairs[$0] != nil }
        return YapWhiteboardDiff(
            addedLines: fresh.filter { pairs[$0] == nil }.map { after[$0].text },
            removedLines: gone.subtracting(changedBefore).sorted().map { before[$0].text },
            modifiedPairs: changed.compactMap { index in
                pairs[index].map { YapWhiteboardModification(before: before[$0].text, after: after[index].text) }
            },
            newHeardTerms: !isBoard ? [] : heardTerms(
                in: fresh.map { after[$0].text },
                knownFrom: beforeLines,
                earlier: earlierLines,
                isEveryday: isEveryday
            )
        )
    }

    /// The system's word list, when there is one.
    public static var wordList: ((String) -> Bool)? {
        YapLexicon.hasWordList ? YapLexicon.isEveryday : nil
    }

    /// What a line takes of a limit: its bytes, and one more, so that empty ones count too.
    private static func cost(_ line: String) -> Int {
        line.utf8.count + 1
    }

    /// The first of `lines` that fit in `limit` together, looking at no more than
    /// `lineLimit` of them. One that does not fit is passed over.
    private static func fitting(_ lines: some Sequence<String>, limit: Int, lineLimit: Int) -> [String] {
        var left = limit
        return lines.prefix(lineLimit).filter { line in
            guard cost(line) <= left else { return false }
            left -= cost(line)
            return true
        }
    }

    /// The part of the older photos that is read, the oldest first.
    /// - Parameter newestFirst: their lines, from the latest back. Best a lazy sequence: no
    ///   more of it is made than is looked at.
    fileprivate static func history(_ newestFirst: some Sequence<String>) -> [String] {
        fitting(newestFirst, limit: historyLimit, lineLimit: historyLineLimit).reversed()
    }

    /// Two readings of one line have one key: what is left of `line` without case, accents,
    /// bullets, spacing and punctuation. What changes a number stays.
    static func normalized(_ line: String) -> String {
        Line(line)?.key ?? ""
    }

    // MARK: Lines

    private struct Line {
        /// As it was read, on one line.
        var text: String
        var words: [String]
        var key: String

        /// `nil` for a line with nothing on it but marks.
        init?(_ raw: String) {
            text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            words = Self.words(of: text)
            guard words.contains(where: { $0.contains { $0.isLetter || $0.isNumber } }) else { return nil }
            // "road map" and "roadmap" are one reading apart, "1 5" and "15" are two numbers.
            var key = ""
            for word in words {
                if let last = key.last, let first = word.first, last.isNumber, first.isNumber { key.append(" ") }
                key += word
            }
            self.key = key
        }

        /// The line and nothing worked out about it, for a board over `boardLimit`.
        init?(asRead raw: String) {
            guard raw.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            text = raw
            words = []
            key = raw
        }

        private static func words(of text: String) -> [String] {
            let folded = Array(
                text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            )
            var out = ""
            for (index, character) in folded.enumerated() {
                let previous = index > 0 ? folded[index - 1] : nil
                let next = index + 1 < folded.count ? folded[index + 1] : nil
                let beforeDigit = next?.isNumber ?? false
                let afterDigit = previous?.isNumber ?? false
                switch character {
                case _ where character.isLetter || character.isNumber:
                    out.append(character)
                case "+", "#", "%", "$", "€", "£", "¥", "<", ">", "=":
                    // First on the line with a space after it, it is a bullet.
                    let isBullet = previous == nil && (next?.isWhitespace ?? true)
                    out.append(isBullet ? " " : character)
                case ".":
                    // 1.5 is not 15. A full stop is nothing.
                    out.append(afterDigit && beforeDigit ? "." : " ")
                case ",":
                    // 1,000 is 1000.
                    if !(afterDigit && beforeDigit) { out.append(" ") }
                case "-", "−", "–":
                    // A minus stands against its number, with nothing before it.
                    let opens = previous.map { $0.isWhitespace || "($=<>".contains($0) } ?? true
                    out.append(opens && beforeDigit ? "-" : " ")
                case "'", "’", "‘":
                    break
                default:
                    out.append(" ")
                }
            }
            return out.split(separator: " ").map(String.init)
        }
    }

    // MARK: Changed Lines

    /// A line that is on one board only, made ready once to be compared with many others.
    private struct Unmatched {
        var index: Int
        /// Each word by its number: its bytes are read once, and not again for every line it
        /// is compared with.
        var words: [Int]
        var counts: [Int: Int]
        /// Empty when the line is too long to be compared letter by letter.
        var spelling: [UInt8]

        /// - Parameter numbers: the number of every word so far, the same for both boards.
        init(_ line: Line, index: Int, numbers: inout [String: Int]) {
            self.index = index
            words = []
            words.reserveCapacity(line.words.count)
            for word in line.words {
                let number = numbers[word] ?? numbers.count
                numbers[word] = number
                words.append(number)
            }
            counts = words.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            spelling = line.key.utf8.count <= spellingLimit ? Array(line.key.utf8) : []
        }
    }

    /// Which earlier line each fresh one was, by index: the most alike first.
    private static func modifiedPairs(before: [Line], gone: [Int], after: [Line], fresh: [Int]) -> [Int: Int] {
        guard gone.count * fresh.count <= pairLimit else { return [:] }
        let goneWords = gone.reduce(0) { $0 + before[$1].words.count }
        let freshWords = fresh.reduce(0) { $0 + after[$1].words.count }
        guard gone.count * freshWords + fresh.count * goneWords <= wordWorkLimit else { return [:] }

        var numbers: [String: Int] = [:]
        let old = gone.map { Unmatched(before[$0], index: $0, numbers: &numbers) }
        let new = fresh.map { Unmatched(after[$0], index: $0, numbers: &numbers) }
        let spellingWork = old.reduce(0) { $0 + $1.spelling.count } * new.reduce(0) { $0 + $1.spelling.count }
        let comparesSpelling = spellingWork <= spellingWorkLimit
        var candidates: [(score: Double, before: Int, after: Int)] = []
        for a in old {
            for b in new {
                let score = similarity(a, b, comparesSpelling: comparesSpelling)
                if score >= modifiedSimilarity { candidates.append((score, a.index, b.index)) }
            }
        }
        candidates.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            // Alike to the same degree: the line in the same place is the likelier one.
            let (nearA, nearB) = (abs(a.before - a.after), abs(b.before - b.after))
            if nearA != nearB { return nearA < nearB }
            return (a.after, a.before) < (b.after, b.before)
        }
        var pairs: [Int: Int] = [:]
        var taken = Set<Int>()
        for candidate in candidates where pairs[candidate.after] == nil && !taken.contains(candidate.before) {
            pairs[candidate.after] = candidate.before
            taken.insert(candidate.before)
        }
        return pairs
    }

    /// By the letters, for lines short enough, or by the words they share in any order:
    /// whichever finds them more alike.
    private static func similarity(_ a: Unmatched, _ b: Unmatched, comparesSpelling: Bool) -> Double {
        var spelling = 0.0
        if comparesSpelling, !a.spelling.isEmpty, !b.spelling.isEmpty {
            spelling = YapLexicon.similarity(a.spelling, b.spelling)
        }
        let (short, long) = a.words.count <= b.words.count ? (a, b) : (b, a)
        // "Launch plan" that became "Launch plan: beta on Friday, press on Monday".
        if short.words.count >= 2, long.words.starts(with: short.words) { return max(spelling, 0.75) }
        let shared = short.counts.reduce(0) { $0 + min($1.value, long.counts[$1.key] ?? 0) }
        return max(spelling, 2 * Double(shared) / Double(short.words.count + long.words.count))
    }

    // MARK: Heard

    /// Names and technical terms in `lines` that are not in `knownFrom` or `earlier`, each
    /// once, in order. No more is read of any of them than of a board, or of its history.
    static func heardTerms(
        in lines: [String],
        knownFrom: [String],
        earlier: [String] = [],
        isEveryday: ((String) -> Bool)?
    ) -> [String] {
        let lines = fitting(lines, limit: boardLimit, lineLimit: boardLimit)
        // A line that stayed on the board is in every photo, and is read once.
        let old = Set(fitting(knownFrom, limit: boardLimit, lineLimit: boardLimit))
            .union(history(earlier.lazy.reversed()))
        let known = Set(old.flatMap(candidates).map { $0.lowercased() })
        let knownSpellings = known.filter { $0.count >= 5 }.map(Spelling.init)
        let knownLength = knownSpellings.reduce(0) { $0 + $1.bytes.count }
        var work = 0
        var seen = Set<String>()
        var terms: [String] = []
        for line in lines {
            let words = candidates(in: line)
            // On a board written all in capitals, capitals say nothing.
            let isShouted = !line.contains(where: \.isLowercase)
            let isSentence = words.dropFirst().contains(where: isPlainWord)
            for (index, word) in words.enumerated() {
                // "Ask Maya about Stripe": both are words as well, and here they are names.
                // In "Launch Plan" the capitals are a heading's.
                let isNamed = isSentence && index > 0 && isCapitalized(word)
                    && (!isCapitalized(words[index - 1]) || (index == 1 && addressing.contains(words[0].lowercased())))
                guard isTerm(word, isShouted: isShouted, isNamed: isNamed, isEveryday: isEveryday) else { continue }
                let key = word.lowercased()
                guard !known.contains(key), !seen.contains(key) else { continue }
                seen.insert(key)
                if key.count >= 5 {
                    let spelling = Spelling(key)
                    work += knownLength * spelling.bytes.count
                    guard work <= termWorkLimit else { return terms }
                    if knownSpellings.contains(where: spelling.isMisreading) { continue }
                }
                terms.append(word)
                if terms.count == termCountLimit { return terms }
            }
        }
        return terms
    }

    private struct Spelling {
        var bytes: [UInt8]
        var digits: String

        init(_ word: String) {
            bytes = Array(word.utf8)
            digits = word.filter(\.isNumber)
        }

        /// "Kubemetes" is "Kubernetes" misread, and not a new term. "GPT-5" is not "GPT-4".
        func isMisreading(of known: Spelling) -> Bool {
            digits == known.digits && YapLexicon.similarity(bytes, known.bytes) >= 0.8
        }
    }

    /// The words of a line, as written. Addresses and links are left out: they are not
    /// words anyone says, and an email address is somebody's.
    private static func candidates(in line: String) -> [String] {
        line.split(whereSeparator: \.isWhitespace)
            .filter { !$0.contains("@") && !$0.contains("://") && !$0.lowercased().hasPrefix("www.") }
            .flatMap { $0.split { !($0.isLetter || $0.isNumber || "-.+#'’&".contains($0)) } }
            .compactMap { piece in
                var word = Substring(piece)
                while let first = word.first, !first.isLetter, !first.isNumber { word.removeFirst() }
                while let last = word.last, !last.isLetter, !last.isNumber, last != "+", last != "#" { word.removeLast() }
                for ending in ["'s", "’s"] where word.hasSuffix(ending) { word.removeLast(2) }
                return word.isEmpty || word.utf8.count > termLimit ? nil : String(word)
            }
    }

    /// A word in small letters that a heading would have capitalised.
    private static func isPlainWord(_ word: String) -> Bool {
        word.count >= 4 && word.allSatisfy(\.isLowercase) && !["with", "from", "into", "over", "than"].contains(word)
    }

    /// What a line begins with when somebody's name comes next.
    private static let addressing: Set<String> = ["ask", "tell", "ping", "meet", "invite", "thank", "remind"]

    /// "Maya", not "MAYA" and not "gRPC".
    private static func isCapitalized(_ word: String) -> Bool {
        word.first?.isUppercase == true && word.count > 1 && word.dropFirst().allSatisfy { !$0.isUppercase }
    }

    /// What everybody writes on a board. The days and the months are capitalised and are not
    /// in the system's word list.
    private static let boardWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "onboarding",
        "todo", "ok", "asap", "tbd", "tba", "fyi", "eod", "eow", "eta", "wip", "am", "pm", "vs", "ps", "nb",
        "faq", "diy", "rsvp", "na",
    ]

    private static func isTerm(_ word: String, isShouted: Bool, isNamed: Bool, isEveryday: ((String) -> Bool)?) -> Bool {
        let letters = word.filter(\.isLetter)
        // "5pm", "3rd" and "10x" begin with a number; "Q3", "v2" and "P0" are one letter.
        guard let first = word.first, first.isLetter, !boardWords.contains(word.lowercased()) else { return false }
        if letters.count == 1 {
            return word.dropFirst().allSatisfy { $0 == "+" || $0 == "#" } && word.count > 1
        }
        if isNamed || isTechnical(word, letters: letters, isShouted: isShouted) { return true }
        guard let isEveryday, letters.count >= (isShouted ? 3 : 2), first.isUppercase else { return false }
        // Every part of "Follow-Up" is a word.
        return word.split(whereSeparator: { "-.&".contains($0) }).contains { !isEveryday(String($0)) }
    }

    /// Whether it looks like a term whatever it says: "gRPC", "ShazamKit", "K8s", "Node.js".
    private static func isTechnical(_ word: String, letters: String, isShouted: Bool) -> Bool {
        if word.contains(where: \.isNumber) { return true }
        if let last = word.last, last == "+" || last == "#" { return true }
        if let dot = word.lastIndex(of: "."), word[word.index(after: dot)...].count <= 3,
           word[word.index(after: dot)...].allSatisfy(\.isLowercase) {
            return true
        }
        guard !isShouted else { return false }
        // A capital after a small letter. "McKay" and "ShazamKit" alike, "Ray-Ban" by its name.
        return zip(letters, letters.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
            && !word.contains("-")
    }
}

// MARK: - Snaps

/// One photo of the board, and the lines read off it.
public struct YapWhiteboardSnap: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    /// Its place among the meeting's snaps, from 0. Set by `YapWhiteboardTimeline`.
    public fileprivate(set) var snapIndex: Int
    public let capturedAt: Date
    public let lines: [String]
    /// In the Photos library. `false` until the user shares this snap.
    public private(set) var savedToPhotos: Bool

    public init(id: UUID = UUID(), snapIndex: Int = 0, capturedAt: Date, lines: [String]) {
        self.id = id
        self.snapIndex = max(0, snapIndex)
        self.capturedAt = capturedAt
        self.lines = lines
        savedToPhotos = false
    }

    private enum CodingKeys: String, CodingKey {
        case id, snapIndex, capturedAt, lines, savedToPhotos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            snapIndex: (try? c.decodeIfPresent(Int.self, forKey: .snapIndex)) ?? 0,
            capturedAt: try c.decode(Date.self, forKey: .capturedAt),
            lines: (try? c.decodeIfPresent([String].self, forKey: .lines)) ?? []
        )
        savedToPhotos = (try? c.decodeIfPresent(Bool.self, forKey: .savedToPhotos)) ?? false
    }

    /// `<id>.jpg`. Never a path.
    public var imageFilename: String {
        YapVisualMoment.imageFilename(for: id)
    }

    /// Marks the snap as saved to Photos, after the user pressed Share on it. Returns why
    /// not when it may not be.
    @discardableResult
    public mutating func markSavedToPhotos(
        by action: YapCraftShareAction?,
        privacyLockEnabled: Bool
    ) -> YapCraftExportPolicy.Refusal? {
        let refusal = YapCraftExportPolicy.refusal(itemID: id, action: action, privacyLockEnabled: privacyLockEnabled)
        if refusal == nil { savedToPhotos = true }
        return refusal
    }
}

/// Every snap of one meeting's whiteboard, in the order they were taken.
public struct YapWhiteboardTimeline: Equatable, Sendable {
    public private(set) var snaps: [YapWhiteboardSnap]

    public init(snaps: [YapWhiteboardSnap] = []) {
        self.snaps = []
        snaps.forEach { add($0) }
    }

    /// Puts a snap where it belongs by when it was taken, and numbers them all again. A
    /// snap that is there already is replaced.
    public mutating func add(_ snap: YapWhiteboardSnap) {
        snaps.removeAll { $0.id == snap.id }
        let place = snaps.firstIndex { $0.capturedAt > snap.capturedAt } ?? snaps.count
        snaps.insert(snap, at: place)
        for index in snaps.indices { snaps[index].snapIndex = index }
    }

    /// Keeps a change made to one of the snaps, such as its being shared.
    public mutating func update(_ id: UUID, _ change: (inout YapWhiteboardSnap) -> Void) {
        guard let index = snaps.firstIndex(where: { $0.id == id }) else { return }
        change(&snaps[index])
        snaps[index].snapIndex = index
    }

    /// What changed from one snap to a later one. `nil` unless both are there, in that order.
    public func diff(
        from earlier: Int,
        to later: Int,
        isEveryday: ((String) -> Bool)? = YapWhiteboardDiffEngine.wordList
    ) -> YapWhiteboardDiff? {
        guard snaps.indices.contains(earlier), snaps.indices.contains(later), earlier < later else { return nil }
        return YapWhiteboardDiffEngine.diff(
            beforeLines: snaps[earlier].lines,
            afterLines: snaps[later].lines,
            earlierLines: YapWhiteboardDiffEngine.history(
                snaps[..<earlier].lazy.reversed().flatMap { $0.lines.lazy.reversed() }
            ),
            isEveryday: isEveryday
        )
    }

    /// Each snap against the one before it.
    public func steps(isEveryday: ((String) -> Bool)? = YapWhiteboardDiffEngine.wordList) -> [YapWhiteboardDiff] {
        snaps.indices.dropFirst().compactMap { diff(from: $0 - 1, to: $0, isEveryday: isEveryday) }
    }

    /// The last snap against the first: what the meeting did to the board.
    public func overall(isEveryday: ((String) -> Bool)? = YapWhiteboardDiffEngine.wordList) -> YapWhiteboardDiff? {
        diff(from: 0, to: snaps.count - 1, isEveryday: isEveryday)
    }

    /// Minute 10 against minute 50: the snaps taken nearest to each. `nil` when that is the
    /// same snap.
    public func diff(
        fromMinute earlier: Double,
        toMinute later: Double,
        meetingStart: Date,
        isEveryday: ((String) -> Bool)? = YapWhiteboardDiffEngine.wordList
    ) -> YapWhiteboardDiff? {
        guard let from = index(nearestMinute: earlier, meetingStart: meetingStart),
              let to = index(nearestMinute: later, meetingStart: meetingStart) else { return nil }
        return diff(from: from, to: to, isEveryday: isEveryday)
    }

    private func index(nearestMinute minute: Double, meetingStart: Date) -> Int? {
        let wanted = meetingStart.addingTimeInterval(minute * 60)
        return snaps.indices.min {
            abs(snaps[$0].capturedAt.timeIntervalSince(wanted)) < abs(snaps[$1].capturedAt.timeIntervalSince(wanted))
        }
    }
}
