import Foundation

/// How this user writes: their shorthand, how they begin a message, what they do with
/// capitals and full stops in a chat, the emoji they answer with, and how their finger draws
/// a swiped word. Yap Keyboard asks it so that it takes on the user's voice in place of
/// correcting it back to textbook English.
///
/// It is learned on this device, from what is done on the keyboard, and stays in one file of
/// less than 50 KB that is left out of backups. No text is kept: only single words, short
/// terms and emoji, each with how often it was used and how long ago. Nothing is logged.
///
/// **Gate.** Every `record…` and `learn…` does nothing while `gate` does not allow learning:
/// in a sensitive field, under Privacy Lock, and with learning switched off. In the first two
/// nothing that would put a personal word on screen is answered either.
///
/// **Threads.** Safe from any thread. Asking and learning never wait for the disk; `save()`,
/// `syncWithDisk()` and `resetAll()` use it, so call them away from a key press.
///
/// **Processes.** The keyboard is the one that learns and saves. The app opens the same file
/// to show Vibes and to reset it. A reset in one process holds in the other: it renews a
/// stamp beside the file, which is looked at in every `save()` and `syncWithDisk()`. While
/// that stamp cannot be read, the file is neither read nor written until `resetAll()` puts a
/// new one in its place. Only one process at a time does any of this: see `YapStyleFileLock`.
public final class YapTextingStyleProfile: @unchecked Sendable {
    /// The file is never larger. Under 50 KB however it is counted.
    public static let maximumFileBytes = 48 * 1_024
    public static let fileName = "yap.shared.textingStyle.v1.json"
    /// Encrypted until the iPhone is first unlocked after it starts, as the keyboard may be
    /// asked to save while it is locked.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    /// `nil` for a profile that is only kept in memory.
    public let fileURL: URL?

    /// Held for all of a read or write of the file, and taken before `lock`.
    private let diskLock = NSLock()
    /// Whether the file is known to be this profile's: read from it, or written by it.
    private var isOnDisk = false
    private let resetStamp: YapStyleResetStamp?
    private let fileLock: YapStyleFileLock?
    /// How long another process is waited for. It needs a few milliseconds.
    var lockWait: TimeInterval = 1
    /// The reset that what is in memory was learned after. `nil` until the stamp was read.
    private var seenReset: YapStyleResetStamp.Mark?
    /// A reset asked for here that could not be stamped. Until it is, the file is neither
    /// read nor replaced.
    private var owesReset = false

    private let lock = NSLock()
    private var state = YapTextingStyleState()
    private var currentGate: YapStyleLearningGate
    /// Moves on with everything learned.
    private var revision: UInt64 = 0
    private var savedRevision: UInt64 = 0

    /// Reads the file, if there is one.
    public init(fileURL: URL?, gate: YapStyleLearningGate = .closed, now: Date = Date()) {
        self.fileURL = fileURL
        resetStamp = fileURL.map(YapStyleResetStamp.init)
        fileLock = fileURL.map(YapStyleFileLock.init)
        currentGate = gate
        syncWithDisk(now: now)
    }

    /// The profile in Yap's shared container.
    public convenience init(store: YapSharedStore, gate: YapStyleLearningGate = .closed) {
        self.init(fileURL: store.containerURL.appendingPathComponent(Self.fileName, isDirectory: false), gate: gate)
    }

    /// Set it before anything typed in a new field is recorded.
    public var gate: YapStyleLearningGate {
        get { lock.withLock { currentGate } }
        set { lock.withLock { currentGate = newValue } }
    }

    /// Something was learned that is not in the file yet.
    public var hasUnsavedChanges: Bool {
        lock.withLock { revision != savedRevision }
    }

    /// Does `change` if learning is allowed, and notes it if it changed anything.
    @discardableResult
    private func learn(_ change: (inout YapTextingStyleState) -> Bool) -> Bool {
        lock.withLock {
            guard currentGate.allowsLearning, change(&state) else { return false }
            revision &+= 1
            return true
        }
    }

