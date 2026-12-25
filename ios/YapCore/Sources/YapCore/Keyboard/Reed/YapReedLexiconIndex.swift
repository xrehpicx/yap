import Foundation

/// The words a run of taps can be read as, in the order of the letters that are tapped.
///
/// `YapGlideLexicon` counts a doubled letter once, since a finger does not leave a key to swipe
/// it again. A tap does: here `lose` and `loose` are different, and so are `of` and `off`.
///
/// It is a trie that was never built. The words' letters are kept sorted, so all the words that
/// begin alike sit together, a node is the range they take up, and one letter further is a
/// binary search for either end of a smaller range. The least any word of a range costs for
/// being uncommon is kept by the block, for ruling out a whole branch in one look.
///
/// About 0.4 MB for the English list, beside the words themselves, which are shared with the
/// `YapGlideLexicon` it was made from. Never changed once made.
public final class YapReedLexiconIndex: @unchecked Sendable {
    /// The longest word that is kept, in letters.
    public static let maximumKeys = YapGlideLexicon.maximumKeys
    /// Words are numbered in 16 bits.
    static let maximumWords = Int(UInt16.max)
    private static let blockSize = 32
    /// `YapGlideLexicon.prior`, rounded down to this, is what the blocks hold.
    private static let priorStep: Float = 1.0 / 28

    /// The words as they are typed. The same storage as the lexicon's.
    let words: [String]
    /// What being uncommon costs each word, by its place in `words`.
    let priors: [Float]
    /// How many words are filed.
    public let count: Int
    /// Every word's letters, `0` for `a` to `25` for `z`, one word after another, sorted.
    let keys: UnsafeMutablePointer<UInt8>
    /// Where each slot's letters start in `keys`. One more entry than there are slots.
    let starts: UnsafeMutablePointer<Int32>
    /// Which word each slot is.
    let wordIDs: UnsafeMutablePointer<UInt16>
    /// Slots by first and last letter, `first * 26 + last`, the commonest first.
    let bucketStarts: UnsafeMutablePointer<Int32>
    let bucketSlots: UnsafeMutablePointer<UInt16>
    private let slotPriors: UnsafeMutablePointer<UInt8>
    /// `blockMinima[level * blockCount + b]`: the least prior of `2^level` blocks from `b` on.
    private let blockMinima: UnsafeMutablePointer<UInt8>
    private let blockCount: Int
    private let levelCount: Int
    private let keyCount: Int

    // MARK: Making one

    /// The words of `lexicon`, with their doubled letters.
    public convenience init(_ lexicon: YapGlideLexicon) {
        self.init(words: lexicon.words, priors: lexicon.prior)
    }

    /// Words as they are typed, with the rank each has. A word may be a single letter here.
    public convenience init(entries: [(word: String, rank: Int)]) {
        var seen = Set<String>()
        let kept = entries.filter { seen.insert($0.word.lowercased()).inserted }
        self.init(words: kept.map(\.word), priors: kept.map { YapGlideLexicon.priorCost(rank: $0.rank) })
    }

    /// The user's own: contacts, learned terms, what the Mac has synced.
    public convenience init(userWords: [String], rank: Int = YapGlideLexicon.userWordRank) {
        self.init(entries: userWords.map { ($0, rank) })
    }

