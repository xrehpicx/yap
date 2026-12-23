import Foundation

// The text side of Yap's Live Activity (Dynamic Island and Lock Screen). The ActivityKit
// types live in the app and widget targets; what they show is decided here so that
// Privacy Lock redaction can be unit tested.

public enum YapLiveSessionMode: String, Codable, CaseIterable, Sendable {
    case ambient
    case meeting
    case voiceBridge
    /// An Action Button dictation running in the Dynamic Island, without Yap on screen.
    case dictating
    /// The few seconds after such a dictation, showing where the text went.
    case completed

    public var displayName: String {
        switch self {
        case .ambient: return "Ambient"
        case .meeting: return "Meeting"
        case .voiceBridge: return "Yap Keyboard"
        case .dictating: return "Dictating"
        case .completed: return "Done"
        }
    }

    /// One symbol per mode, no two alike: in the compact and minimal Dynamic Island it is
    /// all there is to say which session is running. A dictation is a microphone, so it
    /// cannot be taken for Ambient Listening's waveform.
    public var symbolName: String {
        switch self {
        case .ambient: return "waveform"
        case .meeting: return "person.2.wave.2"
        case .voiceBridge: return "keyboard"
        case .dictating: return "mic.fill"
        case .completed: return "checkmark"
        }
    }

    /// Ambient and Meeting sessions collect turns that can be bookmarked and summarized.
    public var capturesTurns: Bool {
        self == .ambient || self == .meeting
    }

    /// The Action Button dictation and its result, as opposed to a long-running session.
    public var isDictation: Bool {
        self == .dictating || self == .completed
    }

    /// A dictation and a meeting are recordings somebody asked for, and show their audio
    /// as a waveform. Ambient Listening runs all day and keeps to its latest line.
    public var showsWaveform: Bool {
        self == .dictating || self == .meeting
    }

    /// The microphone is being recorded for this session, as opposed to standing by for
    /// the keyboard or showing a result.
    public var capturesAudio: Bool {
        self == .dictating || self == .meeting || self == .ambient
    }

    /// The Pause button: a dictation and a meeting have one.
    public var canBePaused: Bool {
        self == .dictating || self == .meeting
    }

    /// Ambient Listening can be turned into a meeting recording from its Live Activity.
    /// A meeting already is one, and nothing else is a conversation.
    public var offersMeetingStart: Bool {
        self == .ambient
    }
}

/// How long each part of a Dynamic Island dictation lasts.
///
/// The dictation is press to start, press again (or Done) to stop. Nothing ends it after a
/// short pause any more: thinking for two seconds used to cut people off mid-sentence. What
/// is left is a safety net for a dictation that was forgotten.
public enum YapIslandDictationTiming {
    /// Quiet after real speech that ends the dictation by itself. A safety net, not the way
    /// to stop.
    public static let autoStopSilence: TimeInterval = 7
    /// The last seconds of that quiet are counted down in the Live Activity, so nobody is
    /// surprised. Speaking again cancels it.
    public static let countdownWindow: TimeInterval = 3
    /// Nobody spoke at all: give up instead of holding the microphone.
    public static let giveUpIfSilent: TimeInterval = 18
    /// How long the result stays in the Dynamic Island.
    public static let completedDisplay: TimeInterval = 3.5
    /// A dictation left paused for this long is finished with what it has, so that a
    /// forgotten one does not hold the microphone.
    public static let pauseLimit: TimeInterval = 5 * 60
    /// How much longer the ended activity stays on the Lock Screen after that.
    public static let lockScreenLinger: TimeInterval = 4
    /// The longest an App Intent waits for a dictation to be transcribed, cleaned up and
    /// delivered before it returns. iOS keeps Yap awake for as long as the intent runs.
    public static let finishSafetyCap: TimeInterval = 12
    /// How long an intent waits for the app to finish launching before it gives up.
    public static let launchWait: TimeInterval = 1.5

    /// The number to show in "Finishing in 3…", or `nil` when there is nothing to count
    /// down: nobody has spoken yet, somebody is speaking, or the end is further away.
    public static func countdown(
        heardSpeech: Bool,
        silence: TimeInterval,
        autoStopAfterSilence: TimeInterval? = autoStopSilence
    ) -> Int? {
        guard heardSpeech, let limit = autoStopAfterSilence else { return nil }
        let remaining = limit - silence
        guard remaining > 0, remaining <= countdownWindow else { return nil }
        return max(1, Int(remaining.rounded(.up)))
    }

