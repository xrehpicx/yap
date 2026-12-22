import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Strips anything that could be a credential or a private number before a word is considered.
enum BenchSecretFilter {
    /// Matches are removed whole, so no half of a secret is left behind to be learned.
    private static let patterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]+-----[\s\S]*?(?:-----END [A-Z ]+-----|$)"#,
        #"\b(?:proxy-)?authorization\s*[:=]\s*[^\n]+"#,
        #"\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{6,}"#,
        #"\b(?:set-)?cookie\s*:\s*[^\n]+"#,
        // password = …, API_KEY: …, "token": "…"
        #"[A-Za-z0-9_.-]*(?:password|passwd|passphrase|pwd|secret|token|api[_ -]?key|access[_ -]?key|private[_ -]?key|credential|client[_ -]?id|otp|passcode|pin|cvv|cvc)[A-Za-z0-9_.-]*["'”]?\s*(?:[:=]|\bis\b)\s*["'“]?[^\s"'”,;]+"#,
        #"--?(?:password|token|secret|api-key|key|user)[= ]\S+"#,
        #"[a-z][a-z0-9+.-]*://\S+"#,
        #"\S+@\S+"#,
        #"\b(?:sk|pk|rk|ghp|gho|ghu|ghs|ghr|glpat|xox[abeprs]|npm|hf|pat|whsec|shpat)[-_][A-Za-z0-9_-]{8,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]+"#,
        #"\b(?:AKIA|ASIA|AIza)[A-Za-z0-9_-]{12,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]+)*"#,
        // Card, account and phone numbers, however they are grouped, and one-time codes.
        #"(?<![\w.])\+?\d(?:[ -]?\d){7,18}(?![\w.])"#,
        #"\b\d{3}[ -]?\d{3}\b"#,
        #"\b\d{4,8}\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func scrub(_ text: String) -> String {
        var out = text
        for pattern in patterns {
            out = pattern.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "\n")
        }
        return out.split(whereSeparator: \.isWhitespace).filter { !looksRandom(String($0)) }.joined(separator: " ")
    }

    /// Letters and digits shuffled together the way keys and hashes are, and names are not.
    static func looksRandom(_ token: String) -> Bool {
        token.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { part in
            guard part.count >= 12 else { return false }
            let digits = part.filter(\.isNumber).count
            if part.count >= 16, part.allSatisfy(\.isHexDigit), digits > 0 { return true }
            var changes = 0
            var previous: Int?
            for character in part {
                let kind = character.isNumber ? 0 : (character.isUppercase ? 1 : 2)
                if let previous, previous != kind { changes += 1 }
                previous = kind
            }
            return digits >= 2 && changes * 3 >= part.count
        }
    }

    private static let sensitiveLabel = try! NSRegularExpression(
        pattern: #"pass(?:word|code|phrase|wd)|secret|token|api.?key|private.?key|one.?time|\botp\b|\b2fa\b|verification|security code|\bcvv\b|\bcvc\b|\bpin\b|card number|\bssn\b|\biban\b|credential"#,
        options: [.caseInsensitive])

    /// Whether a field says of itself that it holds something private.
    static func isSensitiveField(role: String?, subrole: String?, labels: [String?]) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
        return labels.compactMap { $0 }.contains {
            sensitiveLabel.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
        }
    }
}

/// What is on the bench as a take starts. Lives for one take, and is neither logged nor stored.
struct BenchContext: Equatable, Sendable {
    var branch: String?
    var windowTitle: String?
    var fileNames: [String] = []
    var selection: String?
    var meetingTitles: [String] = []
    var participantNames: [String] = []

    static let maxSelection = 2_000
    static let maxTitle = 300
}

/// The words this person is working with, learned without being asked about.
///
/// Words on the bench help the take they were seen in. One that is then dictated and left alone
/// twice is kept; one that is corrected is replaced on the spot; one that goes unused expires.
/// There is nothing to review: a word that has not been said is never written to disk.
final class BenchVocabularyEngine: @unchecked Sendable {
    struct Term: Codable, Equatable, Sendable {
        var text: String
        var uses: Int
        var lastUsed: Date
        /// Set by a correction, which is worth more than two uses.
        var confirmed = false
    }

    private struct Saved: Codable {
        var terms: [Term] = []
        /// Spellings the user corrected, so the same branch name cannot bring them back.
        var rejected: [String: Date] = [:]
    }

