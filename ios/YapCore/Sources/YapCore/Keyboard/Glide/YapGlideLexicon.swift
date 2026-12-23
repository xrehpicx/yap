import Foundation

/// The words a glide can be read as, packed so the decoder can go through them without
/// touching a `String`.
///
/// A word is kept three ways: as it is typed (`I'm`), as the keys its path runs over
/// (`i`, `m`: letters only, without case, and with a doubled letter counted once, since a
/// finger does not leave a key to press it again), and as how common it is. Words are
/// filed by first and last key, which is all the decoder needs to find the couple of
/// thousand a path could be out of twenty-five thousand.
///
/// Never changed once made, so one instance serves the main thread and anything else
/// that reads it. The English list is about 220 KB of source and 1.2 MB in memory,
/// and is only in memory while it is wanted: see `purgeCache()`.
public final class YapGlideLexicon: @unchecked Sendable {
    /// The rank given to a word of the user's own: a contact's name, a learned term. Common
    /// for this user, whatever it is in the language.
    public static let userWordRank = 500
    /// The longest word that is kept. Nothing longer is ever glided.
    public static let maximumKeys = 24

    /// The words as they are typed.
    public let words: [String]
    /// Every word's keys, `0` for `a` to `25` for `z`, one after another.
    let keys: [UInt8]
    /// Where each word's keys start in `keys`. One more entry than there are words.
    let keyStart: [Int32]
    /// What being uncommon costs each word: zero for the commonest, a few units at most.
    let prior: [Float]
    /// The words that start on one key and end on another, by `first * 26 + last`:
    /// `bucketItems[bucketStart[b]..<bucketStart[b + 1]]`, commonest first.
    let bucketStart: [Int32]
    let bucketItems: [Int32]

    public var count: Int { words.count }

    /// - Parameter entries: words as they are typed, with the rank each has: 0 for the
    ///   commonest. A word with a digit, or with a letter that is on no key, is left out,
    ///   and so is one that is a single key: neither can be glided.
    public init(entries: [(word: String, rank: Int)]) {
        var words: [String] = []
        var keys: [UInt8] = []
        var keyStart: [Int32] = [0]
        var prior: [Float] = []
        var bucketOf: [Int32] = []
        var seen = Set<String>()
        words.reserveCapacity(entries.count)
        keys.reserveCapacity(entries.count * 6)
        keyStart.reserveCapacity(entries.count + 1)

        for entry in entries {
            guard let path = Self.keyPath(of: entry.word), path.count >= 2 else { continue }
            guard seen.insert(entry.word.lowercased()).inserted else { continue }
            words.append(entry.word)
            keys.append(contentsOf: path)
            keyStart.append(Int32(keys.count))
            prior.append(Self.priorCost(rank: entry.rank))
            bucketOf.append(Int32(path[0]) * 26 + Int32(path[path.count - 1]))
        }

        // A counting sort into the 676 buckets, which keeps each one in the order given.
        var start = [Int32](repeating: 0, count: 26 * 26 + 1)
        for bucket in bucketOf { start[Int(bucket) + 1] += 1 }
        for index in 1..<start.count { start[index] += start[index - 1] }
        var cursor = start
        var items = [Int32](repeating: 0, count: words.count)
        for (word, bucket) in bucketOf.enumerated() {
            items[Int(cursor[Int(bucket)])] = Int32(word)
            cursor[Int(bucket)] += 1
        }

        self.words = words
        self.keys = keys
        self.keyStart = keyStart
        self.prior = prior
        bucketStart = start
        bucketItems = items
    }

    /// Words of the user's own, all at one rank.
    public convenience init(userWords: [String], rank: Int = YapGlideLexicon.userWordRank) {
        self.init(entries: userWords.map { ($0, rank) })
    }

    // MARK: The English list

