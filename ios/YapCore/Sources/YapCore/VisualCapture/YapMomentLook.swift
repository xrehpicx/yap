import Foundation

// The Day Look as Yap for iPhone uses it: which days have one, and which look a photo is shown in.
// What a look is, and how it is drawn, is in `Look/`, which Yap for Mac has as well.

/// The two switches a look goes by.
public struct YapLookRules: Equatable, Sendable {
    /// "Day Look". Off, every photo is shown as it is, and none is given a look.
    public var isOn: Bool
    /// "Look Off for Documents".
    public var staysOffDocuments: Bool

    public init(isOn: Bool = true, staysOffDocuments: Bool = true) {
        self.isOn = isOn
        self.staysOffDocuments = staysOffDocuments
    }

    public init(_ settings: YapSettings) {
        self.init(isOn: settings.dayLookEnabled, staysOffDocuments: settings.lookOffForDocuments)
    }
}

public extension YapVisualMoment {
    /// There is something written on it: its kind says so, a page was found in it, or text was read.
    ///
    /// - Parameter words: those of a locked moment that is open, whose record has none.
    func isDocument(words: YapSealedWords? = nil) -> Bool {
        YapLookBypass.isDocument(
            kind: kind.rawValue, subject: (subject ?? words?.subject)?.rawValue, hasPage: page != nil,
            hasText: trimmedOCRText != nil || words?.ocrText?.contains { !$0.isWhitespace } == true)
    }

    /// How it is shown. `nil` for one that has no look, and while "Day Look" is off.
    func lookState(_ rules: YapLookRules, words: YapSealedWords? = nil) -> YapLookState? {
        guard rules.isOn, let look else { return nil }
        return YapLookBypass.state(
            of: look, isDocument: isDocument(words: words), staysOffDocuments: rules.staysOffDocuments)
    }

    /// The look to draw it in, or `nil` to draw the photo as it is.
    func drawnLook(_ rules: YapLookRules, words: YapSealedWords? = nil) -> YapLookRecipe? {
        guard case .look = lookState(rules, words: words) else { return nil }
        return look
    }

    /// The look as it goes to the Mac, with this iPhone's word on whether it is of something
    /// written: the Mac knows neither what Scan saw nor the switch.
    func sentLook(staysOffDocuments: Bool = true) -> YapLookRecipe? {
        guard var look else { return nil }
        look.isDocument = isDocument() && staysOffDocuments
        return look
    }
}

public extension YapDayLook.Day {
    /// The user's own moods when there are any, and otherwise everybody's.
    init(_ day: YapVibesDay) {
        var moods: [String: Double] = [:]
        for share in day.moods.isEmpty ? day.conversationMoods : day.moods { moods[share.mood] = share.fraction }
        if moods.isEmpty, let mood = day.dominantMood { moods[mood] = 1 }
        self.init(
            day: day.date, chillScore: day.chillScore, moods: moods,
            accent: day.palette.map { [$0.accent.r, $0.accent.g, $0.accent.b] })
    }
}

/// Leave to use a look, which is made from the day's Vibes: Privacy Lock is off, and every saved copy
/// of the settings says so. Two that are equal mean that it was not on in between either.
public struct YapLookPermit: Equatable, Sendable {
    let generation: UInt64
    let locksSeen: Int
}

/// The look of a photo or a clip that is being taken, as it was when the shutter was pressed. It is
/// some time before what was taken can be stored, and Privacy Lock can come on meanwhile.
public struct YapCaptureLook: Equatable, Sendable {
    private let look: YapLookRecipe?
    private let permit: YapLookPermit?

    public init(_ look: YapLookRecipe?, permit: YapLookPermit?) {
        self.look = permit == nil ? nil : look
        self.permit = permit
    }

    /// For what was taken with nobody asking about Privacy Lock. It never has a look, whatever the
    /// lock says by the time it is stored.
    public static let unattested = YapCaptureLook(nil, permit: nil)

    /// What is stored with it. `nil` when Privacy Lock is on by now, or was at any time since the
    /// shutter was pressed.
    ///
    /// - Parameter permit: asked for now, right before it is stored.
    public func look(under permit: YapLookPermit?) -> YapLookRecipe? {
        guard let permit, permit == self.permit else { return nil }
        return look
    }
}

public extension YapLockedCaptureFile {
    /// None, for a photo and for a clip. The locked camera only knows of Privacy Lock what Yap last told
    /// it, so that it is off as Yap takes the file in says nothing of when it was taken.
    var shutterLook: YapCaptureLook { .unattested }
}

public extension YapSharedStore {
    /// `nil` while Privacy Lock is on or there is no telling: settings that are missing, cannot be
    /// read or do not agree count as locked (`isPrivacyLockConfirmedOff`).
    ///
    /// - Parameter locksSeen: how often the app itself saw the lock go on. One that could not be
    ///   saved counts too, and the saved settings know nothing of it.
    func lookPermit(locksSeen: Int = 0) -> YapLookPermit? {
        guard case .off(let generation) = savedPrivacyLock() else { return nil }
        return YapLookPermit(generation: generation, locksSeen: locksSeen)
    }
}

/// The looks there are to choose from.
public enum YapLookStrip {
    /// Days before today that are looked at.
    public static let daysBack = 7

    /// The look of today and of each of the seven days before it that has one, newest first. None
    /// under Privacy Lock, which hides Vibes and everything made from them.
    public static func looks(
        days: [YapVibesDay], now: Date = Date(), calendar: Calendar, isPrivacyLocked: Bool, rules: YapLookRules = YapLookRules()
    ) -> [YapLookRecipe] {
        guard !isPrivacyLocked, rules.isOn else { return [] }
        return (0...daysBack).compactMap { back in
            guard let date = calendar.date(byAdding: .day, value: -back, to: now) else { return nil }
            let key = YapVibesDates.dayKey(for: date, calendar: calendar)
            return days.first { $0.date == key }.flatMap { YapDayLook.recipe(for: YapDayLook.Day($0)) }
        }
    }

    /// How lively it was around a clip, from what was heard while it ran and just before. `nil`
    /// when nothing was.
    public static func liveliness(turns: [YapTranscriptTurn], from start: Date, seconds: Double) -> Double? {
        let lead: TimeInterval = 20
        let length = max(0, seconds.isFinite ? seconds : 0)
        let from = start.addingTimeInterval(-lead), to = start.addingTimeInterval(length)
        let heard = turns.filter { $0.duplicateOfTurnID == nil && $0.timestamp >= from && $0.timestamp <= to }
        return YapRoomLook.liveliness(
            words: heard.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count },
            speakers: Set(heard.map(\.speaker)).count,
            laughs: heard.filter { $0.soundTags.contains(.laughter) || $0.soundTags.contains(.applause) }.count,
            seconds: length + lead)
    }
}