    /// "Finishing in 3…"
    public static func countdownText(_ seconds: Int) -> String {
        "Finishing in \(max(1, seconds))…"
    }
}

/// Where a Dynamic Island dictation ended up. Carries no spoken words. It does say which
/// app the text went into, on which computer, and how many words it was, so under
/// Privacy Lock only `redactedForPrivacyLock()` of it is ever handed to ActivityKit.
public struct YapDictationCompletion: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case pastedOnMac
        /// Typed straight into the app on screen by Yap Keyboard.
        case insertedInKeyboard
        case copied
        /// A meeting recording was stopped and is in Yap.
        case meetingSaved
        case nothingHeard
        case failed
    }

    public var kind: Kind
    /// "Pasted into Notes on Raj's MacBook", "Copied to Clipboard · 14 words".
    public var title: String
    public var detail: String
    public var wordCount: Int
    /// The Mac the text was pasted on, and the app it went into there. Only for
    /// `.pastedOnMac`, and only what the Mac reported.
    public var macName: String?
    public var appName: String?
    /// The paired Mac that transcribed and cleaned up the dictation, when one did and not
    /// this iPhone. It need not be the Mac the text was pasted on. See `processed(by:)`.
    public var processedOn: String?

    public static let nothingHeardTitle = "Didn't Catch That"
    public static let insertedInKeyboardTitle = "Inserted in Keyboard"
    public static let meetingSavedTitle = "Meeting Saved"

    /// A dictation that produced text. `outcome` is the paired Mac's answer, `nil` when
    /// nothing was sent to a Mac.
    public init(outcome: YapMacPasteOutcome?, text: String) {
        let words = YapLiveActivityFormat.wordCount(text)
        let feedback = YapPasteFeedback(outcome: outcome)
        wordCount = words
        if feedback.didPasteOnMac {
            kind = .pastedOnMac
            if case let .pasted(app, mac)? = outcome {
                appName = app
                macName = mac
            }
            title = feedback.title
            detail = "Also copied to clipboard · \(YapLiveActivityFormat.wordCountLabel(words))"
        } else {
            kind = .copied
            title = "\(YapPasteFeedback.clipboardTitle) · \(YapLiveActivityFormat.wordCountLabel(words))"
            detail = "Saved to Yap history"
        }
    }

    private init(kind: Kind, title: String, detail: String) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.wordCount = 0
    }

    /// Yap Keyboard was on screen and put the text in at the cursor. It is on the clipboard
    /// and in history as well; nothing was sent to the Mac.
    public static func insertedInKeyboard(text: String) -> YapDictationCompletion {
        let words = YapLiveActivityFormat.wordCount(text)
        var completion = YapDictationCompletion(
            kind: .insertedInKeyboard,
            title: insertedInKeyboardTitle,
            detail: "Also copied to clipboard · \(YapLiveActivityFormat.wordCountLabel(words))"
        )
        completion.wordCount = words
        return completion
    }

    /// A meeting recording was stopped. `duration` is the time recorded, without pauses.
    public static func meetingSaved(turnCount: Int, duration: TimeInterval) -> YapDictationCompletion {
        let length = YapLiveActivityFormat.elapsed(Int(max(0, duration).rounded(.down)))
        return YapDictationCompletion(
            kind: .meetingSaved,
            title: meetingSavedTitle,
            detail: "Saved to Yap · \(YapLiveActivityFormat.turnCount(turnCount)) · \(length)"
        )
    }

    /// A meeting recording was stopped. Says "Meeting Saved" when there is something to
    /// have saved, and that nothing was recorded when the microphone never took anything
    /// in (the whole meeting was spent paused, or in a dictation that had the microphone).
    ///
    /// - Parameter duration: the time recorded, without pauses.
    public static func meetingEnded(turnCount: Int, duration: TimeInterval) -> YapDictationCompletion {
        guard turnCount > 0 || duration >= emptyMeetingDuration else {
            return YapDictationCompletion(
                kind: .nothingHeard,
                title: nothingRecordedTitle,
                detail: "The meeting had no audio to save"
            )
        }
        return meetingSaved(turnCount: turnCount, duration: duration)
    }

    public static let nothingRecordedTitle = "Nothing Recorded"
    /// Less than this recorded, and not a turn: there is no meeting to speak of.
    public static let emptyMeetingDuration: TimeInterval = 1

    public static let nothingHeard = YapDictationCompletion(
        kind: .nothingHeard,
        title: nothingHeardTitle,
        detail: "Yap didn't hear anything to copy"
    )

    // MARK: Paired Mac Compute

    /// The same result, saying which Mac did the work when one did.
    ///
    /// - Parameter processedBy: the label kept with the dictation (`YapProcessedBy`):
    ///   "Mac Studio · Gemma 4 E2B", or "This iPhone · Parakeet".
    ///
    /// A dictation this iPhone transcribed comes back unchanged, and so does a result
    /// without text. The title still says where the text went ("Copied to Clipboard",
    /// "Pasted into Notes on …"); the line under it names the Mac. Under Privacy Lock none
    /// of it is shown: `redactedForPrivacyLock()` carries nothing over.
    public func processed(by processedBy: String?) -> YapDictationCompletion {
        guard hasText, let mac = YapProcessedBy.macName(processedBy)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !mac.isEmpty else { return self }
        var noted = self
        noted.processedOn = mac
        switch kind {
        case .copied:
            // The words are counted in the title.
            noted.detail = "Processed on \(mac) · saved to Yap history"
        case .pastedOnMac, .insertedInKeyboard:
            noted.detail = "Processed on \(mac) · \(YapLiveActivityFormat.wordCountLabel(wordCount))"
        case .meetingSaved, .nothingHeard, .failed:
            break
        }
        return noted
    }

    // MARK: Privacy Lock & Size

    /// What a locked Live Activity may say about this result: that it happened, and
    /// nothing about it. No app, no computer, no word or turn count, no duration.
    ///
    /// The title and detail are fixed words for each kind. Nothing is carried over from
    /// the original, so nothing can leak through it: "Pasted into Messages on Raj's
    /// MacBook Pro" tells whoever picks up the phone where the user was writing.
    public func redactedForPrivacyLock() -> YapDictationCompletion {
        let title: String
        let detail: String
        switch kind {
        case .copied:
            title = "Copied"
            detail = "Saved to Yap history"
        case .pastedOnMac:
            title = "Pasted"
            detail = "Also copied to clipboard"
        case .insertedInKeyboard:
            title = "Inserted"
            detail = "Also copied to clipboard"
        case .meetingSaved:
            title = "Meeting saved"
            detail = "Saved to Yap"
        case .nothingHeard:
            title = "Nothing heard"
            detail = "Nothing was saved"
        case .failed:
            title = "Couldn't dictate"
            detail = "Open Yap to try again"
        }
        return YapDictationCompletion(kind: kind, title: title, detail: detail)
    }

    /// The same result with its strings held to a number of UTF-8 bytes. The names of an
    /// app and a computer come from the paired computer and can be any length.
    ///
    /// - Parameter keepsNames: `false` drops the app's and the computer's name.
    public func fittedToPayload(
        titleBytes: Int = YapLiveActivityPayload.maximumTitleBytes,
        detailBytes: Int = YapLiveActivityPayload.maximumDetailBytes,
        keepsNames: Bool = true
    ) -> YapDictationCompletion {
        var fitted = self
        fitted.title = YapLiveActivityPayload.clip(title, maxBytes: titleBytes)
        fitted.detail = YapLiveActivityPayload.clip(detail, maxBytes: detailBytes)
        let nameBytes = YapLiveActivityPayload.maximumNameBytes
        fitted.macName = keepsNames ? macName.map { YapLiveActivityPayload.clip($0, maxBytes: nameBytes) } : nil
        fitted.appName = keepsNames ? appName.map { YapLiveActivityPayload.clip($0, maxBytes: nameBytes) } : nil
        fitted.processedOn = keepsNames ? processedOn.map { YapLiveActivityPayload.clip($0, maxBytes: nameBytes) } : nil
        return fitted
    }

    /// The microphone could not be used. `message` comes from Yap, never from speech.
    public static func failed(_ message: String) -> YapDictationCompletion {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return YapDictationCompletion(
            kind: .failed,
            title: "Couldn't Dictate",
            detail: trimmed.isEmpty ? "Open Yap to try again" : trimmed
        )
    }

    /// The dictation was stopped and its words did not come back in the time an App
    /// Intent has. Fixed words, as for every failure: nothing here was said by anybody.
    public static let timedOut = failed("Transcribing took too long. Try again.")

    /// Text reached the clipboard (and maybe the Mac, or the app on screen), or a
    /// meeting was saved.
    public var isSuccess: Bool {
        kind == .pastedOnMac || kind == .copied || kind == .insertedInKeyboard || kind == .meetingSaved
    }

    /// There is dictated text to show under the title.
    public var hasText: Bool {
        kind == .pastedOnMac || kind == .copied || kind == .insertedInKeyboard
    }

    public var symbolName: String {
        switch kind {
        case .pastedOnMac: return "macbook.and.iphone"
        case .insertedInKeyboard: return "keyboard"
        case .copied, .meetingSaved: return "checkmark.circle.fill"
        case .nothingHeard: return "mic.slash"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

/// What the host app knows about the session it is showing.
public struct YapLiveSessionSnapshot: Equatable, Sendable {
    public var mode: YapLiveSessionMode
    public var startedAt: Date
    public var isPaused: Bool
    public var isListening: Bool
    public var turnCount: Int
    public var latestSpeaker: String?
    public var latestText: String?
    public var privacyLockEnabled: Bool
    /// Set in `.completed`: where the dictation went.
    public var completion: YapDictationCompletion?
    /// Seconds until a quiet dictation finishes by itself; `nil` when it is not about to.
    public var finishCountdown: Int?
    /// The Pause button was pressed, as opposed to iOS taking the microphone away.
    public var pausedByUser: Bool
    /// What paused it was a squeeze of an AirPods stem, which is a mute to whoever squeezed.
    public var isMicMuted: Bool
    /// The recording's waveform strip. Only a dictation and a meeting have one.
    public var waveform: YapWaveformBars?
    /// The recording's clock, when it can be paused: it says how long the pauses were.
    public var clock: YapRecordingClock?

    public init(
        mode: YapLiveSessionMode,
        startedAt: Date,
        isPaused: Bool = false,
        isListening: Bool = true,
        turnCount: Int = 0,
        latestSpeaker: String? = nil,
        latestText: String? = nil,
        privacyLockEnabled: Bool = false,
        completion: YapDictationCompletion? = nil,
        finishCountdown: Int? = nil,
        pausedByUser: Bool = false,
        isMicMuted: Bool = false,
        waveform: YapWaveformBars? = nil,
        clock: YapRecordingClock? = nil
    ) {
        self.mode = mode
        self.startedAt = startedAt
        self.isPaused = isPaused
        self.isListening = isListening
        self.turnCount = turnCount
        self.latestSpeaker = latestSpeaker
        self.latestText = latestText
        self.privacyLockEnabled = privacyLockEnabled
        self.completion = completion
        self.finishCountdown = finishCountdown
        self.pausedByUser = pausedByUser
        self.isMicMuted = isMicMuted && pausedByUser
        self.waveform = waveform
        self.clock = clock
    }

    /// A dictation running in the Dynamic Island. It records first and is transcribed
    /// once it is stopped, so there is normally no `partialText`; once `isListening` is
    /// false the recording is being transcribed, cleaned up and delivered.
    ///
    /// - Parameter clock: the dictation's clock. A paused one pauses the snapshot.
    public static func dictating(
        startedAt: Date,
        partialText: String = "",
        isListening: Bool = true,
        privacyLockEnabled: Bool = false,
        finishCountdown: Int? = nil,
        waveform: YapWaveformBars? = nil,
        clock: YapRecordingClock? = nil
    ) -> YapLiveSessionSnapshot {
        // Pausing is for a dictation that is still being recorded.
        let isPaused = isListening && clock?.isPaused == true
        return YapLiveSessionSnapshot(
            mode: .dictating,
            startedAt: startedAt,
            isPaused: isPaused,
            isListening: isListening,
            turnCount: YapLiveActivityFormat.wordCount(partialText),
            latestText: partialText,
            privacyLockEnabled: privacyLockEnabled,
            // Only while listening: once stopped, or paused, there is nothing to count down to.
            finishCountdown: (isListening && !isPaused) ? finishCountdown : nil,
            pausedByUser: isPaused,
            waveform: waveform,
            clock: clock
        )
    }

    /// The result of a Dynamic Island dictation.
    public static func completed(
        startedAt: Date,
        text: String,
        completion: YapDictationCompletion,
        privacyLockEnabled: Bool = false
    ) -> YapLiveSessionSnapshot {
        YapLiveSessionSnapshot(
            mode: .completed,
            startedAt: startedAt,
            isListening: false,
            turnCount: completion.wordCount,
            latestText: text,
            privacyLockEnabled: privacyLockEnabled,
            completion: completion
        )
    }
}

/// The speaker and line a Live Activity may show. Built by the host app *before* anything is
/// handed to ActivityKit, so with Privacy Lock on no spoken words ever leave the app.
public struct YapLiveActivityLine: Equatable, Sendable {
    public var speaker: String?
    public var snippet: String?
    public var isRedacted: Bool

    public static let privacyLockText = "Privacy Lock enabled"
    /// What fits on the two lines the latest line gets. Its size in bytes is held to
    /// `YapLiveActivityPayload.maximumSnippetBytes` as well: ActivityKit's 4 KB limit
    /// counts bytes, and a character can be dozens of them.
    public static let maximumSnippetLength = 140
    /// What fits on the two lines a dictation in progress gets, so its newest words are
    /// always the ones in view.
    public static let maximumDictationSnippetLength = 72

    /// - Parameter keepsTail: when the text is too long, keep its end instead of its start.
    ///   A dictation in progress shows the words just spoken.
    public init(speaker: String?, text: String?, privacyLockEnabled: Bool, keepsTail: Bool = false) {
        guard !privacyLockEnabled else {
            self.speaker = nil
            self.snippet = Self.privacyLockText
            self.isRedacted = true
            return
        }
        let trimmedSpeaker = speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speaker = (trimmedSpeaker?.isEmpty ?? true)
            ? nil
            : trimmedSpeaker.flatMap { Self.fit($0, bytes: YapLiveActivityPayload.maximumSpeakerBytes) }
        // Cut to its number of characters for the eye, then to its number of bytes for
        // ActivityKit: 140 emoji are 140 characters and several kilobytes.
        self.snippet = (keepsTail ? Self.clipTail(text) : Self.clip(text)).flatMap {
            Self.fit($0, bytes: YapLiveActivityPayload.maximumSnippetBytes, keepsTail: keepsTail)
        }
        self.isRedacted = false
    }

    /// `nil` when nothing is left of it.
    private static func fit(_ text: String, bytes: Int, keepsTail: Bool = false) -> String? {
        let fitted = YapLiveActivityPayload.clip(text, maxBytes: bytes, keepsTail: keepsTail)
        return fitted.isEmpty ? nil : fitted
    }

    public init(_ snapshot: YapLiveSessionSnapshot) {
        self.init(
            speaker: snapshot.latestSpeaker,
            text: snapshot.latestText,
            // The keyboard voice bridge's activity has nothing to hide, so it is never locked.
            privacyLockEnabled: snapshot.privacyLockEnabled && YapPrivacyLock.appliesToLiveActivity(snapshot.mode),
            keepsTail: snapshot.mode == .dictating
        )
    }

    /// One line, whitespace collapsed, cut at a word boundary with an ellipsis.
    static func clip(_ text: String?, limit: Int = maximumSnippetLength) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > limit else { return collapsed }
        let head = collapsed.prefix(max(0, limit - 1))
        let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
        return String(cut).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    /// The end of the text: whitespace collapsed, started at a word boundary after an ellipsis.
    static func clipTail(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maximumDictationSnippetLength else { return collapsed }
        let tail = collapsed.suffix(maximumDictationSnippetLength - 1)
        let cut = tail.firstIndex(of: " ").map { tail[tail.index(after: $0)...] } ?? tail
        return "…" + String(cut)
    }

    /// "Alex: Privacy Lock zeroes out…", "Privacy Lock enabled", or the idle line for the mode.
    public func displayText(mode: YapLiveSessionMode, isPaused: Bool = false) -> String {
        if isRedacted {
            return Self.privacyLockText
        }
        if let snippet {
            if let speaker {
                return "\(speaker): \(snippet)"
            }
            return snippet
        }
        if isPaused {
            return "Paused"
        }
        switch mode {
        case .ambient: return "Listening for conversation"
        case .meeting: return "Recording this meeting"
        case .voiceBridge: return "Dictate in any app without opening Yap"
        case .dictating: return "Listening…"
        case .completed: return "Saved to Yap history"
        }
    }
}

/// Quick Catch-Up as the Live Activity shows it: a few short lines in place of the live
/// transcript line, without opening Yap. Like `YapLiveActivityLine`, it is built by the host
/// app *before* anything is handed to ActivityKit, so with Privacy Lock on no summary ever
/// leaves the app.
public struct YapLiveActivityCatchUp: Equatable, Sendable {
    /// What the Lock Screen and the expanded Dynamic Island have room for.
    public static let maximumBullets = 3
    /// Two lines of small text on an iPhone.
    public static let maximumBulletLength = 95
    /// A bullet's size in ActivityKit's 4 KB content state, whatever script it is written in.
    static let maximumBulletBytes = 4 * maximumBulletLength

    public var windowMinutes: Int
    /// What to show, in order: the summary's bullets, or one line saying why there are none.
    public var bullets: [String]
    public var isRedacted: Bool

    /// - Parameter bullets: a summary's bullets, oldest first. When there are more than fit,
    ///   the newest are kept.
    public init(bullets: [String], window: YapCatchUpWindow, privacyLockEnabled: Bool) {
        windowMinutes = window.minutes
        guard !privacyLockEnabled else {
            self.bullets = [YapLiveActivityLine.privacyLockText]
            isRedacted = true
            return
        }
        let compact = bullets.compactMap(Self.compact)
        self.bullets = compact.isEmpty
            ? [Self.emptyText(windowMinutes: window.minutes)]
            : Array(compact.suffix(Self.maximumBullets))
        isRedacted = false
    }

    public init(_ summary: YapCatchUpSummary, privacyLockEnabled: Bool) {
        self.init(
            bullets: summary.bullets,
            window: summary.window,
            privacyLockEnabled: privacyLockEnabled || summary.isPrivacyLocked
        )
    }

    /// "Nothing heard in the last 10m".
    public static func emptyText(windowMinutes: Int) -> String {
        "Nothing heard in the last \(windowMinutes)m"
    }

    /// One line instead of bullets: the lock text, or that nothing was heard.
    public var notice: String? {
        if isRedacted {
            return YapLiveActivityLine.privacyLockText
        }
        let empty = Self.emptyText(windowMinutes: windowMinutes)
        return bullets == [empty] ? empty : nil
    }

    /// The same Catch-Up, with its bullets taken out if Privacy Lock is on. Applied once
    /// more as the activity's state is built, in case the lock was switched on in between.
    public func redacted(if privacyLockEnabled: Bool) -> YapLiveActivityCatchUp {
        guard privacyLockEnabled, !isRedacted else { return self }
        var locked = self
        locked.bullets = [YapLiveActivityLine.privacyLockText]
        locked.isRedacted = true
        return locked
    }

    /// One bullet: a single line, cut at a word boundary with an ellipsis. `nil` if blank.
    static func compact(_ bullet: String) -> String? {
        guard var line = YapLiveActivityLine.clip(bullet, limit: maximumBulletLength) else { return nil }
        guard line.utf8.count > maximumBulletBytes else { return line }
        // Characters built from very many code points. Speech never produces these.
        while !line.isEmpty, line.utf8.count > maximumBulletBytes - 3 {
            line.removeLast()
        }
        return line.isEmpty ? nil : line + "…"
    }
}

/// Which of its two bodies an Ambient or Meeting Live Activity is showing: the latest
/// line, or Quick Catch-Up. The activity's own Catch-Up button switches between them.
public struct YapLiveActivityPresentation: Equatable, Sendable {
    /// The session on show; `nil` when there is no activity.
    public private(set) var mode: YapLiveSessionMode?
    public private(set) var showsCatchUp = false

    public init() {}

    /// Called with the session the activity now shows. Catch-Up belongs to the session it
    /// was asked for in: a different one (Ambient turned into a meeting, a dictation taking
    /// over, the session ending) starts on its live line.
    public mutating func sessionChanged(to mode: YapLiveSessionMode?) {
        guard mode != self.mode else { return }
        self.mode = mode
        showsCatchUp = false
    }

    /// "Catch-Up" asks for `true`, "Live" for `false`. Each button says what it wants
    /// instead of flipping whatever is there, so a second tap made while the first is still
    /// on its way changes nothing. Only sessions that collect turns have a Catch-Up.
    /// Returns whether Catch-Up is showing afterwards.
    @discardableResult
    public mutating func setCatchUp(_ shows: Bool) -> Bool {
        showsCatchUp = shows && mode?.capturesTurns == true
        return showsCatchUp
    }
}

public enum YapLiveActivityFormat {
    /// "No turns", "1 turn", "12 turns".
    public static func turnCount(_ count: Int) -> String {
        switch count {
        case ..<1: return "No turns"
        case 1: return "1 turn"
        default: return "\(count) turns"
        }
    }

    /// The count under the latest line: turns for Ambient and Meeting, dictations for the voice bridge.
    public static func countLabel(_ count: Int, mode: YapLiveSessionMode) -> String {
        switch mode {
        case .ambient, .meeting:
            return turnCount(count)
        case .dictating, .completed:
            return wordCountLabel(count)
        case .voiceBridge:
            switch count {
            case ..<1: return "No dictations yet"
            case 1: return "1 dictation"
            default: return "\(count) dictations"
            }
        }
    }

    /// "0:42", "12:05", "1:02:09".
    public static func elapsed(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, rest)
        }
        return String(format: "%d:%02d", minutes, rest)
    }

    /// Words in a piece of dictated text.
    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// "0 words", "1 word", "14 words".
    public static func wordCountLabel(_ count: Int) -> String {
        count == 1 ? "1 word" : "\(max(0, count)) words"
    }

    /// Which session the Live Activity shows when several are running. A Dynamic Island
    /// dictation and its result come first: they are what the user just asked for. Then a
    /// meeting, then Ambient, then the keyboard voice bridge.
    public static func activeMode(
        isDictating: Bool = false,
        hasDictationResult: Bool = false,
        isMeetingActive: Bool,
        isAmbientListening: Bool,
        isVoiceBridgeOn: Bool
    ) -> YapLiveSessionMode? {
        if isDictating { return .dictating }
        if hasDictationResult { return .completed }
        if isMeetingActive { return .meeting }
        if isAmbientListening { return .ambient }
        if isVoiceBridgeOn { return .voiceBridge }
        return nil
    }
}

