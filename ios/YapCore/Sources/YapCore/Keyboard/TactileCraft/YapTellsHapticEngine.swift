import Foundation

// Tells: what a keyboard with no letters on it says through the fingertip. A key going down
// is soft, a key coming up is crisp, a word autocorrect changed is two ticks, and a word
// nobody knows is a dull thud. This decides what is felt and when; the keyboard extension
// owns the feedback generators and plays what comes out.

// MARK: - Signals

/// One thing to feel. Every intensity is above 0 and at most 1.
public enum YapTellSignal: Equatable, Hashable, Sendable {
    /// A key went down.
    case keyDownSoft(intensity: Double)
    /// The key came back up.
    case keyUpCrisp(intensity: Double)
    /// Autocorrect changed the word: a tick, and a second one `secondDelayMs` later.
    case autocorrectDoubleTick(firstIntensity: Double, secondDelayMs: Int, secondIntensity: Double)
    /// Space left a word alone that is in no dictionary.
    case unknownWordThud(intensity: Double)
    /// Tape's ribbon passed a checkpoint.
    case tapeDetent(intensity: Double)
    /// Stretch added or took away a character.
    case stretchTick(intensity: Double)
    /// Tape would not touch the text: the app changed it since.
    case hostDivergedThud(intensity: Double)
}

// MARK: - Policy

/// How strongly tells are felt.
///
/// The raw values are those of the keyboard's haptic profile, so one is made from the other
/// with `YapTellsHapticProfile(rawValue:)`.
public enum YapTellsHapticProfile: String, CaseIterable, Codable, Sendable {
    case off
    case whisper
    case crisp
    case mechanical

    /// Whether a key is felt coming up. `whisper` is one touch per key and no more.
    public var allowsKeyUp: Bool {
        self == .crisp || self == .mechanical
    }

    var strength: Double {
        switch self {
        case .off: return 0
        case .whisper: return 0.6
        case .crisp: return 1
        case .mechanical: return 1.25
        }
    }
}

/// When tells are felt.
public struct YapTellsPolicy: Equatable, Sendable {
    /// The themes with no letters on their keys, by `YapKeyboardThemeID.rawValue`: Blank,
    /// Glass Blank and Phantom. Raw values, so a theme need not exist in this build.
    public static let blankThemeRawValues: Set<String> = ["blank", "glassBlank", "phantomGlass"]

    public var hapticProfile: YapTellsHapticProfile
    /// The user turned tells on in Settings, whatever the theme.
    public var tellsEnabled: Bool
    /// The theme prints no letters, so tells are on without being asked for.
    public var isBlankTheme: Bool
    /// Off, no key is felt coming up, whatever the profile says.
    public var keyUpEnabled: Bool

    public init(
        hapticProfile: YapTellsHapticProfile = .crisp,
        tellsEnabled: Bool = false,
        isBlankTheme: Bool = false,
        keyUpEnabled: Bool = true
    ) {
        self.hapticProfile = hapticProfile
        self.tellsEnabled = tellsEnabled
        self.isBlankTheme = isBlankTheme
        self.keyUpEnabled = keyUpEnabled
    }

    /// The policy for the keyboard's settings. The haptics master switch stands over the
    /// profile: with it off, nothing is felt.
    public init(
        settings: YapKeyboardRuntimeSettings,
        hapticProfile: YapTellsHapticProfile = .crisp,
        tellsEnabled: Bool = false,
        keyUpEnabled: Bool = true
    ) {
        self.init(
            hapticProfile: settings.hapticFeedbackEnabled ? hapticProfile : .off,
            tellsEnabled: tellsEnabled,
            isBlankTheme: Self.isBlankTheme(rawValue: settings.themeID.rawValue),
            keyUpEnabled: keyUpEnabled
        )
    }

    public static func isBlankTheme(rawValue: String) -> Bool {
        blankThemeRawValues.contains(rawValue)
    }

    /// Keys and words are felt: haptics are on, and the theme is blank or the user asked.
    public var feelsTyping: Bool {
        hapticProfile != .off && (tellsEnabled || isBlankTheme)
    }

    /// Tape and Stretch are felt. They are gestures of their own, on every theme, so only
    /// `off` silences them.
    public var feelsGestures: Bool {
        hapticProfile != .off
    }

    var feelsKeyUp: Bool {
        feelsTyping && keyUpEnabled && hapticProfile.allowsKeyUp
    }
}

// MARK: - Engine

/// What finished a word.
public enum YapTellWordTrigger: String, CaseIterable, Sendable {
    case space
    case punctuation
}

