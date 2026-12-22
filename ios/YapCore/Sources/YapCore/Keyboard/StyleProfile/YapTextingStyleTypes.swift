import Foundation

// The small types the texting style profile is spoken to in, and the one kind of number it
// remembers: a weight that fades.

// MARK: - Gate

/// Whether anything may be learned right now, and whether anything learned may be shown.
///
/// Yap Keyboard sets it on the profile whenever the field, Privacy Lock or the learning
/// switch changes. A profile starts out `.closed`: one nobody has told about the field it
/// is in learns nothing.
public struct YapStyleLearningGate: Equatable, Hashable, Sendable {
    /// A password, a code, a phone pad: nothing typed here may be remembered.
    public var isSensitiveField: Bool
    public var isPrivacyLocked: Bool
    /// The user's own switch for learning.
    public var learningEnabled: Bool

    public init(isSensitiveField: Bool, isPrivacyLocked: Bool, learningEnabled: Bool) {
        self.isSensitiveField = isSensitiveField
        self.isPrivacyLocked = isPrivacyLocked
        self.learningEnabled = learningEnabled
    }

    /// The gate for a field Yap Keyboard has a policy for. A field that is not prose (a web
    /// address, an email address) counts as sensitive: `allowsLearning` is off there.
    public init(policy: YapKeyboardPrivacyPolicy, isPrivacyLocked: Bool, learningEnabled: Bool) {
        self.init(
            isSensitiveField: policy.isRestricted || !policy.allowsLearning,
            isPrivacyLocked: isPrivacyLocked,
            learningEnabled: learningEnabled
        )
    }

    /// Learns nothing. What was learned before can still be read.
    public static let closed = YapStyleLearningGate(
        isSensitiveField: false, isPrivacyLocked: false, learningEnabled: false
    )
    public static let open = YapStyleLearningGate(
        isSensitiveField: false, isPrivacyLocked: false, learningEnabled: true
    )

    public var allowsLearning: Bool {
        learningEnabled && !isSensitiveField && !isPrivacyLocked
    }

    /// Words, openers and emoji the user has used may be put on screen.
    public var allowsPersonalText: Bool {
        !isSensitiveField && !isPrivacyLocked
    }
}

// MARK: - Buckets

/// The kind of field, told by what its Return key does. How someone writes in a chat says
/// nothing about how they write a note, so each kind is learned on its own.
public enum YapFieldStyleBucket: String, CaseIterable, Codable, Hashable, Sendable {
    /// Return sends: a message.
    case chatSend
    /// Return starts a new line, or moves on: notes, mail, forms.
    case composeReturn
    /// Return looks something up or goes somewhere.
    case searchGo

    public init(returnKeyType: YapReturnKeyType, keyboardType: YapKeyboardType = .default) {
        switch returnKeyType.resolved(for: keyboardType) {
        case .send:
            self = .chatSend
        case .search, .google, .yahoo, .go, .route:
            self = .searchGo
        case .default, .join, .next, .done, .emergencyCall, .continue:
            self = .composeReturn
        }
    }
}

// MARK: - Punctuation and capitals

/// What the user did about a capital or a full stop.
///
/// Only taking back something Yap did can turn a habit on. The passive ones keep a habit
/// alive once it is on, or speak against it.
public enum YapPunctuationStyleEvent: CaseIterable, Hashable, Sendable {
    /// Deleted the letter Yap capitalized, or switched Shift off before typing it.
    case deletedAutoCapital
    /// Went on typing after a capital Yap put in.
    case keptAutoCapital
    /// Began a sentence in lowercase while Yap was leaving capitals alone.
    case typedLowercaseStart
    /// Pressed Shift to begin a sentence with a capital.
    case typedCapitalStart
    /// Deleted the full stop two spaces had become.
    case deletedDoubleSpacePeriod
    case keptDoubleSpacePeriod
    /// Sent a message with no full stop at its end.
    case sentWithoutPeriod
    /// Typed a full stop by hand at the end of a message.
    case typedTrailingPeriod
}

// MARK: - Score boosts