    /// The parsed English list, while it is kept. The source it is parsed from is a
    /// literal in the binary; what is kept here is on the heap and can be let go.
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var lexicon: YapGlideLexicon?
        /// Goes up with every purge, so a warm-up asked for before one is not carried out
        /// after it.
        var epoch: UInt64 = 0
    }

    private static let cache = Cache()

    /// Common English, parsed from `YapGlideWordList` the first time it is asked for and
    /// again the first time after `purgeCache()`: a few milliseconds.
    ///
    /// Whoever asks holds what they are given for as long as they keep it. A decoder made
    /// before a purge goes on reading the list it was made with.
    public static var english: YapGlideLexicon {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let lexicon = cache.lexicon { return lexicon }
        let lexicon = YapGlideLexicon(entries: parse(YapGlideWordList.source))
        cache.lexicon = lexicon
        return lexicon
    }

    /// Lets the parsed English list go: when memory is short, when the keyboard goes
    /// away, and in a field where nothing is glided. It is freed once the last decoder
    /// made with it is gone, and parsed again by the next `english`.
    ///
    /// Reed's index of the same list goes with it.
    public static func purgeCache() {
        cache.lock.lock()
        cache.lexicon = nil
        cache.epoch &+= 1
        cache.lock.unlock()
        // With this lock let go of: Reed takes its own first, then this one.
        YapReedLexiconIndex.purgeCache()
        // An index that was being made just then may have asked for the list again.
        cache.lock.lock()
        cache.lexicon = nil
        cache.lock.unlock()
    }

    /// Whether the parsed English list is in memory on the cache's account.
    public static var isEnglishCached: Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.lexicon != nil
    }

    /// What to hand `warmEnglish(ifNotPurgedSince:)`: read when the warm-up is asked for.
    public static var cacheEpoch: UInt64 {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.epoch
    }

    /// Parses the English list ahead of its first use, for a caller on another thread.
    /// Does nothing if the cache was purged after `epoch` was read: whoever purged it no
    /// longer wants it, and a late warm-up would put it straight back.
    ///
    /// - Returns: whether the list is in memory when this returns.
    @discardableResult
    public static func warmEnglish(ifNotPurgedSince epoch: UInt64) -> Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        guard cache.epoch == epoch else { return cache.lexicon != nil }
        if cache.lexicon == nil {
            cache.lexicon = YapGlideLexicon(entries: parse(YapGlideWordList.source))
        }
        return true
    }

    /// Whether `word` is in the lexicon, whatever its case.
    public func contains(_ word: String) -> Bool {
        guard let path = Self.keyPath(of: word), path.count >= 2 else { return false }
        let bucket = Int(path[0]) * 26 + Int(path[path.count - 1])
        let lowered = word.lowercased()
        for item in bucketItems[Int(bucketStart[bucket])..<Int(bucketStart[bucket + 1])]
        where words[Int(item)].lowercased() == lowered {
            return true
        }
        return false
    }

    // MARK: Whose capitals count

    /// Whether `word`, whatever its case, is one the lexicon writes in lowercase: `test`,
    /// `top`, `mark`. Not `Monday`, `English`, `I'm` or `iPhone`, which have a capital there.
    public func isCommonLowercaseWord(_ word: String) -> Bool {
        let lowered = YapKeyboardEditDistance.normalized(word)
        guard let path = Self.keyPath(of: lowered), path.count >= 2 else { return false }
        let bucket = Int(path[0]) * 26 + Int(path[path.count - 1])
        for item in bucketItems[Int(bucketStart[bucket])..<Int(bucketStart[bucket + 1])]
        where words[Int(item)].lowercased() == lowered {
            return !words[Int(item)].contains(where: \.isUppercase)
        }
        return false
    }

    /// Everyday-spelled acronyms that stay uppercase even when they also appear lowercase in
    /// the English word list (for example, `api`, `asap`, `fyi`, `lol`).
    private static let keptUppercaseAcronyms: Set<String> = [
        "API", "ASAP", "FYI", "LOL", "OMG", "FAQ", "DIY", "VIP", "SSH", "CLI",
        "SDK", "GPU", "CPU", "LLM", "RGB", "FPS", "DNS", "VPN", "URL", "SQL",
        "PDF", "HTML", "CSS", "JSON", "YAML", "HTTP", "HTTPS", "UTC", "PST",
        "EST", "GMT", "ADHD", "STEM", "NASA"
    ]

    /// Whether a word of the user's own (part of a contact's name, a learned term) may be
    /// typed the way they write it. Not when it is an everyday word with a first capital
    /// ("Test", "Top") or shouted in all caps ("TEST", "HOME"): a contact called "TEST" or
    /// "Test User" says nothing about how "test" is written in a sentence.
    ///
    /// Capitals inside a word (`iPhone`, `OpenAI`), genuine acronyms (`API`, `NASA`, `SQL`),
    /// and the first capital of a name that is no everyday word (`Raj`) are kept.
    ///
    /// - Parameter language: The lexicon that says what is an everyday word. `nil` is
    ///   English, asked without reading `english` into memory: this is also called where the
    ///   list has been let go.
    public static func shouldKeepUserTerm(_ term: String, against language: YapGlideLexicon? = nil) -> Bool {
        let pattern = YapKeyboardCorrectorEngine.casePattern(of: term)
        guard pattern == .title || pattern == .upper else { return true }
        // The initial in "John A. Smith" is not how the article is written.
        if term == "A" { return false }
        if pattern == .upper, keptUppercaseAcronyms.contains(term) { return true }
        return !(language?.isCommonLowercaseWord(term) ?? YapEverydayWords.contains(term))
    }

    // MARK: Parsing and keys

    /// Reads the tiers of `YapGlideWordList.source`: a `#rank` line, then its words. Under
    /// `#0` each word's rank is its place in the list.
    static func parse(_ source: String) -> [(word: String, rank: Int)] {
        var entries: [(word: String, rank: Int)] = []
        entries.reserveCapacity(YapGlideWordList.wordCount)
        var tierRank = 0
        // By bytes: the list is long, and a character at a time takes several times as long.
        for piece in source.utf8.split(whereSeparator: { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\n") }) {
            if piece.first == UInt8(ascii: "#") {
                tierRank = Int(Substring(piece.dropFirst())) ?? tierRank
                continue
            }
            entries.append((String(Substring(piece)), tierRank == 0 ? entries.count : tierRank))
        }
        return entries
    }

    /// What being at `rank` costs a word against the commonest one, in the decoder's units.
    /// It grows with the logarithm of the rank, as word frequencies fall.
    static func priorCost(rank: Int) -> Float {
        let rank = Double(max(rank, 0))
        return Float(log((rank + 40) / 40))
    }

    /// The keys a finger passes over to glide `word`: its letters, folded to `a`–`z`, with
    /// a repeated letter counted once. `nil` for a word that is not all letters,
    /// apostrophes and hyphens, or that is too long.
    static func keyPath(of word: String) -> [UInt8]? {
        var folded = Substring(word)
        var holder = ""
        if !word.utf8.allSatisfy({ $0 < 128 }) {
            holder = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            folded = Substring(holder)
        }
        var path: [UInt8] = []
        path.reserveCapacity(folded.utf8.count)
        for scalar in folded.unicodeScalars {
            let value = scalar.value
            let key: UInt8
            if value >= 97, value <= 122 {
                key = UInt8(value - 97)
            } else if value >= 65, value <= 90 {
                key = UInt8(value - 65)
            } else if value == 39 || value == 45 || value == 0x2019 {
                // An apostrophe, straight or curly, and a hyphen are on no letter key.
                continue
            } else {
                return nil
            }
            if path.last != key { path.append(key) }
        }
        guard path.count <= maximumKeys else { return nil }
        return path
    }
}

