import Foundation

// What a recording looks like in its Live Activity: the waveform strip, the clock that
// stops while it is paused, the banner that says where a dictation went, and the content
// state ActivityKit stores. Everything here is plain data, so it can be unit tested; the
// ActivityKit and SwiftUI types that use it live in the app and widget targets.

// MARK: - Waveform

/// The waveform strip of a recording's Live Activity: sixteen bars, the newest last.
///
/// Each bar is one of sixteen heights and travels as a single hexadecimal digit, so the
/// whole strip is sixteen characters of ActivityKit's 4 KB content state. The coarse steps
/// also keep a quiet room from producing updates: bars that all round to the same height
/// make the same state, and the same state is never sent twice.
public struct YapWaveformBars: Codable, Hashable, Sendable {
    public static let barCount = 16
    /// Heights run from 0 to this.
    public static let maximumStep = 15

    /// One hexadecimal digit per bar, oldest first. Always `barCount` characters.
    public let packed: String

    /// - Parameter levels: 0...1 each, oldest first. Fewer than `barCount` are padded
    ///   with silence at the old end; of more, the newest are kept.
    public init(levels: [Double]) {
        let recent = levels.suffix(Self.barCount)
        var steps = [Int](repeating: 0, count: Self.barCount - recent.count)
        steps.append(contentsOf: recent.map(Self.quantize))
        packed = String(steps.map { Character(String($0, radix: 16)) })
    }

    /// `nil` unless `packed` is exactly `barCount` hexadecimal digits.
    public init?(packed: String) {
        let lowered = packed.lowercased()
        guard lowered.count == Self.barCount, lowered.allSatisfy(\.isHexDigit) else { return nil }
        self.packed = lowered
    }

    /// Nothing heard: every bar at its lowest.
    public static let silent = YapWaveformBars(levels: [])

    /// The heights as whole steps, `0...maximumStep`, oldest first.
    public var steps: [Int] {
        packed.map { $0.hexDigitValue ?? 0 }
    }

    /// The heights as 0...1, oldest first.
    public var levels: [Double] {
        steps.map { Double($0) / Double(Self.maximumStep) }
    }

    public var isSilent: Bool {
        packed.allSatisfy { $0 == "0" }
    }

    /// The step a level rounds to. Anything that is not a number counts as silence.
    public static func quantize(_ level: Double) -> Int {
        guard level.isFinite else { return 0 }
        return Int((min(1, max(0, level)) * Double(maximumStep)).rounded())
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        // A strip this build cannot read is drawn flat instead of failing the whole state.
        self = YapWaveformBars(packed: text) ?? .silent
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(packed)
    }
}

/// Turns the microphone's level, read many times a second, into the strip's bars.
///
/// A bar is the loudest moment of its interval. One is finished about every 0.4 seconds,
/// and a finished bar is the only thing that changes the strip, so the Live Activity is
/// updated two or three times a second at most and not at all while the bars stay the same.
public struct YapWaveformMeter: Equatable, Sendable {
    /// How long one bar covers.
    public static let barInterval: TimeInterval = 0.4
    /// The same in Low Power Mode, where every update of the activity is worth saving.
    public static let lowPowerBarInterval: TimeInterval = 1.0
    /// What the capture reports when it hears nothing at all.
    public static let levelFloor: Double = 0.05

    /// And on an iPhone too hot to be given anything to do that can wait.
    public static let criticalBarInterval: TimeInterval = 2.0

    public private(set) var interval: TimeInterval
    /// Finished bars, 0...1, oldest first; at most `YapWaveformBars.barCount`.
    public private(set) var levels: [Double] = []
    private var peak: Double = 0
    private var barStartedAt: TimeInterval?

    public init(interval: TimeInterval = YapWaveformMeter.barInterval) {
        self.interval = max(0.05, interval)
    }

    public static func interval(lowPowerMode: Bool) -> TimeInterval {
        lowPowerMode ? lowPowerBarInterval : barInterval
    }

    public static func interval(for strain: YapDeviceStrain) -> TimeInterval {
        switch strain {
        case .normal: return barInterval
        case .lowPower, .hot: return lowPowerBarInterval
        case .critical: return criticalBarInterval
        }
    }