/// Whose scores a boost is added to. The two are on different scales.
public enum YapStyleScoreChannel: Sendable {
    /// `YapKeyboardEditDistance.score`, 0 to 1.
    case quickType
    /// `YapGlideCandidate.score`.
    case swipe

    /// The most a boost can be. Less than `YapKeyboardEditDistance.autoApplyMargin` and
    /// `YapGlideDecoder.followerBonus`: a habit settles a close call and never overrules a
    /// clear one.
    public var maximumBoost: Double {
        switch self {
        case .quickType: return 0.15
        case .swipe: return 0.45
        }
    }
}

// MARK: - Weights that fade

/// How often something was done, with old times counting for less: it halves every
/// half-life. Kept to thousandths and whole seconds, so it is the same read back from disk.
struct YapStyleWeight: Codable, Equatable, Sendable {
    static let maximum = 16.0

    private(set) var weight: Double
    /// Seconds since 1970.
    private(set) var updatedAt: Int

    init(weight: Double = 0, updatedAt: Int = 0) {
        self.weight = Self.clean(weight)
        self.updatedAt = Self.clean(updatedAt)
    }

    func value(at now: Int, halfLife: Double) -> Double {
        // A clock set back makes nothing negative or larger than it was.
        let elapsed = max(0, now - updatedAt)
        return weight * pow(0.5, Double(elapsed) / halfLife)
    }

    mutating func add(_ amount: Double, at now: Int, halfLife: Double, cap: Double) {
        weight = Self.clean(min(value(at: now, halfLife: halfLife) + amount, cap))
        updatedAt = now
    }

    mutating func scale(by factor: Double) {
        weight = Self.clean(weight * factor)
    }

    /// A time still to come, from a clock that was wrong, would never fade.
    mutating func forgetFuture(now: Int) {
        updatedAt = min(updatedAt, now)
    }

    static func seconds(_ date: Date) -> Int {
        let seconds = date.timeIntervalSince1970
        return seconds.isFinite ? clean(Int(min(max(seconds, 0), 4_000_000_000))) : 0
    }

    private static func clean(_ weight: Double) -> Double {
        guard weight.isFinite else { return 0 }
        return (min(max(weight, 0), maximum) * 1_000).rounded() / 1_000
    }

    private static func clean(_ seconds: Int) -> Int {
        min(max(seconds, 0), 4_000_000_000)
    }

    // `[weight, seconds]`. Anything else is a weight of nothing, which is dropped on its own.
    init(from decoder: Decoder) throws {
        guard var list = try? decoder.unkeyedContainer(),
              let weight = try? list.decode(Double.self),
              let seconds = try? list.decode(Int.self)
        else {
            self.init()
            return
        }
        self.init(weight: weight, updatedAt: seconds)
    }

    func encode(to encoder: Encoder) throws {
        var list = encoder.unkeyedContainer()
        try list.encode(weight)
        try list.encode(updatedAt)
    }
}

extension Dictionary where Value == YapStyleWeight {
    /// Adds to `key`. When that makes one too many, the faintest of the others goes.
    mutating func strengthen(_ key: Key, by amount: Double, at now: Int, halfLife: Double, cap: Double, limit: Int) {
        self[key, default: YapStyleWeight()].add(amount, at: now, halfLife: halfLife, cap: cap)
        while count > limit, let faintest = lazy.filter({ $0.key != key })
            .min(by: { $0.value.value(at: now, halfLife: halfLife) < $1.value.value(at: now, halfLife: halfLife) }) {
            removeValue(forKey: faintest.key)
        }
    }

    /// Keeps the `limit` strongest.
    func strongest(_ limit: Int, at now: Int, halfLife: Double) -> Self {
        guard count > limit else { return self }
        let kept = sorted {
            $0.value.value(at: now, halfLife: halfLife) > $1.value.value(at: now, halfLife: halfLife)
        }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

extension Dictionary where Key == String, Value == YapStyleWeight {
    /// Strongest first, and in a fixed order when two are level.
    func ranked(at now: Int, halfLife: Double, minimum: Double) -> [(key: String, value: Double)] {
        map { (key: $0.key, value: $0.value.value(at: now, halfLife: halfLife)) }
            .filter { $0.value >= minimum }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
    }
}