/// The Live Activity's buttons. Most have a deep link that does the same from outside it;
/// `liveLine` and `startMeeting` are buttons only, and Yap does not answer their links.
public enum YapLiveActivityAction: String, CaseIterable, Sendable {
    /// On an Ambient or Meeting activity: shows Quick Catch-Up in place of the live line,
    /// without opening Yap. As a link (`yap://catchup`): opens Quick Catch-Up in Yap.
    case catchUp = "catchup"
    /// "Live": back from Catch-Up to the latest line.
    case liveLine = "live-line"
    /// "Meeting" on an Ambient session: starts recording a meeting.
    case startMeeting = "start-meeting"
    case markMoment = "mark-moment"
    case stopSession = "stop-session"
    /// "Done" on a Dynamic Island dictation.
    case finishDictation = "finish-dictation"
    /// "Cancel" on a Dynamic Island dictation: throws the audio away.
    case cancelDictation = "cancel-dictation"
    /// "Pause" on a dictation: nothing more is recorded until Resume. The session stays.
    case pauseDictation = "pause-dictation"
    /// "Resume": carries on recording into the same dictation.
    case resumeDictation = "resume-dictation"
    /// "Pause" and "Resume" on a meeting recording.
    case pauseSession = "pause-session"
    case resumeSession = "resume-session"