    /// How long a bar covers from the next one on. A meeting lasts long enough for the
    /// iPhone to get warm in it, or for Low Power Mode to come on.
    public mutating func setInterval(_ seconds: TimeInterval) {
        interval = max(0.05, seconds)
    }

    /// The strip as it goes into the Live Activity.
    public var bars: YapWaveformBars {
        YapWaveformBars(levels: levels)
    }

    /// Takes one reading of the level. Returns whether that finished a bar.
    ///
    /// - Parameters:
    ///   - level: the capture's level, 0...1.
    ///   - time: when it was read, in seconds on any clock that only runs forward.
    @discardableResult
    public mutating func ingest(level: Double, at time: TimeInterval) -> Bool {
        peak = max(peak, Self.shape(level))
        guard let started = barStartedAt else {
            barStartedAt = time
            return false
        }
        // A hair of slack: readings arrive on a timer, and four of its 0.1 s ticks must
        // count as 0.4 s whatever the arithmetic makes of them.
        guard time - started >= interval - 0.001 else { return false }
        // However long it has been (Yap may have been held up), that is one bar.
        levels.append(peak)
        if levels.count > YapWaveformBars.barCount {
            levels.removeFirst(levels.count - YapWaveformBars.barCount)
        }
        peak = 0
        barStartedAt = time
        return true
    }

    /// Forgets the bar being measured, so a pause does not end up in the strip as one
    /// long bar. The finished bars stay.
    public mutating func hold() {
        peak = 0
        barStartedAt = nil
    }

    /// Stretches the quiet end of the scale. Speech at arm's length reads about 0.2 on
    /// the capture's scale, and drawn as is it would barely lift a bar.
    public static func shape(_ level: Double) -> Double {
        guard level.isFinite else { return 0 }
        let lifted = (min(1, max(0, level)) - levelFloor) / (1 - levelFloor)
        guard lifted > 0 else { return 0 }
        return min(1, pow(lifted, 0.6))
    }
}

// MARK: - Recording Clock

/// How long a recording has been running, not counting the time it was paused.
///
/// A recording can be paused for more than one reason at a time (`YapRecordingPauseReason`):
/// the Pause button, a dictation that has the microphone, a phone call. The clock stands
/// still for as long as any of them holds, and runs again when the last one is lifted, so
/// the time it shows is the time audio was actually being taken in.
public struct YapRecordingClock: Codable, Equatable, Sendable {
    public let startedAt: Date
    /// When the pause it is in began; `nil` while it is running.
    public private(set) var pausedAt: Date?
    /// The pauses that are over, added up.
    public private(set) var pausedTotal: TimeInterval = 0
    /// Why it is paused. Empty while it is running.
    public private(set) var pauseReasons: Set<YapRecordingPauseReason> = []

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case startedAt, pausedAt, pausedTotal, pauseReasons
    }

    /// A clock stored before pauses had reasons was paused by the button, if at all.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        pausedAt = try values.decodeIfPresent(Date.self, forKey: .pausedAt)
        pausedTotal = try values.decodeIfPresent(TimeInterval.self, forKey: .pausedTotal) ?? 0
        let stored = try values.decodeIfPresent(Set<YapRecordingPauseReason>.self, forKey: .pauseReasons)
        pauseReasons = stored ?? (pausedAt != nil ? [.user] : [])
        if pausedAt != nil, pauseReasons.isEmpty {
            pauseReasons = [.user]
        }
    }

    public var isPaused: Bool {
        pausedAt != nil
    }

    /// The Pause button is one of the reasons it stands still.
    public var isPausedByUser: Bool {
        pauseReasons.contains(.user)
    }

    /// Returns whether anything changed: pausing what is paused already, for the same
    /// reason, does nothing.
    @discardableResult
    public mutating func pause(at now: Date, reason: YapRecordingPauseReason = .user) -> Bool {
        guard pauseReasons.insert(reason).inserted else { return false }
        if pausedAt == nil {
            pausedAt = max(now, startedAt)
        }
        return true
    }

    /// Lifts the pause for `reason`. The clock only runs again once no reason is left.
    @discardableResult
    public mutating func resume(at now: Date, reason: YapRecordingPauseReason = .user) -> Bool {
        guard pauseReasons.remove(reason) != nil else { return false }
        guard pauseReasons.isEmpty, let pausedAt else { return true }
        pausedTotal += max(0, now.timeIntervalSince(pausedAt))
        self.pausedAt = nil
        return true
    }

    /// Seconds recorded so far. Stands still during a pause.
    public func elapsed(at now: Date) -> TimeInterval {
        let end = pausedAt ?? now
        return max(0, end.timeIntervalSince(startedAt) - pausedTotal)
    }

    /// How long the pause it is in has lasted; zero while it is running.
    public func pausedFor(at now: Date) -> TimeInterval {
        pausedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
    }

    /// Where a timer that counts up has to start so that it shows the recorded time: the
    /// start, moved later by every pause that is over.
    public var timerStart: Date {
        startedAt.addingTimeInterval(pausedTotal)
    }

    /// The whole seconds on the clock while it is paused; `nil` while it is running.
    public var frozenElapsed: Int? {
        pausedAt.map { Int(elapsed(at: $0).rounded(.down)) }
    }
}

