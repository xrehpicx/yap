import Foundation

// How long it takes from starting a dictation to sending it. Only times, a word count and
// how it was sent are measured here. No text ever reaches this file: callers pass lengths.
//
// The Mac app keeps the same record: `native/Sources/yap-helper/DictationSendLatencyTracker.swift`.

/// How Yap could tell that a dictation was sent.
public enum YapDictationSendSignal: String, Codable, CaseIterable, Sendable {
    case returnKey
    case cmdReturn
    /// The app emptied the field by itself: its own Send button was tapped.
    case hostFieldCleared
    /// Yap pressed Return after the text.
    case voiceAutoSend
}

/// The clock the times are taken from. It never goes backward and keeps counting while the
/// device is asleep, so a draft left overnight is not mistaken for one sent in seconds.
public enum YapDictationSendClock {
    public static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// One dictation that was sent. Numbers only.
public struct YapDictationSendSample: Codable, Equatable, Identifiable, Sendable {
    /// A dictation sent later than this after it started is not counted.
    public static let maximumTotalSeconds: Double = 600
    /// Nor is one that sat in the field longer than this.
    public static let maximumReviewSeconds: Double = 90

    public let id: UUID
    public let recordedAt: Date
    /// Dictation start until the final text was in the field.
    public let startToDeliveredSeconds: Double
    /// Text in the field until it was sent.
    public let deliveredToSendSeconds: Double
    public let startToSendSeconds: Double
    public let wordCount: Int
    public let editedBeforeSend: Bool
    public let sendSignal: YapDictationSendSignal
    public let platform: String

    /// From three readings of `YapDictationSendClock`. `nil` when they are not in order, not
    /// numbers, or further apart than a dictation somebody meant to send.
    public init?(
        id: UUID = UUID(),
        recordedAt: Date,
        startedAt: Double,
        deliveredAt: Double,
        sentAt: Double,
        wordCount: Int,
        editedBeforeSend: Bool,
        sendSignal: YapDictationSendSignal,
        platform: String = "ios"
    ) {
        guard startedAt.isFinite, deliveredAt.isFinite, sentAt.isFinite, startedAt >= 0 else { return nil }
        self.id = id
        self.recordedAt = recordedAt
        self.startToDeliveredSeconds = deliveredAt - startedAt
        self.deliveredToSendSeconds = sentAt - deliveredAt
        self.startToSendSeconds = sentAt - startedAt
        self.wordCount = wordCount
        self.editedBeforeSend = editedBeforeSend
        self.sendSignal = sendSignal
        self.platform = platform
        guard isValid else { return nil }
    }

    /// Also asked of what is read back from disk.
    var isValid: Bool {
        let times = [startToDeliveredSeconds, deliveredToSendSeconds, startToSendSeconds]
        return times.allSatisfy { $0.isFinite && $0 >= 0 }
            && startToSendSeconds > 0
            && startToSendSeconds <= Self.maximumTotalSeconds
            && deliveredToSendSeconds <= Self.maximumReviewSeconds
            && abs(startToDeliveredSeconds + deliveredToSendSeconds - startToSendSeconds) < 0.001
            && wordCount >= 0
            && recordedAt.timeIntervalSinceReferenceDate.isFinite
            && ["ios", "macos"].contains(platform)
    }
}

/// The figures for one stretch of time. Everything but the count is `nil` when nothing was
/// sent in it: there is no average of nothing.
public struct YapDictationSendLatencyStats: Codable, Equatable, Sendable {
    public var sampleCount = 0
    public var averageStartToSendSeconds: Double?
    public var medianStartToSendSeconds: Double?
    public var p90StartToSendSeconds: Double?
    /// Speaking, and Yap turning it into text.
    public var averageDeliverySeconds: Double?
    /// Reading it over, and changing it, before sending.
    public var averageReviewToSendSeconds: Double?
    /// From 0 to 1: how many were sent just as Yap wrote them.
    public var uneditedSendRate: Double?

    public init() {}

    public init(samples: [YapDictationSendSample]) {
        guard !samples.isEmpty else { return }
        let count = Double(samples.count)
        let totals = samples.map(\.startToSendSeconds).sorted()
        let middle = totals.count / 2
        sampleCount = samples.count
        averageStartToSendSeconds = totals.reduce(0, +) / count
        medianStartToSendSeconds = totals.count.isMultiple(of: 2)
            ? (totals[middle - 1] + totals[middle]) / 2
            : totals[middle]
        // The nearest rank: a time that was really measured. In whole numbers, because
        // 0.9 × 10 as a `Double` can round up to the next one.
        p90StartToSendSeconds = totals[(totals.count * 9 + 9) / 10 - 1]
        averageDeliverySeconds = samples.map(\.startToDeliveredSeconds).reduce(0, +) / count
        averageReviewToSendSeconds = samples.map(\.deliveredToSendSeconds).reduce(0, +) / count
        uneditedSendRate = Double(samples.filter { !$0.editedBeforeSend }.count) / count
    }
}

public struct YapDictationSendLatencySummary: Codable, Equatable, Sendable {
    public var today = YapDictationSendLatencyStats()
    public var last7Days = YapDictationSendLatencyStats()
    public var last30Days = YapDictationSendLatencyStats()
    /// Everything that is kept: `YapDictationSendLatencyStore.retentionDays`.
    public var allTime = YapDictationSendLatencyStats()

