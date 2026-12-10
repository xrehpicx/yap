import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

// MARK: - Stable-Prefix Consensus Algorithm

/// Append-only stable-prefix consensus extractor for incremental ASR passes.
///
/// Requires each word to remain stable across **2 consecutive passes** while maintaining a
/// trailing `stabilityLag` (default 2 words) so words still being articulated or subject to
/// homophone revision are held back — guaranteeing zero flicker and zero duplicate emission.
struct StablePrefixConsensus: Sendable {
    let stabilityLag: Int
    private(set) var emittedWords: [String] = []
    private var previousWords: [String] = []
    private var previousNormalized: [String] = []

    init(stabilityLag: Int = 2) {
        self.stabilityLag = max(0, stabilityLag)
    }

    /// Feeds the latest full partial hypothesis string from incremental ASR and returns ONLY the
    /// newly confirmed words to append right now. Never mutates or re-emits previously confirmed words.
    mutating func ingest(hypothesis: String) -> [String] {
        let words = Self.tokenize(hypothesis)
        let norm = words.map(Self.normalizeToken)

        defer {
            previousWords = words
            previousNormalized = norm
        }

        // Need at least 2 passes and enough words beyond the stability lag to confirm anything.
        guard !previousNormalized.isEmpty, words.count > stabilityLag else {
            return []
        }

        let maxConfirmable = words.count - stabilityLag
        let emittedCount = emittedWords.count
        guard maxConfirmable > emittedCount else {
            return []
        }

        // 1. Standard longest common normalized prefix between previous and current passes.
        let commonPrefix = Self.longestCommonPrefixCount(previousNormalized, norm)

        let confirmedEnd: Int
        if commonPrefix >= emittedCount {
            confirmedEnd = min(commonPrefix, maxConfirmable)
        } else {
            // 2. Resilient tail-anchor check: if an early already-emitted word was tweaked by ASR
            //    (e.g., "to" -> "two" at index 1 while we already emitted 6 words), verify that the
            //    trailing 2 emitted words still anchor at `emittedCount` in both passes before
            //    advancing — never duplicating earlier words!
            let anchorLen = min(2, emittedCount)
            guard anchorLen > 0,
                  previousNormalized.count >= emittedCount,
                  norm.count >= emittedCount
            else { return [] }

            let emittedNormTail = emittedWords[(emittedCount - anchorLen)..<emittedCount].map(Self.normalizeToken)
            let prevTail = Array(previousNormalized[(emittedCount - anchorLen)..<emittedCount])
            let currTail = Array(norm[(emittedCount - anchorLen)..<emittedCount])
            guard prevTail == emittedNormTail, currTail == emittedNormTail else {
                return []
            }

            var end = emittedCount
            let limit = min(previousNormalized.count, maxConfirmable)
            while end < limit, previousNormalized[end] == norm[end] {
                end += 1
            }
            confirmedEnd = end
        }

        guard confirmedEnd > emittedCount else { return [] }
        let newlyConfirmed = Array(words[emittedCount..<confirmedEnd])
        emittedWords.append(contentsOf: newlyConfirmed)
        return newlyConfirmed
    }

    mutating func reset() {
        emittedWords.removeAll(keepingCapacity: false)
        previousWords.removeAll(keepingCapacity: false)
        previousNormalized.removeAll(keepingCapacity: false)
    }

    static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func normalizeToken(_ token: String) -> String {
        let trimSet = CharacterSet(charactersIn: ".,!?;:\"'()[]{}—–-…“”‘’`")
        let stripped = token.trimmingCharacters(in: trimSet).lowercased()
        return stripped.isEmpty ? token.lowercased() : stripped
    }

    private static func longestCommonPrefixCount(_ a: [String], _ b: [String]) -> Int {
        let limit = min(a.count, b.count)
        var i = 0
        while i < limit, a[i] == b[i] {
            i += 1
        }
        return i
    }
}

// MARK: - Key-Up Minimal Suffix Diff

struct KeyUpPatch: Equatable, Sendable {
    /// Number of trailing characters of `alreadyTyped` to delete via Backspace (`kVK_Delete`).
    let backspaceCount: Int
    /// Exact suffix text to insert after backspacing.
    let textToInsert: String
    /// True when paragraph-preservation anchored on the tail instead of replacing an early edit.
    let preservedEarlyParagraph: Bool

    var isNoOp: Bool { backspaceCount == 0 && textToInsert.isEmpty }
}

