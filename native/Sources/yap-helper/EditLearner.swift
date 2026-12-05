import AppKit
import ApplicationServices
import Foundation

/// Watches the focused text field briefly after Yap pastes a dictation. When the user fixes a
/// misheard word or name (e.g. "Ania" → "Anya", "IMEI" → "IMAI", "super base" → "Supabase"),
/// extracts the high-confidence correction and promotes it into Yap's vocabulary & replacements.
///
/// Privacy & safety:
/// - Only inspects the single focused field that received Yap's paste, for at most 30 seconds.
/// - Never logs keystrokes or raw field contents; literal correction words are only logged when debug mode is on.
/// - Rejects meaning changes ("five" → "six"), whole-sentence rewrites, and stop-word overrides.
struct LearnedCorrection: Equatable {
    let wrong: String
    let right: String
    /// True when `right` is a proper/unusual term (name, product, acronym) that can be promoted on
    /// the first correction and added to acoustic vocabulary. Everyday words require 2 sightings.
    let isUnusualTerm: Bool
    /// When false, only promotes `vocabularyTerm` into acoustic vocabulary (never creates a global text replacement).
    let addToReplacements: Bool
    /// The specific word/term to add to acoustic vocabulary (defaults to `right`).
    let vocabularyTerm: String

    init(
        wrong: String, right: String, isUnusualTerm: Bool,
        addToReplacements: Bool = true, vocabularyTerm: String? = nil
    ) {
        self.wrong = wrong
        self.right = right
        self.isUnusualTerm = isUnusualTerm
        self.addToReplacements = addToReplacements
        self.vocabularyTerm = vocabularyTerm ?? right
    }
}

