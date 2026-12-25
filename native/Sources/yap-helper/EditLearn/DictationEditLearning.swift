import AppKit
import ApplicationServices
import Foundation

// Where edit-to-learn and code grounding meet live dictation on this Mac.
//
// `LearnedStore` decides what is replaced. This adds words to listen for, from corrections that
// `YapEditToLearnEngine` is sure of, and puts names of the open workspace into what was said.
// Both ask `DictationLearningGate` at the moment they act: the vault, Privacy Mute, a locked
// screen and a password being typed each stop them. Neither logs a word.

extension YapEditLearnGate {
    /// This Mac's locks as one answer. A password manager in front counts as a secure field.
    init(_ gate: DictationLearningGate, bundleID: String?) {
        let isLocked = gate.isLocked
        self.init(
            isPrivacyLocked: isLocked, isPrivacyMuted: gate.privacyMuted(), isVaultLocked: gate.vaultOn(),
            isSecureField: isLocked || MakimaControlPrivacy.isPasswordManager(bundleID: bundleID))
    }
}

struct DictationEditLearning: Sendable {
    let gate: DictationLearningGate
    let store: YapEditLearnVocabularyStore

    init(gate: DictationLearningGate, directory: URL = Paths.support) {
        self.gate = gate
        store = YapEditLearnVocabularyStore(directory: directory)
    }

    /// Compares what was typed for the user with what they made of it. Any thread but the main
    /// one: it may wait for the file. `permit` is the one the edit was watched under.
    @discardableResult
    func learn(dictated: String, committed: String, bundleID: String?, permit: DictationLearningPermit? = nil) -> Int {
        // Asked again by the store once it has the file: the wait for it may outlast a lock.
        func now() -> YapEditLearnGate {
            var now = YapEditLearnGate(gate, bundleID: bundleID)
            if permit?.isValid == false { now.isPrivacyLocked = true }
            return now
        }
        let corrections = YapEditToLearnEngine.compare(dictated: dictated, committed: committed, gate: now()).corrections
        guard !corrections.isEmpty else { return 0 }
        do {
            let confirmed = try store.record(corrections, gate: now())
            if !confirmed.isEmpty { Log.info("edit-learn: \(confirmed.count) new word(s) to listen for") }
            return confirmed.count
        } catch {
            Log.info("edit-learn: vocabulary not saved")
            return 0
        }
    }

    /// The confirmed words, the latest first. None while anything is locked.
    func vocabulary(bundleID: String?) -> [String] {
        (try? store.vocabulary(gate: YapEditLearnGate(gate, bundleID: bundleID))) ?? []
    }

    /// Works while locked: it only takes words away.
    func forget(heard: String, meant: String) {
        _ = try? store.forget(heard: heard, meant: meant)
    }

    func forgetAll() {
        do { try store.forgetAll() } catch { Log.info("edit-learn: vocabulary not forgotten, the file is in use") }
    }
}

/// What an edit changed in the learned corrections.
struct LearnedEditRecord {
    var promoted: [LearnedEntry] = []
    var pending: [LearnedEntry] = []
    var demoted = 0

    /// Nil, with `store` as it was, when `permit` is no longer valid: something locked after the
    /// edit was read, even if it is unlocked again by now.
    static func apply(
        _ result: EditWatchResult, to store: inout LearnedStore, userVocabulary: Set<String>, permit: DictationLearningPermit
    ) -> LearnedEditRecord? {
        guard permit.isValid else { return nil }
        var record = LearnedEditRecord()
        for id in result.outcome.reverts where store.recordRevert(id: id, userVocabulary: userVocabulary) {
            record.demoted += 1
        }
        for id in result.outcome.keeps { store.recordKeep(id: id) }
        for correction in result.outcome.corrections {
            guard let recorded = store.record(correction, bundleID: result.bundleID, userVocabulary: userVocabulary)
            else { continue }
            if recorded.promoted {
                record.promoted.append(recorded.entry)
            } else if recorded.entry.status == .pending {
                record.pending.append(recorded.entry)
            }
        }
        return record
    }
}

/// The names of one workspace, and the gate to ask before any of them is used.
struct CodeWorkspaceGrounding: Sendable {
    let index: CodeTokenIndex
    let gate: DictationLearningGate
    var bundleID: String?

    /// Unchanged while anything is locked, also when that came on after the names were read.
    func ground(_ text: String) -> String {
        CodeTokenGroundingEngine(index: index).ground(text, gate: YapEditLearnGate(gate, bundleID: bundleID))
    }