    static let usesToKeep = 2
    static let lifetime: TimeInterval = 14 * 24 * 3600
    static let maxTerms = 120
    static let maxOnBench = 40
    static let maxRejected = 120

    static let fileURL = Paths.support.appendingPathComponent("bench-vocabulary.json")

    private let lock = NSLock()
    private let url: URL?
    private let isLocked: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "yap.bench-vocabulary", qos: .utility)
    private var saved = Saved()
    private var onBench: [String] = []

    /// `url: nil` keeps everything in memory.
    init(
        url: URL? = BenchVocabularyEngine.fileURL, isLocked: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.url = url.flatMap { TestDataGuard.refusesToTouch($0) ? nil : $0 }
        self.isLocked = isLocked
        self.now = now
        if let url = self.url, let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder.learned.decode(Saved.self, from: data)
        {
            saved = decoded
        }
        expire()
    }

    /// Words that have earned their place.
    var keptTerms: [String] { lock.withLock { saved.terms.filter(Self.isKept).map(\.text) } }

    private static func isKept(_ term: Term) -> Bool { term.confirmed || term.uses >= usesToKeep }

    // MARK: - A take

    /// Reads the bench for a new take and returns the words to listen for, kept ones first.
    /// Nothing at all while locked.
    func prime(_ context: BenchContext) -> [String] {
        guard !isLocked() else {
            lock.withLock { onBench = [] }
            return []
        }
        let found = Self.extract(from: context)
        expire()
        return lock.withLock {
            onBench = Array(found.filter { saved.rejected[$0.lowercased()] == nil }.prefix(Self.maxOnBench))
            let kept = saved.terms.filter(Self.isKept).sorted { $0.lastUsed > $1.lastUsed }.map(\.text)
            let known = Set(kept.map { $0.lowercased() })
            return kept + onBench.filter { !known.contains($0.lowercased()) }
        }
    }

    /// A take was delivered. Bench words it contains, spelled as they are on the bench, were used.
    func noteDelivered(_ text: String) {
        guard !isLocked() else { return }
        let said = Set(Self.tokens(in: text))
        let date = now()
        let changed: Bool = lock.withLock {
            var changed = false
            var seen: Set<String> = []
            for text in saved.terms.map(\.text) + onBench where said.contains(text) && seen.insert(text.lowercased()).inserted {
                changed = true
                if let index = index(of: text) {
                    saved.terms[index].uses += 1
                    saved.terms[index].lastUsed = date
                } else {
                    saved.terms.append(Term(text: text, uses: 1, lastUsed: date))
                }
            }
            if changed { enforceCap() }
            return changed
        }
        if changed { save() }
    }

    /// The user changed `wrong` to `right` in text Yap had just inserted. Only words this engine
    /// had a hand in matter here; everything else belongs to `LearnedStore`.
    func noteCorrection(wrong: String, right: String) {
        guard !isLocked() else { return }
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrongKey = wrong.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let date = now()
        let changed: Bool = lock.withLock {
            let bench = Set((saved.terms.map(\.text) + onBench).map { $0.lowercased() })
            guard !wrongKey.isEmpty, bench.contains(wrongKey) || bench.contains(right.lowercased()) else { return false }
            if wrongKey != right.lowercased() {
                saved.rejected[wrongKey] = date
            }
            saved.rejected[right.lowercased()] = nil
            saved.terms.removeAll { [wrongKey, right.lowercased()].contains($0.text.lowercased()) }
            onBench.removeAll { [wrongKey, right.lowercased()].contains($0.lowercased()) }
            if Self.isLearnable(right) {
                saved.terms.append(Term(text: right, uses: 1, lastUsed: date, confirmed: true))
            }
            enforceCap()
            return true
        }
        if changed { save() }
    }

    func reset() {
        lock.withLock {
            saved = Saved()
            onBench = []
        }
        guard let url else { return }
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Blocks until queued writes are done (tests).
    func waitUntilIdle() { queue.sync {} }

    // MARK: - Upkeep

    private func index(of text: String) -> Int? {
        saved.terms.firstIndex { $0.text.lowercased() == text.lowercased() }
    }

    private func expire() {
        guard !isLocked() else { return }
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        let changed: Bool = lock.withLock {
            let before = (saved.terms.count, saved.rejected.count)
            saved.terms.removeAll { $0.lastUsed < cutoff }
            saved.rejected = saved.rejected.filter { $0.value >= cutoff }
            return before != (saved.terms.count, saved.rejected.count)
        }
        if changed { save() }
    }

    /// Words said once go before kept ones, and the longest unused go first.
    private func enforceCap() {
        if saved.terms.count > Self.maxTerms {
            saved.terms = Array(saved.terms.sorted {
                Self.isKept($0) != Self.isKept($1) ? Self.isKept($0) : $0.lastUsed > $1.lastUsed
            }.prefix(Self.maxTerms))
        }
        if saved.rejected.count > Self.maxRejected {
            let newest = saved.rejected.sorted { $0.value > $1.value }.prefix(Self.maxRejected)
            saved.rejected = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    private func save() {
        guard let url, !isLocked() else { return }
        let snapshot = lock.withLock { saved }
        queue.async {
            guard let data = try? JSONEncoder.learned.encode(snapshot) else { return }
            LearnedStore.write(data, to: url)
        }
    }

    // MARK: - Reading the bench

    private static let ticket = try! NSRegularExpression(pattern: #"\b[A-Z]{2,8}-\d{1,6}\b"#)
    private static let branchTicket = try! NSRegularExpression(pattern: #"(?:(?<=/)|^)[a-z]{2,5}-\d{2,6}(?=[-_/]|$)"#)
    /// Branch prefixes and title furniture that are nobody's vocabulary.
    private static let furniture: Set<String> = [
        "feat", "fix", "chore", "refactor", "docs", "test", "tests", "hotfix", "bugfix", "release", "main", "master",
        "head", "origin", "wip", "untitled", "zsh", "bash", "localhost", "readme",
    ]

    /// Words worth listening for, most specific source first.
    static func extract(from context: BenchContext) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        func add(_ words: [String]) {
            for word in words where isLearnable(word) && seen.insert(word.lowercased()).inserted { out.append(word) }
        }
        if var branch = context.branch {
            // Taken out first: the number in "eng-4521" would pass for a one-time code below.
            for pattern in [ticket, branchTicket] {
                let found = matches(of: pattern, in: branch)
                add(found.map { $0.uppercased() })
                for match in found { branch = branch.replacingOccurrences(of: match, with: " ") }
            }
            branch = BenchSecretFilter.scrub(branch)
            add(branch.split(whereSeparator: { "/-_. ".contains($0) }).map(String.init))
        }
        for name in context.fileNames.map(BenchSecretFilter.scrub) where !name.isEmpty {
            let stem = name.split(separator: "/").last.map(String.init) ?? name
            // ".env.local" and the like say nothing by their name.
            guard !stem.hasPrefix(".") else { continue }
            add([stem.split(separator: ".").first.map(String.init) ?? stem])
        }
        if let title = context.windowTitle {
            let clean = BenchSecretFilter.scrub(String(title.prefix(BenchContext.maxTitle)))
            add(Vocabulary.filePaths(in: [clean]).compactMap {
                $0.split(separator: "/").last?.split(separator: ".").first.map(String.init)
            })
            add(Vocabulary.extractTerms(in: clean))
        }
        if let selection = context.selection {
            add(Vocabulary.extractTerms(in: BenchSecretFilter.scrub(String(selection.prefix(BenchContext.maxSelection)))))
        }
        add(Vocabulary.speakerNameTerms(from: context.participantNames))
        for title in context.meetingTitles where !title.hasPrefix("Meeting —") {
            add(Vocabulary.extractTerms(in: BenchSecretFilter.scrub(String(title.prefix(BenchContext.maxTitle)))))
        }
        return Array(out.prefix(maxOnBench))
    }

    static func isLearnable(_ word: String) -> Bool {
        guard (3...40).contains(word.count), !furniture.contains(word.lowercased()),
              !word.contains(where: { $0.isWhitespace || "@:/=".contains($0) }) else { return false }
        if matches(of: ticket, in: word) == [word] {
            return !["OTP", "PIN", "CODE", "CVV", "CVC", "SSN"].contains(word.prefix(while: \.isLetter))
        }
        guard !BenchSecretFilter.looksRandom(word), !BenchSecretFilter.scrub(word).isEmpty else { return false }
        if word.contains("_") {
            return word.split(separator: "_").allSatisfy { $0.allSatisfy { $0.isLetter || $0.isNumber } }
                && word.contains(where: \.isLetter)
        }
        // Never an everyday word, names included: "Will" on the bench would capitalise every "will".
        return Vocabulary.isTerm(word)
    }

    private static func matches(of pattern: NSRegularExpression, in text: String) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    /// Whole words as written, so "Supabase" is a use of Supabase and "supabase" is not.
    private static func tokens(in text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && !"_-'".contains($0) }).flatMap { token -> [String] in
            let word = String(token)
            return word.hasSuffix("'s") ? [word, String(word.dropLast(2))] : [word]
        }
    }
}

/// Reads the bench from the frontmost app. Text stays in memory, and is never logged.
enum BenchContextReader {
    /// `nil` when nothing may be read: a password manager, secure keyboard entry, or a field
    /// that says it holds something private.
    static func read(_ app: NSRunningApplication?, timeout: Float = 0.05) -> BenchContext? {
        guard let app, app.processIdentifier != getpid(), AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              !LylaControlPrivacy.isPasswordManager(bundleID: app.bundleIdentifier) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, timeout)
        if let field = ScreenContext.element(root, kAXFocusedUIElementAttribute) {
            AXUIElementSetMessagingTimeout(field, timeout)
            guard !BenchSecretFilter.isSensitiveField(
                role: ScreenContext.string(field, kAXRoleAttribute),
                subrole: ScreenContext.string(field, kAXSubroleAttribute),
                labels: [
                    ScreenContext.string(field, kAXTitleAttribute), ScreenContext.string(field, kAXDescriptionAttribute),
                    ScreenContext.string(field, kAXPlaceholderValueAttribute),
                ]) else { return nil }
        }
        var context = BenchContext()
        if let window = ScreenContext.element(root, kAXFocusedWindowAttribute) {
            AXUIElementSetMessagingTimeout(window, timeout)
            context.windowTitle = ScreenContext.string(window, kAXTitleAttribute).map { String($0.prefix(BenchContext.maxTitle)) }
            if let document = ScreenContext.string(window, kAXDocumentAttribute), let url = URL(string: document), url.isFileURL {
                if !url.hasDirectoryPath { context.fileNames = [url.lastPathComponent] }
                context.branch = GitBranchReader.branch(near: url)
            }
        }
        context.selection = ScreenContext.selectedText(of: app, timeout: timeout).map { String($0.prefix(BenchContext.maxSelection)) }
        return context
    }
}

