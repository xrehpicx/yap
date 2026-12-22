import Foundation
import CoreFoundation

/// Darwin notification names used for real-time cross-process IPC between
/// the Yap host app and the YapKeyboard extension.
public enum YapDarwinNotification: String, CaseIterable, Sendable {
    case sessionUpdated = "com.yap-dictate.ios.darwin.sessionUpdated"
    case commandPosted = "com.yap-dictate.ios.darwin.commandPosted"
    case storeUpdated = "com.yap-dictate.ios.darwin.storeUpdated"
    /// The host app's voice bridge went warm or cold.
    case bridgeChanged = "com.yap-dictate.ios.darwin.bridgeChanged"
    /// Yap has an Action Button dictation for the keyboard on screen to type.
    case keyboardDelivery = "com.yap-dictate.ios.darwin.keyboardDelivery"
    /// Yap Keyboard has answered such a delivery.
    case keyboardDeliveryAck = "com.yap-dictate.ios.darwin.keyboardDeliveryAck"
    /// The keyboard's own settings (`YapKeyboardPreferences`) were saved.
    case keyboardPreferencesChanged = "com.yap-dictate.ios.darwin.keyboardPreferencesChanged"

    public var cfName: CFNotificationName {
        CFNotificationName(rawValue as CFString)
    }
}

/// Manages Darwin notifications safely across host app and keyboard extension.
public final class YapDarwinNotifier: @unchecked Sendable {
    public static let shared = YapDarwinNotifier()

    private let lock = NSLock()
    private var callbacks: [String: [UUID: @Sendable () -> Void]] = [:]
    private var registeredNames: Set<String> = []

    private init() {}

    public func post(_ notification: YapDarwinNotification) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, notification.cfName, nil, nil, true)
    }

    @discardableResult
    public func observe(
        _ notification: YapDarwinNotification,
        handler: @escaping @Sendable () -> Void
    ) -> UUID {
        let token = UUID()
        let name = notification.rawValue

        lock.lock()
        var map = callbacks[name] ?? [:]
        map[token] = handler
        callbacks[name] = map
        let needsRegistration = !registeredNames.contains(name)
        if needsRegistration {
            registeredNames.insert(name)
        }
        lock.unlock()

        if needsRegistration {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(
                center,
                observer,
                { _, observer, name, _, _ in
                    guard let observer, let cfName = name else { return }
                    let notifier = Unmanaged<YapDarwinNotifier>.fromOpaque(observer).takeUnretainedValue()
                    notifier.dispatch(name: cfName.rawValue as String)
                },
                notification.rawValue as CFString,
                nil,
                .deliverImmediately
            )
        }
        return token
    }

    public func removeObserver(_ token: UUID, for notification: YapDarwinNotification) {
        lock.lock()
        callbacks[notification.rawValue]?.removeValue(forKey: token)
        lock.unlock()
    }

    private func dispatch(name: String) {
        lock.lock()
        let handlers = Array((callbacks[name] ?? [:]).values)
        lock.unlock()
        for handler in handlers {
            handler()
        }
    }
}

/// App Group (`group.com.yap-dictate.app`) shared storage with graceful fallback to
/// standard `UserDefaults` and a local container directory when running unsigned on
/// iOS Simulator or unit tests without provisioning entitlements.
public final class YapSharedStore: @unchecked Sendable {
    public static let defaultAppGroupID = "group.com.yap-dictate.app"

    public static let shared = YapSharedStore()

    private enum Key: String {
        case history = "yap.shared.history.v1"
        case turns = "yap.shared.turns.v1"
        case meetings = "yap.shared.meetings.v1"
        case settings = "yap.shared.settings.v1"
        case keyboardSession = "yap.shared.keyboardSession.v1"
        case pendingCommand = "yap.shared.pendingCommand.v1"
        case bridgeStatus = "yap.shared.bridgeStatus.v1"
        case keyboardRequest = "yap.shared.keyboardRequest.v1"
        case syncState = "yap.shared.syncState.v1"
        case bookmarks = "yap.shared.bookmarks.v1"
        case timelineGaps = "yap.shared.timelineGaps.v1"
        case keyboardSetup = "yap.shared.keyboardSetup.v1"
        case learnedCorrections = "yap.shared.learnedCorrections.v1"
        case vibes = "yap.shared.vibes.v1"
        case keyboardPresence = "yap.shared.keyboardPresence.v1"
        case keyboardDelivery = "yap.shared.keyboardDelivery.v1"
        case keyboardDeliveryAck = "yap.shared.keyboardDeliveryAck.v1"
        case dictationActivity = "yap.shared.dictationActivity.v1"
        case meetingActivity = "yap.shared.meetingActivity.v1"
        case ambientActivity = "yap.shared.ambientActivity.v1"
        case computePreference = "yap.shared.computePreference.v1"
        case onboarding = "yap.shared.onboarding.v1"
        case visualMoments = "yap.shared.visualMoments.v1"
        case formerPrivateCovers = "yap.shared.formerPrivateCovers.v1"
        case privateCoverDays = "yap.shared.privateCoverDays.v1"
        case photoCoverVersions = "yap.shared.photoCoverVersions.v1"
        case meetingAnnotations = "yap.shared.meetingAnnotations.v1"
        case pendingMediaRemovals = "yap.shared.pendingMediaRemovals.v1"
        case playbackPlaces = "yap.shared.playbackPlaces.v1"
    }

    public let appGroupID: String
    public let isUsingAppGroupContainer: Bool
    public let containerURL: URL

    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let lock = NSLock()
    private let notifier: YapDarwinNotifier?
    /// How long saving settings waits for the other process to be done with its own, which
    /// takes a few milliseconds. Settings are saved on the main thread. After it nothing is saved.
    var settingsLockWait: TimeInterval = 1
    /// Privacy Lock went on and that could not be saved. It counts with the next save, even
    /// when the lock is off again by then.
    private var hasUncountedPrivacyLock = false
    /// The photo records as last read, and the state of their file then.
    private var visualMomentCache: (stamp: VisualMomentFileStamp, moments: [YapVisualMoment])?

