import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

// MARK: - Stable-Prefix Consensus Algorithm

/// Append-only stable-prefix consensus extractor for incremental ASR passes.
///
/// Requires each word to remain stable across **2 consecutive passes** while maintaining an
/// active-speech `stabilityLag` (default 1 word so only the single in-progress word is held back
/// for zero jitter/flicker). When the speaker pauses (`trailingSilenceSeconds >= pauseFlushSilenceSeconds`)
/// and 2 consecutive passes agree on the exact trailing words, the effective lag drops to `0` so
/// the final 1–2 words flush immediately without waiting for key-up or a second sentence.
struct StablePrefixConsensus: Sendable {
    /// Minimum trailing silence (seconds) before dropping effective lag to `0` to flush the tail.
    static let defaultPauseFlushSilenceSeconds: Double = 0.45

    let stabilityLag: Int
    let pauseFlushSilenceSeconds: Double
    private(set) var emittedWords: [String] = []
    private(set) var didPauseFlush = false
    private var previousWords: [String] = []
    private var previousNormalized: [String] = []

    init(
        stabilityLag: Int = 1,
        pauseFlushSilenceSeconds: Double = defaultPauseFlushSilenceSeconds
    ) {
        self.stabilityLag = max(0, stabilityLag)
        self.pauseFlushSilenceSeconds = max(0, pauseFlushSilenceSeconds)
    }

    /// Feeds the latest full partial hypothesis string from incremental ASR along with the current
    /// trailing silence duration (seconds) and returns ONLY the newly confirmed words to append
    /// right now. Never mutates or re-emits previously confirmed words.
    mutating func ingest(hypothesis: String, trailingSilenceSeconds: Double = 0) -> [String] {
        let words = Self.tokenize(hypothesis)
        let norm = words.map(Self.normalizeToken)

        defer {
            previousWords = words
            previousNormalized = norm
        }

        // Need at least 2 consecutive passes to confirm anything.
        guard !previousNormalized.isEmpty, !words.isEmpty else {
            didPauseFlush = false
            return []
        }

        let emittedCount = emittedWords.count

        // 1. Standard longest common normalized prefix between previous and current passes.
        let commonPrefix = Self.longestCommonPrefixCount(previousNormalized, norm)

        let stableEnd: Int
        if commonPrefix >= emittedCount {
            stableEnd = commonPrefix
        } else {
            // 2. Resilient tail-anchor check: if an early already-emitted word was tweaked by ASR
            //    (e.g., "to" -> "two" at index 1 while we already emitted 6 words), verify that the
            //    trailing 2 emitted words still anchor at `emittedCount` in both passes before
            //    advancing — never duplicating earlier words!
            let anchorLen = min(2, emittedCount)
            guard anchorLen > 0,
                  previousNormalized.count >= emittedCount,
                  norm.count >= emittedCount
            else {
                didPauseFlush = false
                return []
            }

            let emittedNormTail = emittedWords[(emittedCount - anchorLen)..<emittedCount].map(Self.normalizeToken)
            let prevTail = Array(previousNormalized[(emittedCount - anchorLen)..<emittedCount])
            let currTail = Array(norm[(emittedCount - anchorLen)..<emittedCount])
            guard prevTail == emittedNormTail, currTail == emittedNormTail else {
                didPauseFlush = false
                return []
            }

            var end = emittedCount
            let limit = min(previousNormalized.count, norm.count)
            while end < limit, previousNormalized[end] == norm[end] {
                end += 1
            }
            stableEnd = end
        }

        // Actively speaking mid-sentence -> keep full `stabilityLag` (zero jitter/flicker).
        // Paused (`trailingSilenceSeconds >= pauseFlushSilenceSeconds`) AND 2 consecutive ASR
        // passes produced the exact same trailing words -> drop effective lag to 0 and flush!
        let isSilentPause = trailingSilenceSeconds >= pauseFlushSilenceSeconds
        let trailingWordsStable = (previousNormalized.count == norm.count) && (stableEnd == words.count)
        let effectiveLag = (isSilentPause && trailingWordsStable) ? 0 : stabilityLag

        if !isSilentPause {
            didPauseFlush = false
        }

        guard words.count > effectiveLag else {
            return []
        }

        let maxConfirmable = words.count - effectiveLag
        let confirmedEnd = min(stableEnd, maxConfirmable)
        guard confirmedEnd > emittedCount else { return [] }

        let newlyConfirmed = Array(words[emittedCount..<confirmedEnd])
        emittedWords.append(contentsOf: newlyConfirmed)
        if effectiveLag == 0 {
            didPauseFlush = true
        }
        return newlyConfirmed
    }