    private init(words: [String], priors: [Float]) {
        self.words = words
        self.priors = priors

        // The first twelve letters of a word as one number that sorts as they do.
        struct Entry { var head: UInt64; var from: Int32; var length: UInt8; var word: UInt16 }
        var entries: [Entry] = []
        var letters: [UInt8] = []
        entries.reserveCapacity(min(words.count, Self.maximumWords))
        letters.reserveCapacity(words.count * 7)
        for (word, text) in words.prefix(Self.maximumWords).enumerated() {
            let from = letters.count
            guard Self.appendKeys(of: text, to: &letters) else { continue }
            var head: UInt64 = 0
            for place in 0..<12 {
                head = head << 5 | (from + place < letters.count ? UInt64(letters[from + place]) + 1 : 0)
            }
            entries.append(Entry(head: head, from: Int32(from), length: UInt8(letters.count - from), word: UInt16(word)))
        }
        letters.withUnsafeBufferPointer { letters in
            entries.sort { first, second in
                if first.head != second.head { return first.head < second.head }
                let shorter = Int(min(first.length, second.length))
                var place = 12
                while place < shorter {
                    let one = letters[Int(first.from) + place], other = letters[Int(second.from) + place]
                    if one != other { return one < other }
                    place += 1
                }
                if first.length != second.length { return first.length < second.length }
                return first.word < second.word
            }
        }

        let count = entries.count
        self.count = count
        keyCount = letters.count
        keys = .allocate(capacity: max(letters.count, 1))
        starts = .allocate(capacity: count + 1)
        wordIDs = .allocate(capacity: max(count, 1))
        slotPriors = .allocate(capacity: max(count, 1))
        starts[0] = 0
        for (slot, entry) in entries.enumerated() {
            let to = Int(starts[slot])
            for place in 0..<Int(entry.length) { keys[to + place] = letters[Int(entry.from) + place] }
            starts[slot + 1] = Int32(to + Int(entry.length))
            wordIDs[slot] = entry.word
            slotPriors[slot] = UInt8(min(max(priors[Int(entry.word)] / Self.priorStep, 0), 255))
        }

        blockCount = (count + Self.blockSize - 1) / Self.blockSize
        var levels = 1
        while 1 << levels <= blockCount { levels += 1 }
        levelCount = levels
        blockMinima = .allocate(capacity: max(levels * blockCount, 1))
        for block in 0..<blockCount {
            var least = UInt8.max
            for slot in (block * Self.blockSize)..<min((block + 1) * Self.blockSize, count) { least = min(least, slotPriors[slot]) }
            blockMinima[block] = least
        }
        for level in 1..<max(levels, 1) {
            let row = level * blockCount, below = row - blockCount, half = 1 << (level - 1)
            for block in 0..<blockCount {
                let other = min(block + half, blockCount - 1)
                blockMinima[row + block] = min(blockMinima[below + block], blockMinima[below + other])
            }
        }

        // By first and last letter, commonest first within each.
        bucketStarts = .allocate(capacity: 26 * 26 + 1)
        bucketSlots = .allocate(capacity: max(count, 1))
        bucketStarts.initialize(repeating: 0, count: 26 * 26 + 1)
        let bucketOf = entries.map { entry -> Int in
            Int(letters[Int(entry.from)]) * 26 + Int(letters[Int(entry.from) + Int(entry.length) - 1])
        }
        for bucket in bucketOf { bucketStarts[bucket + 1] += 1 }
        for bucket in 1...(26 * 26) { bucketStarts[bucket] += bucketStarts[bucket - 1] }
        var next = (0..<26 * 26).map { Int(bucketStarts[$0]) }
        let byPrior = (0..<count).sorted { slotPriors[$0] != slotPriors[$1] ? slotPriors[$0] < slotPriors[$1] : $0 < $1 }
        for slot in byPrior {
            bucketSlots[next[bucketOf[slot]]] = UInt16(slot)
            next[bucketOf[slot]] += 1
        }
    }

    deinit {
        keys.deallocate()
        starts.deallocate()
        wordIDs.deallocate()
        slotPriors.deallocate()
        blockMinima.deallocate()
        bucketStarts.deallocate()
        bucketSlots.deallocate()
    }

    /// What it takes in memory, in bytes, without the words it shares.
    public var memoryFootprint: Int {
        keyCount + (count + 1) * 4 + count * 2 + count + max(levelCount * blockCount, 1) + (26 * 26 + 1) * 4 + count * 2
    }

    // MARK: Letters

    /// The letters tapped to type `word`: folded to `a` to `z`, doubles and all, without
    /// apostrophes and hyphens. `nil` for a word with anything else in it.
    static func tapKeys(of word: String) -> [UInt8]? {
        var keys: [UInt8] = []
        return appendKeys(of: word, to: &keys) ? keys : nil
    }

    /// Leaves `keys` as it was when the word cannot be tapped.
    private static func appendKeys(of word: String, to keys: inout [UInt8]) -> Bool {
        let from = keys.count
        func append(_ scalars: some Sequence<UInt32>, to keys: inout [UInt8]) -> Bool {
            for value in scalars {
                if value >= 97, value <= 122 {
                    keys.append(UInt8(value - 97))
                } else if value >= 65, value <= 90 {
                    keys.append(UInt8(value - 65))
                } else if value != 39, value != 45, value != 0x2019 {
                    return false
                }
            }
            return true
        }
        let isRead: Bool
        if word.utf8.allSatisfy({ $0 < 128 }) {
            isRead = append(word.utf8.lazy.map(UInt32.init), to: &keys)
        } else {
            let folded = word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            isRead = append(folded.unicodeScalars.lazy.map(\.value), to: &keys)
        }
        guard isRead, keys.count > from, keys.count - from <= maximumKeys else {
            keys.removeSubrange(from...)
            return false
        }
        return true
    }