/// Computes the minimal trailing edit required on key-up to reconcile `alreadyTyped` with the
/// complete formatted `finalText` — appending remaining words cleanly, fixing tiny trailing
/// punctuation/clause cleanups via minimal Backspace + retype, and NEVER deleting a whole paragraph.
enum KeyUpSuffixDiff {
    /// Maximum trailing characters we will ever backspace when reconciling a live-typed take.
    static let defaultMaxSafeBackspaces = 48

    static func compute(
        alreadyTyped: String,
        finalText: String,
        maxSafeBackspaces: Int = defaultMaxSafeBackspaces
    ) -> KeyUpPatch {
        if alreadyTyped == finalText {
            return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: false)
        }
        if alreadyTyped.isEmpty {
            return KeyUpPatch(backspaceCount: 0, textToInsert: finalText, preservedEarlyParagraph: false)
        }
        if finalText.isEmpty {
            return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: true)
        }

        let aChars = Array(alreadyTyped)
        let fChars = Array(finalText)

        // 1. Exact common character prefix from index 0.
        let minLen = min(aChars.count, fChars.count)
        var common = 0
        while common < minLen, aChars[common] == fChars[common] {
            common += 1
        }

        let exactBackspaces = aChars.count - common
        // Pure append!
        if exactBackspaces == 0 {
            return KeyUpPatch(
                backspaceCount: 0,
                textToInsert: String(fChars[common...]),
                preservedEarlyParagraph: false
            )
        }

        // Small trailing patch (e.g. punctuation, trailing space removal, or last-word repair).
        let effectiveCap: Int = aChars.count > 64
            ? min(maxSafeBackspaces, aChars.count / 2)
            : maxSafeBackspaces
        if exactBackspaces <= effectiveCap {
            return KeyUpPatch(
                backspaceCount: exactBackspaces,
                textToInsert: String(fChars[common...]),
                preservedEarlyParagraph: false
            )
        }

        // 2. Paragraph-preservation anchor: an early word/capitalization/comma changed in a long
        //    dictation (e.g. "hello world ... feature " -> "Hello world, ... feature tomorrow.").
        //    Align on the trailing words of `alreadyTyped` inside `finalText` so we NEVER delete
        //    the whole paragraph — only patch/append the tiny trailing suffix!
        if let anchored = computeAnchoredTailPatch(
            alreadyTyped: alreadyTyped,
            finalText: finalText,
            maxSafeBackspaces: effectiveCap
        ) {
            return anchored
        }

        // 3. Conservative fallback: if text was completely rewritten beyond the safe backspace cap,
        //    preserve the already-typed paragraph untouched rather than deleting it.
        return KeyUpPatch(backspaceCount: 0, textToInsert: "", preservedEarlyParagraph: true)
    }

    private struct WordSpan {
        let normalized: String
        let startIndex: String.Index
        let endIndex: String.Index
    }

    private static func wordSpans(in text: String) -> [WordSpan] {
        var spans: [WordSpan] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let raw = String(text[start..<idx])
            spans.append(WordSpan(
                normalized: StablePrefixConsensus.normalizeToken(raw),
                startIndex: start,
                endIndex: idx
            ))
        }
        return spans
    }

    private static func computeAnchoredTailPatch(
        alreadyTyped: String,
        finalText: String,
        maxSafeBackspaces: Int
    ) -> KeyUpPatch? {
        let aSpans = wordSpans(in: alreadyTyped)
        let fSpans = wordSpans(in: finalText)
        guard !aSpans.isEmpty, !fSpans.isEmpty else { return nil }

        // Try trimming 0, 1, or 2 trailing words from `alreadyTyped` (in case the very last word
        // got corrected/repaired) and matching an anchor of length 4 → 1 words against `finalText`.
        for trim in 0...min(2, aSpans.count - 1) {
            let anchorEndIdx = aSpans.count - trim
            let maxAnchorLen = min(4, anchorEndIdx)
            guard maxAnchorLen >= 1 else { continue }

            for anchorLen in stride(from: maxAnchorLen, through: 1, by: -1) {
                let aStart = anchorEndIdx - anchorLen
                let needle = aSpans[aStart..<anchorEndIdx].map(\.normalized)

                // Search backwards from end of `finalText` so we bind to the latest occurrence.
                guard fSpans.count >= anchorLen else { continue }
                for fStart in stride(from: fSpans.count - anchorLen, through: 0, by: -1) {
                    var matched = true
                    for k in 0..<anchorLen {
                        if fSpans[fStart + k].normalized != needle[k] {
                            matched = false
                            break
                        }
                    }
                    guard matched else { continue }

                    let aAnchorEnd = aSpans[anchorEndIdx - 1].endIndex
                    let fAnchorEnd = fSpans[fStart + anchorLen - 1].endIndex

                    let aTail = Array(alreadyTyped[aAnchorEnd...])
                    let fTail = Array(finalText[fAnchorEnd...])

                    // Exact common prefix on just the tiny post-anchor tail.
                    let m = min(aTail.count, fTail.count)
                    var c = 0
                    while c < m, aTail[c] == fTail[c] {
                        c += 1
                    }
                    let backspaces = aTail.count - c
                    guard backspaces <= maxSafeBackspaces else { continue }

                    return KeyUpPatch(
                        backspaceCount: backspaces,
                        textToInsert: String(fTail[c...]),
                        preservedEarlyParagraph: true
                    )
                }
            }
        }
        return nil
    }
}