// MARK: - Completion Banner

/// The words of the banner that opens the Dynamic Island when a dictation has been
/// delivered or a meeting saved. It never carries anything that was said. With Privacy
/// Lock on it says what happened and nothing else: no word count, no app, no computer.
public struct YapLiveActivityAlert: Equatable, Sendable {
    /// Short enough for one line of the banner.
    public static let maximumTitleLength = 40

    public var title: String
    public var body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    public init(completion: YapDictationCompletion, privacyLockEnabled: Bool = false) {
        guard !privacyLockEnabled else {
            // The same words the locked activity shows. They go to the system (and to
            // an Apple Watch) too, so they are redacted just the same.
            let locked = completion.redactedForPrivacyLock()
            title = locked.title
            body = locked.detail
            return
        }
        let words = YapLiveActivityFormat.wordCountLabel(completion.wordCount)
        // A paired Mac transcribed and cleaned this one up: the banner says which.
        let processedOn = Self.trimmed(completion.processedOn)
        switch completion.kind {
        case .copied:
            title = YapPasteFeedback.clipboardTitle
            if let processedOn {
                body = Self.clipBody("Processed on \(processedOn) · \(words)")
            } else {
                body = "Last note copied · \(words)"
            }
        case .pastedOnMac:
            title = Self.clip("Pasted on \(Self.name(completion.macName, fallback: "Mac"))")
            if let processedOn {
                body = Self.clipBody("Processed on \(processedOn) · also copied")
            } else if let app = Self.trimmed(completion.appName) {
                body = Self.clipBody("Pasted into \(app) · also copied")
            } else {
                body = "Pasted at the cursor · also copied"
            }
        case .insertedInKeyboard:
            title = YapDictationCompletion.insertedInKeyboardTitle
            if let processedOn {
                body = Self.clipBody("Processed on \(processedOn) · \(words)")
            } else {
                body = "Typed at the cursor · \(words)"
            }
        case .meetingSaved:
            title = YapDictationCompletion.meetingSavedTitle
            body = completion.detail
        case .nothingHeard:
            // A meeting that recorded nothing says so in its own words.
            title = completion.title
            body = completion.title == YapDictationCompletion.nothingHeardTitle
                ? "Nothing was copied"
                : completion.detail
        case .failed:
            title = completion.title
            body = completion.detail
        }
    }

    /// The body is one line of small print. An app's name comes from the paired
    /// computer, so it is held to a size as well.
    static func clipBody(_ text: String) -> String {
        YapLiveActivityPayload.clip(text, maxBytes: YapLiveActivityPayload.maximumDetailBytes)
    }