    private struct VisualMomentFileStamp: Equatable {
        var modified: Date
        var bytes: Int
    }

    public init(
        appGroupID: String = YapSharedStore.defaultAppGroupID,
        customContainerURL: URL? = nil,
        customDefaults: UserDefaults? = nil,
        enableDarwinNotifications: Bool = true
    ) {
        self.appGroupID = appGroupID
        self.fileManager = FileManager.default
        self.notifier = enableDarwinNotifications ? .shared : nil

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        if let customContainerURL {
            self.containerURL = customContainerURL
            self.isUsingAppGroupContainer = false
        } else if let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID
        ) {
            self.containerURL = groupURL.appendingPathComponent("YapShared", isDirectory: true)
            self.isUsingAppGroupContainer = true
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.containerURL = appSupport.appendingPathComponent("YapSharedFallback", isDirectory: true)
            self.isUsingAppGroupContainer = false
        }

        if let customDefaults {
            self.defaults = customDefaults
        } else if self.isUsingAppGroupContainer, let suiteDefaults = UserDefaults(suiteName: appGroupID) {
            self.defaults = suiteDefaults
        } else {
            self.defaults = .standard
        }

        try? fileManager.createDirectory(at: containerURL, withIntermediateDirectories: true)
    }

    // MARK: - Dictation History

    public func loadHistory() -> [YapDictationItem] {
        load([YapDictationItem].self, for: .history) ?? []
    }

    public func saveHistory(_ items: [YapDictationItem]) {
        save(Array(items.prefix(200)), for: .history)
        notifier?.post(.storeUpdated)
    }

    public func appendDictation(_ item: YapDictationItem) {
        var items = loadHistory()
        items.insert(item, at: 0)
        saveHistory(items)
    }

    public func deleteDictation(id: UUID) {
        var items = loadHistory()
        items.removeAll { $0.id == id }
        saveHistory(items)

        // Remember the deletion so a later Mac sync does not bring the item back.
        var sync = loadSyncState()
        sync.rememberDeletedDictation(id)
        saveSyncState(sync)
    }

    // MARK: - Ambient & Meeting Turns

    public func loadTurns() -> [YapTranscriptTurn] {
        load([YapTranscriptTurn].self, for: .turns) ?? []
    }

    public func saveTurns(_ turns: [YapTranscriptTurn]) {
        let sorted = turns.sorted { $0.timestamp < $1.timestamp }
        save(Array(sorted.suffix(500)), for: .turns)
        notifier?.post(.storeUpdated)
    }

    public func appendTurn(_ turn: YapTranscriptTurn) {
        var turns = loadTurns()
        turns.append(turn)
        saveTurns(turns)
    }

    /// Removes everything from the timeline, and remembers what was removed so a later
    /// sync with the Mac does not bring it back.
    public func clearTurns() {
        let removed = loadTurns().map(\.id)
        saveTurns([])
        rememberDeletedTurns(removed)
    }

    public func deleteTurn(id: UUID) {
        deleteTurns(ids: [id])
    }

    /// Removes several turns at once: a meeting's transcript, when the meeting is deleted.
    ///
    /// The other device's version of a deleted sentence goes with it, or what the user just
    /// deleted would come back in other words. One that is part of a meeting recorded here
    /// stays, as a turn of its own: it is in that meeting's transcript, which was not deleted.
    public func deleteTurns(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var removing = Set(ids)
        let turns = loadTurns()
        let copies = turns.filter { turn in
            guard let original = turn.duplicateOfTurnID, turn.sessionId == nil else { return false }
            return removing.contains(original) && !removing.contains(turn.id)
        }.map(\.id)
        removing.formUnion(copies)
        saveTurns(turns.compactMap { turn in
            guard !removing.contains(turn.id) else { return nil }
            var kept = turn
            if let original = kept.duplicateOfTurnID, removing.contains(original) { kept.duplicateOfTurnID = nil }
            return kept
        })
        rememberDeletedTurns(ids + copies)
    }

    private func rememberDeletedTurns(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var sync = loadSyncState()
        sync.rememberDeletedTurns(ids)
        saveSyncState(sync)
    }

    // MARK: - Meetings

    public func loadMeetings() -> [YapMeetingSession] {
        load([YapMeetingSession].self, for: .meetings) ?? []
    }

    public func saveMeetings(_ meetings: [YapMeetingSession]) {
        save(meetings, for: .meetings)
        notifier?.post(.storeUpdated)
    }

    // MARK: - Settings

    /// The settings as they were saved. The defaults on a new install, where there are none.
    ///
    /// When there are some and neither copy can be read, the defaults with Privacy Lock on:
    /// whether it was on cannot be told, and what it hides is not shown on a guess. Turning
    /// it off in Settings saves settings that can be read again.
    public func loadSettings() -> YapSettings {
        lock.lock()
        defer { lock.unlock() }
        // Each copy is read once, so that settings another process saves in between are not
        // taken for ones that cannot be read.
        var isNewInstall = true
        do {
            let data = try Data(contentsOf: fileURL(for: .settings))
            if let settings = try? decoder.decode(YapSettings.self, from: data) { return settings }
            isNewInstall = false
        } catch {
            // Any failure other than "there is no such file" is a file that is there.
            isNewInstall = (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
        if let stored = defaults.object(forKey: Key.settings.rawValue) {
            if let data = stored as? Data,
               let settings = try? decoder.decode(YapSettings.self, from: data) { return settings }
            isNewInstall = false
        }
        var settings = YapSettings()
        settings.privacyLockEnabled = !isNewInstall
        return settings
    }

    /// Whether the saved settings say, in so many words, that Privacy Lock is off.
    ///
    /// `loadSettings()` answers with the defaults when nothing can be read, and those have the
    /// lock off. For what must not be written down while it is on, that is not good enough:
    /// here every copy there is has to be readable and has to say so, and one has to exist. One
    /// that has the same key twice does not count as saying anything.
    public func isPrivacyLockConfirmedOff() -> Bool {
        if case .off = savedPrivacyLock() { return true }
        return false
    }

    /// What the saved settings say of Privacy Lock.
    enum SavedPrivacyLockState: Equatable {
        /// There are none yet.
        case neverSaved
        /// Every copy says that it is off. The generation is the highest one saved.
        case off(generation: UInt64)
        /// It is on, or there is no telling.
        case onOrUnknown
    }

    func savedPrivacyLock() -> SavedPrivacyLockState {
        lock.lock()
        defer { lock.unlock() }
        let copies = savedSettingsCopiesUnlocked()
        guard !copies.isEmpty else { return .neverSaved }
        var generation: UInt64 = 0
        for copy in copies {
            guard let data = copy, YapStrictJSON.hasOneReading(data),
                  (try? decoder.decode(YapSettings.self, from: data)) != nil,
                  let saved = try? decoder.decode(SavedPrivacyLock.self, from: data),
                  saved.privacyLockEnabled == false else { return .onOrUnknown }
            generation = max(generation, saved.privacyLockGeneration ?? 0)
        }
        return .off(generation: generation)
    }

    /// The settings file and its copy in the defaults, as they are: `nil` for one that is
    /// there and cannot be read.
    private func savedSettingsCopiesUnlocked() -> Set<Data?> {
        // The two are the same bytes unless one of them could not be written: read once then.
        var copies: Set<Data?> = []
        let url = fileURL(for: .settings)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            copies.insert(try? Data(contentsOf: url))
        } else if errno != ENOENT {
            copies.insert(nil)
        }
        if let mirrored = defaults.object(forKey: Key.settings.rawValue) {
            copies.insert(mirrored as? Data)
        }
        return copies
    }

    /// `YapSettings` takes a lock that is not in the file for one that is off. This does not.
    private struct SavedPrivacyLock: Decodable {
        let privacyLockEnabled: Bool
        let privacyLockGeneration: UInt64?
    }

    /// Saves the settings. `privacyLockGeneration` is worked out here, from what is saved
    /// already: it goes up when Privacy Lock is on, and never down, not even when an older
    /// copy of the settings is saved or Yap and Yap Keyboard save at the same moment.
    ///
    /// Returns `false`, with everything left as it was, when the other process could not be
    /// kept from saving at the same time: one of the two would undo what the other saved, and
    /// that may be Privacy Lock going on. Whoever saves what the user chose tries again.
    @discardableResult
    public func saveSettings(_ settings: YapSettings) -> Bool {
        // Before the lock in memory, so that nothing else here waits for the other process.
        guard let file = lockSettingsFile() else {
            if settings.privacyLockEnabled { lock.withLock { hasUncountedPrivacyLock = true } }
            return false
        }
        // Closing it is what lets go of the lock.
        defer { close(file) }
        let isSaved = lock.withLock {
            var next = settings
            next.privacyLockGeneration = nextPrivacyLockGenerationUnlocked(for: settings, lockFile: file)
            // First, so that it is never behind what is saved.
            writeHighestGeneration(next.privacyLockGeneration, to: file)
            hasUncountedPrivacyLock = false
            return saveUnlocked(next, for: .settings, mirrorToDefaults: true)
        }
        notifier?.post(.storeUpdated)
        return isSaved
    }

    /// At least the highest generation there is: in `settings`, in either saved copy, and in
    /// the lock file, which has it when both copies are damaged.
    ///
    /// When one of them cannot be read, what it was cannot be told. The time in microseconds
    /// is far above any number of saves, and one more than the highest is new in any case.
    private func nextPrivacyLockGenerationUnlocked(for settings: YapSettings, lockFile: Int32) -> UInt64 {
        struct Saved: Decodable { let privacyLockGeneration: UInt64? }
        var highest = settings.privacyLockGeneration
        var isDamaged = false
        for copy in savedSettingsCopiesUnlocked() {
            if let copy, let saved = try? decoder.decode(Saved.self, from: copy) {
                highest = max(highest, saved.privacyLockGeneration ?? 0)
            } else {
                isDamaged = true
            }
        }
        if let written = highestGeneration(in: lockFile) {
            highest = max(highest, written)
        } else {
            isDamaged = true
        }
        if isDamaged { highest = max(highest, UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000))) }
        guard isDamaged || settings.privacyLockEnabled || hasUncountedPrivacyLock, highest < .max else { return highest }
        return highest + 1
    }

    /// The generation written in the lock file: 0 when there is none yet, `nil` when what is
    /// there is no number.
    private func highestGeneration(in file: Int32) -> UInt64? {
        var bytes = [UInt8](repeating: 0, count: 64)
        let count = pread(file, &bytes, bytes.count, 0)
        guard count >= 0 else { return nil }
        return count == 0 ? 0 : UInt64(String(decoding: bytes[..<count], as: UTF8.self))
    }

    /// Always 20 digits, as many as the highest one has: it is written over in one go.
    private func writeHighestGeneration(_ generation: UInt64, to file: Int32) {
        let digits = String(generation)
        let bytes = Array((String(repeating: "0", count: 20 - digits.count) + digits).utf8)
        if pwrite(file, bytes, bytes.count, 0) == bytes.count { ftruncate(file, off_t(bytes.count)) }
    }

    var settingsLockURL: URL { containerURL.appendingPathComponent("\(Key.settings.rawValue).lock") }

    /// Keeps the other process from saving settings between this one reading and writing
    /// them. `nil` when that cannot be had within `settingsLockWait`.
    ///
    /// Its file has the protection of the settings themselves, which are also saved while
    /// the iPhone is locked.
    private func lockSettingsFile() -> Int32? {
        let path = settingsLockURL.path
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var file: Int32 = -1
        // Not O_CREAT alone: APFS can answer ENOENT when two processes make it at once. On a
        // new install the folder may be on its way as well.
        for attempt in 0..<20 where file < 0 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.001) }
            try? fileManager.createDirectory(at: containerURL, withIntermediateDirectories: true)
            file = open(path, flags)
            if file < 0, errno == ENOENT { file = open(path, flags | O_CREAT | O_EXCL, 0o600) }
            if file < 0, ![ENOENT, EEXIST, EINTR].contains(errno) { return nil }
        }
        guard file >= 0 else { return nil }
        let end = ProcessInfo.processInfo.systemUptime + settingsLockWait
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ProcessInfo.processInfo.systemUptime < end else {
                close(file)
                return nil
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return file
    }

    // MARK: - Learned Corrections

    public static let learnedCorrectionLimit = 500

    /// Sound-alikes learned for this speaker, tombstones included. Use
    /// `YapLearnedCorrections.apply` to put them to work.
    public func loadLearnedCorrections() -> [YapLearnedCorrection] {
        load([YapLearnedCorrection].self, for: .learnedCorrections) ?? []
    }

    /// Replaces the list. One entry per `heard → intended` pair is kept: the newest.
    public func saveLearnedCorrections(_ corrections: [YapLearnedCorrection]) {
        var newest: [String: YapLearnedCorrection] = [:]
        for correction in corrections {
            if let existing = newest[correction.id], existing.updatedAt >= correction.updatedAt { continue }
            newest[correction.id] = correction
        }
        let ordered = newest.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
        save(Array(ordered.prefix(Self.learnedCorrectionLimit)), for: .learnedCorrections, mirrorToDefaults: false)
    }

    /// Adds or updates one correction; the newer of the two wins.
    public func upsertLearnedCorrection(_ correction: YapLearnedCorrection) {
        saveLearnedCorrections(loadLearnedCorrections() + [correction])
    }

    /// The corrections to show and to use: no tombstones, most confident first.
    public func loadActiveLearnedCorrections() -> [YapLearnedCorrection] {
        loadLearnedCorrections()
            .filter(\.isUsable)
            .sorted {
                if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
                return $0.id < $1.id
            }
    }

    /// "Forget": leaves a tombstone that the next sync sends to the Mac, where it mutes the
    /// correction for good. Returns `false` when there is no such correction to forget.
    @discardableResult
    public func forgetLearnedCorrection(id: String, now: Date = YapSyncClock.now()) -> Bool {
        var corrections = loadLearnedCorrections()
        guard let index = corrections.firstIndex(where: { $0.id == id && !$0.deleted }) else { return false }
        corrections[index] = corrections[index].forgotten(now: now)
        saveLearnedCorrections(corrections)
        return true
    }

    // MARK: - Vibes

    /// The Vibes the paired Mac last sent, kept so the Vibes tab opens with something on it
    /// away from the Mac. `nil` until a first sync, and again after unpairing.
    public func loadVibesSnapshot() -> YapVibesSnapshot? {
        load(YapVibesSnapshot.self, for: .vibes)
    }

    public func saveVibesSnapshot(_ snapshot: YapVibesSnapshot) {
        save(snapshot, for: .vibes, mirrorToDefaults: false)
    }

    public func clearVibesSnapshot() {
        lock.lock()
        removeUnlocked(for: .vibes)
        lock.unlock()
    }

    // MARK: - Keyboard IPC Bridge

    public func loadKeyboardSession() -> YapKeyboardSessionState {
        load(YapKeyboardSessionState.self, for: .keyboardSession) ?? YapKeyboardSessionState()
    }

    public func saveKeyboardSession(_ state: YapKeyboardSessionState) {
        var stamped = state
        stamped.updatedAt = Date()
        save(stamped, for: .keyboardSession)
        notifier?.post(.sessionUpdated)
    }

    public func postKeyboardCommand(_ command: YapKeyboardCommand) {
        save(command, for: .pendingCommand)
        notifier?.post(.commandPosted)
    }

    public func loadPendingKeyboardCommand() -> YapKeyboardCommand? {
        load(YapKeyboardCommand.self, for: .pendingCommand)
    }

    public func consumePendingKeyboardCommand() -> YapKeyboardCommand? {
        lock.lock()
        defer { lock.unlock() }
        guard let cmd = loadUnlocked(YapKeyboardCommand.self, for: .pendingCommand) else {
            return nil
        }
        removeUnlocked(for: .pendingCommand)
        return cmd
    }

    public func clearPendingKeyboardCommand() {
        lock.lock()
        defer { lock.unlock() }
        removeUnlocked(for: .pendingCommand)
    }

    /// The dictation the keyboard is waiting on, kept across keyboard process restarts.
    public func loadPendingKeyboardRequest() -> YapKeyboardPendingRequest? {
        load(YapKeyboardPendingRequest.self, for: .keyboardRequest)
    }

    public func savePendingKeyboardRequest(_ request: YapKeyboardPendingRequest) {
        save(request, for: .keyboardRequest)
    }

    public func clearPendingKeyboardRequest() {
        lock.lock()
        defer { lock.unlock() }
        removeUnlocked(for: .keyboardRequest)
    }

    // MARK: - Action Button Straight Into Yap Keyboard

    /// What Yap Keyboard last said about being on screen; `nil` when it never has.
    public func loadActiveKeyboardPresence() -> YapActiveKeyboardPresence? {
        load(YapActiveKeyboardPresence.self, for: .keyboardPresence)
    }

    /// Stamped by Yap Keyboard every second or so while it is on screen, and once more as
    /// it goes away. The small file only: no `UserDefaults`, no notification.
    public func saveActiveKeyboardPresence(_ presence: YapActiveKeyboardPresence) {
        save(presence, for: .keyboardPresence, mirrorToDefaults: false)
    }

    public func clearActiveKeyboardPresence() {
        lock.lock()
        removeUnlocked(for: .keyboardPresence)
        lock.unlock()
    }

    /// Hands a finished dictation to the keyboard on screen and tells it so.
    public func postKeyboardDelivery(_ delivery: YapKeyboardDirectDelivery) {
        lock.lock()
        removeUnlocked(for: .keyboardDeliveryAck)
        lock.unlock()
        save(delivery, for: .keyboardDelivery, mirrorToDefaults: false)
        notifier?.post(.keyboardDelivery)
    }

    public func loadKeyboardDelivery() -> YapKeyboardDirectDelivery? {
        load(YapKeyboardDirectDelivery.self, for: .keyboardDelivery)
    }

    /// Takes the delivery out of its slot, so it is typed once.
    public func consumeKeyboardDelivery() -> YapKeyboardDirectDelivery? {
        lock.lock()
        defer { lock.unlock() }
        guard let delivery = loadUnlocked(YapKeyboardDirectDelivery.self, for: .keyboardDelivery) else {
            return nil
        }
        removeUnlocked(for: .keyboardDelivery)
        return delivery
    }

    /// Withdraws a delivery the keyboard did not pick up in time.
    public func clearKeyboardDelivery() {
        lock.lock()
        removeUnlocked(for: .keyboardDelivery)
        lock.unlock()
    }

    public func saveKeyboardDeliveryAck(_ ack: YapKeyboardDeliveryAck) {
        save(ack, for: .keyboardDeliveryAck, mirrorToDefaults: false)
        notifier?.post(.keyboardDeliveryAck)
    }

    public func loadKeyboardDeliveryAck() -> YapKeyboardDeliveryAck? {
        load(YapKeyboardDeliveryAck.self, for: .keyboardDeliveryAck)
    }

    // MARK: - Dictation In Progress (Yap Dictate Control)

    /// Whether an Action Button dictation is running, as the Yap Dictate control shows it.
    public func isDictationActive(now: Date = Date()) -> Bool {
        load(YapDictationActivityState.self, for: .dictationActivity)?.isActive(now: now) ?? false
    }

    /// Returns whether the value changed, so the control is only redrawn when it has to be.
    @discardableResult
    public func setDictationActive(_ isDictating: Bool, now: Date = Date()) -> Bool {
        let wasActive = isDictationActive(now: now)
        save(
            YapDictationActivityState(isDictating: isDictating, updatedAt: now),
            for: .dictationActivity,
            mirrorToDefaults: false
        )
        return wasActive != isDictating
    }

    // MARK: - Meeting In Progress (Yap Meeting Control)

    /// Whether a meeting is being recorded, as the Yap Meeting control shows it.
    public func isMeetingActive(now: Date = Date()) -> Bool {
        load(YapMeetingActivityState.self, for: .meetingActivity)?.isActive(now: now) ?? false
    }

    /// Returns whether the value changed, so the control is only redrawn when it has to be.
    @discardableResult
    public func setMeetingActive(_ isRecording: Bool, now: Date = Date()) -> Bool {
        let wasActive = isMeetingActive(now: now)
        save(
            YapMeetingActivityState(isRecording: isRecording, updatedAt: now),
            for: .meetingActivity,
            mirrorToDefaults: false
        )
        return wasActive != isRecording
    }

    // MARK: - Ambient Listening In Progress (Yap Ambient Control)

    /// Whether Ambient Listening is on, as the Yap Ambient control shows it.
    public func isAmbientActive(now: Date = Date()) -> Bool {
        load(YapAmbientActivityState.self, for: .ambientActivity)?.isActive(now: now) ?? false
    }

    /// Returns whether the value changed, so the control is only redrawn when it has to be.
    @discardableResult
    public func setAmbientActive(_ isListening: Bool, now: Date = Date()) -> Bool {
        let wasActive = isAmbientActive(now: now)
        save(
            YapAmbientActivityState(isListening: isListening, updatedAt: now),
            for: .ambientActivity,
            mirrorToDefaults: false
        )
        return wasActive != isListening
    }

    /// Whether the control of `kind` shows as on. An unknown kind is off.
    public func isControlActive(_ kind: String, now: Date = Date()) -> Bool {
        switch kind {
        case YapControlKind.dictate: return isDictationActive(now: now)
        case YapControlKind.meeting: return isMeetingActive(now: now)
        case YapControlKind.ambient: return isAmbientActive(now: now)
        default: return false
        }
    }

    /// Writes what the control of `kind` shows. Returns whether that changed; an unknown
    /// kind changes nothing. Used by a control's intent to clear the flag a process that
    /// is gone left behind, when there is no app to ask.
    @discardableResult
    public func setControlActive(_ kind: String, _ isActive: Bool, now: Date = Date()) -> Bool {
        switch kind {
        case YapControlKind.dictate: return setDictationActive(isActive, now: now)
        case YapControlKind.meeting: return setMeetingActive(isActive, now: now)
        case YapControlKind.ambient: return setAmbientActive(isActive, now: now)
        default: return false
        }
    }

    // MARK: - Keyboard Setup

    /// What Yap Keyboard last reported about itself; `nil` until it has been seen once.
    public func loadKeyboardSetupStatus() -> YapKeyboardSetupStatus? {
        load(YapKeyboardSetupStatus.self, for: .keyboardSetup)
    }

    /// Called by Yap Keyboard each time it appears. Only a change in Full Access is
    /// announced; the time it was last seen is just written down.
    public func saveKeyboardSetupStatus(_ status: YapKeyboardSetupStatus) {
        let previous = loadKeyboardSetupStatus()
        save(status, for: .keyboardSetup, mirrorToDefaults: false)
        if previous?.hasFullAccess != status.hasFullAccess {
            notifier?.post(.storeUpdated)
        }
    }

    // MARK: - Warm Voice Bridge Heartbeat

    public func loadBridgeStatus() -> YapBridgeStatus? {
        load(YapBridgeStatus.self, for: .bridgeStatus)
    }

    /// Stamps `bridgeHeartbeatAt`. Called every couple of seconds by the host app, so it
    /// writes the small file only and skips `UserDefaults` and Darwin notifications.
    public func writeBridgeHeartbeat(
        now: Date = Date(),
        warmUntil: Date,
        isCapturing: Bool = false
    ) {
        let status = YapBridgeStatus(heartbeatAt: now, warmUntil: warmUntil, isCapturing: isCapturing)
        let wasWarm = YapBridgeLogic.isWarm(loadBridgeStatus(), now: now)
        save(status, for: .bridgeStatus, mirrorToDefaults: false)
        if !wasWarm {
            notifier?.post(.bridgeChanged)
        }
    }

    public func clearBridgeStatus() {
        lock.lock()
        removeUnlocked(for: .bridgeStatus)
        lock.unlock()
        notifier?.post(.bridgeChanged)
    }

    public var bridgeHeartbeatAt: Date? {
        loadBridgeStatus().map { Date(timeIntervalSince1970: $0.heartbeatAt) }
    }

    public func isBridgeWarm(
        now: Date = Date(),
        maxAge: TimeInterval = YapBridgeTiming.heartbeatFreshness
    ) -> Bool {
        YapBridgeLogic.isWarm(loadBridgeStatus(), now: now, maxAge: maxAge)
    }

    // MARK: - Mac Sync State

    public func loadSyncState() -> YapSyncState {
        if let state = load(YapSyncState.self, for: .syncState) {
            return state
        }
        let fresh = YapSyncState()
        save(fresh, for: .syncState)
        return fresh
    }

    public func saveSyncState(_ state: YapSyncState) {
        save(state, for: .syncState)
    }

    // MARK: - Paired Macs & Compute

    /// The sync state with every paired Mac in `pairedMacs`. A pairing saved by a build
    /// that knew one Mac is moved into the list the first time this is called, with the
    /// "Away From This Wi-Fi" host from Settings, and written back.
    public func loadSyncStateMigratingPairedMacs(now: Date = Date()) -> YapSyncState {
        var state = loadSyncState()
        let wasListed = state.pairedMacs != nil
        guard state.reconcilePairedMacs(now: now) else { return state }
        if !wasListed {
            let settings = loadSettings()
            let host = settings.macCompanionHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty {
                state.setPrimaryAwayHost(YapSyncEndpoint(host: host, port: settings.macCompanionPort), now: now)
            }
        }
        saveSyncState(state)
        return state
    }

    /// Every Mac this iPhone is paired with, in the order they were paired.
    public func loadPairedMacs() -> [YapPairedMac] {
        loadSyncState().macs
    }

    /// Where Yap processes voice. Automatic until the user chooses otherwise; the setup
    /// guide always saves a choice, and This iPhone Only when it is left with no Mac paired.
    public func loadComputePreference() -> YapComputePreference {
        load(YapComputePreference.self, for: .computePreference) ?? YapComputePreference()
    }

    public func saveComputePreference(_ preference: YapComputePreference) {
        save(preference, for: .computePreference, mirrorToDefaults: false)
        notifier?.post(.storeUpdated)
    }

    // MARK: - Onboarding

    public func loadOnboardingState() -> YapOnboardingState {
        load(YapOnboardingState.self, for: .onboarding) ?? YapOnboardingState()
    }

    public func saveOnboardingState(_ state: YapOnboardingState) {
        save(state, for: .onboarding, mirrorToDefaults: false)
    }

    public var hasCompletedOnboarding: Bool {
        loadOnboardingState().hasCompletedOnboarding
    }

    /// The guide was on screen and answered: finished ("Start Using Yap", `skipped: false`)
    /// or left with Skip (`skipped: true`). Either way it is not shown at launch again.
    public func markOnboardingCompleted(skipped: Bool = false, now: Date = Date()) {
        saveOnboardingState(loadOnboardingState().acknowledged(skipped: skipped, now: now))
    }

    /// Whether the setup guide should come up at launch: until this version of it has been
    /// finished or skipped on screen. Asking changes nothing on disk, so someone who updated
    /// from a build without the guide, or whom an earlier build marked as done without
    /// showing it, sees it once, and keeps seeing it until they answer.
    public func shouldPresentOnboardingAtLaunch() -> Bool {
        YapOnboardingPolicy.shouldPresentAtLaunch(state: loadOnboardingState())
    }

    /// Whether Yap was already in use before the guide was answered: there are dictations,
    /// turns, a paired Mac, or the keyboard has been on screen. The guide greets an upgrade
    /// differently from a fresh install.
    public var isExistingUserForOnboarding: Bool {
        YapOnboardingPolicy.isExistingUser(
            hasHistory: !loadHistory().isEmpty,
            hasTurns: !loadTurns().isEmpty,
            hasPairedMac: !loadSyncState().macs.isEmpty,
            hasUsedKeyboard: loadKeyboardSetupStatus() != nil
        )
    }

    /// For store extensions in other files: posts only where this store posts at all.
    func postIfNotifying(_ notification: YapDarwinNotification) {
        notifier?.post(notification)
    }

    // MARK: - Sample Conversation Seeder (Simulator / Demo Helper)

    public static func makeSampleConversation(now: Date = Date()) -> [YapTranscriptTurn] {
        let sessionId = UUID()
        return [
            YapTranscriptTurn(
                speaker: "Maya",
                text: "Let's lock the iOS TestFlight scope for Friday so we ship a rock-solid local keyboard first.",
                timestamp: now.addingTimeInterval(-13 * 60),
                source: .meeting,
                sessionId: sessionId,
                soundTags: [.decision],
                moodTag: .focused,
                moodConfidence: 0.72
            ),
            YapTranscriptTurn(
                speaker: "Alex",
                text: "Parakeet via FluidAudio is running completely offline in the host app while the keyboard stays under 25 MB.",
                timestamp: now.addingTimeInterval(-11.5 * 60),
                source: .meeting,
                sessionId: sessionId,
                soundTags: [.focus, .laughter],
                moodTag: .upbeat,
                moodConfidence: 0.81
            ),
            YapTranscriptTurn(
                speaker: "You",
                text: "Awesome — we should verify the 5, 10, and 15 minute Quick Catch-Up strip right inside the keyboard tray.",
                timestamp: now.addingTimeInterval(-8.5 * 60),
                source: .meeting,
                sessionId: sessionId,
                soundTags: [.actionItem],
                moodTag: .energetic,
                moodConfidence: 0.64
            ),
            YapTranscriptTurn(
                speaker: "Maya",
                text: "Did we double-check that Privacy Lock hides Catch-Up summaries on both Home and Keyboard?",
                timestamp: now.addingTimeInterval(-6.5 * 60),
                source: .meeting,
                sessionId: sessionId,
                soundTags: [.question, .typing],
                moodTag: .calm,
                moodConfidence: 0.55
            ),
            YapTranscriptTurn(
                speaker: "Alex",
                text: "Yes, Privacy Lock zeroes out the summary payload before anything reaches the UI.",
                timestamp: now.addingTimeInterval(-3.5 * 60),
                source: .ambient,
                sessionId: sessionId,
                soundTags: [.decision, .doorbell],
                moodTag: .upbeat,
                moodConfidence: 0.6
            ),
            YapTranscriptTurn(
                speaker: "You",
                text: "Next step: I will run a full Simulator pass on iPhone 18 Pro and share screenshots with the team.",
                timestamp: now.addingTimeInterval(-1.2 * 60),
                source: .ambient,
                sessionId: sessionId,
                soundTags: [.actionItem],
                moodTag: .focused,
                moodConfidence: 0.7
            )
        ]
    }

    // MARK: - Marked Moments

    public static let bookmarkLimit = 200

    /// Oldest first, like turns.
    public func loadBookmarks() -> [YapMomentBookmark] {
        load([YapMomentBookmark].self, for: .bookmarks) ?? []
    }

    public func appendBookmark(_ bookmark: YapMomentBookmark) {
        var bookmarks = loadBookmarks()
        bookmarks.append(bookmark)
        if bookmarks.count > Self.bookmarkLimit {
            bookmarks.removeFirst(bookmarks.count - Self.bookmarkLimit)
        }
        save(bookmarks, for: .bookmarks, mirrorToDefaults: false)
    }

    public func deleteBookmark(id: UUID) {
        var bookmarks = loadBookmarks()
        bookmarks.removeAll { $0.id == id }
        save(bookmarks, for: .bookmarks, mirrorToDefaults: false)
    }

    public func clearBookmarks() {
        lock.lock()
        removeUnlocked(for: .bookmarks)
        lock.unlock()
    }

    // MARK: - Timeline Gaps

    public static let timelineGapLimit = 200

    /// When nothing was recorded, and why. Oldest first, like turns, and without the ones
    /// too short to show: what is stored can end with some that may still grow.
    public func loadTimelineGaps() -> [YapTimelineGapSpan] {
        YapTimelineGapSpan.coalesced(load([YapTimelineGapSpan].self, for: .timelineGaps) ?? [])
    }

    /// Adds a gap that is over. One too short to show is kept until the next one, which may
    /// carry on from it (`YapTimelineGapSpan.kept`). Returns the gaps to show now.
    @discardableResult
    public func appendTimelineGap(_ gap: YapTimelineGapSpan) -> [YapTimelineGapSpan] {
        lock.lock()
        defer { lock.unlock() }
        let stored = loadUnlocked([YapTimelineGapSpan].self, for: .timelineGaps) ?? []
        let gaps = Array(YapTimelineGapSpan.kept(stored, adding: gap).suffix(Self.timelineGapLimit))
        if gaps != stored {
            saveUnlocked(gaps, for: .timelineGaps, mirrorToDefaults: false)
        }
        return YapTimelineGapSpan.coalesced(gaps)
    }

    /// Removes the gaps of a meeting that was deleted. Returns the ones that are left.
    @discardableResult
    public func deleteTimelineGaps(sessionId: UUID) -> [YapTimelineGapSpan] {
        lock.lock()
        defer { lock.unlock() }
        let stored = loadUnlocked([YapTimelineGapSpan].self, for: .timelineGaps) ?? []
        let gaps = stored.filter { $0.sessionId != sessionId }
        if gaps != stored {
            saveUnlocked(gaps, for: .timelineGaps, mirrorToDefaults: false)
        }
        return YapTimelineGapSpan.coalesced(gaps)
    }

    public func clearTimelineGaps() {
        lock.lock()
        removeUnlocked(for: .timelineGaps)
        lock.unlock()
    }

    // MARK: - Visual Moments
    // The records only. Their photos, the limits and everything built on these two are in
    // `YapVisualCaptureModels.swift`.

    /// Catch-Up asks for these with every turn and every time Yap Keyboard draws its
    /// drawer, so the file is only read again when it has changed: here, or in the other
    /// process.
    func loadVisualMomentRecords() -> [YapVisualMoment] {
        lock.lock()
        defer { lock.unlock() }
        let values = try? fileURL(for: .visualMoments)
            .resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = values?.contentModificationDate.map {
            VisualMomentFileStamp(modified: $0, bytes: values?.fileSize ?? 0)
        }
        if let stamp, let cached = visualMomentCache, cached.stamp == stamp {
            return cached.moments
        }
        let stored = loadUnlocked([YapVisualMoment].self, for: .visualMoments) ?? []
        // A photo an earlier build left a `.dayCover` after it stopped being the cover is
        // put right here, before anything reads it: the first upload pass included.
        let moments = YapVisualMoment.settlingLegacyCovers(stored)
        // Kept under the stamp the file had when it was read. Writing it back below changes
        // the file, so the next read takes it in once more and finds nothing to settle.
        visualMomentCache = stamp.map { ($0, moments) }
        if moments != stored {
            // Where this cannot be written (Yap Keyboard without Full Access) every read
            // settles the same way: the new `uploadId` follows from the old one.
            saveUnlocked(moments, for: .visualMoments, mirrorToDefaults: false)
        }
        return moments
    }

    func saveVisualMomentRecords(_ moments: [YapVisualMoment]) {
        save(moments, for: .visualMoments, mirrorToDefaults: false)
        lock.lock()
        visualMomentCache = nil
        lock.unlock()
        notifier?.post(.storeUpdated)
    }

    /// The Mac's artwork of days whose cover it made from a private photo, kept apart from
    /// the photos so it outlasts them (`privateCoverArtworkIDs`).
    func loadFormerPrivateCoverArtworkIDs() -> [String] {
        (load([String].self, for: .formerPrivateCovers) ?? []).filter(YapArtwork.isValidID)
    }

    func saveFormerPrivateCoverArtworkIDs(_ ids: [String]) {
        guard ids != loadFormerPrivateCoverArtworkIDs() else { return }
        save(ids, for: .formerPrivateCovers, mirrorToDefaults: false)
    }

    /// The days a private photo was sent to the Mac to be the cover of (`privateCoverDays`).
    func loadPrivateCoverDayRecords() -> [YapPrivateCoverDay] {
        load([YapPrivateCoverDay].self, for: .privateCoverDays) ?? []
    }

    /// Returns whether the days are on disk now: already there, or written just now. A
    /// private photo is only sent to the Mac to be a cover once this has said yes
    /// (`mediaUploadRequest`), so a write that failed is never passed over in silence.
    @discardableResult
    func savePrivateCoverDayRecords(_ days: [YapPrivateCoverDay]) -> Bool {
        guard days != loadPrivateCoverDayRecords() else { return true }
        return save(days, for: .privateCoverDays, mirrorToDefaults: false)
    }

    /// The photos deleted on this iPhone that a Mac may still have, until that Mac has
    /// said each is gone (`YapVisualMediaRemovalQueue`). Ids only.
    public func loadPendingMediaRemovals() -> YapVisualMediaRemovalQueue {
        YapVisualMediaRemovalQueue(entries: load([YapPendingMediaRemoval].self, for: .pendingMediaRemovals) ?? [])
    }

    /// Reads the queue, changes it and writes it back as one step, so a deletion written
    /// down on one thread and an answer taken in on another never undo each other.
    /// Written only when it changed.
    @discardableResult
    public func updatePendingMediaRemovals<Result>(
        _ change: (inout YapVisualMediaRemovalQueue) -> Result
    ) -> Result {
        lock.lock()
        defer { lock.unlock() }
        let stored = YapVisualMediaRemovalQueue(
            entries: loadUnlocked([YapPendingMediaRemoval].self, for: .pendingMediaRemovals) ?? []
        )
        var queue = stored
        let result = change(&queue)
        if queue != stored {
            saveUnlocked(queue.entries, for: .pendingMediaRemovals, mirrorToDefaults: false)
        }
        return result
    }

    /// The versions of a day's cover on the Mac that are a photo from this iPhone, kept
    /// apart from the photos so they outlast them (`photoCoverVersions`).
    func loadPhotoCoverVersionRecords() -> [YapPhotoCoverVersion] {
        (load([YapPhotoCoverVersion].self, for: .photoCoverVersions) ?? []).filter(\.isValid)
    }

    func savePhotoCoverVersionRecords(_ versions: [YapPhotoCoverVersion]) {
        guard versions != loadPhotoCoverVersionRecords() else { return }
        save(versions, for: .photoCoverVersions, mirrorToDefaults: false)
    }

    // MARK: - Meeting Annotations
    // The record only. What is built on it is in `YapMeetingLibrary.swift`.

    func loadMeetingAnnotationRecord() -> YapMeetingAnnotations? {
        load(YapMeetingAnnotations.self, for: .meetingAnnotations)
    }

    func saveMeetingAnnotationRecord(_ annotations: YapMeetingAnnotations) {
        save(annotations, for: .meetingAnnotations, mirrorToDefaults: false)
    }

    // MARK: - Playback Places
    // The record only. What is kept in it is in `YapPlaybackThreadMath.swift`.

    func loadPlaybackPlaces() -> YapPlaybackPlaces {
        load(YapPlaybackPlaces.self, for: .playbackPlaces) ?? YapPlaybackPlaces()
    }

    /// Nothing is written when nothing changes.
    func updatePlaybackPlaces(_ change: (inout YapPlaybackPlaces) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let stored = loadUnlocked(YapPlaybackPlaces.self, for: .playbackPlaces) ?? YapPlaybackPlaces()
        var next = stored
        change(&next)
        guard next != stored else { return }
        saveUnlocked(next, for: .playbackPlaces, mirrorToDefaults: false)
    }

    // MARK: - Low-Level Persistence

    private func fileURL(for key: Key) -> URL {
        containerURL.appendingPathComponent("\(key.rawValue).json")
    }

    /// Returns whether the value can be read back: its file was written, or, where it is
    /// mirrored, the defaults have it.
    @discardableResult
    private func save<T: Encodable>(_ value: T, for key: Key, mirrorToDefaults: Bool = true) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return saveUnlocked(value, for: key, mirrorToDefaults: mirrorToDefaults)
    }

    @discardableResult
    private func saveUnlocked<T: Encodable>(_ value: T, for key: Key, mirrorToDefaults: Bool) -> Bool {
        guard let data = try? encoder.encode(value) else { return false }
        try? fileManager.createDirectory(at: containerURL, withIntermediateDirectories: true)
        var isWritten = true
        do {
            try data.write(to: fileURL(for: key), options: .atomic)
        } catch {
            isWritten = false
        }
        if mirrorToDefaults {
            defaults.set(data, forKey: key.rawValue)
        }
        return isWritten || mirrorToDefaults
    }

    private func load<T: Decodable>(_ type: T.Type, for key: Key) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked(type, for: key)
    }

    private func loadUnlocked<T: Decodable>(_ type: T.Type, for key: Key) -> T? {
        let url = fileURL(for: key)
        if let data = try? Data(contentsOf: url),
           let decoded = try? decoder.decode(type, from: data) {
            return decoded
        }
        if let data = defaults.data(forKey: key.rawValue),
           let decoded = try? decoder.decode(type, from: data) {
            return decoded
        }
        return nil
    }

    private func removeUnlocked(for key: Key) {
        try? fileManager.removeItem(at: fileURL(for: key))
        defaults.removeObject(forKey: key.rawValue)
    }
}