    public var url: URL {
        URL(string: "yap://\(rawValue)")!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "yap", let host = url.host?.lowercased() else { return nil }
        self.init(rawValue: host)
    }

    /// The word on the button. Short on purpose: an Ambient session has four in a row.
    public var buttonTitle: String {
        switch self {
        case .catchUp: return "Catch-Up"
        case .liveLine: return "Live"
        case .startMeeting: return "Meeting"
        case .markMoment: return "Mark"
        case .stopSession: return "Stop"
        case .finishDictation: return "Done"
        case .cancelDictation: return "Cancel"
        case .pauseDictation, .pauseSession: return "Pause"
        case .resumeDictation, .resumeSession: return "Resume"
        }
    }

    public var symbolName: String {
        switch self {
        case .catchUp: return "sparkles"
        case .liveLine: return "waveform"
        case .startMeeting: return "record.circle"
        case .markMoment: return "bookmark"
        case .stopSession: return "stop.fill"
        case .finishDictation: return "checkmark"
        case .cancelDictation: return "xmark"
        case .pauseDictation, .pauseSession: return "pause.fill"
        case .resumeDictation, .resumeSession: return "play.fill"
        }
    }

    /// The word on the button for `mode`. Stopping the keyboard voice bridge is "Turn Off":
    /// nothing is being recorded there to stop.
    public func title(for mode: YapLiveSessionMode) -> String {
        (self == .stopSession && mode == .voiceBridge) ? "Turn Off" : buttonTitle
    }