/// Decides what is felt. The same calls always give the same signals: it reads no clock and
/// plays nothing.
///
/// Times are seconds on any clock that only goes forward, such as `UITouch.timestamp`.
///
/// When Space finishes a word, call `wordFinished` before `keyUp`: the key's own up-stroke
/// is then left out, so a double tick is never three.
public struct YapTellsHapticEngine: Sendable {
    /// Keys closer together than this are felt going down only. Up-strokes in between would
    /// smear a fast typist's taps into a buzz.
    public static let fastTypingInterval: TimeInterval = 0.075
    /// Between the two ticks of a correction: far enough apart to be counted as two.
    public static let doubleTickDelayMs = 70
    /// Two clock readings `fastTypingInterval` apart may subtract to a hair less.
    private static let clockTolerance: TimeInterval = 1e-6

    public var policy: YapTellsPolicy

    /// The keys that are down, and how long after the key before it each went down:
    /// `infinity` for the first.
    private var pressed: [String: TimeInterval] = [:]
    private var lastDown: (key: String, time: TimeInterval)?
    private var lastInterval = TimeInterval.infinity
    /// No up-stroke before this: a word's own signal is being felt.
    private var quietUntil = -TimeInterval.infinity

    public init(policy: YapTellsPolicy = YapTellsPolicy()) {
        self.policy = policy
    }

    /// Forgets the keys that are down. For when the keyboard goes away.
    public mutating func reset() {
        self = YapTellsHapticEngine(policy: policy)
    }

    // MARK: Keys

    /// - Parameter key: anything that tells this key from the others that may be down.
    public mutating func keyDown(_ key: String, at time: TimeInterval) -> YapTellSignal? {
        if time.isFinite {
            // A clock that went back reads as no time at all, which only keeps things quiet.
            lastInterval = lastDown.map { max(0, time - $0.time) } ?? .infinity
            lastDown = (key, time)
        }
        pressed[key] = lastInterval
        guard policy.feelsTyping else { return nil }
        return .keyDownSoft(intensity: scaled(0.45))
    }

    /// `nil` in fast typing: when this key or the latest came less than
    /// `fastTypingInterval` after the one before, or another key went down that recently.
    public mutating func keyUp(_ key: String, at time: TimeInterval) -> YapTellSignal? {
        guard let interval = pressed.removeValue(forKey: key), time.isFinite else { return nil }
        guard policy.feelsKeyUp, time >= quietUntil else { return nil }
        guard !Self.isFast(interval), !Self.isFast(lastInterval) else { return nil }
        if let lastDown, lastDown.key != key, Self.isFast(time - lastDown.time) { return nil }
        return .keyUpCrisp(intensity: scaled(0.35))
    }

    /// The touch was cancelled or became a gesture: the key is up and nothing is felt.
    public mutating func keyCancelled(_ key: String) {
        pressed[key] = nil
    }

    private static func isFast(_ interval: TimeInterval) -> Bool {
        interval < fastTypingInterval - clockTolerance
    }

    // MARK: Words

    /// A word was finished.
    ///
    /// - Parameters:
    ///   - typed: the word as the user typed it.
    ///   - committed: the word as it stands in the text now.
    ///   - isKnown: the word typed is in a dictionary or one the keyboard has learned.
    /// - Returns: two ticks when the word was changed. A thud when Space left an unknown word
    ///   as it was; punctuation after one is not remarked on. Otherwise `nil`.
    public mutating func wordFinished(
        typed: String, committed: String, isKnown: Bool, trigger: YapTellWordTrigger, at time: TimeInterval
    ) -> YapTellSignal? {
        guard policy.feelsTyping, !typed.isEmpty else { return nil }
        if Self.plainApostrophes(typed) != Self.plainApostrophes(committed) {
            keepQuiet(from: time, for: Double(Self.doubleTickDelayMs) / 1000 + Self.fastTypingInterval)
            return .autocorrectDoubleTick(
                firstIntensity: scaled(0.7),
                secondDelayMs: Self.doubleTickDelayMs,
                secondIntensity: scaled(0.9)
            )
        }
        guard trigger == .space, !isKnown else { return nil }
        keepQuiet(from: time, for: Self.fastTypingInterval)
        return .unknownWordThud(intensity: scaled(0.5))
    }

    private mutating func keepQuiet(from time: TimeInterval, for duration: TimeInterval) {
        guard time.isFinite else { return }
        quietUntil = time + duration
    }

    /// A curly apostrophe for a straight one is smart punctuation, not a changed word.
    private static func plainApostrophes(_ word: String) -> String {
        word.replacingOccurrences(of: "’", with: "'")
    }

    // MARK: Gestures

    public func tapeDetent() -> YapTellSignal? {
        policy.feelsGestures ? .tapeDetent(intensity: scaled(0.5)) : nil
    }

    public func stretchTick() -> YapTellSignal? {
        policy.feelsGestures ? .stretchTick(intensity: scaled(0.4)) : nil
    }

    public func hostDiverged() -> YapTellSignal? {
        policy.feelsGestures ? .hostDivergedThud(intensity: scaled(0.7)) : nil
    }

    private func scaled(_ intensity: Double) -> Double {
        min(intensity * policy.hapticProfile.strength, 1)
    }
}
