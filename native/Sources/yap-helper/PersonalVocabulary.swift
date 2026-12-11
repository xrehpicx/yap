import Foundation

/// Loads permission-free personal vocabulary terms from local macOS and Yap sources:
/// 1. `~/Library/Spelling/LocalDictionary` ("Learn Spelling" words)
/// 2. macOS Keyboard Text Replacements (`NSUserDictionaryReplacementItems`, `with` values when `on == 1`)
/// 3. Recurring personal terms from Yap's own local `history.jsonl` (`>= 2` distinct entries, top 20)
///
/// Designed for zero hot-path latency: `PersonalVocabularyCache.shared.cachedTerms()` returns
/// immediately from memory while mtime/TTL refreshes happen asynchronously at `.utility` priority.
enum PersonalVocabulary {
    static let defaultHistoryEntryLimit = 500
    static let defaultHistoryMinEntries = 2
    static let defaultHistoryMaxTerms = 20

    static var defaultLocalDictionaryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Spelling/LocalDictionary")
    }

    // MARK: - Pure parsers (injectable & unit-testable)

    /// Parses newline-separated "Learn Spelling" words from `LocalDictionary`, keeping only
    /// `Vocabulary.isTerm` tokens, deduped case-insensitively.
    static func parseLocalDictionary(_ contents: String) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        let lines = contents
            .replacingOccurrences(of: "\0", with: "\n")
            .split(whereSeparator: \.isNewline)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            for word in Vocabulary.extractTerms(in: line) {
                if seen.insert(word.lowercased()).inserted {
                    out.append(word)
                }
            }
        }
        return out
    }

    /// Extracts non-everyday `Vocabulary.isTerm` tokens from enabled (`on == 1`) macOS Keyboard
    /// Text Replacement `with` phrases. Trigger abbreviations (`replace`, e.g. `"omw"`) are ignored.
    static func parseTextReplacements(_ items: [[String: Any]]) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for item in items {
            guard isReplacementEnabled(item["on"]),
                  let replacement = item["with"] as? String,
                  !replacement.isEmpty
            else { continue }
            for word in Vocabulary.extractTerms(in: replacement) {
                if seen.insert(word.lowercased()).inserted {
                    out.append(word)
                }
            }
        }
        return out
    }

    private static func isReplacementEnabled(_ raw: Any?) -> Bool {
        if let value = raw as? Int { return value == 1 }
        if let value = raw as? Bool { return value }
        if let value = raw as? NSNumber { return value.intValue == 1 }
        if let value = raw as? String { return value == "1" || value.lowercased() == "true" }
        return false
    }

    /// Scans dictation texts (newest-first or chronological) and returns tokens passing
    /// `Vocabulary.isTerm` that appear in at least `minEntries` distinct entries, sorted by
    /// distinct-entry frequency descending (ties broken by first-seen order), capped at `maxCount`.
    static func recurringHistoryTerms(
        in texts: [String],
        minEntries: Int = defaultHistoryMinEntries,
        maxCount: Int = defaultHistoryMaxTerms
    ) -> [String] {
        guard minEntries > 0, maxCount > 0 else { return [] }
        var entryCounts: [String: Int] = [:]
        var casingCounts: [String: [String: Int]] = [:]
        var firstSeen: [String: Int] = [:]
        var seenOrder = 0

        for text in texts {
            var entryTokens: [String: String] = [:]
            for word in Vocabulary.extractTerms(in: text) {
                let lower = word.lowercased()
                if entryTokens[lower] == nil {
                    entryTokens[lower] = word
                }
                casingCounts[lower, default: [:]][word, default: 0] += 1
            }
            for (lower, _) in entryTokens {
                if firstSeen[lower] == nil {
                    firstSeen[lower] = seenOrder
                    seenOrder += 1
                }
                entryCounts[lower, default: 0] += 1
            }
        }

        let ranked = entryCounts
            .filter { $0.value >= minEntries }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return (firstSeen[lhs.key] ?? .max) < (firstSeen[rhs.key] ?? .max)
            }
            .prefix(maxCount)

        return ranked.compactMap { lower, _ in
            guard let forms = casingCounts[lower] else { return nil }
            // Prefer the most frequent casing; break ties toward mixed/capitalized casing.
            return forms.max { a, b in
                if a.value != b.value { return a.value < b.value }
                let aCaps = a.key.filter(\.isUppercase).count
                let bCaps = b.key.filter(\.isUppercase).count
                if aCaps != bCaps { return aCaps < bCaps }
                return a.key > b.key
            }?.key
        }
    }

    // MARK: - Source loaders (XCTest-safe)

    static func loadLocalDictionary(
        from url: URL = defaultLocalDictionaryURL,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest
    ) -> [String] {
        if underTest,
           url.standardizedFileURL.resolvingSymlinksInPath().path
            == defaultLocalDictionaryURL.standardizedFileURL.resolvingSymlinksInPath().path
        {
            return []
        }
        guard let contents = try? String(contentsOf: url, encoding: .utf8), !contents.isEmpty else {
            return []
        }
        return parseLocalDictionary(contents)
    }

    static func loadTextReplacements(
        from domain: [String: Any]? = nil,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest
    ) -> [String] {
        let resolvedDomain: [String: Any]?
        if let domain {
            resolvedDomain = domain
        } else if underTest {
            return []
        } else {
            resolvedDomain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        }
        guard let items = resolvedDomain?["NSUserDictionaryReplacementItems"] as? [[String: Any]] else {
            return []
        }
        return parseTextReplacements(items)
    }

    static func loadHistoryTerms(
        from url: URL = Paths.history,
        limit: Int = defaultHistoryEntryLimit,
        minEntries: Int = defaultHistoryMinEntries,
        maxCount: Int = defaultHistoryMaxTerms,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest
    ) -> [String] {
        guard !TestDataGuard.refusesToTouch(url, underTest: underTest) else { return [] }
        let texts = History.entries(limit: limit, from: url)
            .filter(\.isByMe)
            .map(\.text)
        return recurringHistoryTerms(in: texts, minEntries: minEntries, maxCount: maxCount)
    }

    /// Combines source lists in priority order (`LocalDictionary` → `TextReplacements` → `history.jsonl`),
    /// deduplicating case-insensitively.
    static func combine(
        localDictionary: [String],
        textReplacements: [String],
        history: [String]
    ) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for group in [localDictionary, textReplacements, history] {
            for term in group {
                if seen.insert(term.lowercased()).inserted {
                    out.append(term)
                }
            }
        }
        return out
    }
}