    public func symbolName(for mode: YapLiveSessionMode) -> String {
        (self == .stopSession && mode == .voiceBridge) ? "power" : symbolName
    }

    /// What VoiceOver says, where the word on the button is not enough.
    public var accessibilityLabel: String {
        switch self {
        case .catchUp: return "Show Catch-Up"
        case .liveLine: return "Show latest line"
        case .startMeeting: return "Record meeting"
        case .markMoment: return "Mark this moment"
        case .pauseDictation: return "Pause dictation"
        case .resumeDictation: return "Resume dictation"
        case .pauseSession: return "Pause recording"
        case .resumeSession: return "Resume recording"
        case .stopSession, .finishDictation, .cancelDictation: return buttonTitle
        }
    }

    /// The buttons a Live Activity shows, in order.
    ///
    /// Ambient gets four: Catch-Up, Meeting, Mark, Stop. A meeting has Pause where Ambient
    /// has Meeting. While Catch-Up is showing, its button reads "Live" and leads back.
    /// The keyboard voice bridge has one: Turn Off. A dictation has Pause, Done and
    /// Cancel. A paused recording has Resume where Pause was.
    ///
    /// - Parameter isPaused: the Pause button was pressed.
    public static func buttons(
        for mode: YapLiveSessionMode,
        showingCatchUp: Bool = false,
        isPaused: Bool = false
    ) -> [YapLiveActivityAction] {
        switch mode {
        case .meeting:
            return [
                isPaused ? .resumeSession : .pauseSession,
                showingCatchUp ? .liveLine : .catchUp,
                .markMoment,
                .stopSession
            ]
        case .ambient:
            return [showingCatchUp ? .liveLine : .catchUp, .startMeeting, .markMoment, .stopSession]
        case .voiceBridge:
            // Standing by, with no conversation of its own: all there is to do is turn it off.
            return [.stopSession]
        case .dictating:
            return [isPaused ? .resumeDictation : .pauseDictation, .finishDictation, .cancelDictation]
        case .completed:
            return []
        }
    }