    public init() {}

    public init(samples: [YapDictationSendSample], now: Date = Date(), calendar: Calendar = .current) {
        func since(_ start: Date) -> YapDictationSendLatencyStats {
            YapDictationSendLatencyStats(samples: samples.filter { $0.recordedAt >= start && $0.recordedAt <= now })
        }
        today = since(calendar.startOfDay(for: now))
        last7Days = since(now.addingTimeInterval(-7 * 86_400))
        last30Days = since(now.addingTimeInterval(-30 * 86_400))
        allTime = YapDictationSendLatencyStats(samples: samples)
    }

    public var sampleCount: Int { allTime.sampleCount }
    public var averageStartToSendSeconds: Double? { allTime.averageStartToSendSeconds }
    public var medianStartToSendSeconds: Double? { allTime.medianStartToSendSeconds }
    public var p90StartToSendSeconds: Double? { allTime.p90StartToSendSeconds }
    public var averageDeliverySeconds: Double? { allTime.averageDeliverySeconds }
    public var averageReviewToSendSeconds: Double? { allTime.averageReviewToSendSeconds }
    public var uneditedSendRate: Double? { allTime.uneditedSendRate }
}

/// Follows one dictation from its start to its send.
///
/// Every time passed in is a reading of `YapDictationSendClock`. Whatever is not certainly a
/// send is dropped, and the draft with it: a missing sample does the average no harm, a wrong
/// one does.
public struct YapDictationSendSessionTracker: Sendable {
    /// For this long after the keyboard changes the text, an app may still report the text
    /// from before. An empty field is not believed until it has been.
    public static let hostSettleSeconds: Double = 0.35

    private struct Draft {
        var startedAt: Double
        var deliveredAt: Double
        var wordCount: Int
        var isEdited = false
        /// The latest event of any kind. One from before it means the clock cannot be trusted.
        var latestAt: Double
        var lastOwnEditAt: Double
        /// The app has shown that there is text in the field. Some never do, and an empty
        /// field says nothing in those.
        var hostShowedText = false
        /// Return put a new line in the field, and the app has not shown its text since.
        var awaitsTextAfterNewline = false
        /// The field last read as empty.
        var hostReadsEmpty = false
        /// The field first read as empty then, too soon after an edit to be believed.
        var emptySince: Double?
    }

    private enum State {
        case idle
        case dictating(startedAt: Double)
        case delivered(Draft)
    }

    private var state = State.idle
    private let wallClock: @Sendable () -> Date

    /// Turning it on drops the dictation being followed. While it is on nothing is followed.
    public var isPrivacyLocked = false {
        didSet { if isPrivacyLocked { state = .idle } }
    }

    /// The same, for a field that nothing may be recorded about. See `isSensitive`.
    public var isInSensitiveField = false {
        didSet { if isInSensitiveField { state = .idle } }
    }

    private var isBlocked: Bool { isPrivacyLocked || isInSensitiveField }

    public init(wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.wallClock = wallClock
    }

    /// Whether a field may hold a secret or an identifier: a password, a code, a user name, an
    /// address, a number. The typing policy decides, as it does for everything else that is
    /// written to disk.
    ///
    /// - Parameters:
    ///   - traits: `nil` when the field did not say. It may be a password then, so it is
    ///     treated as one.
    ///   - contentType: the raw value of the field's `UITextContentType`. All of them name
    ///     something in a form, and none a message, so a field that has one is left alone.
    public static func isSensitive(_ traits: YapTextFieldTraits?, contentType: String?) -> Bool {
        guard let traits else { return true }
        return !traits.policy.allowsLearning || contentType?.isEmpty == false
    }

    /// The text is in the field and may still be sent.
    public var isAwaitingSend: Bool {
        if case .delivered = state { return true }
        return false
    }

    /// The field read as empty too soon after an edit. Read it again once
    /// `hostSettleSeconds` have passed, and call `hostDocumentChanged` with what it says.
    public var needsHostRecheck: Bool {
        if case .delivered(let draft) = state { return draft.emptySince != nil }
        return false
    }

    // MARK: The Dictation

    /// A draft that was still waiting to be sent is dropped.
    public mutating func dictationStarted(at time: Double) {
        guard !isBlocked, time.isFinite, time >= 0 else {
            state = .idle
            return
        }
        state = .dictating(startedAt: time)
    }

    public mutating func dictationDelivered(at time: Double, wordCount: Int, insertedCharCount: Int) {
        // Text from anywhere else, such as the Action Button, has no start known here.
        guard case .dictating(let startedAt) = state, !isBlocked,
              time.isFinite, time >= startedAt, time - startedAt <= YapDictationSendSample.maximumTotalSeconds,
              wordCount >= 0, insertedCharCount > 0
        else {
            state = .idle
            return
        }
        state = .delivered(Draft(
            startedAt: startedAt, deliveredAt: time, wordCount: wordCount, latestAt: time, lastOwnEditAt: time
        ))
    }