/// The branch checked out where a document lives, read from `.git/HEAD`. No process is started.
enum GitBranchReader {
    /// Folders macOS asks the user about. A question about folder access in the middle of a
    /// dictation costs more than a branch name is worth.
    static func mayRead(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        let home = home.resolvingSymlinksInPath()
        guard path == home.path || path.hasPrefix(home.path + "/") else { return false }
        return !["Desktop", "Documents", "Downloads", "Library", "Pictures", "Movies", "Music"].contains {
            path == home.path + "/" + $0 || path.hasPrefix(home.path + "/" + $0 + "/")
        }
    }

    static func branch(near url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        guard mayRead(url, home: home) else { return nil }
        var folder = url.hasDirectoryPath ? url.standardizedFileURL : url.standardizedFileURL.deletingLastPathComponent()
        for _ in 0..<12 {
            guard mayRead(folder, home: home), folder.path != home.path else { return nil }
            let git = folder.appendingPathComponent(".git")
            if let head = head(of: git, home: home) { return head }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    private static func head(of git: URL, home: URL) -> String? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: git.path, isDirectory: &isFolder) else { return nil }
        var folder = git
        if !isFolder.boolValue {
            // A linked worktree keeps a file that points at its real git folder.
            guard let line = firstLine(of: git), line.hasPrefix("gitdir: ") else { return nil }
            folder = URL(fileURLWithPath: String(line.dropFirst(8)), relativeTo: git.deletingLastPathComponent())
            guard mayRead(folder, home: home) else { return nil }
        }
        guard let line = firstLine(of: folder.appendingPathComponent("HEAD")), line.hasPrefix("ref: refs/heads/") else { return nil }
        return String(line.dropFirst(16))
    }

    private static func firstLine(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1024), let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }
}