/// Which words of `YapGlideWordList` are written in lowercase, and nothing else about them.
///
/// Kept apart from `YapGlideLexicon.english` because it is asked in places where that is not
/// kept: when contact names arrive, and when a learned word is about to be offered. It is a
/// sorted list of hashes, 200 KB, made on first use and not let go. There is nothing of the
/// user's in it.
enum YapEverydayWords {
    static func contains(_ word: String) -> Bool {
        let wanted = hash(YapKeyboardEditDistance.normalized(word).utf8)
        var low = 0, high = hashes.count
        while low < high {
            let middle = (low + high) / 2
            if hashes[middle] < wanted { low = middle + 1 } else { high = middle }
        }
        return low < hashes.count && hashes[low] == wanted
    }

    private static let hashes: [UInt64] = {
        var found: [UInt64] = []
        found.reserveCapacity(YapGlideWordList.wordCount)
        var seen = Set<UInt64>(minimumCapacity: YapGlideWordList.wordCount)
        let space = UInt8(ascii: " "), newline = UInt8(ascii: "\n")
        for piece in YapGlideWordList.source.utf8.split(whereSeparator: { $0 == space || $0 == newline }) {
            guard piece.first != UInt8(ascii: "#") else { continue }
            let value = hash(piece)
            // The first spelling of a word is the one that counts, as in the lexicon.
            guard seen.insert(value).inserted, !piece.contains(where: { $0 >= 65 && $0 <= 90 }) else { continue }
            found.append(value)
        }
        return found.sorted()
    }()

    /// FNV-1a over the letters in lowercase. The list is ASCII.
    private static func hash<Bytes: Sequence>(_ bytes: Bytes) -> UInt64 where Bytes.Element == UInt8 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            let lowered = byte >= 65 && byte <= 90 ? byte + 32 : byte
            value = (value ^ UInt64(lowered)) &* 0x100_0000_01B3
        }
        return value
    }
}