    // MARK: Walking it

    /// All the words that begin with some letters: the slots `low..<high`, `depth` letters in.
    struct Node: Equatable {
        var low: Int32
        var high: Int32
        var depth: Int32
    }

    var root: Node { Node(low: 0, high: Int32(count), depth: 0) }

    @inline(__always)
    func length(of slot: Int) -> Int { Int(starts[slot + 1] - starts[slot]) }

    /// Where the words that are the node's own letters and no more end. They come first.
    @inline(__always)
    func endOfWords(in node: Node) -> Int32 {
        var slot = node.low
        while slot < node.high, starts[Int(slot) + 1] - starts[Int(slot)] == node.depth { slot += 1 }
        return slot
    }

    /// The end of the words from `low` on whose letter at `depth` is the same as `low`'s.
    @inline(__always)
    func endOfBranch(from low: Int32, high: Int32, depth: Int32, key: UInt8) -> Int32 {
        // Most branches are short: double the stride until past the end, then close in.
        var inside = low, step: Int32 = 1
        while inside + step < high, keys[Int(starts[Int(inside + step)] + depth)] == key {
            inside += step
            step <<= 1
        }
        var outside = min(inside + step, high)
        while outside - inside > 1 {
            let middle = inside + (outside - inside) / 2
            if keys[Int(starts[Int(middle)] + depth)] == key { inside = middle } else { outside = middle }
        }
        return outside
    }

    /// No word of `low..<high` costs less than this for being uncommon. A bounded number of
    /// looks, however many words there are; over more than a block it takes in the rest of the
    /// blocks at either end, so it may be a little low.
    @inline(__always)
    func leastPrior(_ low: Int32, _ high: Int32) -> Float {
        guard low < high else { return .infinity }
        if high - low <= Int32(Self.blockSize) {
            var least = UInt8.max
            var slot = Int(low)
            while slot < Int(high) {
                if slotPriors[slot] < least { least = slotPriors[slot] }
                slot += 1
            }
            return Float(least) * Self.priorStep
        }
        let first = Int(low) / Self.blockSize, last = Int(high - 1) / Self.blockSize
        let level = Int.bitWidth - 1 - (last - first + 1).leadingZeroBitCount
        let row = level * blockCount
        return Float(min(blockMinima[row + first], blockMinima[row + last + 1 - (1 << level)])) * Self.priorStep
    }

    /// The words that begin with `prefix`, from two binary searches. `nil` when none does.
    func node(for prefix: [UInt8]) -> Node? {
        guard prefix.count <= Self.maximumKeys else { return nil }
        /// The first slot at or after the letters, or after all that begin with them.
        func bound(after: Bool) -> Int32 {
            var low = 0, high = count
            while low < high {
                let middle = (low + high) / 2
                let from = Int(starts[middle]), length = length(of: middle)
                var isBefore = after
                for (place, key) in prefix.enumerated() {
                    guard place < length else { isBefore = true; break }
                    let own = keys[from + place]
                    if own != key { isBefore = own < key; break }
                }
                if isBefore { low = middle + 1 } else { high = middle }
            }
            return Int32(low)
        }
        let low = bound(after: false), high = bound(after: true)
        return low < high ? Node(low: low, high: high, depth: Int32(prefix.count)) : nil
    }

    /// The slots of the words tapped with exactly these letters.
    func slots(for keys: [UInt8]) -> Range<Int> {
        guard let node = node(for: keys) else { return 0..<0 }
        return Int(node.low)..<Int(endOfWords(in: node))
    }

    func word(at slot: Int) -> String { words[Int(wordIDs[slot])] }
    func prior(at slot: Int) -> Float { priors[Int(wordIDs[slot])] }

    /// Whether `word` is in the index, whatever its case.
    public func contains(_ word: String) -> Bool {
        guard let keys = Self.tapKeys(of: word) else { return false }
        let wanted = YapKeyboardEditDistance.normalized(word)
        return slots(for: keys).contains { YapKeyboardEditDistance.normalized(self.word(at: $0)) == wanted }
    }

    /// How many words begin with `prefix`.
    public func count(withPrefix prefix: String) -> Int {
        guard let keys = Self.tapKeys(of: prefix), let node = node(for: keys) else { return 0 }
        return Int(node.high - node.low)
    }