    private static func trimmed(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func name(_ value: String?, fallback: String) -> String {
        trimmed(value) ?? fallback
    }

    static func clip(_ text: String) -> String {
        let cut: String
        if text.count > maximumTitleLength {
            cut = String(text.prefix(maximumTitleLength - 1))
                .trimmingCharacters(in: .whitespaces) + "…"
        } else {
            cut = text
        }
        // Forty characters can still be a kilobyte of emoji.
        return YapLiveActivityPayload.clip(cut, maxBytes: YapLiveActivityPayload.maximumTitleBytes)
    }
}

// MARK: - Payload Size

/// Keeps what Yap hands to ActivityKit inside its limit.
///
/// ActivityKit refuses a Live Activity whose attributes and content state together come
/// to more than 4 KB, and it counts **bytes**. A limit in characters is not a limit in
/// bytes: one family emoji is a single character and 25 bytes, so a line of 140 of them
/// is 3.5 KB by itself. Every string that can vary is therefore held to a number of
/// UTF-8 bytes, and the state as a whole to `maximumBytes` once it is encoded.
public enum YapLiveActivityPayload {
    /// The most the encoded content state may come to. ActivityKit's limit is 4,096
    /// bytes for the state and the attributes together; the rest is headroom for the
    /// attributes and for the system's own framing.
    public static let maximumBytes = 3_200

    public static let maximumSnippetBytes = 480
    public static let maximumSpeakerBytes = 96
    public static let maximumTitleBytes = 160
    public static let maximumDetailBytes = 240
    /// The name of an app or a computer, as the paired computer reports it.
    public static let maximumNameBytes = 96
    public static let maximumBulletBytes = YapLiveActivityCatchUp.maximumBulletBytes

    /// `text` cut to at most `maxBytes` of UTF-8, never in the middle of a character,
    /// with an ellipsis where it was cut.
    ///
    /// - Parameter keepsTail: keep the end instead of the start (a dictation's newest words).
    public static func clip(_ text: String, maxBytes: Int, keepsTail: Bool = false) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let ellipsis = "…"
        let budget = maxBytes - ellipsis.utf8.count
        guard budget > 0 else { return "" }
        var used = 0
        var kept: [Character] = []
        for character in (keepsTail ? Array(text.reversed()) : Array(text)) {
            let size = String(character).utf8.count
            guard used + size <= budget else { break }
            used += size
            kept.append(character)
        }
        let body = String(keepsTail ? kept.reversed() : kept).trimmingCharacters(in: .whitespaces)
        return keepsTail ? ellipsis + body : body + ellipsis
    }

    /// The size of `content` as ActivityKit stores it.
    public static func encodedSize(_ content: YapLiveActivityContent) -> Int {
        (try? JSONEncoder().encode(content).count) ?? Int.max
    }
}

// MARK: - Controls

/// Yap's controls for Control Center, the Lock Screen's bottom corners and the Action
/// Button. The app needs the kinds as well, to have a control redrawn when what it shows
/// has changed.
public enum YapControlKind {
    public static let dictate = "com.yap-dictate.ios.control.dictate"
    public static let meeting = "com.yap-dictate.ios.control.meeting"
    /// Yap Snap: opens Yap's camera. A button, not a toggle; it has no state to redraw.
    public static let camera = "com.yap-dictate.ios.control.camera"
    /// Yap Ambient: Ambient Listening on or off.
    public static let ambient = "com.yap-dictate.ios.control.ambient"
}

/// Whether Ambient Listening is on right now, for the Yap Ambient control.
public struct YapAmbientActivityState: Codable, Equatable, Sendable {
    /// A flag older than this was left by a process that is gone. Yap also clears it
    /// every time it launches, and writes it again every minute while Ambient Listening
    /// is on (`YapControlActivityPublisher`). It is this long because a call can take the
    /// microphone, and with it Yap's time in the background, for hours.
    public static let lifetime: TimeInterval = 12 * 60 * 60

    public var isListening: Bool
    public var updatedAt: TimeInterval

    public init(isListening: Bool, updatedAt: Date = Date()) {
        self.isListening = isListening
        self.updatedAt = updatedAt.timeIntervalSince1970
    }

    public func isActive(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - updatedAt
        return isListening && age >= -1 && age < Self.lifetime
    }
}