// MARK: - Synthetic Unicode Keystroke Emitter (Zero Clipboard Touch)

/// Emits Unicode characters and Backspaces directly via `CGEventKeyboardSetUnicodeString`, tagged
/// with `HotkeyMonitor.syntheticEventTag` so Yap's hotkey monitor ignores its own keystrokes and
/// the user's clipboard is NEVER modified.
enum SyntheticUnicodeTyper {
    static func postCharacter(_ ch: Character) {
        let source = CGEventSource(stateID: .hidSystemState)
        if ch == "\n" || ch == "\r" {
            postVirtualKey(CGKeyCode(kVK_Return), source: source)
            return
        }
        if ch == "\t" {
            postVirtualKey(CGKeyCode(kVK_Tab), source: source)
            return
        }
        let utf16 = Array(String(ch).utf16)
        guard !utf16.isEmpty else { return }
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown) else {
                continue
            }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            event.post(tap: .cghidEventTap)
        }
    }

    static func postBackspace() {
        let source = CGEventSource(stateID: .hidSystemState)
        postVirtualKey(CGKeyCode(kVK_Delete), source: source)
    }

    private static func postVirtualKey(_ keyCode: CGKeyCode, source: CGEventSource?) {
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
                continue
            }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyMonitor.syntheticEventTag)
            event.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Live Dictation Typer Controller

/// Coordinates **"Type as you speak" (Stable-Prefix Live Dictation)** while the user holds the
/// dictation hotkey:
/// 1. Polls incremental ASR every ~300 ms and confirms words via `StablePrefixConsensus` (2-pass
///    agreement + 2-word stability lag).
/// 2. Streams confirmed words into the focused input via `CGEventKeyboardSetUnicodeString` with a
///    silky ~65–80 chars/sec fluid micro-cadence (zero clipboard modification!).
/// 3. Measures each landed word's exact screen `CGRect` via `TypingCaretLocator` (3-tier universal
///    tracker) and triggers Style A Liquid Ink Shimmer + warm glowing caret aura via
///    `TypingShimmerOverlay`.
/// 4. Enforces strict focus-lock safety (pauses immediately if the frontmost app changes).
/// 5. Finalizes cleanly on key-up via `KeyUpSuffixDiff` minimal suffix patch + one final shimmer.
final class LiveDictationTyper: @unchecked Sendable {
    struct SessionSummary: Sendable {
        let wasActive: Bool
        let focusLost: Bool
        let alreadyTypedText: String
        let targetPID: pid_t?
    }

    /// Incremental ASR poll cadence (~300 ms).
    static let pollIntervalNs: UInt64 = 300_000_000
    /// Base fluid micro-cadence per character (~72 chars/sec = 13.8 ms/char).
    static let baseCharDelayNs: UInt64 = 13_800_000
    /// Accelerated catch-up cadence when backlog > 24 chars so typing NEVER falls behind speech.
    static let catchUpCharDelayNs: UInt64 = 7_500_000
    /// Subtle inter-word breath after space (~18 ms) so each word's Liquid Ink Shimmer breathes.
    static let wordBreathDelayNs: UInt64 = 18_000_000

    private let locator = TypingCaretLocator()
    private var _overlay: TypingShimmerOverlay?

    private var sessionID: UInt64 = 0
    private var isActive = false
    private var focusLost = false
    private var targetPID: pid_t?
    private var targetBundleID: String?
    private var targetElement: AXUIElement?
    private var shimmerEnabled = true
    private var hasLeadingContextWhitespace = true