    // MARK: Before It Is Sent

    /// - Parameter fieldIsNowEmpty: the user took all of the text out again. There is nothing
    ///   left to send.
    public mutating func userEdited(at time: Double, fieldIsNowEmpty: Bool = false) {
        guard var draft = draft(at: time) else { return }
        // Typing into a field that reads as empty may well be the next message.
        guard !fieldIsNowEmpty, !draft.hostReadsEmpty else {
            state = .idle
            return
        }
        draft.isEdited = true
        draft.lastOwnEditAt = time
        state = .delivered(draft)
    }

    /// Return on the keyboard.
    ///
    /// - Parameter returnKeyType: the raw value of the field's `UIReturnKeyType`. In a field
    ///   that did not ask for a Send, Go or Search key, Return only starts a new line, as in
    ///   Messages: that is an edit. ⌘Return sends whatever the field asked for.
    public mutating func returnOrSendKeyPressed(
        at time: Double, isShiftModified: Bool, isCommandModified: Bool, returnKeyType: Int
    ) -> YapDictationSendSample? {
        guard var draft = draft(at: time) else { return nil }
        if !isShiftModified {
            if isCommandModified { return send(draft, at: time, signal: .cmdReturn) }
            if Self.submits(returnKeyType) { return send(draft, at: time, signal: .returnKey) }
        }
        guard !draft.hostReadsEmpty else {
            state = .idle
            return nil
        }
        draft.isEdited = true
        draft.lastOwnEditAt = time
        draft.awaitsTextAfterNewline = true
        state = .delivered(draft)
        return nil
    }

    /// Yap pressed Return itself.
    public mutating func autoSent(at time: Double) -> YapDictationSendSample? {
        guard let draft = draft(at: time) else { return nil }
        return send(draft, at: time, signal: .voiceAutoSend)
    }

    /// The app says the text or the cursor changed, or it was asked again.
    ///
    /// - Parameters:
    ///   - beforeLength: the length of the text before the cursor, a selection included.
    ///   - hadRecentDeleteOrCut: the user may have emptied the field.
    public mutating func hostDocumentChanged(
        at time: Double, beforeLength: Int, afterLength: Int, hadRecentDeleteOrCut: Bool
    ) -> YapDictationSendSample? {
        guard var draft = draft(at: time) else { return nil }
        guard beforeLength == 0, afterLength == 0 else {
            draft.hostShowedText = true
            draft.awaitsTextAfterNewline = false
            draft.hostReadsEmpty = false
            draft.emptySince = nil
            state = .delivered(draft)
            return nil
        }
        // Emptied by hand. After a new line it could be either: some apps report only the
        // line the cursor is on.
        guard !hadRecentDeleteOrCut, !draft.awaitsTextAfterNewline else {
            state = .idle
            return nil
        }
        draft.hostReadsEmpty = true
        guard time - draft.lastOwnEditAt >= Self.hostSettleSeconds else {
            draft.emptySince = draft.emptySince ?? time
            state = .delivered(draft)
            return nil
        }
        guard draft.hostShowedText else {
            draft.emptySince = nil
            state = .delivered(draft)
            return nil
        }
        // The moment it was emptied, not the moment that was certain.
        return send(draft, at: draft.emptySince ?? time, signal: .hostFieldCleared)
    }

    // MARK: Not Sent

    public mutating func fieldOrAppChanged() { state = .idle }
    public mutating func timeoutExpired() { state = .idle }
    public mutating func cancelled() { state = .idle }

    // MARK: Helpers

    /// The draft, if it is still one at `time`. Dropped when it has waited too long, when the
    /// clock went backward, and under Privacy Lock.
    private mutating func draft(at time: Double) -> Draft? {
        guard case .delivered(var draft) = state else { return nil }
        guard !isBlocked, time.isFinite, time >= draft.latestAt,
              time - draft.deliveredAt <= YapDictationSendSample.maximumReviewSeconds
        else {
            state = .idle
            return nil
        }
        draft.latestAt = time
        return draft
    }

    private mutating func send(_ draft: Draft, at time: Double, signal: YapDictationSendSignal) -> YapDictationSendSample? {
        state = .idle
        return YapDictationSendSample(
            recordedAt: wallClock(),
            startedAt: draft.startedAt,
            deliveredAt: draft.deliveredAt,
            sentAt: time,
            wordCount: draft.wordCount,
            editedBeforeSend: draft.isEdited,
            sendSignal: signal
        )
    }

    /// Whether Return acts on the text. `default` starts a new line, `next` moves on to
    /// another field and `done` puts the keyboard away.
    private static func submits(_ returnKeyType: Int) -> Bool {
        switch YapReturnKeyType(uiReturnKeyTypeRawValue: returnKeyType) {
        case .go, .google, .join, .route, .search, .send, .yahoo, .emergencyCall, .continue: return true
        case .default, .next, .done: return false
        }
    }
}