/// Whether Yap is recording a meeting right now, for the Yap Meeting control.
public struct YapMeetingActivityState: Codable, Equatable, Sendable {
    /// A flag older than this was left by a process that is gone. Yap also clears it
    /// every time it launches.
    public static let lifetime: TimeInterval = 12 * 60 * 60

    public var isRecording: Bool
    public var updatedAt: TimeInterval

    public init(isRecording: Bool, updatedAt: Date = Date()) {
        self.isRecording = isRecording
        self.updatedAt = updatedAt.timeIntervalSince1970
    }

    public func isActive(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - updatedAt
        return isRecording && age >= -1 && age < Self.lifetime
    }
}

// MARK: - Content State

/// What ActivityKit stores for Yap's Live Activity, and so everything the widget has to
/// draw it with. It is `YapLiveActivityAttributes.ContentState`.
///
/// Built by the app from a `YapLiveSessionSnapshot`. The spoken line goes through
/// `YapLiveActivityLine` on the way, so with Privacy Lock on no words reach the system.
public struct YapLiveActivityContent: Codable, Hashable, Sendable {
    public var mode: YapLiveSessionMode
    public var startedAt: Date
    public var isPaused: Bool
    public var turnCount: Int
    public var latestSpeaker: String?
    public var latestSnippet: String?
    public var isListening: Bool
    /// Privacy Lock was on when this state was built; `latestSnippet` is then the lock text.
    public var isPrivacyLocked: Bool
    /// Moments marked during this session.
    public var bookmarkCount: Int
    /// Where a dictation went, or that a meeting was saved. Only set in `.completed`.
    public var completion: YapDictationCompletion?
    /// The Catch-Up button was pressed: Quick Catch-Up takes the place of the live line.
    public var showingCatchUp: Bool
    /// The window the bullets cover: 5, 10 or 15. Zero while the live line is showing.
    public var catchUpWindowMinutes: Int
    /// At most three short lines (`YapLiveActivityCatchUp`), so the whole state stays far
    /// below ActivityKit's 4 KB. With Privacy Lock on this is the lock text alone.
    public var catchUpBullets: [String]
    /// Seconds until a quiet dictation finishes by itself. Only set in `.dictating`,
    /// for the last few seconds; speaking again clears it.
    public var finishCountdown: Int?
    /// The Pause button was pressed. `isPaused` alone can also mean that iOS has taken
    /// the microphone for a call.
    public var pausedByUser: Bool
    /// The waveform strip of a dictation or a meeting; `nil` for everything else.
    public var waveform: YapWaveformBars?
    /// The pauses that are over, in seconds. The timer starts that much later.
    public var pausedDuration: TimeInterval
    /// The seconds on the clock while the recording is paused; `nil` while it runs.
    public var frozenElapsed: Int?
    /// A paired computer's activity: the symbol that computer goes by now, one of
    /// `YapDeviceIconCatalog.all`. It is here, and not only in the attributes, because the
    /// attributes of an activity cannot change: choosing another symbol in Mac Sync
    /// updates the state, and the activity that is up is redrawn with it. `nil` for this
    /// iPhone's own sessions and for a state from before the picker.
    public var remoteIconSymbolName: String?

    public init(
        mode: YapLiveSessionMode,
        startedAt: Date,
        isPaused: Bool = false,
        turnCount: Int = 0,
        latestSpeaker: String? = nil,
        latestSnippet: String? = nil,
        isListening: Bool = true,
        isPrivacyLocked: Bool = false,
        bookmarkCount: Int = 0,
        completion: YapDictationCompletion? = nil,
        showingCatchUp: Bool = false,
        catchUpWindowMinutes: Int = 0,
        catchUpBullets: [String] = [],
        finishCountdown: Int? = nil,
        pausedByUser: Bool = false,
        waveform: YapWaveformBars? = nil,
        pausedDuration: TimeInterval = 0,
        frozenElapsed: Int? = nil,
        remoteIconSymbolName: String? = nil
    ) {
        self.mode = mode
        self.startedAt = startedAt
        self.isPaused = isPaused
        self.turnCount = turnCount
        self.latestSpeaker = latestSpeaker
        self.latestSnippet = latestSnippet
        self.isListening = isListening
        self.isPrivacyLocked = isPrivacyLocked
        self.bookmarkCount = bookmarkCount
        self.completion = completion
        self.showingCatchUp = showingCatchUp
        self.catchUpWindowMinutes = catchUpWindowMinutes
        self.catchUpBullets = catchUpBullets
        self.finishCountdown = finishCountdown
        self.pausedByUser = pausedByUser
        self.waveform = waveform
        self.pausedDuration = pausedDuration
        self.frozenElapsed = frozenElapsed
        self.remoteIconSymbolName = YapDeviceIconCatalog.validated(remoteIconSymbolName)
    }