enum EditDiff {
    private static let stopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "is", "it", "on", "or", "and", "for", "be", "do", "go", "so",
        "no", "my", "we", "he", "me", "at", "by", "as", "if", "up", "us", "you", "are", "was", "not", "but",
        "can", "had", "has", "her", "him", "his", "how", "its", "our", "out", "she", "too", "use", "who",
        "all", "any", "one", "two", "this", "that", "with", "from", "they", "have", "been", "will", "just",
        "like", "what", "when", "your", "were", "then", "than", "into", "also", "more", "some", "them",
        "here", "there", "where", "which", "would", "could", "should", "about", "their", "these", "those",
    ]

    /// Normalizes Chromium/Electron non-breaking spaces, Windows newlines, and curly quotes so AX text
    /// matches what Yap pasted.
    static func normalizeForMatching(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Extracts the edited version of `pasted` from `fieldAfter`, using `prefix` and `suffix`
    /// captured right around the paste site. Returns nil if the pasted text was cleared or sent.
    static func extractEditedSpan(
        pasted: String, prefix: String, suffix: String, from fieldAfter: String
    ) -> String? {
        let fieldAfter = normalizeForMatching(fieldAfter)
        let prefix = normalizeForMatching(prefix)
        let suffix = normalizeForMatching(suffix)
        let trimmedAfter = fieldAfter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAfter.isEmpty else { return nil }

        // If the paste was the entire field, compare directly.
        if prefix.isEmpty && suffix.isEmpty {
            return trimmedAfter
        }

        var start = fieldAfter.startIndex
        if !prefix.isEmpty {
            let anchor = String(prefix.suffix(32))
            if let range = fieldAfter.range(of: anchor) {
                start = range.upperBound
            } else {
                return nil
            }
        }

        var end = fieldAfter.endIndex
        if !suffix.isEmpty {
            let anchor = String(suffix.prefix(32))
            if let range = fieldAfter.range(of: anchor, range: start..<fieldAfter.endIndex) {
                end = range.lowerBound
            } else {
                return nil
            }
        }

        guard start < end else { return nil }
        return String(fieldAfter[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compares `original` (what Yap pasted) against `edited` (what the user changed it to) and
    /// returns high-confidence phonetic/spelling corrections only.
    static func extractCorrections(original: String, edited: String) -> [LearnedCorrection] {
        let origTokens = tokenize(original)
        let editTokens = tokenize(edited)
        guard !origTokens.isEmpty, !editTokens.isEmpty else { return [] }
        guard origTokens != editTokens else { return [] }

        // Align using LCS to isolate contiguous replacement hunks (removed span <-> inserted span) with indices.
        let hunks = replacementHunks(from: origTokens, to: editTokens)

        // Ignore large rewrites (>50% of original words changed): the user is rephrasing, not fixing ASR.
        let removedWordCount = hunks.reduce(0) { $0 + $1.removed.count }
        if origTokens.count >= 4, Double(removedWordCount) / Double(origTokens.count) > 0.50 {
            return []
        }

        var results: [LearnedCorrection] = []

        for hunk in hunks {
            let removed = hunk.removed
            let inserted = hunk.inserted
            // Only learn concise 1–2 word substitutions (never pure insertions or pure deletions).
            guard (1...2).contains(removed.count), (1...2).contains(inserted.count) else { continue }
            let wrong = removed.joined(separator: " ")
            let right = inserted.joined(separator: " ")
            guard wrong != right, (2...32).contains(wrong.count), (2...32).contains(right.count) else { continue }
            // Never learn purely numeric changes ("5" -> "6").
            if wrong.allSatisfy({ $0.isNumber || $0 == "." }) || right.allSatisfy({ $0.isNumber || $0 == "." }) {
                continue
            }
            // Never promote meaning-reversing antonym pairs ("Enable" -> "Disable", "start" -> "stop").
            if removed.count == 1 && inserted.count == 1 && isMeaningReversal(wrong, right) { continue }
            guard isPlausibleCorrection(wrong: wrong, right: right) else { continue }

            // If the heard word was a single stop-word (e.g. "or" -> "org" inside "round or picker"),
            // NEVER create a global stop-word replacement. Instead, when `right` is a real non-stopword
            // term (>=3 chars), learn the safe surrounding phrase (if content flanks exist) + add `right` to vocabulary.
            if removed.count == 1 && stopWords.contains(wrong.lowercased()) {
                guard inserted.count == 1, right.count >= 3, !stopWords.contains(right.lowercased()) else { continue }
                let leftIdx = hunk.origStart - 1
                let rightIdx = hunk.origEnd
                let leftWord = leftIdx >= 0 ? origTokens[leftIdx] : nil
                let rightWord = rightIdx < origTokens.count ? origTokens[rightIdx] : nil
                let hasContentLeft = leftWord.map { $0.count >= 3 && !stopWords.contains($0.lowercased()) } ?? false
                let hasContentRight = rightWord.map { $0.count >= 3 && !stopWords.contains($0.lowercased()) } ?? false
                if hasContentLeft && hasContentRight, let lw = leftWord, let rw = rightWord {
                    let wrongPhrase = "\(lw) \(wrong) \(rw)"
                    let rightPhrase = "\(lw) \(right) \(rw)"
                    results.append(
                        LearnedCorrection(
                            wrong: wrongPhrase, right: rightPhrase, isUnusualTerm: true,
                            addToReplacements: true, vocabularyTerm: right))
                } else if Vocabulary.isTerm(right) {
                    results.append(
                        LearnedCorrection(
                            wrong: wrong, right: right, isUnusualTerm: true,
                            addToReplacements: false, vocabularyTerm: right))
                }
                continue
            }

            // Only promote on 1 sighting when the heard word isn't an everyday single English word
            // (so fixing "cloud" -> "Claude" once doesn't hijack every future "cloud", while "Ania" -> "Anya" still learns immediately).
            let heardIsEverydayWord = removed.count == 1 && Vocabulary.isEveryday(wrong)
            let unusual = !heardIsEverydayWord && (
                inserted.contains { Vocabulary.isTerm($0) }
                    || (inserted.count == 1 && wrong.lowercased() == right.lowercased() && right != right.lowercased())
            )
            results.append(LearnedCorrection(wrong: wrong, right: right, isUnusualTerm: unusual))
        }
        return results
    }

    private static let antonymPairs: Set<String> = [
        "enable|disable", "enabled|disabled", "enabling|disabling",
        "allow|deny", "allowed|denied", "accept|reject", "accepted|rejected",
        "add|remove", "create|delete", "open|close", "start|stop", "show|hide",
        "true|false", "yes|no", "on|off", "in|out", "up|down", "push|pull",
        "include|exclude", "lock|unlock", "load|unload", "mount|unmount",
        "connect|disconnect", "install|uninstall", "check|uncheck", "read|unread",
        "valid|invalid", "visible|invisible", "active|inactive", "sync|async",
    ]

    private static func isMeaningReversal(_ a: String, _ b: String) -> Bool {
        let la = a.lowercased(), lb = b.lowercased()
        return antonymPairs.contains("\(la)|\(lb)") || antonymPairs.contains("\(lb)|\(la)")
    }

    /// True when `wrong` and `right` are orthographically or phonetically close enough to be an ASR
    /// mishearing rather than the user changing their mind ("five" → "six").
    static func isPlausibleCorrection(wrong: String, right: String) -> Bool {
        let normA = normalizedBytes(wrong)
        let normB = normalizedBytes(right)
        guard !normA.isEmpty, !normB.isEmpty else { return false }

        // Exact same letters with different spacing/casing/punctuation ("super base" -> "Supabase").
        if normA == normB { return true }

        let editSim = Vocabulary.similarity(normA, normB)
        if editSim >= 0.50 { return true }

        // Phonetic skeleton check ("clod code" -> "Claude Code", "broad" -> "prod", "Ania" -> "Anya").
        let soundA = joinedSoundKey(wrong)
        let soundB = joinedSoundKey(right)
        if !soundA.isEmpty && !soundB.isEmpty {
            let soundSim = Vocabulary.similarity(soundA, soundB)
            if soundSim >= 0.65 { return true }
        }
        return false
    }

    private static let tokenPattern = try! NSRegularExpression(pattern: #"[A-Za-z0-9]+(?:['’.+#-][A-Za-z0-9]+)*"#)

    private static func tokenize(_ text: String) -> [String] {
        // Keep apostrophes and intra-word hyphens/dots/pluses (e.g. "fal.ai", "C++", "don't").
        return tokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private static func normalizedBytes(_ text: String) -> [UInt8] {
        Array(text.lowercased().utf8.filter { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
    }

    private static func joinedSoundKey(_ text: String) -> [UInt8] {
        var joined: [UInt8] = []
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            for byte in Vocabulary.soundKey(String(word)) where joined.last != byte {
                joined.append(byte)
            }
        }
        return joined
    }

    private struct DiffHunk {
        let origStart: Int
        let origEnd: Int
        let removed: [String]
        let inserted: [String]
    }

    /// Computes aligned replacement hunks via bounded DP LCS on token arrays after trimming
    /// identical prefix and suffix spans so huge documents never allocate quadratic DP matrices.
    private static func replacementHunks(from a: [String], to b: [String]) -> [DiffHunk] {
        var commonPrefix = 0
        let minLen = min(a.count, b.count)
        while commonPrefix < minLen && a[commonPrefix] == b[commonPrefix] {
            commonPrefix += 1
        }
        var commonSuffix = 0
        while commonSuffix < (minLen - commonPrefix)
            && a[a.count - 1 - commonSuffix] == b[b.count - 1 - commonSuffix]
        {
            commonSuffix += 1
        }

        let aMid = Array(a[commonPrefix..<(a.count - commonSuffix)])
        let bMid = Array(b[commonPrefix..<(b.count - commonSuffix)])
        let m = aMid.count
        let n = bMid.count
        guard m > 0 || n > 0 else { return [] }
        // Guard against pathological large rewrites: a real spelling fix never rewrites >200 tokens.
        guard m <= 200, n <= 200 else { return [] }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if aMid[i] == bMid[j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var hunks: [DiffHunk] = []
        var i = 0
        var j = 0
        while i < m || j < n {
            if i < m && j < n && aMid[i] == bMid[j] {
                i += 1
                j += 1
            } else {
                let startI = i
                var rem: [String] = []
                var ins: [String] = []
                while i < m || j < n {
                    if i < m && j < n && aMid[i] == bMid[j] { break }
                    if i < m && (j == n || dp[i + 1][j] >= dp[i][j + 1]) {
                        rem.append(aMid[i])
                        i += 1
                    } else if j < n {
                        ins.append(bMid[j])
                        j += 1
                    }
                }
                if !rem.isEmpty || !ins.isEmpty {
                    hunks.append(
                        DiffHunk(
                            origStart: commonPrefix + startI,
                            origEnd: commonPrefix + i,
                            removed: rem,
                            inserted: ins))
                }
            }
        }
        return hunks
    }
}

/// Persists candidate edit counts (`learned.json`) so everyday-word corrections require 2 sightings
/// before becoming permanent replacements, while unusual names/terms learn on the first edit.
struct LearnedStore: Codable {
    /// Keyed by "<wrong.lowercased()>→<right>" -> number of times seen.
    var sightings: [String: Int] = [:]

    static let fileURL = Paths.support.appendingPathComponent("learned.json")

    static func load(from url: URL = fileURL) -> LearnedStore {
        guard let data = try? Data(contentsOf: url),
            let decoded = try? JSONDecoder().decode(LearnedStore.self, from: data)
        else { return LearnedStore() }
        return decoded
    }

    func save(to url: URL = fileURL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard var data = try? encoder.encode(self) else { return }
        data.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Records a correction and returns true if it should now be promoted to config.
    mutating func record(_ correction: LearnedCorrection) -> Bool {
        let key = "\(correction.wrong.lowercased())→\(correction.right)"
        let count = (sightings[key] ?? 0) + 1
        sightings[key] = count
        if correction.isUnusualTerm { return count >= 1 }
        return count >= 2
    }
}

/// Briefly observes the focused AX text element after a paste and reports any user corrections.
/// All AX reads and diffing run on a dedicated background serial queue so the main run loop and
/// global hotkey event tap are never stalled by slow editors.
final class EditObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "yap.edit-observer", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var generation: Int = 0
    private var element: AXUIElement?
    private var targetPID: pid_t = 0
    private var bundleID: String?
    private var pastedText = ""
    private var prefix = ""
    private var suffix = ""
    private var lastObservedSpan = ""
    private var lastChangeAt = Date.distantPast
    private var startedAt = Date.distantPast
    private var onLearned: (([LearnedCorrection]) -> Void)?

    /// Maximum window to watch for a correction after pasting.
    private static let maxWindow: TimeInterval = 30
    /// Once the user pauses editing for this long, finalize and extract corrections.
    private static let settleDelay: TimeInterval = 2.0

    func cancel() {
        queue.async { [weak self] in
            self?.cancelOnQueue()
        }
    }

    private func cancelOnQueue() {
        generation += 1
        timer?.cancel()
        timer = nil
        element = nil
        targetPID = 0
        bundleID = nil
        onLearned = nil
    }

    /// Starts observing the currently focused text element right after Yap pasted `pastedText`.
    /// Waits 0.35s (with a 0.85s retry for async Electron/web editors) before capturing the initial field state.
    func beginWatching(pastedText: String, onLearned: @escaping ([LearnedCorrection]) -> Void) {
        let cleaned = EditDiff.normalizeForMatching(pastedText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, AXIsProcessTrusted() else {
            cancel()
            return
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
            let bundleID = frontApp.bundleIdentifier,
            bundleID != Bundle.main.bundleIdentifier
        else {
            cancel()
            return
        }
        let pid = frontApp.processIdentifier
        let isElectronApp = Self.isElectron(frontApp)

        queue.async { [weak self] in
            guard let self else { return }
            self.cancelOnQueue()
            let gen = self.generation
            self.pastedText = cleaned
            self.targetPID = pid
            self.bundleID = bundleID
            self.onLearned = onLearned
            self.startedAt = Date()

            self.queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.generation == gen else { return }
                if !self.captureBaselineOnQueue(isElectronApp: isElectronApp) {
                    self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.generation == gen else { return }
                        if !self.captureBaselineOnQueue(isElectronApp: isElectronApp) {
                            self.cancelOnQueue()
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private func captureBaselineOnQueue(isElectronApp: Bool) -> Bool {
        guard let bundleID,
            let frontApp = NSWorkspace.shared.frontmostApplication,
            frontApp.processIdentifier == targetPID,
            frontApp.bundleIdentifier == bundleID,
            let focused = focusedTextElement(pid: targetPID, isElectronApp: isElectronApp),
            let rawValue = stringValue(of: focused)
        else { return false }

        let initialValue = EditDiff.normalizeForMatching(rawValue)
        var target = pastedText
        var pastedRange = initialValue.range(of: target, options: .backwards)
        // Rich editors (Slack, Linear, Notion, T3 Code) often render inline `backticks` as styled code spans.
        if pastedRange == nil && target.contains("`") {
            let unbackticked = target.replacingOccurrences(of: "`", with: "")
            if let r = initialValue.range(of: unbackticked, options: .backwards) {
                target = unbackticked
                pastedRange = r
            }
        }
        guard let pastedRange else { return false }

        pastedText = target
        element = focused
        prefix = String(initialValue[..<pastedRange.lowerBound])
        suffix = String(initialValue[pastedRange.upperBound...])
        lastObservedSpan = target
        lastChangeAt = Date()

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 0.4, repeating: 0.4, leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            self?.pollOnQueue()
        }
        source.resume()
        self.timer = source
        return true
    }

    private func pollOnQueue() {
        guard let element, let bundleID else {
            cancelOnQueue()
            return
        }
        let now = Date()
        let front = NSWorkspace.shared.frontmostApplication
        let sameApp = front?.processIdentifier == targetPID && front?.bundleIdentifier == bundleID
        guard sameApp, let value = stringValue(of: element) else {
            finalizeAndStopOnQueue()
            return
        }

        guard let currentSpan = EditDiff.extractEditedSpan(
            pasted: pastedText, prefix: prefix, suffix: suffix, from: value)
        else {
            // Field was cleared (e.g., message sent) or anchors vanished — commit whatever edit we last saw.
            finalizeAndStopOnQueue()
            return
        }

        if currentSpan != lastObservedSpan {
            lastObservedSpan = currentSpan
            lastChangeAt = now
        } else if lastObservedSpan != pastedText, now.timeIntervalSince(lastChangeAt) >= Self.settleDelay {
            finalizeAndStopOnQueue()
            return
        }

        if now.timeIntervalSince(startedAt) >= Self.maxWindow {
            finalizeAndStopOnQueue()
        }
    }

    private func finalizeAndStopOnQueue() {
        let finalSpan = lastObservedSpan
        let original = pastedText
        let callback = onLearned
        cancelOnQueue()

        guard finalSpan != original else { return }
        let corrections = EditDiff.extractCorrections(original: original, edited: finalSpan)
        if !corrections.isEmpty, let callback {
            DispatchQueue.main.async {
                callback(corrections)
            }
        }
    }

    private static func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let bundle = app.bundleURL else { return false }
        return FileManager.default.fileExists(
            atPath: bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }

    private func focusedTextElement(pid: pid_t, isElectronApp: Bool) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.2)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        {
            return (value as! AXUIElement)
        }
        // Fallback: query the frontmost app directly (works reliably in Electron/Chromium apps).
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2)
        if isElectronApp {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        var appFocused: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &appFocused) == .success,
            let appFocused, CFGetTypeID(appFocused) == AXUIElementGetTypeID()
        {
            return (appFocused as! AXUIElement)
        }
        return nil
    }

    private func stringValue(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        // 1) Standard native text fields / text areas (`kAXValueAttribute`).
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
            let str = value as? String, !str.isEmpty
        {
            return str
        }
        // 2) Chromium / Electron `contenteditable` editors (T3 Code, Slack, Linear, Notion, Chrome).
        var markerRange: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            element, "AXTextMarkerRangeForUIElement" as CFString, element, &markerRange) == .success,
            let markerRange
        {
            var text: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, "AXStringForTextMarkerRange" as CFString, markerRange, &text) == .success,
                let str = text as? String, !str.isEmpty
            {
                return str
            }
        }
        // 3) Rich-text editors exposing paragraphs as child `AXStaticText` nodes (bounded shallow walk).
        return collectChildText(of: element, maxNodes: 64)
    }

    private func collectChildText(of root: AXUIElement, maxNodes: Int) -> String? {
        var queue = [root]
        var index = 0
        var pieces: [String] = []
        while index < queue.count, index < maxNodes {
            let cur = queue[index]
            index += 1
            if index > 1 {
                var roleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(cur, kAXRoleAttribute as CFString, &roleRef)
                if (roleRef as? String) == kAXStaticTextRole {
                    var valRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(cur, kAXValueAttribute as CFString, &valRef) == .success,
                        let s = valRef as? String, !s.isEmpty
                    {
                        pieces.append(s)
                    }
                    continue
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(cur, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                let kids = childrenRef as? [AXUIElement]
            {
                queue.append(contentsOf: kids)
            }
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }
}
