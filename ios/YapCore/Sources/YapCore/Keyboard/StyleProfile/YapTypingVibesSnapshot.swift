import Foundation

// What the Vibes tab shows of how the user types: the mix of voice and keys, the rhythm of
// the day, and what Yap has picked up. Worked out on this device from the texting style
// profile. It is not `Codable`: it is for the screen, and is written nowhere.

/// The whole of someone's typing in two or three words.
public enum YapTypingVibe: String, CaseIterable, Hashable, Sendable {
    case voiceFirst
    case swipeNative
    case relaxed
    case crisp
    case balanced

    public var label: String {
        switch self {
        case .voiceFirst: return "Voice-First"
        case .swipeNative: return "Swipe Native"
        case .relaxed: return "Relaxed & Fast"
        case .crisp: return "Crisp & Structured"
        case .balanced: return "Balanced"
        }
    }
}

/// How much Yap has adapted, in counts.
public struct YapStylePersonalization: Equatable, Hashable, Sendable {
    /// Pairs where the user writes the short form and Yap leaves it.
    public let shorthandHabits: Int
    public let swipeTunes: Int
    /// Names, terms and words of the user's own.
    public let personalWords: Int

    public init(shorthandHabits: Int = 0, swipeTunes: Int = 0, personalWords: Int = 0) {
        self.shorthandHabits = max(0, shorthandHabits)
        self.swipeTunes = max(0, swipeTunes)
        self.personalWords = max(0, personalWords)
    }

    /// 0 to 1, for a ring or a bar: a third for each, full at 10 habits, 20 tunes and 50
    /// words. It is a sense of progress, not a measurement.
    public var progress: Double {
        func part(_ count: Int, of full: Int) -> Double { Double(min(count, full)) / Double(full) }
        return (part(shorthandHabits, of: 10) + part(swipeTunes, of: 20) + part(personalWords, of: 50)) / 3
    }
}

public struct YapTypingVibesSnapshot: Equatable, Sendable {
    public let isPrivacyLocked: Bool

    // MARK: Counts

    /// Words typed key by key.
    public let typedWords: Int
    public let swipedWords: Int
    public let dictatedWords: Int
    public let autocorrectAccepts: Int
    public let swipeTunesApplied: Int
    public let shorthandProtectedCount: Int

    // MARK: Yap Ratio

    /// Each 0 to 1. Together 1, or all of them 0 when nothing was written.
    public let dictatedShare: Double
    public let swipedShare: Double
    public let tappedShare: Double

    // MARK: Character

    public let vibe: YapTypingVibe
    public let personalization: YapStylePersonalization
    /// How the user begins a message, likeliest first. Empty when locked.
    public let topOpeners: [String]
    /// The emoji they answer with, likeliest first. Empty when locked.
    public let topReactions: [String]
    /// How many messages they send in a row. `nil` when locked or not known.
    public let typicalBurstLength: Double?

    // MARK: Rhythm

    /// Words by the hour, dictated ones included. Always 24, and all 0 when locked: when
    /// someone is awake and writing is nobody else's business.
    public let hourlyActivity: [Int]
    /// The hour (0 to 23) most is typed or swiped in, and most is dictated in. The earlier
    /// one of two that are level. `nil` when there is none, and when locked.
    public let peakTypingHour: Int?
    public let peakVoiceHour: Int?

    public var totalWords: Int { typedWords + swipedWords + dictatedWords }
    public var vibeLabel: String { vibe.label }
    public var isEmpty: Bool { totalWords == 0 }

    /// Fewer words than this are too few to call anything but balanced.
    static let minimumWordsForVibe = 50