/// Thread-safe, mtime + TTL cached loader for `PersonalVocabulary`.
/// `cachedTerms()` is lock-only (0 ms on the dictation hot path); `refreshIfNeeded()` reloads
/// asynchronously at `.utility` priority only when TTL expires or file mtimes change.
final class PersonalVocabularyCache: @unchecked Sendable {
    static let shared = PersonalVocabularyCache()

    private let lock = NSLock()
    private let localDictionaryURL: URL
    private let historyURL: URL
    private let textReplacementsLoader: @Sendable () -> [String]
    private let ttlSeconds: TimeInterval
    private let underTest: Bool

    private var cached: [String] = []
    private var localDictTerms: [String] = []
    private var localDictLoaded = false
    private var localDictMtime: Date?
    private var historyTerms: [String] = []
    private var historyLoaded = false
    private var historyMtime: Date?
    private var textReplacementTerms: [String] = []
    private var lastRefreshedUptime: TimeInterval = -.greatestFiniteMagnitude
    private var isRefreshing = false

    init(
        localDictionaryURL: URL = PersonalVocabulary.defaultLocalDictionaryURL,
        historyURL: URL = Paths.history,
        ttlSeconds: TimeInterval = 60,
        underTest: Bool = TestDataGuard.isRunningUnderXCTest,
        textReplacementsLoader: (@Sendable () -> [String])? = nil
    ) {
        self.localDictionaryURL = localDictionaryURL
        self.historyURL = historyURL
        self.ttlSeconds = ttlSeconds
        self.underTest = underTest
        self.textReplacementsLoader = textReplacementsLoader ?? {
            PersonalVocabulary.loadTextReplacements(underTest: underTest)
        }
    }

    /// Instant O(1) memory read for the dictation hot path (zero disk or UserDefaults I/O).
    func cachedTerms() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    /// Triggers an asynchronous background reload if the TTL has elapsed (or `force == true`).
    /// Returns immediately without blocking the caller.
    func refreshIfNeeded(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldStart = !isRefreshing && (force || now - lastRefreshedUptime >= ttlSeconds)
        if shouldStart {
            isRefreshing = true
        }
        lock.unlock()
        guard shouldStart else { return }

        Task.detached(priority: .utility) { [weak self] in
            _ = self?.performReload(force: force)
        }
    }

    /// Synchronous reload with mtime/TTL checking (used by background refresh and unit tests).
    @discardableResult
    func reloadNow(force: Bool = false) -> [String] {
        lock.lock()
        isRefreshing = true
        lock.unlock()
        return performReload(force: force)
    }

    private func performReload(force: Bool) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        let prevLocalLoaded = localDictLoaded
        let prevLocalMtime = localDictMtime
        let prevLocalTerms = localDictTerms
        let prevHistoryLoaded = historyLoaded
        let prevHistoryMtime = historyMtime
        let prevHistoryTerms = historyTerms
        let prevTextTerms = textReplacementTerms
        let prevRefreshUptime = lastRefreshedUptime
        lock.unlock()

        let curLocalMtime = fileMtime(at: localDictionaryURL)
        let newLocalTerms: [String]
        if force || !prevLocalLoaded || curLocalMtime != prevLocalMtime {
            newLocalTerms = PersonalVocabulary.loadLocalDictionary(from: localDictionaryURL, underTest: underTest)
        } else {
            newLocalTerms = prevLocalTerms
        }

        let curHistoryMtime = fileMtime(at: historyURL)
        let newHistoryTerms: [String]
        if force || !prevHistoryLoaded || curHistoryMtime != prevHistoryMtime {
            newHistoryTerms = PersonalVocabulary.loadHistoryTerms(from: historyURL, underTest: underTest)
        } else {
            newHistoryTerms = prevHistoryTerms
        }

        let newTextTerms: [String]
        if force || now - prevRefreshUptime >= ttlSeconds {
            newTextTerms = textReplacementsLoader()
        } else {
            newTextTerms = prevTextTerms
        }

        let combined = PersonalVocabulary.combine(
            localDictionary: newLocalTerms,
            textReplacements: newTextTerms,
            history: newHistoryTerms)

        lock.lock()
        localDictTerms = newLocalTerms
        localDictLoaded = true
        localDictMtime = curLocalMtime
        historyTerms = newHistoryTerms
        historyLoaded = true
        historyMtime = curHistoryMtime
        textReplacementTerms = newTextTerms
        cached = combined
        lastRefreshedUptime = now
        isRefreshing = false
        lock.unlock()
        return combined
    }

    private func fileMtime(at url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }
}
