import AppKit
import Carbon.HIToolbox
import Foundation

// How long it takes from starting a dictation to sending it. Only times, a word count and
// how it was sent are measured here. No text ever reaches this file: callers pass lengths.
//
// Yap for iPhone keeps the same record, in the same format:
// `ios/YapCore/Sources/YapCore/Metrics/YapDictationSendLatencyTracker.swift`.

/// How Yap could tell that a dictation was sent.
enum DictationSendSignal: String, Codable, CaseIterable, Sendable {
    case returnKey
    case cmdReturn
    /// The app emptied the field by itself: its own Send button was tapped.
    case hostFieldCleared
    /// Yap pressed Return after the text.
    case voiceAutoSend
}

/// The clock the times are taken from. It never goes backward and keeps counting while the
/// device is asleep, so a draft left overnight is not mistaken for one sent in seconds.
enum DictationSendClock {
    static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// One dictation that was sent. Numbers only.
struct DictationSendSample: Codable, Equatable, Identifiable, Sendable {
    /// A dictation sent later than this after it started is not counted.
    static let maximumTotalSeconds: Double = 600
    /// Nor is one that sat in the field longer than this.
    static let maximumReviewSeconds: Double = 90

    let id: UUID
    let recordedAt: Date
    /// Dictation start until the final text was in the field.
    let startToDeliveredSeconds: Double
    /// Text in the field until it was sent.
    let deliveredToSendSeconds: Double
    let startToSendSeconds: Double
    let wordCount: Int
    let editedBeforeSend: Bool
    let sendSignal: DictationSendSignal
    let platform: String