    mutating func reset() {
        emittedWords.removeAll(keepingCapacity: false)
        previousWords.removeAll(keepingCapacity: false)
        previousNormalized.removeAll(keepingCapacity: false)
        didPauseFlush = false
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

// MARK: - Voice-Paced Adaptive Character Drip

/// Tracks the speaker's rolling speaking rate (chars/sec) and adapts keystroke drip speed so
/// live typing glides continuously at ~1.15× voice pace when backlog is small, accelerating
/// smoothly only if backlog builds — eliminating chunky burst-and-stall interval pasting.
struct VoicePacedCadence: Sendable {
    static let defaultSpeakingCharsPerSecond: Double = 18.0
    static let minSpeakingCharsPerSecond: Double = 12.0
    static let maxSpeakingCharsPerSecond: Double = 34.0
    static let minCruiseCharsPerSecond: Double = 16.0
    static let maxCruiseCharsPerSecond: Double = 32.0
    static let lowBacklogLimit = 10
    static let accelerateThreshold = 14
    static let maxCatchUpCharsPerSecond: Double = 65.0

    private(set) var speakingCharsPerSecond: Double = defaultSpeakingCharsPerSecond
    private var lastArrivalTime: TimeInterval?

    init(initialSpeakingCharsPerSecond: Double = defaultSpeakingCharsPerSecond) {
        self.speakingCharsPerSecond = Self.clamp(
            initialSpeakingCharsPerSecond,
            min: Self.minSpeakingCharsPerSecond,
            max: Self.maxSpeakingCharsPerSecond
        )
    }

    /// Updates the rolling speaking rate EMA from newly confirmed characters arriving at monotonic
    /// timestamp `now` (seconds). Long silence pauses (`> 2.5 s`) reset the anchor instead of
    /// pulling down the estimated speech rate.
    mutating func recordArrival(charCount: Int, now: TimeInterval) {
        guard charCount > 0 else { return }
        defer { lastArrivalTime = now }
        guard let prev = lastArrivalTime else { return }
        let dt = now - prev
        guard dt >= 0.08, dt <= 2.5 else { return }
        let sample = Self.clamp(
            Double(charCount) / dt,
            min: Self.minSpeakingCharsPerSecond,
            max: Self.maxSpeakingCharsPerSecond
        )
        speakingCharsPerSecond = speakingCharsPerSecond * 0.65 + sample * 0.35
    }

    /// Computes the smooth target emission rate (chars/sec) for `backlogChars` remaining in queue.
    func targetCharsPerSecond(backlogChars: Int) -> Double {
        let backlog = max(0, backlogChars)
        let cruiseRate = Self.clamp(
            speakingCharsPerSecond * 1.15,
            min: Self.minCruiseCharsPerSecond,
            max: Self.maxCruiseCharsPerSecond
        )
        if backlog <= Self.lowBacklogLimit {
            return cruiseRate
        }
        if backlog <= Self.accelerateThreshold {
            let t = Double(backlog - Self.lowBacklogLimit) / Double(Self.accelerateThreshold - Self.lowBacklogLimit)
            let rampTarget = max(cruiseRate, 35.0)
            return cruiseRate + (rampTarget - cruiseRate) * t
        }
        let catchUpStart = max(cruiseRate, 35.0)
        let t = min(1.0, Double(backlog - Self.accelerateThreshold) / 30.0)
        return catchUpStart + (Self.maxCatchUpCharsPerSecond - catchUpStart) * t
    }

    /// Per-character keystroke delay in nanoseconds.
    func charDelayNanoseconds(backlogChars: Int) -> UInt64 {
        let cps = targetCharsPerSecond(backlogChars: backlogChars)
        return UInt64((1_000_000_000.0 / cps).rounded())
    }

    /// Subtle inter-word breath after emitting a space (zero when catching up).
    func wordBreathNanoseconds(backlogChars: Int) -> UInt64 {
        backlogChars <= Self.lowBacklogLimit ? 10_000_000 : 0
    }

    mutating func reset() {
        speakingCharsPerSecond = Self.defaultSpeakingCharsPerSecond
        lastArrivalTime = nil
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, value))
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
    /// Maximum trailing characters we will backspace for routine punctuation / trailing-word cleanup.
    static let defaultMaxSafeBackspaces = 48
    /// Extended backspace cap when reconciling an active-sentence spoken self-correction
    /// (e.g. `"10 minutes? No, 20 minutes."` → `"20 minutes?"`).
    static let maxSelfCorrectionBackspaces = 120

    private static let selfCorrectionSingleCues: Set<String> = [
        "no", "actually", "wait", "sorry", "instead", "not", "nevermind",
    ]
    private static let selfCorrectionPhraseCues: [(String, String)] = [
        ("i", "mean"), ("scratch", "that"), ("never", "mind"), ("make", "that"), ("make", "it"),
    ]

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

        // 1b. Active-sentence spoken self-correction rewrite (up to ~120 chars back within the
        //     current paragraph): e.g. `"Can you wake me up in 10 minutes? No, 20 minutes. "` →
        //     `"Can you wake me up in 20 minutes?"`.
        if exactBackspaces <= maxSelfCorrectionBackspaces {
            let retracted = String(aChars[common...])
            let replacement = String(fChars[common...])
            if isActiveSentenceSelfCorrection(retracted: retracted, replacement: replacement) {
                return KeyUpPatch(
                    backspaceCount: exactBackspaces,
                    textToInsert: replacement,
                    preservedEarlyParagraph: false
                )
            }
        }

        // 1c. Case-insensitive prefix match for self-corrections when an earlier capitalization
        //     change prevented an exact prefix match from index 0.
        var ciCommon = 0
        while ciCommon < minLen, String(aChars[ciCommon]).lowercased() == String(fChars[ciCommon]).lowercased() {
            ciCommon += 1
        }
        let ciBackspaces = aChars.count - ciCommon
        if ciCommon > common, ciBackspaces <= maxSelfCorrectionBackspaces {
            let retracted = String(aChars[ciCommon...])
            let replacement = String(fChars[ciCommon...])
            if isActiveSentenceSelfCorrection(retracted: retracted, replacement: replacement) {
                return KeyUpPatch(
                    backspaceCount: ciBackspaces,
                    textToInsert: replacement,
                    preservedEarlyParagraph: ciCommon > 0
                )
            }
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

    private static func isActiveSentenceSelfCorrection(retracted: String, replacement: String) -> Bool {
        guard !retracted.contains("\n"),
              replacement.count < retracted.count
        else { return false }

        let tokens = StablePrefixConsensus.tokenize(retracted).map(StablePrefixConsensus.normalizeToken)
        guard !tokens.isEmpty else { return false }
        if tokens.contains(where: { selfCorrectionSingleCues.contains($0) }) {
            return true
        }
        if tokens.count >= 2 {
            for i in 0..<(tokens.count - 1) {
                if selfCorrectionPhraseCues.contains(where: { $0.0 == tokens[i] && $0.1 == tokens[i + 1] }) {
                    return true
                }
            }
        }
        return false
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
/// 1. Polls incremental ASR every ~160 ms and confirms words via `StablePrefixConsensus` (2-pass
///    agreement + 1-word active-speech lag, dropping to 0-word lag on a >= 0.45 s pause to flush
///    the sentence tail immediately).
/// 2. Streams confirmed words into the focused input via `CGEventKeyboardSetUnicodeString` with an
///    adaptive `VoicePacedCadence` matching the speaker's natural voice pace (zero clipboard touch!).
/// 3. When the optional word-only shimmer is opted in (`Config.typingShimmerAnimation == true`),
///    measures each landed word's exact screen `CGRect` via `TypingCaretLocator` and sweeps Style A
///    Liquid Ink Shimmer across the word (NEVER draws a fake caret — always uses the native caret).
/// 4. Enforces strict focus-lock safety (pauses immediately if the frontmost app changes).
/// 5. Finalizes cleanly on key-up via `KeyUpSuffixDiff` minimal suffix patch (including active-
///    sentence spoken self-corrections).
final class LiveDictationTyper: @unchecked Sendable {
    struct SessionSummary: Sendable {
        let wasActive: Bool
        let focusLost: Bool
        let alreadyTypedText: String
        let targetPID: pid_t?
    }

    /// Incremental ASR poll cadence (~160 ms so confirmed words arrive continuously without bursts).
    static let pollIntervalNs: UInt64 = 160_000_000
    /// Initial speech accumulation wait before the first incremental pass (~220 ms).
    static let initialPollDelayNs: UInt64 = 220_000_000

    private let locator = TypingCaretLocator()
    private var _overlay: TypingShimmerOverlay?

    private var sessionID: UInt64 = 0
    private var isActive = false
    private var focusLost = false
    private var targetPID: pid_t?
    private var targetBundleID: String?
    private var targetElement: AXUIElement?
    private var shimmerEnabled = false
    private var locatorSessionActive = false
    private var hasLeadingContextWhitespace = true

    private var consensus = StablePrefixConsensus(
        stabilityLag: 1,
        pauseFlushSilenceSeconds: StablePrefixConsensus.defaultPauseFlushSilenceSeconds
    )
    private var cadence = VoicePacedCadence()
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

    private func withOverlayIfCreated(_ body: @escaping @MainActor (TypingShimmerOverlay) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let existing = self._overlay else { return }
                body(existing)
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    guard let existing = self._overlay else { return }
                    body(existing)
                }
            }
        }
    }

    /// Starts a live typing session on `keyDown` if a text target is focused and Accessibility is trusted.
    ///
    /// - Parameters:
    ///   - targetSnapshot: Captured focus snapshot at `keyDown`.
    ///   - focus: Resolved `Inserter.Focus` (refuses to start if `.none`).
    ///   - shimmer: Whether optional word-only Liquid Ink Shimmer is enabled (defaults to `false`).
    ///   - trailingSilenceProvider: Returns current trailing audio silence in seconds for pause tail-flush.
    ///   - fetchPartialHypothesis: Async closure returning the latest cumulative partial transcript
    ///     (or `nil` if not enough audio yet / unchanged).
    func startSession(
        targetSnapshot: Inserter.FocusSnapshot?,
        focus: Inserter.Focus,
        shimmer: Bool,
        trailingSilenceProvider: (@Sendable () -> Double)? = nil,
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
        locatorSessionActive = shimmer
        hasLeadingContextWhitespace = true
        consensus.reset()
        cadence.reset()
        alreadyTypedText = ""
        pendingWordQueue.removeAll(keepingCapacity: true)

        // Only start the 3-tier bounds locator / SCStream when the optional word-only shimmer is
        // explicitly enabled — zero overlay and zero capture overhead in default live typing mode.
        if shimmer {
            let locatorRef = locator
            let pid = snapshot.pid
            let bundleID = snapshot.bundleID
            let focusedEl = snapshot.element
            Task.detached(priority: .userInitiated) {
                locatorRef.beginSession(pid: pid, bundleID: bundleID, focusedElement: focusedEl)
            }
        }

        // Start incremental ~160 ms ASR poll loop with silence-aware tail flush.
        pollTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.initialPollDelayNs)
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
                    let trailingSilence = trailingSilenceProvider?() ?? 0
                    let newWords = self.consensus.ingest(
                        hypothesis: hypothesis,
                        trailingSilenceSeconds: trailingSilence
                    )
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
    /// without touching the clipboard, optionally firing one closing word shimmer if enabled,
    /// then tearing down any active locator session.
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
            await applyFinalPatch(patch, shimmer: shimmer && shimmerEnabled)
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

    // MARK: - Word Queue & Voice-Paced Adaptive Cadence

    @MainActor
    private func enqueueWords(_ words: [String], session: UInt64) {
        let addedChars = words.reduce(0) { $0 + $1.count + 1 }
        cadence.recordArrival(charCount: addedChars, now: ProcessInfo.processInfo.systemUptime)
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

        // 1. Capture pre-word bounds anchor only when optional word shimmer is enabled.
        if shouldShimmer {
            await Task.detached(priority: .userInitiated) {
                locatorRef.prepareWordAnchor()
            }.value
        }

        guard sessionID == session, isActive, !focusLost, verifyFocusLocked() else {
            if !verifyFocusLocked() { handleFocusLost() }
            return
        }

        // 2. Drip word characters smoothly at adaptive voice-following cadence, dynamically
        //    recomputing per-character delay as the queue drains so typing never bursts & stalls.
        let wordChars = Array(word)
        for (idx, ch) in wordChars.enumerated() {
            guard !Task.isCancelled, sessionID == session, isActive, !focusLost else { return }
            if !verifyFocusLocked() {
                handleFocusLost()
                return
            }
            SyntheticUnicodeTyper.postCharacter(ch)
            alreadyTypedText.append(ch)

            let remainingInWord = (wordChars.count - idx - 1) + (addTrailingSpace ? 1 : 0)
            let queuedChars = pendingWordQueue.reduce(0) { $0 + $1.count + 1 }
            let charDelay = cadence.charDelayNanoseconds(backlogChars: remainingInWord + queuedChars)
            try? await Task.sleep(nanoseconds: charDelay)
        }

        // 3. Optional word-only shimmer (never draws a synthetic caret).
        if shouldShimmer {
            let charCount = word.count
            let measurement = await Task.detached(priority: .userInitiated) {
                await locatorRef.resolveWordBounds(expectedCharCount: charCount)
            }.value

            if sessionID == session, isActive, !focusLost,
               !measurement.scrolled, let wordRect = measurement.wordRectAppKit
            {
                getOverlay().emitWordShimmer(rectAppKit: wordRect)
            }
        }

        // 4. Emit trailing space cleanly.
        if addTrailingSpace {
            guard !Task.isCancelled, sessionID == session, isActive, !focusLost, verifyFocusLocked() else {
                if !verifyFocusLocked() { handleFocusLost() }
                return
            }
            SyntheticUnicodeTyper.postCharacter(" ")
            alreadyTypedText.append(" ")
            let queuedChars = pendingWordQueue.reduce(0) { $0 + $1.count + 1 }
            let breath = cadence.wordBreathNanoseconds(backlogChars: queuedChars)
            if breath > 0 {
                try? await Task.sleep(nanoseconds: breath)
            }
        }
    }

    @MainActor
    private func applyFinalPatch(_ patch: KeyUpPatch, shimmer: Bool) async {
        guard verifyFocusLocked() else { return }

        // 1. Minimal trailing Backspaces (punctuation, last-word cleanup, or spoken self-correction).
        if patch.backspaceCount > 0 {
            let bsDelay: UInt64 = patch.backspaceCount > 20 ? 3_500_000 : 6_000_000
            for _ in 0..<patch.backspaceCount {
                guard verifyFocusLocked() else { return }
                SyntheticUnicodeTyper.postBackspace()
                if !alreadyTypedText.isEmpty {
                    alreadyTypedText.removeLast()
                }
                try? await Task.sleep(nanoseconds: bsDelay)
            }
            // Brief settle before typing replacement suffix.
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        guard !patch.textToInsert.isEmpty, verifyFocusLocked() else { return }

        // 2. Type trailing suffix cleanly and fire one closing word shimmer if opted in.
        let locatorRef = locator
        let trimmedForShimmer = patch.textToInsert.trimmingCharacters(in: .whitespacesAndNewlines)

        if shimmer && !trimmedForShimmer.isEmpty {
            await Task.detached(priority: .userInitiated) {
                locatorRef.prepareWordAnchor()
            }.value
        }

        // Brisk finish cadence (~10 ms/char) so key-up feels instant and effortless.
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
        withOverlayIfCreated { $0.endSession() }
        if locatorSessionActive {
            locatorSessionActive = false
            locator.endSession()
        }
        Log.info("live typing: paused safely (focus changed away from pid \(targetPID ?? 0))")
    }

    private func finishVisualsAndLocator(immediately: Bool) {
        if immediately {
            withOverlayIfCreated { $0.hideImmediately() }
        } else {
            withOverlayIfCreated { $0.endSession() }
        }
        if locatorSessionActive {
            locatorSessionActive = false
            locator.endSession()
        }
    }

    private func resetState() {
        isActive = false
        focusLost = false
        targetPID = nil
        targetBundleID = nil
        targetElement = nil
        shimmerEnabled = false
        locatorSessionActive = false
        alreadyTypedText = ""
        pendingWordQueue.removeAll(keepingCapacity: false)
        consensus.reset()
        cadence.reset()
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
