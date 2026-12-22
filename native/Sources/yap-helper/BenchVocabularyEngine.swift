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

    private struct Saved: Codable, Equatable {
        var terms: [Term] = []
        /// Spellings the user corrected, so the same branch name cannot bring them back.
        var rejected: [String: Date] = [:]
    }

    /// What happened, rather than what the list came to, so it can be applied again to a file
    /// another process has changed in the meantime.
    private enum Change {
        case used([String], Date)
        case corrected(wrong: String, right: String, Date)
        case expired(Date)
        case reset

        var isReset: Bool { if case .reset = self { true } else { false } }
    }

    static let usesToKeep = 2
    static let lifetime: TimeInterval = 14 * 24 * 3600
    static let maxTerms = 120
    static let maxOnBench = 40
    static let maxRejected = 120
    /// Far more than a full list takes. Anything larger is not decoded.
    static let maxFileBytes = 2 * 1024 * 1024
    private static let maxPending = 200

    static let fileURL = Paths.support.appendingPathComponent("bench-vocabulary.json")

    private let lock = NSLock()
    private let url: URL?
    private let isLocked: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "yap.bench-vocabulary", qos: .utility)
    private var saved = Saved()
    /// Changes in `saved` that are not in the file yet.
    private var pending: [(id: Int, change: Change)] = []
    private var lastID = 0
    private var onBench: [String] = []

    /// `url: nil` keeps everything in memory.
    init(
        url: URL? = BenchVocabularyEngine.fileURL, isLocked: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.url = url.flatMap { TestDataGuard.refusesToTouch($0) ? nil : $0 }
        self.isLocked = isLocked
        self.now = now
        if let url = self.url, let folder = Self.openFolder(of: url, create: false) {
            defer { close(folder) }
            // No lock: the file is only ever replaced whole.
            if case .saved(let found) = Self.load(url.lastPathComponent, in: folder) { saved = found }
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
        lock.withLock {
            var seen: Set<String> = []
            let used = (saved.terms.map(\.text) + onBench).filter { said.contains($0) && seen.insert($0.lowercased()).inserted }
            if !used.isEmpty { record(.used(used, date)) }
        }
        flushSoon()
    }

    /// The user changed `wrong` to `right` in text Yap had just inserted. Only words this engine
    /// had a hand in matter here; everything else belongs to `LearnedStore`.
    func noteCorrection(wrong: String, right: String) {
        guard !isLocked() else { return }
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrongKey = wrong.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let date = now()
        lock.withLock {
            let bench = Set((saved.terms.map(\.text) + onBench).map { $0.lowercased() })
            guard !wrongKey.isEmpty, bench.contains(wrongKey) || bench.contains(right.lowercased()) else { return }
            onBench.removeAll { [wrongKey, right.lowercased()].contains($0.lowercased()) }
            record(.corrected(wrong: wrongKey, right: right, date))
        }
        flushSoon()
    }

    func reset() {
        lock.withLock {
            onBench = []
            pending = []
            record(.reset)
        }
        flushSoon()
    }

    /// Blocks until queued writes are done (tests).
    func waitUntilIdle() { queue.sync {} }

    // MARK: - Upkeep

    private func expire() {
        guard !isLocked() else { return }
        let cutoff = now().addingTimeInterval(-Self.lifetime)
        let changed: Bool = lock.withLock {
            guard saved.terms.contains(where: { $0.lastUsed < cutoff }) || saved.rejected.values.contains(where: { $0 < cutoff })
            else { return false }
            record(.expired(cutoff))
            return true
        }
        if changed { flushSoon() }
    }

    /// Call with `lock` held.
    private func record(_ change: Change) {
        Self.apply(change, to: &saved)
        guard url != nil else { return }
        lastID += 1
        pending.append((lastID, change))
        // The file cannot be written. Memory still has everything; only a reset must not be lost.
        if pending.count > Self.maxPending { pending.remove(at: pending[0].change.isReset ? 1 : 0) }
    }

    private static func apply(_ change: Change, to saved: inout Saved) {
        switch change {
        case .used(let words, let date):
            for word in words where saved.rejected[word.lowercased()] == nil {
                if let index = saved.terms.firstIndex(where: { $0.text.lowercased() == word.lowercased() }) {
                    saved.terms[index].uses += 1
                    saved.terms[index].lastUsed = max(saved.terms[index].lastUsed, date)
                } else {
                    saved.terms.append(Term(text: word, uses: 1, lastUsed: date))
                }
            }
        case .corrected(let wrongKey, let right, let date):
            let rightKey = right.lowercased()
            if wrongKey != rightKey { saved.rejected[wrongKey] = date }
            saved.rejected[rightKey] = nil
            saved.terms.removeAll { [wrongKey, rightKey].contains($0.text.lowercased()) }
            if isLearnable(right) { saved.terms.append(Term(text: right, uses: 1, lastUsed: date, confirmed: true)) }
        case .expired(let cutoff):
            saved.terms.removeAll { $0.lastUsed < cutoff }
            saved.rejected = saved.rejected.filter { $0.value >= cutoff }
        case .reset:
            saved = Saved()
        }
        enforceCap(&saved)
    }

    /// Words said once go before kept ones, and the longest unused go first.
    private static func enforceCap(_ saved: inout Saved) {
        if saved.terms.count > maxTerms {
            saved.terms = Array(saved.terms.sorted {
                isKept($0) != isKept($1) ? isKept($0) : $0.lastUsed > $1.lastUsed
            }.prefix(maxTerms))
        }
        if saved.rejected.count > maxRejected {
            let newest = saved.rejected.sorted { $0.value > $1.value }.prefix(maxRejected)
            saved.rejected = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }

    // MARK: - The file

    private enum Loaded {
        case saved(Saved)
        /// Not a list this engine wrote. It is replaced by the next write.
        case unusable
        /// Could not be read just now, so it must not be replaced either.
        case failed
    }

    private static func openFolder(of url: URL, create: Bool) -> Int32? {
        NoFollowFile.openFolder((NoFollowFile.canonicalPath(url) as NSString).deletingLastPathComponent, create: create)
    }

    private static func load(_ name: String, in folder: Int32) -> Loaded {
        switch NoFollowFile.read(name, in: folder, maxBytes: maxFileBytes) {
        case .missing: return .saved(Saved())
        case .refused: return .unusable
        case .failed: return .failed
        case .data(let data):
            guard var saved = try? JSONDecoder.learned.decode(Saved.self, from: data) else { return .unusable }
            saved.terms.removeAll { !(3...40).contains($0.text.count) }
            for index in saved.terms.indices { saved.terms[index].uses = min(max(saved.terms[index].uses, 0), 1_000_000) }
            enforceCap(&saved)
            return .saved(saved)
        }
    }

    private func flushSoon() {
        guard url != nil, lock.withLock({ !pending.isEmpty }) else { return }
        queue.async { self.flush() }
    }

    /// Applies what is pending to the file as it is now, under a lock other processes also take,
    /// so two of them learning at once keep each other's words. On `queue`.
    private func flush() {
        guard let url else { return }
        let locked = isLocked()
        var (batch, current) = lock.withLock { (pending, saved) }
        // Forgetting works while locked; learning waits.
        if locked {
            guard batch.first?.change.isReset == true else { return }
            batch = [batch[0]]
        }
        guard let lastWritten = batch.last?.id else { return }
        let resets = batch[0].change.isReset
        let name = url.lastPathComponent
        // Forgetting is done once. Left in line, it would come back later for words learned since.
        func forgotten() { lock.withLock { pending.removeAll { $0.id == batch[0].id } } }
        guard let folder = Self.openFolder(of: url, create: !resets || batch.count > 1) else {
            if resets { forgotten() }
            return
        }
        defer { close(folder) }

        let written: Bool? = NoFollowFile.withLock(name + ".lock", in: folder) {
            if resets, batch.count == 1 {
                guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else { return false }
                current = Saved()
                return true
            }
            switch Self.load(name, in: folder) {
            case .failed: return false
            case .unusable: break
            case .saved(let found):
                current = found
                for item in batch { Self.apply(item.change, to: &current) }
            }
            guard let data = try? JSONEncoder.learned.encode(current) else { return false }
            return NoFollowFile.replace(name, in: folder, with: data)
        }
        guard written == true else {
            // Someone sits on the lock. Words the user asked to forget still go now.
            if written == nil, resets, unlinkat(folder, name, 0) == 0 || errno == ENOENT { forgotten() }
            return
        }
        lock.withLock {
            pending.removeAll { $0.id <= lastWritten }
            saved = current
            // What came in while the file was being written, a reset included.
            for item in pending { Self.apply(item.change, to: &saved) }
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
        // Where the document really is, so nothing below has a link to follow.
        let start = (url.hasDirectoryPath ? url : url.deletingLastPathComponent()).resolvingSymlinksInPath()
        let home = home.resolvingSymlinksInPath()
        var folder = start
        for _ in 0..<12 {
            guard mayRead(folder, home: home), folder.path != home.path else { return nil }
            switch head(in: folder, home: home) {
            case .found(let branch): return branch
            case .unreadable: return nil
            case .noRepository: folder.deleteLastPathComponent()
            }
        }
        return nil
    }

    private enum Head {
        case found(String)
        /// There is a `.git` here, but no branch to be had from it.
        case unreadable
        case noRepository
    }

    private static let maxBytes = 4096

    /// Every file is opened as itself. A link in place of `.git`, `HEAD`, or anywhere on the way
    /// to a worktree's git folder is refused, not followed.
    private static func head(in folder: URL, home: URL) -> Head {
        guard let parent = NoFollowFile.openFolder(NoFollowFile.canonicalPath(folder)) else { return .noRepository }
        defer { close(parent) }
        let git = openat(parent, ".git", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard git >= 0 else { return errno == ENOENT ? .noRepository : .unreadable }
        defer { close(git) }
        var info = stat()
        guard fstat(git, &info) == 0 else { return .unreadable }
        if info.st_mode & S_IFMT == S_IFDIR { return branch(inGitFolder: git) }

        // A linked worktree keeps a file that points at its real git folder.
        guard let line = firstLine(NoFollowFile.read(git, maxBytes: maxBytes)), line.hasPrefix("gitdir: ") else { return .unreadable }
        let path = String(line.dropFirst(8))
        let target = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)
        guard mayRead(target, home: home), let real = NoFollowFile.openFolder(NoFollowFile.canonicalPath(target)) else { return .unreadable }
        defer { close(real) }
        return branch(inGitFolder: real)
    }

    private static func branch(inGitFolder folder: Int32) -> Head {
        guard let line = firstLine(NoFollowFile.read("HEAD", in: folder, maxBytes: maxBytes)),
              line.hasPrefix("ref: refs/heads/") else { return .unreadable }
        return .found(String(line.dropFirst(16)))
    }

    private static func firstLine(_ contents: NoFollowFile.Contents) -> String? {
        guard case .data(let data) = contents, let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }
}