    private func read<Value>(_ answer: (YapTextingStyleState) -> Value) -> Value {
        lock.withLock { answer(state) }
    }

    /// An answer with the user's own words in it: `hidden` where those may not be shown.
    private func readPersonal<Value>(hidden: Value, _ answer: (YapTextingStyleState) -> Value) -> Value {
        lock.withLock { currentGate.allowsPersonalText ? answer(state) : hidden }
    }

    // MARK: - Shorthand

    /// A finished word that the user typed or swiped, as they wrote it: not what autocorrect
    /// made of it, which would teach Yap its own corrections. Counts the word as well.
    ///
    /// - Parameter contextBefore: what stands before the word. Its last few words are looked
    ///   at for "right now", "kind of" and the like, and none of it is kept.
    public func recordTypedWord(
        _ word: String, after contextBefore: String = "", swiped: Bool = false,
        now: Date = Date(), calendar: Calendar = .current
    ) {
        guard !word.allSatisfy(\.isWhitespace) else { return }
        learn { state in
            state.typed(word, after: contextBefore, at: YapStyleWeight.seconds(now))
            state.count(at: now, calendar: calendar) { $0.add(1, swiped ? .swiped : .typed, hour: $1) }
            return true
        }
    }

    /// The user took back a correction: Backspace after it, or the word in quotation marks.
    public func recordAutocorrectRejected(typed: String, proposed: String, now: Date = Date()) {
        learn { $0.rejected(typed: typed, proposed: proposed, at: YapStyleWeight.seconds(now)) }
    }

    /// A correction was applied and left. Only counted: the user typed something else.
    public func recordAutocorrectAccepted(now: Date = Date(), calendar: Calendar = .current) {
        learn { state in
            state.count(at: now, calendar: calendar) { day, _ in day.autocorrectAccepts += 1 }
            return true
        }
    }

    /// A correction was held back because of `shouldSuppressAutocorrect`. Call it once, when
    /// the word is finished, not each time the bar is drawn.
    public func recordShorthandProtected(now: Date = Date(), calendar: Calendar = .current) {
        learn { state in
            state.count(at: now, calendar: calendar) { day, _ in day.shorthandProtectedCount += 1 }
            return true
        }
    }

    /// Shorthand of the user's own: "hyd" for "Hyderabad". Returns whether it was taken: not
    /// when it would give a known form a second meaning.
    @discardableResult
    public func learnShorthand(_ shorthand: String, for longForm: String, now: Date = Date()) -> Bool {
        learn { $0.learnPair(shorthand, for: longForm, at: YapStyleWeight.seconds(now)) }
    }

    /// The form the user writes, for either form of a pair: "cuz" for "because" and for "cuz"
    /// itself. With the capitals of `word`. `nil` for a word with no pair, and while it is
    /// not clear which of the two they prefer.
    public func preferredForm(for word: String, now: Date = Date()) -> String? {
        readPersonal(hidden: nil) { $0.preferredForm(for: word, at: YapStyleWeight.seconds(now)) }
    }