    /// Builds the state ActivityKit stores.
    ///
    /// - Parameter catchUp: set while Quick Catch-Up is showing in place of the live line.
    public init(
        _ snapshot: YapLiveSessionSnapshot,
        bookmarkCount: Int = 0,
        catchUp: YapLiveActivityCatchUp? = nil
    ) {
        let line = YapLiveActivityLine(snapshot)
        // Only a session that collects turns has a Catch-Up.
        let shown = snapshot.mode.capturesTurns ? catchUp?.redacted(if: line.isRedacted) : nil
        // A dictation records first and is transcribed afterwards: nothing that was said
        // is in its activity until the result, and with Privacy Lock on not then either.
        let carriesWords = snapshot.mode != .dictating
        // With Privacy Lock on a result says what happened and no more. Where the text
        // went (which app, on which computer) and how long it was are taken out here,
        // before the state is encoded: what ActivityKit is never given cannot show up on
        // the Lock Screen, on a paired watch or in a sysdiagnose.
        let completion = line.isRedacted
            ? snapshot.completion?.redactedForPrivacyLock()
            : snapshot.completion
        // With Privacy Lock on no count leaves the app, whatever the session is. A
        // result's count is its word count. An Ambient session's or a meeting's is how
        // many times somebody spoke, and how many moments were marked: both say how
        // much was going on to whoever picks up the phone.
        let hidesCounts = line.isRedacted
        self.init(
            mode: snapshot.mode,
            startedAt: snapshot.startedAt,
            isPaused: snapshot.isPaused,
            turnCount: hidesCounts ? 0 : snapshot.turnCount,
            latestSpeaker: carriesWords ? line.speaker : nil,
            latestSnippet: carriesWords ? line.snippet : nil,
            isListening: snapshot.isListening,
            isPrivacyLocked: line.isRedacted,
            bookmarkCount: hidesCounts ? 0 : bookmarkCount,
            completion: completion,
            showingCatchUp: shown != nil,
            catchUpWindowMinutes: shown?.windowMinutes ?? 0,
            catchUpBullets: shown?.bullets ?? [],
            finishCountdown: snapshot.mode == .dictating ? snapshot.finishCountdown : nil,
            pausedByUser: snapshot.pausedByUser,
            waveform: snapshot.mode.showsWaveform ? snapshot.waveform : nil,
            pausedDuration: snapshot.clock?.pausedTotal ?? 0,
            frozenElapsed: snapshot.clock?.frozenElapsed
        )
        self = fittedToPayload()
    }

    // MARK: Size