    /// From three readings of `DictationSendClock`. `nil` when they are not in order, not
    /// numbers, or further apart than a dictation somebody meant to send.
    init?(
        id: UUID = UUID(),
        recordedAt: Date,
        startedAt: Double,
        deliveredAt: Double,
        sentAt: Double,
        wordCount: Int,
        editedBeforeSend: Bool,
        sendSignal: DictationSendSignal,
        platform: String = "macos"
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
struct DictationSendLatencyStats: Codable, Equatable, Sendable {
    var sampleCount = 0
    var averageStartToSendSeconds: Double?
    var medianStartToSendSeconds: Double?
    var p90StartToSendSeconds: Double?
    /// Speaking, and Yap turning it into text.
    var averageDeliverySeconds: Double?
    /// Reading it over, and changing it, before sending.
    var averageReviewToSendSeconds: Double?
    /// From 0 to 1: how many were sent just as Yap wrote them.
    var uneditedSendRate: Double?

    init() {}

    init(samples: [DictationSendSample]) {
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

struct DictationSendLatencySummary: Codable, Equatable, Sendable {
    var today = DictationSendLatencyStats()
    var last7Days = DictationSendLatencyStats()
    var last30Days = DictationSendLatencyStats()
    /// Everything that is kept: `DictationSendLatencyStore.retentionDays`.
    var allTime = DictationSendLatencyStats()

    init() {}

    init(samples: [DictationSendSample], now: Date = Date(), calendar: Calendar = .current) {
        func since(_ start: Date) -> DictationSendLatencyStats {
            DictationSendLatencyStats(samples: samples.filter { $0.recordedAt >= start && $0.recordedAt <= now })
        }
        today = since(calendar.startOfDay(for: now))
        last7Days = since(now.addingTimeInterval(-7 * 86_400))
        last30Days = since(now.addingTimeInterval(-30 * 86_400))
        allTime = DictationSendLatencyStats(samples: samples)
    }

    var sampleCount: Int { allTime.sampleCount }
    var averageStartToSendSeconds: Double? { allTime.averageStartToSendSeconds }
    var medianStartToSendSeconds: Double? { allTime.medianStartToSendSeconds }
    var p90StartToSendSeconds: Double? { allTime.p90StartToSendSeconds }
    var averageDeliverySeconds: Double? { allTime.averageDeliverySeconds }
    var averageReviewToSendSeconds: Double? { allTime.averageReviewToSendSeconds }
    var uneditedSendRate: Double? { allTime.uneditedSendRate }
}

/// A key that went on to the app in front, as the hotkey's event tap saw it.
struct DictationSendKeyPress: Equatable, Sendable {
    var keyCode: Int
    var flags: CGEventFlags = []
    var isRepeat = false
    /// Yap pressed it, not the user.
    var isSynthetic = false
}

/// What a key means for a dictation that is waiting to be sent.
enum DictationSendKeyMeaning: Equatable, Sendable {
    case send(DictationSendSignal)
    case edit
    case deleteCharacter
    case deleteWord
    case selectAll
    /// Moves to another conversation, tab or page, or throws the draft away.
    case leave
    case nothing

    /// Apps where Return is a new line in a document or an email, and nothing is sent by it.
    /// ⌘Return still counts.
    static let newlineApps: Set<String> = [
        "com.apple.TextEdit", "com.apple.Notes", "com.apple.mail", "com.apple.iWork.Pages",
        "com.apple.dt.Xcode", "com.microsoft.Word", "com.microsoft.Outlook", "md.obsidian",
    ]

    static func of(_ key: DictationSendKeyPress, bundleID: String?) -> Self {
        let command = key.flags.contains(.maskCommand)
        let control = key.flags.contains(.maskControl)
        let option = key.flags.contains(.maskAlternate)
        switch key.keyCode {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // Return held down is not pressed again.
            if key.isRepeat { return .nothing }
            if key.flags.contains(.maskShift) || option || control { return .edit }
            if command { return .send(.cmdReturn) }
            return bundleID.map(newlineApps.contains) == true ? .edit : .send(.returnKey)
        case kVK_Delete, kVK_ForwardDelete:
            // ⌘Delete takes the whole line.
            return command ? .leave : (option || control ? .deleteWord : .deleteCharacter)
        case kVK_Tab:
            return control ? .leave : .nothing
        case kVK_Escape, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End,
             kVK_PageUp, kVK_PageDown, kVK_Help, kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
             kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20:
            return .nothing
        default:
            break
        }
        if command {
            switch key.keyCode {
            case kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_B, kVK_ANSI_I, kVK_ANSI_U: return .edit
            case kVK_ANSI_A: return .selectAll
            case kVK_ANSI_C, kVK_ANSI_S, kVK_ANSI_Equal, kVK_ANSI_Minus, kVK_ANSI_0: return .nothing
            // Taking a screenshot.
            case kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5: return key.flags.contains(.maskShift) ? .nothing : .leave
            // Spotlight, Find, a jump to another channel: Return means something else there.
            default: return .leave
            }
        }
        if control {
            switch key.keyCode {
            // In a terminal these drop the line.
            case kVK_ANSI_C, kVK_ANSI_U: return .leave
            case kVK_ANSI_H, kVK_ANSI_D: return .deleteCharacter
            case kVK_ANSI_W: return .deleteWord
            case kVK_ANSI_K, kVK_ANSI_Y, kVK_ANSI_T: return .edit
            default: return .nothing
            }
        }
        return .edit
    }
}

/// Follows one dictation from its start to its send.
///
/// Every time passed in is a reading of `DictationSendClock`. Whatever is not certainly a send
/// is dropped, and the draft with it: a missing sample does the average no harm, a wrong one
/// does.
struct DictationSendSessionTracker: Sendable {
    private struct Draft {
        var startedAt: Double
        var deliveredAt: Double
        var wordCount: Int
        var characterCount: Int
        var awaitsAutoSend: Bool
        var isEdited = false
        var isAllSelected = false
        /// How much of the dictation Delete may have taken out again: all of it at 1.
        var deletedShare = 0.0
        /// The latest event of any kind. One from before it means the clock cannot be trusted.
        var latestAt: Double
    }

    private enum State {
        case idle
        case dictating(startedAt: Double)
        case delivered(Draft)
    }

    private var state = State.idle
    private let wallClock: @Sendable () -> Date

    /// Turning it on drops the dictation being followed. While it is on nothing is followed.
    var isPrivacyLocked = false {
        didSet { if isPrivacyLocked { state = .idle } }
    }

    init(wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.wallClock = wallClock
    }

    /// The text is in the field and may still be sent.
    var isAwaitingSend: Bool {
        if case .delivered = state { return true }
        return false
    }

    /// A draft that was still waiting to be sent is dropped.
    mutating func dictationStarted(at time: Double) {
        guard !isPrivacyLocked, time.isFinite, time >= 0 else {
            state = .idle
            return
        }
        state = .dictating(startedAt: time)
    }

    /// - Parameter awaitsAutoSend: Yap is about to press Return, or just has.
    mutating func dictationDelivered(
        at time: Double, wordCount: Int, insertedCharCount: Int, awaitsAutoSend: Bool = false
    ) {
        guard case .dictating(let startedAt) = state, !isPrivacyLocked,
              time.isFinite, time >= startedAt, time - startedAt <= DictationSendSample.maximumTotalSeconds,
              wordCount >= 0, insertedCharCount > 0
        else {
            state = .idle
            return
        }
        state = .delivered(Draft(
            startedAt: startedAt, deliveredAt: time, wordCount: wordCount, characterCount: insertedCharCount,
            awaitsAutoSend: awaitsAutoSend, latestAt: time))
    }

    /// A key reached the app the text is in. Returns the sample when that sent it.
    mutating func keyPressed(_ key: DictationSendKeyPress, at time: Double, bundleID: String?) -> DictationSendSample? {
        guard case .delivered(var draft) = state else { return nil }
        guard !isPrivacyLocked, time.isFinite, time >= draft.latestAt,
              time - draft.deliveredAt <= DictationSendSample.maximumReviewSeconds
        else {
            state = .idle
            return nil
        }
        draft.latestAt = time
        if key.isSynthetic {
            // The paste itself is one of these too.
            guard draft.awaitsAutoSend, key.keyCode == kVK_Return else { return nil }
            return send(draft, at: time, signal: .voiceAutoSend)
        }
        let wasAllSelected = draft.isAllSelected
        draft.isAllSelected = false
        let meaning = DictationSendKeyMeaning.of(key, bundleID: bundleID)
        switch meaning {
        case .send(let signal):
            return send(draft, at: time, signal: signal)
        case .leave:
            state = .idle
            return nil
        case .selectAll:
            draft.isAllSelected = true
        case .nothing:
            break
        case .edit:
            draft.isEdited = true
        case .deleteCharacter:
            draft.isEdited = true
            draft.deletedShare += 1 / Double(draft.characterCount)
        case .deleteWord:
            draft.isEdited = true
            draft.deletedShare += 1 / Double(max(1, draft.wordCount))
        }
        // Nothing of the dictation is left to send. Just under 1, for the rounding.
        let replacedAll = wasAllSelected && meaning != .nothing && meaning != .selectAll
        state = replacedAll || draft.deletedShare > 0.9999 ? .idle : .delivered(draft)
        return nil
    }

    mutating func fieldOrAppChanged() { state = .idle }
    mutating func timeoutExpired() { state = .idle }
    mutating func cancelled() { state = .idle }

    private mutating func send(_ draft: Draft, at time: Double, signal: DictationSendSignal) -> DictationSendSample? {
        state = .idle
        return DictationSendSample(
            recordedAt: wallClock(), startedAt: draft.startedAt, deliveredAt: draft.deliveredAt, sentAt: time,
            wordCount: draft.wordCount, editedBeforeSend: draft.isEdited, sendSignal: signal)
    }
}

/// Whether what has the keyboard is a password field.
enum DictationSendSecureField {
    /// A key waits for this while it is checked, so an app that hangs may not hold it long.
    private static let timeout: Float = 0.1

    /// Also true when the app does not answer: it could be one. An app that answers that it has
    /// no such thing is not one, and for those there is still `IsSecureEventInputEnabled`.
    static func isFocused(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return !saysThereIsNone(result)
        }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        return isSecure { name in
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return (result, value as? String)
        }
    }

    static func isSecure(_ attribute: (String) -> (AXError, String?)) -> Bool {
        [kAXSubroleAttribute, kAXRoleAttribute].contains { name in
            let (result, value) = attribute(name)
            return result == .success ? value == "AXSecureTextField" : !saysThereIsNone(result)
        }
    }

    static func saysThereIsNone(_ result: AXError) -> Bool {
        result == .noValue || result == .attributeUnsupported || result == .notImplemented
    }
}

/// Runs the tracker in the app: which app the text went into, how long to wait, and where a
/// finished sample goes. Main thread only.
final class DictationSendTimer {
    /// What came of the text.
    enum Landing {
        case landed
        /// Pasted into something that may not have been a text field. `deliveryResolved` says.
        case unconfirmed
        case notInserted
    }

    private var tracker: DictationSendSessionTracker
    /// Which start the check of its field belongs to.
    private var startCount = 0
    private var isStartFieldClear = false
    private let now: () -> Double
    private let frontmostPID: () -> pid_t?
    private let isPrivate: () -> Bool
    private let isConfirmedUnlocked: () -> Bool
    private let isSecureInputOn: () -> Bool
    private let isSecureField: (pid_t) -> Bool
    private let checkAtStart: (_ check: @escaping () -> Bool, _ done: @escaping (Bool) -> Void) -> Void
    private let save: (DictationSendSample) -> Void
    private let watchesClicks: Bool

    private var target: (pid: pid_t, bundleID: String?)?
    private var isUnconfirmed = false
    /// Sent before it was known whether the paste had landed.
    private var held: DictationSendSample?
    private var expiry: DispatchWorkItem?
    private var clickMonitor: Any?

    /// - Parameters:
    ///   - isPrivate: nothing may be recorded at the moment.
    ///   - isConfirmedUnlocked: the settings file says so itself. Reads the disk, so it is asked
    ///     at the start and when the text lands, not for every key; `save` asks it once more.
    ///   - isSecureInputOn: some app has asked that nobody sees the keys. As in a password field.
    ///   - isSecureField: whether a password field has the keyboard in that app.
    ///   - checkAtStart: runs that for the start of a dictation, which must not wait for it.
    ///   - watchesClicks: off in tests, which have no window server to ask.
    init(
        now: @escaping () -> Double = DictationSendClock.now,
        wallClock: @escaping @Sendable () -> Date = { Date() },
        frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        isPrivate: @escaping () -> Bool,
        isConfirmedUnlocked: @escaping () -> Bool = { Config.reasonNotToTimeSends() == nil },
        isSecureInputOn: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        isSecureField: @escaping (pid_t) -> Bool = DictationSendSecureField.isFocused,
        checkAtStart: @escaping (@escaping () -> Bool, @escaping (Bool) -> Void) -> Void = { check, done in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = check()
                DispatchQueue.main.async { done(result) }
            }
        },
        watchesClicks: Bool = true,
        save: @escaping (DictationSendSample) -> Void = DictationSendLatencyStore.saveInBackground
    ) {
        self.tracker = DictationSendSessionTracker(wallClock: wallClock)
        self.now = now
        self.frontmostPID = frontmostPID
        self.isPrivate = isPrivate
        self.isConfirmedUnlocked = isConfirmedUnlocked
        self.isSecureInputOn = isSecureInputOn
        self.isSecureField = isSecureField
        self.checkAtStart = checkAtStart
        self.watchesClicks = watchesClicks
        self.save = save
    }

    deinit { stopWaiting() }

    private var isBlocked: Bool { isPrivate() || isSecureInputOn() }

    func started(at time: Double) {
        cancel()
        startCount += 1
        isStartFieldClear = false
        tracker.isPrivacyLocked = isBlocked
        guard !tracker.isPrivacyLocked, let pid = frontmostPID() else { return }
        tracker.dictationStarted(at: time)
        let start = startCount
        checkAtStart({ [isSecureField, isConfirmedUnlocked] in
            isSecureField(pid) || !isConfirmedUnlocked()
        }) { [weak self] isBlocked in
            guard let self, self.startCount == start else { return }
            if isBlocked { self.cancel() } else { self.isStartFieldClear = true }
        }
    }

    /// - Parameter action: what Yap presses after the text, when it does.
    func delivered(_ text: String, landing: Landing, pid: pid_t?, bundleID: String?, action: PostPasteAction? = nil) {
        let deliveredAt = now()
        tracker.isPrivacyLocked = isBlocked
        let sends = action?.action == .pressReturn || action?.action == .pressCmdReturn
        // Undo, Clear and the like do away with the text, or may.
        guard landing != .notInserted, let pid, action == nil || sends,
              // Not known yet is as good as private.
              isStartFieldClear, !tracker.isPrivacyLocked, !isSecureField(pid), isConfirmedUnlocked()
        else {
            cancel()
            return
        }
        tracker.dictationDelivered(
            at: deliveredAt, wordCount: text.split(whereSeparator: \.isWhitespace).count,
            insertedCharCount: text.count, awaitsAutoSend: sends)
        guard tracker.isAwaitingSend else { return }
        target = (pid, bundleID)
        isUnconfirmed = landing == .unconfirmed
        startWaiting()
    }

    /// Whether an `unconfirmed` paste went in after all.
    func deliveryResolved(landed: Bool) {
        guard isUnconfirmed else { return }
        isUnconfirmed = false
        guard landed else {
            cancel()
            return
        }
        if let held, !isBlocked { save(held) }
        held = nil
    }

    /// Called from the event tap for every key, so it returns at once when nothing is waiting.
    func keyPressed(_ key: DictationSendKeyPress) {
        guard tracker.isAwaitingSend, let target else { return }
        guard frontmostPID() == target.pid else {
            tracker.fieldOrAppChanged()
            stopWaiting()
            return
        }
        tracker.isPrivacyLocked = isBlocked
        let sample = tracker.keyPressed(key, at: now(), bundleID: target.bundleID)
        guard !tracker.isAwaitingSend else { return }
        stopWaiting()
        // Asked before the key reaches the app, which may move on to another field with it.
        // Only the key that sends waits for this.
        guard let sample, !isSecureField(target.pid) else { return }
        if isUnconfirmed { held = sample } else { save(sample) }
    }

    func appActivated(pid: pid_t) {
        guard let target, target.pid != pid else { return }
        tracker.fieldOrAppChanged()
        stopWaiting()
    }

    func cancel() {
        tracker.cancelled()
        isUnconfirmed = false
        held = nil
        stopWaiting()
    }

    private func startWaiting() {
        stopWaiting(keepsTarget: true)
        let work = DispatchWorkItem { [weak self] in
            self?.tracker.timeoutExpired()
            self?.stopWaiting()
        }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DictationSendSample.maximumReviewSeconds, execute: work)
        guard watchesClicks else { return }
        // A click may be the app's Send button or another conversation. What is typed after it
        // cannot be told from the next message, so the draft is let go.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.tracker.fieldOrAppChanged()
            self?.stopWaiting()
        }
    }

    private func stopWaiting(keepsTarget: Bool = false) {
        expiry?.cancel()
        expiry = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if !keepsTarget { target = nil }
    }
}