    /// Whether `typed` is how the user writes it, so that it must not become `proposed`: their
    /// shorthand, a word they have taken back before, or a name they have spoken.
    ///
    /// Not for a text replacement the user has set up in Settings: that is their own wish.
    /// Still answered under Privacy Lock, as it shows nothing that was not just typed.
    public func shouldSuppressAutocorrect(typed: String, proposed: String, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !currentGate.isSensitiveField else { return false }
            return state.suppressesCorrection(of: typed, to: proposed, at: YapStyleWeight.seconds(now))
        }
    }

    /// What to add to the score of `word` as a QuickType candidate or a swipe: 0 for a word
    /// that is not the user's own, up to the channel's `maximumBoost`.
    public func scoreBoost(for word: String, channel: YapStyleScoreChannel, now: Date = Date()) -> Double {
        readPersonal(hidden: 0) {
            min(max($0.strength(of: word, at: YapStyleWeight.seconds(now)), 0), 1) * channel.maximumBoost
        }
    }

    // MARK: - Voice

    /// Names, jargon and short phrases that were spoken, picked out by the caller: not a
    /// transcript. They are kept apart from typing. Speaking "because" never weakens "cuz",
    /// and nothing spoken touches the capitals or full stops of a chat.
    public func recordVoiceVocabulary(_ terms: [String], now: Date = Date()) {
        learn { $0.spoke(terms, at: YapStyleWeight.seconds(now)) }
    }

    public func recordVoiceVocabulary(_ term: String, now: Date = Date()) {
        recordVoiceVocabulary([term], now: now)
    }

    /// Spoken terms, the most used first.
    public func voiceVocabulary(limit: Int = 50, now: Date = Date()) -> [String] {
        readPersonal(hidden: []) { $0.voiceVocabulary(limit: limit, at: YapStyleWeight.seconds(now)) }
    }

    /// How many words a dictation put in the text. Counted only.
    public func recordDictatedWords(_ count: Int, now: Date = Date(), calendar: Calendar = .current) {
        guard count > 0 else { return }
        learn { state in
            state.count(at: now, calendar: calendar) { $0.add(count, .dictated, hour: $1) }
            return true
        }
    }

    // MARK: - Capitals and full stops

    public func recordPunctuation(
        _ event: YapPunctuationStyleEvent, in bucket: YapFieldStyleBucket, now: Date = Date()
    ) {
        learn { $0.punctuated(event, in: bucket, at: YapStyleWeight.seconds(now)) }
    }

    /// Leave sentences in lowercase in this kind of field.
    public func prefersRelaxedCaps(in bucket: YapFieldStyleBucket, now: Date = Date()) -> Bool {
        lock.withLock {
            !currentGate.isSensitiveField
                && state.fingerprint(bucket).relaxedCaps.isOn(at: YapStyleWeight.seconds(now))
        }
    }

    /// Do not make a full stop out of two spaces in this kind of field.
    public func prefersNoTrailingPeriod(in bucket: YapFieldStyleBucket, now: Date = Date()) -> Bool {
        lock.withLock {
            !currentGate.isSensitiveField
                && state.fingerprint(bucket).noPeriod.isOn(at: YapStyleWeight.seconds(now))
        }
    }

    // MARK: - Openers

    /// The first word of a field, or of the next message after Send.
    public func recordOpener(_ word: String, in bucket: YapFieldStyleBucket, now: Date = Date()) {
        learn { $0.opened(with: word, in: bucket, at: YapStyleWeight.seconds(now)) }
    }

    /// The words the user begins with, the likeliest first, in lowercase but for "I". Fewer
    /// than `limit`, or none, until there are enough of them: fill the rest of the bar with
    /// `YapNextWordTable.sentenceStarters`.
    public func topOpeners(in bucket: YapFieldStyleBucket, limit: Int = 3, now: Date = Date()) -> [String] {
        readPersonal(hidden: []) { $0.topOpeners(in: bucket, limit: limit, at: YapStyleWeight.seconds(now)) }
    }

    /// A message was sent.
    public func recordSend(in bucket: YapFieldStyleBucket, now: Date = Date()) {
        guard bucket == .chatSend else { return }
        learn { state in
            state.sent(at: YapStyleWeight.seconds(now))
            return true
        }
    }

    /// How many messages the user usually sends in a row. `nil` until a first run has ended.
    public var typicalBurstLength: Double? {
        read { $0.burst.average > 0 ? $0.burst.average : nil }
    }

    // MARK: - Reactions

    /// The user put `emoji` after `word`. Kept only when the word is one people react with
    /// ("haha", "nice", "thanks"), however drawn out.
    public func recordReaction(_ emoji: String, after word: String, now: Date = Date()) {
        learn { $0.reacted(emoji, after: word, at: YapStyleWeight.seconds(now)) }
    }

    /// The emoji this user puts after `word`, the likeliest first. Empty when they never have.
    public func preferredReactions(for word: String, limit: Int = 3, now: Date = Date()) -> [String] {
        readPersonal(hidden: []) { $0.reactions(for: word, limit: limit, at: YapStyleWeight.seconds(now)) }
    }

    // MARK: - Swipes

    /// How this user draws. Numbers only, so it is answered everywhere.
    public var swipeCurveStyle: YapSwipeCurveStyle {
        read(\.swipe)
    }

    /// The user replaced a swiped word: `misdecoded` went in, `intended` was meant. See
    /// `YapSwipeCurveStyle.learn` for the curvatures.
    public func recordSwipeCorrection(
        intended: String, misdecoded: String,
        intendedCurvature: Double? = nil, misdecodedCurvature: Double? = nil,
        now: Date = Date(), calendar: Calendar = .current
    ) {
        learn { state in
            guard state.corrected(
                swipe: intended, from: misdecoded, curvatures: (intendedCurvature, misdecodedCurvature)
            ) else { return false }
            state.count(at: now, calendar: calendar) { day, _ in day.swipeTunesApplied += 1 }
            return true
        }
    }

    // MARK: - Settings and Vibes

    /// One line for Settings, with counts and no words: "Chat style: relaxed · 42 personal
    /// words · 12 swipe tunes".
    public var settingsSummary: String { settingsSummary(now: Date()) }

    public func settingsSummary(now: Date) -> String {
        let now = YapStyleWeight.seconds(now)
        return read { state in
            let style: String
            switch state.chatStyle(at: now) {
            case .relaxed: style = "relaxed"
            case .crisp: style = "crisp"
            case nil: style = "still learning"
            }
            func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
            return [
                "Chat style: \(style)", counted(state.personalWords, "personal word"),
                counted(state.swipeTunes, "swipe tune")
            ].joined(separator: " · ")
        }
    }

    /// What the Vibes tab shows of the last `days` days, 30 at most. Locked when asked to be,
    /// and whenever the gate allows no personal text.
    public func snapshot(
        isPrivacyLocked: Bool, days: Int = 30, now: Date = Date(), calendar: Calendar = .current
    ) -> YapTypingVibesSnapshot {
        let (state, gate) = lock.withLock { (self.state, currentGate) }
        return YapTypingVibesSnapshot(
            state: state, isPrivacyLocked: isPrivacyLocked || !gate.allowsPersonalText,
            days: days, now: now, calendar: calendar
        )
    }

    // MARK: - Disk

    /// Writes what was learned since the last save. Returns whether the file has everything:
    /// not when it cannot be written, as without Full Access, when another process does not
    /// let go of it, or when it cannot be told whether there was a reset. The profile goes on
    /// in memory then, and the next save tries again. What was learned before a reset is
    /// dropped, not written.
    @discardableResult
    public func save(now: Date = Date()) -> Bool {
        guard let fileURL else { return false }
        return withDisk {
            guard followResets() else { return false }
            // With nothing to write, a file from before a reset still has to go.
            guard hasUnsavedChanges || !isOnDisk else { return true }
            guard adoptDiskIfNotOurs(now: now) else { return false }
            var (state, revision) = lock.withLock { (self.state, self.revision) }
            // What was on disk took the place of what was here, or there is nothing left.
            guard revision != lock.withLock({ savedRevision }) else { return true }
            state.resetID = seenReset?.id
            guard let data = Self.encoded(state, now: YapStyleWeight.seconds(now)) else { return false }
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                return false
            }
            isOnDisk = true
            // Protected as it was written; said again for a disk that ignored the option. The
            // file is a new one after every save, so it is left out of backups every time.
            try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: fileURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var file = fileURL
            try? file.setResourceValues(values)
            lock.withLock { savedRevision = revision }
            return true
        }
    }

    /// Takes notice of what another process has saved, or reset. The keyboard calls it as it
    /// comes on screen, and the app before it shows Vibes. What was learned here and not
    /// saved stays, unless there was a reset or the file is no longer the one it was learned
    /// on top of. Returns `false` when the disk could not be read, and nothing was taken.
    @discardableResult
    public func syncWithDisk(now: Date = Date()) -> Bool {
        withDisk { followResets() && adoptDiskIfNotOurs(now: now) }
    }

    /// Does `work` while nobody else is at the file, in this process or another. Returns
    /// `false`, with nothing done, when that cannot be had.
    private func withDisk(_ work: () -> Bool) -> Bool {
        diskLock.withLock {
            guard let fileLock else { return work() }
            return fileLock.withLock(wait: lockWait, work) ?? false
        }
    }

    /// Forgets everything, in memory and on disk, whatever the gate says. Returns whether
    /// that holds everywhere: the reset is stamped, for other processes to see, and the file
    /// is gone.
    ///
    /// On `false` it is forgotten here only, so tell the user that it did not work. If it was
    /// the stamp that could not be written, the file is left as it was, as deleting it alone
    /// would let another process put it back. The next `save()` or `syncWithDisk()` tries
    /// again. A stamp that cannot be read is replaced: this is the way out of that.
    @discardableResult
    public func resetAll() -> Bool {
        // A save under way is waited for, so it cannot put back what is being forgotten.
        diskLock.withLock {
            forgetInMemory()
            guard let fileURL, let fileLock else { return true }
            isOnDisk = false
            owesReset = true
            return fileLock.withLock(wait: lockWait) { followResets() && Self.remove(fileURL) } ?? false
        }
    }

    private static func remove(_ url: URL) -> Bool {
        try? FileManager.default.removeItem(at: url)
        return !FileManager.default.fileExists(atPath: url.path)
    }

    private func forgetInMemory() {
        lock.withLock {
            state = YapTextingStyleState()
            savedRevision = revision
        }
    }

    /// Drops what was learned before a reset made elsewhere, and stamps one that is owed
    /// here. Within `withDisk`, and before anything is done with the file. Returns `false`
    /// when it cannot be told what was reset: the file must be left alone.
    private func followResets() -> Bool {
        guard let resetStamp else { return true }
        let mark = resetStamp.mark()
        var next = mark
        if owesReset {
            guard let id = resetStamp.renew() else { return false }
            next = .reset(id)
            owesReset = false
        }
        guard let next else { return false }
        if mark == nil || mark != seenReset {
            // Also when it could not be read until now: what was learned meanwhile may be
            // from before the reset.
            forgetInMemory()
            isOnDisk = false
        }
        seenReset = next
        return true
    }

    /// Makes sure that the file, if there is one, is what this profile was learned on top of,
    /// and takes it over if it is not. Within `withDisk`, after `followResets`. Returns
    /// `false` when there is a file that cannot be read now, or one from before a reset that
    /// cannot be deleted: nothing may be written then.
    private func adoptDiskIfNotOurs(now: Date) -> Bool {
        guard let fileURL else { return true }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            // It was there and is gone: deleted by something else.
            if isOnDisk { forgetInMemory() }
            isOnDisk = false
            return true
        }
        guard let data = try? Data(contentsOf: fileURL) else { return false }
        guard data.count <= Self.maximumFileBytes,
              let stored = try? JSONDecoder().decode(YapTextingStyleState.self, from: data)
        else {
            // Not a profile. The next save replaces it.
            return true
        }
        guard stored.resetID == seenReset?.id else {
            isOnDisk = false
            return Self.remove(fileURL)
        }
        let clean = stored.sanitized(now: YapStyleWeight.seconds(now))
        lock.withLock {
            // The same profile, perhaps saved since by another process: only what has not
            // been saved here is worth more than that.
            if isOnDisk, clean.lineage == state.lineage, revision != savedRevision { return }
            state = clean
            savedRevision = revision
        }
        isOnDisk = true
        return true
    }

    /// The file's contents. Its limits keep it under `maximumFileBytes`; if they ever do not,
    /// the faintest half goes until it fits.
    static func encoded(_ state: YapTextingStyleState, now: Int) -> Data? {
        var state = state
        for _ in 0..<8 {
            guard let data = try? JSONEncoder().encode(state) else { return nil }
            if data.count <= maximumFileBytes { return data }
            state = state.thinned(now: now)
        }
        return nil
    }
}
