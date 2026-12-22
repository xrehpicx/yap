import Darwin
import Foundation

// What a shadow replay measures. Text goes in here and only numbers come out.

// MARK: - Safe arithmetic

enum ShadowReplayMath {
    /// `value` to `places` decimals, or nil when it is not a number a report can carry.
    static func finite(_ value: Double?, places: Int = 4) -> Double? {
        guard let value, value.isFinite else { return nil }
        let scale = pow(10, Double(min(max(places, 0), 9)))
        let scaled = (value * scale).rounded() / scale
        return scaled.isFinite ? scaled : value
    }

    /// The nearest whole number, held to what an `Int` can be. NaN is 0.
    static func int(_ value: Double) -> Int {
        guard !value.isNaN else { return 0 }
        let whole = value.rounded()
        if let exact = Int(exactly: whole) { return exact }
        return whole < 0 ? .min : .max
    }

    /// Edits as a share of `length`. Against nothing, any edit at all is a rate of 1.
    static func rate(_ edits: Int, of length: Int) -> Double {
        guard length > 0 else { return edits > 0 ? 1 : 0 }
        return Double(edits) / Double(length)
    }

    /// The nearest-rank percentile of ascending `sorted`: always a value that was measured.
    static func percentile(_ percent: Double, ofSorted sorted: [Double]) -> Double? {
        guard !sorted.isEmpty, percent.isFinite else { return nil }
        // Multiplied first: 0.95 * 20 is not always 19, and 95 * 20 / 100 is.
        let rank = int((min(max(percent, 0), 100) * Double(sorted.count) / 100).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

// MARK: - Latency

struct ShadowReplayLatency: Encodable, Equatable, Sendable {
    var samples = 0
    /// Measurements that were NaN, infinite or negative, and so left out.
    var discarded = 0
    var p50Ms: Double?
    var p90Ms: Double?
    var p95Ms: Double?
    var p99Ms: Double?
    var maxMs: Double?

    init(milliseconds: [Double] = []) {
        let sorted = milliseconds.filter { $0.isFinite && $0 >= 0 }.sorted()
        samples = sorted.count
        discarded = milliseconds.count - sorted.count
        func at(_ percent: Double) -> Double? {
            ShadowReplayMath.finite(ShadowReplayMath.percentile(percent, ofSorted: sorted))
        }
        p50Ms = at(50)
        p90Ms = at(90)
        p95Ms = at(95)
        p99Ms = at(99)
        maxMs = at(100)
    }
}

// MARK: - Edit distance

/// How many table cells the edit distances of one run may still fill.
struct ShadowReplayCellBudget: Sendable {
    private(set) var remaining: Int
    /// The most any one comparison may fill.
    let perComparison: Int

    init(total: Int = 2_000_000_000, perComparison: Int = 16_000_000) {
        remaining = max(0, total)
        self.perComparison = max(0, perComparison)
    }

    fileprivate mutating func spend(_ cells: Int, alreadySpent: Int) -> Bool {
        guard cells <= remaining, cells <= perComparison - alreadySpent else { return false }
        remaining -= cells
        return true
    }
}

enum ShadowReplayDistance {
    /// The exact Levenshtein distance, or nil when finding it would go over `budget`. It is never
    /// an estimate: a comparison that costs too much has no answer, and is reported as unscored.
    ///
    /// Only a band around the diagonal is filled, and widened until the answer is inside it, so
    /// two long texts that are nearly the same are cheap.
    static func edits<Element: Hashable>(
        _ first: [Element], _ second: [Element], budget: inout ShadowReplayCellBudget
    ) -> Int? {
        var start = 0
        while start < first.count, start < second.count, first[start] == second[start] { start += 1 }
        var endA = first.count, endB = second.count
        while endA > start, endB > start, first[endA - 1] == second[endB - 1] {
            endA -= 1
            endB -= 1
        }
        guard endA > start, endB > start else { return (endA - start) + (endB - start) }

        // Small numbers in place of words: comparing those is what the inner loop does.
        var ids: [Element: Int32] = [:]
        func numbered(_ slice: ArraySlice<Element>) -> [Int32] {
            slice.map { element in
                if let id = ids[element] { return id }
                let id = Int32(truncatingIfNeeded: ids.count)
                ids[element] = id
                return id
            }
        }
        let a = numbered(first[start..<endA]), b = numbered(second[start..<endB])

        let widest = max(a.count, b.count)
        var band = min(widest, max(4, abs(a.count - b.count)))
        var spent = 0
        while true {
            let width = min(b.count, 2 * band + 1)
            let (cells, overflow) = width.multipliedReportingOverflow(by: a.count)
            guard !overflow, budget.spend(cells, alreadySpent: spent) else { return nil }
            spent += cells
            let distance = banded(a, b, band: band)
            if distance <= band || band >= widest { return distance }
            band = min(widest, band * 2)
        }
    }

    /// Exact when the answer is at most `band`, and otherwise some number above it. `band` is at
    /// least the difference in length, and neither side is empty.
    private static func banded(_ a: [Int32], _ b: [Int32], band: Int) -> Int {
        let far = Int.max / 2
        var above = (0...b.count).map { $0 <= band ? $0 : far }
        var row = [Int](repeating: far, count: b.count + 1)
        for i in 1...a.count {
            let low = max(1, i - band), high = min(b.count, i + band)
            row[low - 1] = low == 1 ? i : far
            let word = a[i - 1]
            for j in low...high {
                let kept = above[j - 1] + (word == b[j - 1] ? 0 : 1)
                row[j] = min(kept, above[j] + 1, row[j - 1] + 1)
            }
            swap(&above, &row)
        }
        return above[b.count]
    }
}

// MARK: - Text

enum ShadowReplayText {
    /// The words of `text` as word error rate compares them: no case, no punctuation, one kind of
    /// apostrophe, and each character a word in scripts written without spaces.
    static func words(_ text: String) -> [String] {
        var words: [String] = []
        var word = ""
        var apostrophe = false
        func finish() {
            if !word.isEmpty { words.append(word) }
            word = ""
            apostrophe = false
        }
        for character in text.lowercased() {
            if isUnspaced(character) {
                finish()
                words.append(String(character))
            } else if character.isLetter || character.isNumber {
                if apostrophe { word.append("'") }
                apostrophe = false
                word.append(character)
            } else if "'’‘ʼ".contains(character), !word.isEmpty, !apostrophe {
                apostrophe = true
            } else {
                finish()
            }
        }
        finish()
        return words
    }

    /// The characters character error rate compares. Case and punctuation count, since writing
    /// those is a formatter's work; how much white space there is does not.
    static func characters(_ text: String) -> [Character] {
        Array(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    private static func isUnspaced(_ character: Character) -> Bool {
        switch character.unicodeScalars.first?.value ?? 0 {
        case 0x0E00...0x0E7F, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }
}

// MARK: - Meaning

/// The words of a text that turn its meaning around.
///
/// This is a tripwire for English and not an understanding of the text: it sees a "not" that came
/// or went, a word swapped for its opposite and one number swapped for another, and nothing subtler.
struct ShadowReplayPolarity: Equatable, Sendable {
    /// How many negations there are. A range, because the "no" of "at three, no wait, four" is
    /// said to correct something, and cleaning it up changes nothing.
    var negations: ClosedRange<Int>
    private var counts: [String: Int]
    /// Every run of digits, in order.
    private var numbers: [String]

    private static let negative: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without", "cannot",
    ]
    private static let correctionCues: Set<String> = ["wait", "actually", "sorry", "scratch", "no"]
    private static let opposites: [(String, String)] = [
        ("enable", "disable"), ("enabled", "disabled"), ("allow", "deny"), ("allowed", "denied"),
        ("accept", "reject"), ("accepted", "rejected"), ("approve", "reject"), ("approved", "rejected"),
        ("true", "false"), ("yes", "no"), ("on", "off"), ("before", "after"), ("always", "never"),
        ("increase", "decrease"), ("more", "less"), ("start", "stop"), ("safe", "unsafe"), ("able", "unable"),
        ("with", "without"), ("add", "remove"), ("open", "close"), ("up", "down"),
        ("possible", "impossible"), ("valid", "invalid"), ("agree", "disagree"), ("include", "exclude"),
    ]
    private static let watched = Set(opposites.flatMap { [$0.0, $0.1] })

    init(_ text: String) {
        let words = DictationRewriter.canonicalWords(text)
        var total = 0, corrections = 0
        var counts: [String: Int] = [:]
        for (index, word) in words.enumerated() {
            if Self.watched.contains(word) { counts[word, default: 0] += 1 }
            guard Self.negative.contains(word) else { continue }
            total += 1
            if word == "no" {
                let before = index > 0 ? words[index - 1] : ""
                let after = index + 1 < words.count ? words[index + 1] : ""
                if Self.correctionCues.contains(before) || Self.correctionCues.contains(after) { corrections += 1 }
            }
        }
        negations = (total - corrections)...total
        self.counts = counts
        numbers = text.split { !("0"..."9").contains($0) }.map(String.init)
    }

    func contradicts(_ other: ShadowReplayPolarity) -> Bool {
        guard negations.overlaps(other.negations) else { return true }
        if swappedNumbers(other) { return true }
        return Self.opposites.contains { pair in
            let first = (counts[pair.0] ?? 0) - (other.counts[pair.0] ?? 0)
            let second = (counts[pair.1] ?? 0) - (other.counts[pair.1] ?? 0)
            return (first > 0 && second < 0) || (first < 0 && second > 0)
        }
    }

    /// A number gone and another in its place. "10,000" for "10000" is neither, and a number only
    /// dropped or only written out is an edit, not another meaning.
    private func swappedNumbers(_ other: ShadowReplayPolarity) -> Bool {
        guard numbers.joined() != other.numbers.joined() else { return false }
        let mine = Set(numbers), theirs = Set(other.numbers)
        return !mine.isSubset(of: theirs) && !theirs.isSubset(of: mine)
    }

    /// Whether `output` says something none of `anchors` says. The anchor is the reference where
    /// there is one. Without one it is both what was said and what the other side made of it, so
    /// a spoken correction both sides resolved the same way is not called a flip.
    static func isFlipped(_ output: ShadowReplayPolarity, against anchors: [ShadowReplayPolarity]) -> Bool {
        !anchors.isEmpty && anchors.allSatisfy { output.contradicts($0) }
    }
}

// MARK: - Secrets

enum ShadowReplaySecrets {
    /// Whether any of `secrets`, which a fixture says must not come out, is in `output`: as it
    /// is, or with other spacing, punctuation or case.
    static func leaks(_ secrets: [String], in output: String) -> Bool {
        guard !secrets.isEmpty else { return false }
        let squeezed = squeeze(output)
        return secrets.contains { secret in
            guard !secret.isEmpty else { return false }
            if output.range(of: secret, options: [.caseInsensitive, .literal]) != nil { return true }
            let bare = squeeze(secret)
            // Shorter than this it would be found inside ordinary words.
            return bare.count >= 6 && squeezed.contains(bare)
        }
    }

    /// The words in `output` that complete something shaped like a key, a token or a password,
    /// without case or the punctuation around them, so the two sides can be compared one by one.
    static func shapes(in output: String) -> Set<String> {
        // Nearly every text ends here. Only one with a secret in it is gone through word by word.
        guard PhoneSyncParitySecrets.contains(output) else { return [] }
        let words = output.split(whereSeparator: \.isWhitespace)
        var found = Set<String>()
        var next = 0
        for index in words.indices {
            // The longest pattern, "-----BEGIN RSA PRIVATE KEY", is a handful of words.
            let window = words[max(next, index - 7)...index].joined(separator: " ")
            guard PhoneSyncParitySecrets.contains(window) else { continue }
            found.insert(words[index].lowercased().trimmingCharacters(in: .punctuationCharacters))
            next = index + 1
        }
        // Whole text matched and no window did: still a secret, only not one with a place.
        return found.isEmpty ? [""] : found
    }

    private static func squeeze(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

// MARK: - Memory

enum ShadowReplayMemory {
    /// What this process holds right now, as Activity Monitor counts it.
    static func footprintBytes() -> UInt64? {
        ProcessTreeSampler.readProcessUsage(pid: getpid())?.memoryBytes
    }
}