    /// The document in front, as its app names it. Asks the other app: not for the main thread.
    static func document(of app: NSRunningApplication, timeout: Float = 0.05) -> URL? {
        guard app.processIdentifier != getpid(), AXIsProcessTrusted() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, timeout)
        guard let window = ScreenContext.element(root, kAXFocusedWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, timeout)
        return ScreenContext.string(window, kAXDocumentAttribute).flatMap(URL.init(string:))
    }

    /// Nil when the document is in no repository, when that may not be read, or when it has no
    /// names. Looks at the disk.
    static func read(
        document: URL, gate: DictationLearningGate, bundleID: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CodeWorkspaceGrounding? {
        guard YapEditLearnGate(gate, bundleID: bundleID).isOpen,
              let workspace = GitBranchReader.workspace(of: document, home: home),
              let tokens = try? CodeWorkspaceScanner.tokens(root: workspace.root, openFiles: workspace.openFiles)
        else { return nil }
        let index = CodeTokenIndex(tokens)
        // Locked meanwhile: what was read is dropped.
        guard !index.entries.isEmpty, YapEditLearnGate(gate, bundleID: bundleID).isOpen else { return nil }
        return CodeWorkspaceGrounding(index: index, gate: gate, bundleID: bundleID)
    }
}

/// The names of the last few workspaces, so that a take never waits for a folder to be read. The
/// first take in a repository goes without them and has it read for the next.
final class CodeWorkspaceCache: @unchecked Sendable {
    static let freshFor: TimeInterval = 120
    static let limit = 4

    private let lock = NSLock()
    private var known: [(document: String, grounding: CodeWorkspaceGrounding?, at: TimeInterval)] = []
    private var isReading = false
    private let queue = DispatchQueue(label: "yap.code-workspace", qos: .utility)

    /// What is known about the document in front. While anything is locked everything is forgotten.
    func grounding(
        for app: NSRunningApplication?, gate: DictationLearningGate, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> CodeWorkspaceGrounding? {
        guard let app, YapEditLearnGate(gate, bundleID: app.bundleIdentifier).isOpen else {
            lock.withLock { known = [] }
            return nil
        }
        guard let document = CodeWorkspaceGrounding.document(of: app) else { return nil }
        return grounding(document: document, gate: gate, bundleID: app.bundleIdentifier, now: now)
    }

    func grounding(
        document: URL, gate: DictationLearningGate, bundleID: String?, now: TimeInterval,
        read: @escaping @Sendable (URL, DictationLearningGate, String?) -> CodeWorkspaceGrounding? = {
            CodeWorkspaceGrounding.read(document: $0, gate: $1, bundleID: $2)
        }
    ) -> CodeWorkspaceGrounding? {
        let path = document.path
        let (found, mustRead) = lock.withLock { () -> (CodeWorkspaceGrounding?, Bool) in
            let entry = known.first { $0.document == path }
            let isStale = entry.map { now - $0.at > Self.freshFor } ?? true
            guard isStale, !isReading else { return (entry?.grounding, false) }
            isReading = true
            return (entry?.grounding, true)
        }
        if mustRead {
            queue.async { [self] in
                let grounding = read(document, gate, bundleID)
                let isOpen = YapEditLearnGate(gate, bundleID: bundleID).isOpen
                lock.withLock {
                    isReading = false
                    known.removeAll { $0.document == path }
                    guard isOpen else { return }
                    known.append((path, grounding, now))
                    if known.count > Self.limit { known.removeFirst() }
                }
            }
        }
        return found
    }

    /// Blocks until what was asked for has been read (tests).
    func waitUntilIdle() { queue.sync {} }
}

extension GitBranchReader {
    /// The repository a document is in, and the document's path inside it. The same folders are
    /// off limits as for the branch.
    static func workspace(
        of document: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> (root: URL, openFiles: [String])? {
        guard document.isFileURL, NoFollowFile.canonicalPath(document) != nil else { return nil }
        let place = document.resolvingSymlinksInPath(), home = home.resolvingSymlinksInPath()
        var folder = document.hasDirectoryPath ? place : place.deletingLastPathComponent()
        for _ in 0..<12 {
            guard mayRead(folder, home: home), folder.path != home.path, let open = NoFollowFile.openFolder(folder.path)
            else { return nil }
            defer { close(open) }
            var info = stat()
            if fstatat(open, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { return nil }
                let inside = place.path.dropFirst(folder.path.count + 1)
                return (folder, document.hasDirectoryPath || inside.isEmpty ? [] : [String(inside)])
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}