    /// The same state, made to fit ActivityKit: every string held to its number of bytes,
    /// and the whole to `maximumBytes` once encoded.
    ///
    /// The per-string limits are enough for anything that is spoken. The second pass is
    /// for text that grows when it is encoded (JSON writes a quotation mark as two bytes
    /// and a control character as six): what was said is given up piece by piece, the
    /// least important first, until the state fits. Being over the limit is not an
    /// option, because ActivityKit then drops the update, and with it the Stop button.
    public func fittedToPayload(
        maximumBytes: Int = YapLiveActivityPayload.maximumBytes
    ) -> YapLiveActivityContent {
        typealias Payload = YapLiveActivityPayload
        var fitted = self
        fitted.latestSnippet = latestSnippet.map {
            Payload.clip($0, maxBytes: Payload.maximumSnippetBytes, keepsTail: mode == .dictating)
        }
        fitted.latestSpeaker = latestSpeaker.map { Payload.clip($0, maxBytes: Payload.maximumSpeakerBytes) }
        fitted.catchUpBullets = catchUpBullets
            .prefix(YapLiveActivityCatchUp.maximumBullets)
            .map { Payload.clip($0, maxBytes: Payload.maximumBulletBytes) }
        fitted.completion = completion?.fittedToPayload()
        guard Payload.encodedSize(fitted) > maximumBytes else { return fitted }

        let steps: [(inout YapLiveActivityContent) -> Void] = [
            { $0.catchUpBullets = $0.catchUpBullets.map { Payload.clip($0, maxBytes: 160) } },
            {
                $0.latestSnippet = $0.latestSnippet.map {
                    Payload.clip($0, maxBytes: 160, keepsTail: $0.hasPrefix("…"))
                }
                $0.latestSpeaker = $0.latestSpeaker.map { Payload.clip($0, maxBytes: 48) }
            },
            { $0.completion = $0.completion?.fittedToPayload(titleBytes: 80, detailBytes: 96, keepsNames: false) },
            { $0.catchUpBullets = $0.catchUpBullets.map { Payload.clip($0, maxBytes: 48) } },
            {
                $0.latestSnippet = nil
                $0.latestSpeaker = nil
            },
            { $0.catchUpBullets = [] },
            { $0.completion = $0.completion?.fittedToPayload(titleBytes: 40, detailBytes: 0, keepsNames: false) }
        ]
        for step in steps {
            step(&fitted)
            if Payload.encodedSize(fitted) <= maximumBytes {
                break
            }
        }
        return fitted
    }