    /// What letters can follow `prefix` in this lexicon, scored as log-probabilities in
    /// `[YapEnglishLetterModel.floor, 0]`, plus whether `prefix` itself is already a complete
    /// word. `nil` when `prefix` does not appear in this lexicon at all.
    ///
    /// Runs in O(log N + ≤26): two binary searches to locate the prefix range, then at most
    /// 26 branch hops using the precomputed `blockMinima` table.
    public func nextLetterProfile(for prefix: String) -> YapPrefixLetterProfile? {
        // Apostrophes and hyphens are stripped by `tapKeys(of:)`, so a trailing apostrophe
        // like `"don'"` would otherwise look identical to `"don"` and falsely mark a complete
        // word or offer non-contraction continuations. Let completion-based scoring handle it.
        if let last = prefix.last, last == "'" || last == "’" || last == "‘" || last == "-" {
            return nil
        }
        guard let prefixKeys = Self.tapKeys(of: prefix), !prefixKeys.isEmpty else { return nil }
        let matchedNode = node(for: prefixKeys)
        let isEnglishSingleWord = (self === Self.cachedEnglish)
            && prefix.count == 1
            && prefixKeys.count == 1
            && (prefixKeys[0] == 0 || prefixKeys[0] == 8) // "a", "i"
        guard let node = matchedNode else {
            return isEnglishSingleWord ? YapPrefixLetterProfile(isCompleteWord: true, nextLetters: nil) : nil
        }

        let wordEnd = endOfWords(in: node)
        let isCompleteWord = isEnglishSingleWord || wordEnd > node.low

        var rawWeights = [Double](repeating: -.infinity, count: 26)
        var maxWeight = -Double.infinity
        var slot = wordEnd
        var hasContinuation = false
        while slot < node.high {
            let letter = Int(keys[Int(starts[Int(slot)] + node.depth)])
            let branchEnd = endOfBranch(from: slot, high: node.high, depth: node.depth, key: UInt8(letter))
            if letter >= 0, letter < 26 {
                let bestPrior = Double(leastPrior(slot, branchEnd))
                let branchCount = max(Int(branchEnd - slot), 1)
                let breadthBonus = min(0.15 * log(Double(branchCount)), 0.6)
                let weight = -bestPrior + breadthBonus
                rawWeights[letter] = weight
                if weight > maxWeight { maxWeight = weight }
                hasContinuation = true
            }
            slot = branchEnd
        }

        guard hasContinuation else {
            return YapPrefixLetterProfile(isCompleteWord: isCompleteWord, nextLetters: nil)
        }

        let floor = YapEnglishLetterModel.floor
        var values = [Float](repeating: Float(floor), count: 26)
        for letter in 0..<26 where rawWeights[letter].isFinite {
            let normalized = max(min(rawWeights[letter] - maxWeight, 0), floor)
            values[letter] = Float(normalized)
        }
        return YapPrefixLetterProfile(
            isCompleteWord: isCompleteWord,
            nextLetters: YapNextLetterDistribution(logProbabilities: values)
        )
    }

    // MARK: The English list

    /// The two words of one letter. Nobody swipes them, so `YapGlideLexicon` has neither.
    static let singleLetters = YapReedLexiconIndex(entries: [("I", 3), ("a", 5)])

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var index: YapReedLexiconIndex?
    }

    private static let cache = Cache()

    /// Returns the cached English index if it is already in memory, without parsing or
    /// allocating when purged. Safe to read on the touch-down path.
    public static var cachedEnglish: YapReedLexiconIndex? {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.index
    }

    /// The English list, sorted the first time it is asked for and again the first time after
    /// `purgeCache()`.
    public static var english: YapReedLexiconIndex {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let index = cache.index { return index }
        let index = YapReedLexiconIndex(YapGlideLexicon.english)
        cache.index = index
        return index
    }

    /// Lets the English list go. `YapGlideLexicon.purgeCache()` does this too, so whatever lets
    /// go of the one when memory is short lets go of both. A decoder that has it keeps it.
    public static func purgeCache() {
        cache.lock.lock()
        cache.index = nil
        cache.lock.unlock()
    }

    public static var isEnglishCached: Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.index != nil
    }

    /// Makes the English list ahead of the first tap, for a caller on another thread. Does
    /// nothing if `YapGlideLexicon` was purged after its `cacheEpoch` was read.
    @discardableResult
    public static func warmEnglish(ifNotPurgedSince epoch: UInt64) -> Bool {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        guard YapGlideLexicon.cacheEpoch == epoch else { return cache.index != nil }
        if cache.index == nil { cache.index = YapReedLexiconIndex(YapGlideLexicon.english) }
        return true
    }
}