    private var consensus = StablePrefixConsensus(stabilityLag: 2)
    private var alreadyTypedText = ""
    private var pendingWordQueue: [String] = []
    private var pollTask: Task<Void, Never>?
    private var typingTask: Task<Void, Never>?
    private var inFlightWordTask: Task<Void, Never>?

    var isSessionActive: Bool { isActive }
    var didEmitText: Bool { !alreadyTypedText.isEmpty }
    var didLoseFocus: Bool { focusLost }

    @MainActor
    private func getOverlay() -> TypingShimmerOverlay {
        if let existing = _overlay { return existing }
        let created = TypingShimmerOverlay()
        _overlay = created
        return created
    }

    private func withOverlay(_ body: @escaping @MainActor (TypingShimmerOverlay) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                body(self.getOverlay())
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    body(self.getOverlay())
                }
            }
        }
    }

    /// Starts a live typing session on `keyDown` if a text target is focused and Accessibility is trusted.
    ///
    /// - Parameters:
    ///   - targetSnapshot: Captured focus snapshot at `keyDown`.
    ///   - focus: Resolved `Inserter.Focus` (refuses to start if `.none`).
    ///   - shimmer: Whether Style A Liquid Ink Shimmer + caret aura are enabled.
    ///   - fetchPartialHypothesis: Async closure returning the latest cumulative partial transcript
    ///     (or `nil` if not enough audio yet / unchanged).
    func startSession(
        targetSnapshot: Inserter.FocusSnapshot?,
        focus: Inserter.Focus,
        shimmer: Bool,
        fetchPartialHypothesis: @escaping @Sendable () async -> String?
    ) {
        cancel()

        guard AXIsProcessTrusted(), focus != .none, let snapshot = targetSnapshot else {
            return
        }

        sessionID &+= 1
        let activeSession = sessionID
        isActive = true
        focusLost = false
        targetPID = snapshot.pid
        targetBundleID = snapshot.bundleID
        targetElement = snapshot.element
        shimmerEnabled = shimmer
        hasLeadingContextWhitespace = true
        consensus.reset()
        alreadyTypedText = ""
        pendingWordQueue.removeAll(keepingCapacity: true)

        // Start 3-tier universal bounds tracker (warms AXManualAccessibility + AXEnhancedUserInterface
        // and proactively starts Tier 3 SCStream for known GPU terminals/canvas apps).
        let locatorRef = locator
        let pid = snapshot.pid
        let bundleID = snapshot.bundleID
        let focusedEl = snapshot.element
        Task.detached(priority: .userInitiated) { [weak self] in
            locatorRef.beginSession(pid: pid, bundleID: bundleID, focusedElement: focusedEl)
            if shimmer, let initialCaret = locatorRef.currentCaretRectAppKit() {
                await MainActor.run { [weak self] in
                    guard let self, self.sessionID == activeSession, self.isActive, !self.focusLost else { return }
                    self.getOverlay().updateCaret(rectAppKit: initialCaret)
                }
            }
        }

        // Start incremental ~300 ms ASR poll loop.
        pollTask = Task { @MainActor [weak self] in
            // Let initial speech accumulate (~320 ms) before the first incremental pass.
            try? await Task.sleep(nanoseconds: 320_000_000)
            while !Task.isCancelled {
                guard let self, self.sessionID == activeSession, self.isActive, !self.focusLost else { break }
                if !self.verifyFocusLocked() {
                    self.handleFocusLost()
                    break
                }

                if let hypothesis = await fetchPartialHypothesis(), !hypothesis.isEmpty {
                    guard self.sessionID == activeSession, self.isActive, !self.focusLost else { break }
                    if !self.verifyFocusLocked() {
                        self.handleFocusLost()
                        break
                    }
                    let newWords = self.consensus.ingest(hypothesis: hypothesis)
                    if !newWords.isEmpty {
                        self.enqueueWords(newWords, session: activeSession)
                    }
                }

                try? await Task.sleep(nanoseconds: Self.pollIntervalNs)
            }
        }
    }

    /// Immediately pauses live typing if the user switches to a different app mid-dictation so
    /// keystrokes NEVER spray into the wrong window.
    func handleAppSwitch(toPID newPID: pid_t) {
        guard isActive, let targetPID, newPID != targetPID else { return }
        handleFocusLost()
    }

    /// Synchronously halts the incremental ASR poll loop right at `keyUp` so the `Transcriber`
    /// actor is immediately free for final transcription.
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        pendingWordQueue.removeAll(keepingCapacity: false)
    }

    /// Stops incremental polling on `keyUp` and awaits completion of any single word currently
    /// mid-type so `alreadyTypedText` is exact before key-up finalization runs.
    func stopPollingAndDrain() async -> SessionSummary {
        stopPolling()
        if let activeTyping = typingTask {
            await activeTyping.value
        }
        return SessionSummary(
            wasActive: isActive,
            focusLost: focusLost,
            alreadyTypedText: alreadyTypedText,
            targetPID: targetPID
        )
    }

    /// Reconciles `alreadyTypedText` with `finalPasteText` on key-up using `KeyUpSuffixDiff`
    /// without touching the clipboard, firing one final Style A Liquid Ink Shimmer pulse, then
    /// smoothly fading the caret aura (180 ms) and tearing down Tier 3 `SCStream`.
    ///
    /// Returns `true` if text was cleanly finalized live into the focused field, or `false` if
    /// focus was lost / live session wasn't active (caller should fall back to normal `Inserter`).
    @MainActor
    func finalizeOnKeyUp(finalPasteText: String, shimmer: Bool) async -> Bool {
        let summary = await stopPollingAndDrain()
        guard summary.wasActive, !summary.focusLost, verifyFocusLocked() else {
            finishVisualsAndLocator(immediately: false)
            resetState()
            return false
        }

        let patch = KeyUpSuffixDiff.compute(
            alreadyTyped: summary.alreadyTypedText,
            finalText: finalPasteText
        )

        if !patch.isNoOp {
            await applyFinalPatch(patch, shimmer: shimmer)
        }

        finishVisualsAndLocator(immediately: false)
        resetState()
        return true
    }

    /// Cancels an active live typing session immediately (e.g. Escape key or pause).
    func cancel() {
        sessionID &+= 1
        pollTask?.cancel()
        pollTask = nil
        typingTask?.cancel()
        typingTask = nil
        inFlightWordTask?.cancel()
        inFlightWordTask = nil
        pendingWordQueue.removeAll(keepingCapacity: false)
        finishVisualsAndLocator(immediately: true)
        resetState()
    }

    // MARK: - Word Queue & Fluid Micro-Cadence

    private func enqueueWords(_ words: [String], session: UInt64) {
        pendingWordQueue.append(contentsOf: words)
        guard typingTask == nil else { return }

        typingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionID == session {
                    self.typingTask = nil
                }
            }

            while !Task.isCancelled {
                guard self.sessionID == session, self.isActive, !self.focusLost else { break }
                guard !self.pendingWordQueue.isEmpty else { break }

                let word = self.pendingWordQueue.removeFirst()
                await self.typeSingleWord(word, session: session, addTrailingSpace: true)
            }
        }
    }

    @MainActor
    private func typeSingleWord(_ word: String, session: UInt64, addTrailingSpace: Bool) async {
        guard !word.isEmpty else { return }
        guard verifyFocusLocked() else {
            handleFocusLost()
            return
        }

        let locatorRef = locator
        let shouldShimmer = shimmerEnabled

        // 1. Capture pre-word bounds anchor (Tier 1 location / Tier 2 marker / Tier 3 before-frame).
        if shouldShimmer {
            await Task.detached(priority: .userInitiated) {
                locatorRef.prepareWordAnchor()
            }.value
        }

        guard sessionID == session, isActive, !focusLost, verifyFocusLocked() else {
            if !verifyFocusLocked() { handleFocusLost() }
            return
        }

        // 2. Type word characters with fluid ~65–80 chars/sec micro-cadence.
        let backlogChars = pendingWordQueue.reduce(0) { $0 + $1.count + 1 }
        let charDelay = backlogChars > 24 ? Self.catchUpCharDelayNs : Self.baseCharDelayNs

        for ch in word {
            guard !Task.isCancelled, sessionID == session, isActive, !focusLost else { return }
            if !verifyFocusLocked() {
                handleFocusLost()
                return
            }
            SyntheticUnicodeTyper.postCharacter(ch)
            alreadyTypedText.append(ch)
            try? await Task.sleep(nanoseconds: charDelay)
        }

        // 3. Resolve exact word bounding rect and trigger Style A Liquid Ink Shimmer + caret aura!
        if shouldShimmer {
            let charCount = word.count
            let measurement = await Task.detached(priority: .userInitiated) {
                await locatorRef.resolveWordBounds(expectedCharCount: charCount)
            }.value

            if sessionID == session, isActive, !focusLost {
                if !measurement.scrolled, let wordRect = measurement.wordRectAppKit {
                    getOverlay().emitWordShimmer(rectAppKit: wordRect)
                }
                if let caretRect = measurement.caretRectAppKit {
                    getOverlay().updateCaret(rectAppKit: caretRect)
                }
            }
        }

        // 4. Emit trailing space cleanly after the word shimmer fires.
        if addTrailingSpace {
            guard !Task.isCancelled, sessionID == session, isActive, !focusLost, verifyFocusLocked() else {
                if !verifyFocusLocked() { handleFocusLost() }
                return
            }
            SyntheticUnicodeTyper.postCharacter(" ")
            alreadyTypedText.append(" ")
            if backlogChars <= 16 {
                try? await Task.sleep(nanoseconds: Self.wordBreathDelayNs)
            }
        }
    }

    @MainActor
    private func applyFinalPatch(_ patch: KeyUpPatch, shimmer: Bool) async {
        guard verifyFocusLocked() else { return }

        // 1. Minimal trailing Backspaces (if punctuation or last clause was cleaned up).
        if patch.backspaceCount > 0 {
            for _ in 0..<patch.backspaceCount {
                guard verifyFocusLocked() else { return }
                SyntheticUnicodeTyper.postBackspace()
                if !alreadyTypedText.isEmpty {
                    alreadyTypedText.removeLast()
                }
                try? await Task.sleep(nanoseconds: 6_000_000)
            }
            // Brief settle before typing replacement suffix.
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        guard !patch.textToInsert.isEmpty, verifyFocusLocked() else { return }

        // 2. Type trailing suffix cleanly and fire one closing Style A Liquid Ink Shimmer pulse!
        let locatorRef = locator
        let trimmedForShimmer = patch.textToInsert.trimmingCharacters(in: .whitespacesAndNewlines)

        if shimmer && !trimmedForShimmer.isEmpty {
            await Task.detached(priority: .userInitiated) {
                locatorRef.prepareWordAnchor()
            }.value
        }

        // Slightly brisker finish cadence (~10 ms/char) so key-up feels instant and effortless.
        let finishDelay: UInt64 = patch.textToInsert.count > 36 ? 6_000_000 : 10_000_000
        for ch in patch.textToInsert {
            guard verifyFocusLocked() else { return }
            SyntheticUnicodeTyper.postCharacter(ch)
            alreadyTypedText.append(ch)
            try? await Task.sleep(nanoseconds: finishDelay)
        }

        if shimmer && !trimmedForShimmer.isEmpty {
            let charCount = max(1, trimmedForShimmer.count)
            let measurement = await Task.detached(priority: .userInitiated) {
                await locatorRef.resolveWordBounds(expectedCharCount: charCount)
            }.value
            if !measurement.scrolled, let wordRect = measurement.wordRectAppKit {
                getOverlay().emitWordShimmer(rectAppKit: wordRect)
            }
            if let caretRect = measurement.caretRectAppKit {
                getOverlay().updateCaret(rectAppKit: caretRect)
            }
        }
    }

    // MARK: - Focus Lock & Cleanup

    private func verifyFocusLocked() -> Bool {
        guard let targetPID else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
    }

    private func handleFocusLost() {
        guard !focusLost else { return }
        focusLost = true
        pendingWordQueue.removeAll(keepingCapacity: false)
        pollTask?.cancel()
        pollTask = nil
        withOverlay { $0.endSession() }
        locator.endSession()
        Log.info("live typing: paused safely (focus changed away from pid \(targetPID ?? 0))")
    }

    private func finishVisualsAndLocator(immediately: Bool) {
        if immediately {
            withOverlay { $0.hideImmediately() }
        } else {
            withOverlay { $0.endSession() }
        }
        locator.endSession()
    }

    private func resetState() {
        isActive = false
        focusLost = false
        targetPID = nil
        targetBundleID = nil
        targetElement = nil
        alreadyTypedText = ""
        pendingWordQueue.removeAll(keepingCapacity: false)
        consensus.reset()
    }
}

/// Thread-safe watermark preventing redundant offline incremental ASR passes when no new speech
/// audio has accumulated since the previous poll tick.
actor LivePollWatermark {
    private var lastEndSeconds: Double = 0

    func shouldTranscribe(endSeconds: Double, minDelta: Double) -> Bool {
        guard endSeconds >= lastEndSeconds + minDelta else { return false }
        lastEndSeconds = endSeconds
        return true
    }
}