    /// How wide each button in a row is.
    ///
    /// Equal widths when every label fits one with `minimumInset` to spare on each side:
    /// two or three buttons do. Four on an iPhone do not ("Catch-Up" needs more than a
    /// quarter of the row), so the room left over is shared out equally instead and the
    /// short labels give way to the long ones. Nothing is ever narrower than its label
    /// unless the row itself is too narrow for all of them.
    ///
    /// - Parameters:
    ///   - labelWidths: what each button's symbol and word measure.
    ///   - available: the row's width, without the gaps between buttons.
    public static func buttonWidths(
        labelWidths: [Double],
        available: Double,
        minimumInset: Double = 8
    ) -> [Double] {
        guard !labelWidths.isEmpty, available > 0 else {
            return labelWidths.map { _ in 0 }
        }
        let count = Double(labelWidths.count)
        let equal = available / count
        if labelWidths.allSatisfy({ $0 + 2 * minimumInset <= equal }) {
            return labelWidths.map { _ in equal }
        }
        let total = labelWidths.reduce(0, +)
        if total <= available {
            let share = (available - total) / count
            return labelWidths.map { $0 + share }
        }
        return labelWidths.map { $0 * available / total }
    }
}

/// A moment the user marked during Ambient Listening or a meeting.
public struct YapMomentBookmark: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    /// The moment that is marked: when the thought began, or the tap when there was none.
    public var timestamp: Date
    public var source: YapTurnSource
    public var sessionId: UUID?
    /// The same moment, in seconds into the session.
    public var offsetSeconds: Double
    /// Seconds into the session when Mark was pressed (`YapMarkSnapper`). `nil` for a mark
    /// that was put at a place, and for one made before Yap kept this.
    public var rawTapOffsetSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: YapTurnSource = .ambient,
        sessionId: UUID? = nil,
        offsetSeconds: Double = 0,
        rawTapOffsetSeconds: Double? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.sessionId = sessionId
        self.offsetSeconds = offsetSeconds
        self.rawTapOffsetSeconds = rawTapOffsetSeconds
    }

    /// It was moved back from the tap to the start of what was being said.
    public var isSnapped: Bool {
        rawTapOffsetSeconds.map { $0 > offsetSeconds } ?? false
    }

    /// "0:42", "12:05", "1:02:09".
    public var offsetLabel: String {
        YapLiveActivityFormat.elapsed(Int(max(0, offsetSeconds).rounded(.down)))
    }
}