    public init(
        counters: YapTypingDayCounters,
        chatStyle: YapChatStyle? = nil,
        personalization: YapStylePersonalization = YapStylePersonalization(),
        topOpeners: [String] = [],
        topReactions: [String] = [],
        typicalBurstLength: Double? = nil,
        isPrivacyLocked: Bool
    ) {
        self.isPrivacyLocked = isPrivacyLocked
        // Far beyond anyone's month, and small enough to be added up.
        func usable(_ count: Int) -> Int { min(max(count, 0), 1_000_000_000) }
        let typed = usable(counters.typedWords)
        let swiped = usable(counters.swipedWords)
        let dictated = usable(counters.dictatedWords)
        typedWords = typed
        swipedWords = swiped
        dictatedWords = dictated
        autocorrectAccepts = usable(counters.autocorrectAccepts)
        swipeTunesApplied = usable(counters.swipeTunesApplied)
        shorthandProtectedCount = usable(counters.shorthandProtectedCount)

        let total = Double(typed) + Double(swiped) + Double(dictated)
        func share(_ count: Int) -> Double { total > 0 ? min(max(Double(count) / total, 0), 1) : 0 }
        dictatedShare = share(dictated)
        swipedShare = share(swiped)
        tappedShare = share(typed)

        if total < Double(Self.minimumWordsForVibe) {
            vibe = .balanced
        } else if dictatedShare >= 0.5 {
            vibe = .voiceFirst
        } else if swipedShare >= 0.5 {
            vibe = .swipeNative
        } else {
            switch chatStyle {
            case .relaxed: vibe = .relaxed
            case .crisp: vibe = .crisp
            case nil: vibe = .balanced
            }
        }
        self.personalization = personalization

        // Everything below says what was written, or when. None of it is kept when locked.
        self.topOpeners = isPrivacyLocked ? [] : topOpeners
        self.topReactions = isPrivacyLocked ? [] : topReactions
        self.typicalBurstLength = isPrivacyLocked ? nil : typicalBurstLength.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        hourlyActivity = isPrivacyLocked ? [Int](repeating: 0, count: 24) : counters.hourlyActivity.map { max(0, $0) }
        let typing = zip(counters.hourlyActivity, counters.hourlyVoice).map { max(0, $0 - $1) }
        peakTypingHour = isPrivacyLocked ? nil : Self.peak(typing)
        peakVoiceHour = isPrivacyLocked ? nil : Self.peak(counters.hourlyVoice)
    }

    private static func peak(_ hours: [Int]) -> Int? {
        guard let most = hours.max(), most > 0 else { return nil }
        return hours.firstIndex(of: most)
    }
}

/// How the user writes to people, as far as it is known.
public enum YapChatStyle: String, Hashable, Sendable {
    /// Lowercase, no full stops, or a good deal of shorthand.
    case relaxed
    /// Keeps the capitals and full stops, and writes words out.
    case crisp
}

extension YapTextingStyleState {
    func chatStyle(at now: Int) -> YapChatStyle? {
        let chat = fingerprint(.chatSend)
        if chat.relaxedCaps.isOn(at: now) || chat.noPeriod.isOn(at: now) { return .relaxed }
        let short = shorthandHabits(at: now), long = longFormHabits(at: now)
        if short >= 3, short * 2 >= long { return .relaxed }
        if short > 0 { return nil }
        return long >= 3 || chat.relaxedCaps.isKept(at: now) || chat.noPeriod.isKept(at: now) ? .crisp : nil
    }
}

extension YapTypingVibesSnapshot {
    init(state: YapTextingStyleState, isPrivacyLocked: Bool, days: Int, now: Date, calendar: Calendar) {
        let seconds = YapStyleWeight.seconds(now)
        let first = YapTypingDayCounters.firstKey(ofLast: days, now: now, calendar: calendar)
        let today = YapTypingDayCounters.key(for: now, calendar: calendar)
        self.init(
            counters: .total(of: state.days.filter { $0.day >= first && $0.day <= today }),
            chatStyle: state.chatStyle(at: seconds),
            personalization: YapStylePersonalization(
                shorthandHabits: state.shorthandHabits(at: seconds),
                swipeTunes: state.swipeTunes,
                personalWords: state.personalWords
            ),
            topOpeners: isPrivacyLocked ? [] : state.topOpeners(in: .chatSend, limit: 3, at: seconds),
            topReactions: isPrivacyLocked ? [] : state.topReactions(limit: 5, at: seconds),
            typicalBurstLength: state.burst.average > 0 ? state.burst.average : nil,
            isPrivacyLocked: isPrivacyLocked
        )
    }
}