    /// An activity can outlive the build that started it (an update installed while a
    /// session is running). The fields added since then are read as "not showing", so the
    /// new widget can still draw it and its Stop button still works.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try values.decode(YapLiveSessionMode.self, forKey: .mode),
            startedAt: try values.decode(Date.self, forKey: .startedAt),
            isPaused: try values.decode(Bool.self, forKey: .isPaused),
            turnCount: try values.decode(Int.self, forKey: .turnCount),
            latestSpeaker: try values.decodeIfPresent(String.self, forKey: .latestSpeaker),
            latestSnippet: try values.decodeIfPresent(String.self, forKey: .latestSnippet),
            isListening: try values.decode(Bool.self, forKey: .isListening),
            isPrivacyLocked: try values.decode(Bool.self, forKey: .isPrivacyLocked),
            bookmarkCount: try values.decode(Int.self, forKey: .bookmarkCount),
            completion: try values.decodeIfPresent(YapDictationCompletion.self, forKey: .completion),
            showingCatchUp: try values.decodeIfPresent(Bool.self, forKey: .showingCatchUp) ?? false,
            catchUpWindowMinutes: try values.decodeIfPresent(Int.self, forKey: .catchUpWindowMinutes) ?? 0,
            catchUpBullets: try values.decodeIfPresent([String].self, forKey: .catchUpBullets) ?? [],
            finishCountdown: try values.decodeIfPresent(Int.self, forKey: .finishCountdown),
            pausedByUser: try values.decodeIfPresent(Bool.self, forKey: .pausedByUser) ?? false,
            waveform: try values.decodeIfPresent(YapWaveformBars.self, forKey: .waveform),
            pausedDuration: try values.decodeIfPresent(TimeInterval.self, forKey: .pausedDuration) ?? 0,
            frozenElapsed: try values.decodeIfPresent(Int.self, forKey: .frozenElapsed),
            // One malformed symbol costs the symbol, not the activity and its Stop button.
            remoteIconSymbolName: try? values.decodeIfPresent(String.self, forKey: .remoteIconSymbolName)
        )
    }

    // MARK: What It Says

    /// A dictation has been stopped and its recording is being transcribed, cleaned up
    /// and delivered.
    public var isTranscribing: Bool {
        mode == .dictating && !isListening
    }

    /// A meeting has been stopped and its last words are still being transcribed. It is
    /// not listening any more, and it is not paused either.
    public var isSavingMeeting: Bool {
        mode == .meeting && !isListening && !isPaused
    }

    /// Yap is finishing something off and there is nothing left to press.
    public var isWorking: Bool {
        isTranscribing || isSavingMeeting
    }

    /// "Finishing in 3…" while a quiet dictation is about to end by itself.
    public var countdownText: String? {
        guard mode == .dictating, isListening, !isPaused, let finishCountdown else { return nil }
        return YapIslandDictationTiming.countdownText(finishCountdown)
    }

    /// What Catch-Up shows as one line instead of bullets: the lock text, or that
    /// nothing was heard. `nil` when the live line or the bullets are showing.
    public var catchUpNotice: String? {
        guard showingCatchUp else { return nil }
        if isPrivacyLocked {
            return YapLiveActivityLine.privacyLockText
        }
        let empty = YapLiveActivityCatchUp.emptyText(windowMinutes: catchUpWindowMinutes)
        return (catchUpBullets.isEmpty || catchUpBullets == [empty]) ? empty : nil
    }

    /// Catch-Up has bullets to show. Never true with Privacy Lock on.
    public var showsCatchUpBullets: Bool {
        showingCatchUp && catchUpNotice == nil
    }

    /// What the body line shows.
    public var bodyText: String {
        if let catchUpNotice {
            return catchUpNotice
        }
        if mode == .completed, completion?.isSuccess == false {
            return completion?.detail ?? ""
        }
        return YapLiveActivityLine(
            speaker: latestSpeaker,
            text: latestSnippet,
            privacyLockEnabled: isPrivacyLocked,
            keepsTail: mode == .dictating
        )
        .displayText(mode: mode, isPaused: isPaused)
    }

    /// "12 turns" beside or under the latest line. `nil` with Privacy Lock on: a locked
    /// activity shows no count at all, and that holds for a state an older build stored
    /// with one in it as well.
    public var countText: String? {
        isPrivacyLocked ? nil : YapLiveActivityFormat.countLabel(turnCount, mode: mode)
    }

    /// The moments marked in this session, when there are any to show. Never with
    /// Privacy Lock on.
    public var shownBookmarkCount: Int? {
        isPrivacyLocked || bookmarkCount < 1 ? nil : bookmarkCount
    }

    /// The header: the mode's name, or what is happening to a recording.
    public var titleText: String {
        switch mode {
        case .dictating:
            if isTranscribing { return "Transcribing…" }
            return isPaused ? "Paused" : mode.displayName
        case .completed:
            return completion?.title ?? mode.displayName
        case .meeting:
            if isSavingMeeting { return "Saving Meeting…" }
            return pausedByUser ? "Meeting Paused" : mode.displayName
        case .ambient, .voiceBridge:
            return mode.displayName
        }
    }

    public var titleSymbolName: String {
        mode == .completed ? (completion?.symbolName ?? mode.symbolName) : mode.symbolName
    }

    /// A result at its smallest: it worked, or it did not.
    public var resultMarkSymbolName: String {
        completion?.isSuccess == false ? "xmark" : YapLiveSessionMode.completed.symbolName
    }

    /// The red dot is only shown while a capture is actually taking audio in. The keyboard
    /// voice bridge never shows it: standing by must not look like Ambient recording.
    public var showsLiveDot: Bool {
        isListening && !isPaused && mode != .voiceBridge
    }

    /// The waveform strip is on show: a dictation or a meeting, unless Quick Catch-Up has
    /// taken its place.
    public var showsWaveform: Bool {
        mode.showsWaveform && !showingCatchUp
    }

    /// The bars to draw. A strip that has not been filled yet is drawn flat.
    public var waveformBars: [Double] {
        (waveform ?? .silent).levels
    }

    /// Where the timer counts up from: the start, moved later by the pauses.
    public var timerStart: Date {
        startedAt.addingTimeInterval(max(0, pausedDuration))
    }

    /// "0:42" while the recording is paused; `nil` while its timer runs.
    public var frozenElapsedText: String? {
        frozenElapsed.map(YapLiveActivityFormat.elapsed)
    }

    /// The buttons this state shows, in order.
    public var actions: [YapLiveActivityAction] {
        YapLiveActivityAction.buttons(for: mode, showingCatchUp: showingCatchUp, isPaused: pausedByUser)
    }
}
