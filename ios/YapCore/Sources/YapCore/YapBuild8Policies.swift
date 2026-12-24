import Foundation

// What three of the switches in Settings decide: whether Ambient Listening starts when Yap
// is opened, whether it is picked up again after iOS took the microphone, and whether a
// photo taken in Yap may be copied to the Photos library. Plain logic with no audio and no
// Photos in it, so each rule is unit tested; the speech service, the app model and the
// capture service are built on them.
//
// "Real-Photo Day Covers" is decided where the covers are put on their days:
// `YapLocalVibesBuilder.applyingDayCovers`.

// MARK: - Auto-Start on App Open

/// "Auto-Start on App Open" (`YapSettings.autoStartAmbientOnLaunch`): Ambient Listening
/// comes on when Yap is opened, once per launch.
///
/// It is asked at launch, or once the setup guide is off the screen when the guide was
/// shown first. Asking again is safe: the first time the switch is on is the one look
/// there is, and nothing is started that is already on.
public struct YapAmbientAutoStart: Equatable, Sendable {
    /// The one look has been had this launch.
    public private(set) var wasConsidered = false

    public init() {}

    /// Returns whether Ambient Listening is to be started now.
    ///
    /// - Parameter isMicrophoneOrScreenTaken: a dictation is running or about to, or the
    ///   Action Button's sheet is up. The look is used up all the same: Ambient Listening
    ///   does not come on by itself a while into using Yap.
    public mutating func consider(
        isEnabled: Bool,
        isAmbientListening: Bool,
        isMeetingActive: Bool,
        isMicrophoneOrScreenTaken: Bool
    ) -> Bool {
        guard isEnabled, !wasConsidered else { return false }
        wasConsidered = true
        return !isAmbientListening && !isMeetingActive && !isMicrophoneOrScreenTaken
    }
}

// MARK: - Resume After Calls & Interruptions

/// "Resume After Calls & Interruptions" (`YapSettings.autoResumeAmbientAfterInterruption`),
/// for the moment iOS gives the microphone back: a call is over, Siri is done, another
/// app stopped recording.
///
/// A dictation is not one of these. It is Yap's own use of the microphone, Ambient
/// Listening only waits for it, and it always carries on afterwards, whatever the switch
/// says.
///
/// With the switch off, Ambient Listening is not left paused: it ends, the way it does
/// when it is turned off by hand, and the user starts it again. Paused, it would have no
/// button to resume it, and anything that brings the microphone back for another reason
/// would start it listening again.
///
/// The switch is about Ambient Listening only. A meeting that is being recorded carries
/// on after the call, and so does the keyboard's voice bridge.
public enum YapAmbientResumePolicy {
    public struct Decision: Equatable, Sendable {
        /// Turn Ambient Listening off. It was on, and it is not to be picked up again.
        public var endsAmbientListening: Bool
        /// Bring the audio engine back now, for whatever still needs it.
        public var revivesEngine: Bool

        public init(endsAmbientListening: Bool, revivesEngine: Bool) {
            self.endsAmbientListening = endsAmbientListening
            self.revivesEngine = revivesEngine
        }
    }

    /// - Parameters:
    ///   - autoResume: the switch.
    ///   - isMeetingActive: a meeting is being recorded, with or without Ambient
    ///     Listening underneath it.
    ///   - keepsBridgeWarm: Yap Keyboard's voice bridge is on.
    ///   - systemAllowsResume: iOS said the audio may be resumed (`.shouldResume`). When
    ///     it did not, nothing is started here; Ambient Listening still ends with the
    ///     switch off, so that coming back to Yap does not start it either.
    public static func afterInterruption(
        autoResume: Bool,
        isAmbientListening: Bool,
        isMeetingActive: Bool,
        keepsBridgeWarm: Bool,
        systemAllowsResume: Bool
    ) -> Decision {
        let ends = isAmbientListening && !autoResume
        let stillListening = isAmbientListening && !ends
        let needsEngine = stillListening || isMeetingActive || keepsBridgeWarm
        return Decision(endsAmbientListening: ends, revivesEngine: systemAllowsResume && needsEngine)
    }

    /// Shown on the Ambient tab after Ambient Listening ended this way.
    public static let stoppedMessage = "Ambient Listening ended when something else took the microphone."

    /// The switch in Settings → Ambient & Meetings, and the line under it. They say what
    /// the switch does and nothing more: it is about calls and other interruptions by
    /// iOS, not about dictating.
    public static let settingTitle = "Resume After Calls & Interruptions"
    public static let settingExplanation = "Automatically resume Ambient Listening after phone calls or audio interruptions. When off, Ambient Listening ends and saves your session when interrupted."
}

/// Which capture an interruption belongs to.
///
/// iOS says when an interruption begins and, not always and not always promptly, when it
/// is over. In between, Yap may have answered it already (it came back to the foreground,
/// the audio route changed, something else brought the engine back), and the capture that
/// was interrupted may have been stopped and another one started. The late notice is then
/// about a capture that is gone, or about an interruption that has been dealt with, and
/// must not be answered a second time: with "Resume After Calls & Interruptions" off, the
/// answer is to end Ambient Listening, and it would end the one that was just started.
///
/// So every capture has a token, and the interruption remembers the token of the capture
/// it held. Only an interruption that is still outstanding, of the capture that is running
/// now, is answered (`interruptionEnded`).
public struct YapAmbientInterruptions: Equatable, Sendable {
    public typealias CaptureToken = UInt64

    /// The capture that is running, when one is.
    public private(set) var currentCapture: CaptureToken?
    /// The capture an interruption is holding, until that interruption is answered.
    public private(set) var interruptedCapture: CaptureToken?
    private var lastToken: CaptureToken = 0

    public init() {}

    /// The capture that is running is held by an interruption nobody has answered yet.
    public var isCurrentCaptureInterrupted: Bool {
        Self.isOutstanding(interrupted: interruptedCapture, current: currentCapture)
    }

    /// The whole rule: there is an interruption, and it is of the capture running now.
    public static func isOutstanding(interrupted: CaptureToken?, current: CaptureToken?) -> Bool {
        guard let interrupted, let current else { return false }
        return interrupted == current
    }

    /// A capture started. An interruption of the one before it is not this one's.
    @discardableResult
    public mutating func captureBegan() -> CaptureToken {
        lastToken &+= 1
        currentCapture = lastToken
        interruptedCapture = nil
        return lastToken
    }

    /// The capture was stopped. Whatever interrupted it has nothing left to answer for.
    public mutating func captureEnded() {
        currentCapture = nil
        interruptedCapture = nil
    }

    /// iOS took the microphone. Returns whether a capture is held from here on; with none
    /// running there is nothing to hold, and nothing to answer later.
    @discardableResult
    public mutating func interruptionBegan() -> Bool {
        guard let currentCapture else { return false }
        interruptedCapture = currentCapture
        return true
    }

    /// The interruption is over, as far as whoever calls this can tell: iOS said so, Yap
    /// came back to the foreground, the route changed, or the engine is running again.
    ///
    /// Returns whether it is to be answered: `true` only the first time, and only for the
    /// capture that is running now. `false` for a notice that comes after the interruption
    /// was answered already, after its capture was stopped, or with no interruption on
    /// record at all; Ambient Listening is then left exactly as it is.
    public mutating func interruptionEnded() -> Bool {
        let isOutstanding = isCurrentCaptureInterrupted
        interruptedCapture = nil
        return isOutstanding
    }
}

// MARK: - Real-Photo Day Covers

/// What the "Vibes Cover" controls say about a photo, with "Real-Photo Day Covers"
/// (`YapSettings.useRealPhotoDayCovers`) on and off.
///
/// Off, Vibes shows no photo as a day's cover (`YapLocalVibesBuilder.applyingDayCovers`).
/// A photo can still be chosen as one: the choice is kept, a paired Mac goes by it, and it
/// is what Vibes shows once the switch is on again. So the controls stay, and each says
/// that nothing will be seen of it in Vibes for now, and where to change that. None of
/// them promises a cover that is not going to appear.
public enum YapPhotoCoverCopy {
    /// Where the switch is, as Settings names it.
    public static let settingsPath = "Settings → Vibes & Visual Capture"
    /// One line, beside or under a control.
    public static let offNote = "Photo covers are off in Settings"
    /// The whole of it, where there is room.
    public static let offExplanation = "Real-Photo Day Covers is off, so Vibes does not show photos as covers. Turn it on in \(settingsPath) to see this photo as its day’s cover."

    /// The mark on a photo that is its day's cover.
    public static func mark(useRealPhotoDayCovers: Bool) -> String {
        useRealPhotoDayCovers ? "Vibes Cover" : "Cover Hidden"
    }

    public static func markAccessibilityLabel(useRealPhotoDayCovers: Bool) -> String {
        useRealPhotoDayCovers ? "Vibes cover" : "Vibes cover, hidden. \(offNote)."
    }

    /// Under the switch on a photo's own page. `day` is how the day is written out there.
    public static func detailFooter(day: String, useRealPhotoDayCovers: Bool) -> String {
        useRealPhotoDayCovers ? "Shows this photo as the album art for \(day) in Vibes." : offExplanation
    }

    /// Under the camera's Cover mode.
    public static func cameraHint(useRealPhotoDayCovers: Bool) -> String {
        useRealPhotoDayCovers ? "Becomes today's cover in Vibes" : "\(offNote): not shown in Vibes"
    }

    /// A photo is offered to be made a cover by a swipe only where the swipe does what it
    /// says. Taking a cover away is always offered.
    public static func offersSwipe(isCover: Bool, useRealPhotoDayCovers: Bool) -> Bool {
        isCover || useRealPhotoDayCovers
    }
}

// MARK: - Save Snaps to Photos

/// "Save Snaps to Photos" (`YapSettings.saveSnapsToPhotos`) and Privacy Lock: a photo taken
/// in Yap is copied to the Photos library only with the switch on and the lock off.
public enum YapPhotosSavePolicy {
    /// Why a photo is not copied to Photos. The raw value is what the log says.
    public enum Refusal: String, Equatable, Sendable, CaseIterable {
        case settingOff = "setting_off"
        /// While Privacy Lock is on, a photo taken in Yap stays in Yap.
        case privacyLock = "privacy_lock"
        /// The save was under way when Privacy Lock came on.
        case cancelled
        /// Which photos are held is not read, or not written down (`YapCaptureHold.isBlocked`).
        case holdNotSaved = "hold_not_saved"
    }

    /// The lock is named first: it is the reason that matters when both hold.
    public static func refusal(saveSnapsToPhotos: Bool, privacyLockEnabled: Bool) -> Refusal? {
        if privacyLockEnabled { return .privacyLock }
        if !saveSnapsToPhotos { return .settingOff }
        return nil
    }

    public static func refusal(for settings: YapSettings) -> Refusal? {
        refusal(saveSnapsToPhotos: settings.saveSnapsToPhotos, privacyLockEnabled: settings.privacyLockEnabled)
    }
}

/// The copies to Photos that are under way, and the one place that says whether one of
/// them may still go on.
///
/// Saving takes three steps with a wait before each: iOS asks for permission, the change
/// is handed to the Photos library, and the library runs it. Privacy Lock can come on
/// during any of them, and go off and on again. So a save gets its ticket as the shutter
/// is pressed (`begin`), is asked before each step (`refusal(for:)`), and makes its request
/// to the Photos library only through `performIfAuthorized`, which is told no when
///
///   - Privacy Lock came on since the ticket was handed out (`setPrivacyLock`,
///     `cancelAll`), even if the lock has been turned off again: a save that was called
///     off stays called off; or
///   - Privacy Lock is on, as this gate was last told or as the settings say, read afresh;
///     or
///   - "Save Snaps to Photos" is off in those settings, unless the user asked for this photo by
///     name (`beginExplicit`); or
///   - which photos are held is not on disk (`settleHold`).
///
/// One lock is held across all of it. Asking whether a save may go on and making its
/// request are a single step, and so are writing the setting that turns Privacy Lock on
/// and calling the saves off. Neither can land in the middle of the other: a request is
/// made either wholly before the lock came on, or not at all.
///
/// A request that has been made cannot be called off: the library takes a moment over it, and tells
/// nobody that it has begun. The gate goes on following it until the library is done. One that was
/// to be called off in that time is in Photos and was not to be, which is what `requestEnded` says:
/// whoever made it takes it out again.
///
/// Asked from any thread: the Photos library runs its change block on a queue of its own.
/// What is passed to `performIfAuthorized`, `setPrivacyLock` and `settleHold` runs with that lock
/// held and must not call back into the gate.
public final class YapPhotoSaveGate: @unchecked Sendable {
    /// One save that is under way.
    public struct Ticket: Hashable, Sendable {
        fileprivate let id: UUID
    }

    private let lock = NSLock()
    private var pending: Set<UUID> = []
    /// The saves the user asked for by name ("Save to Photos"), which the switch has no say over.
    private var explicit: Set<UUID> = []
    /// The requests the library has and is not done with, and why the photo of each was not to be
    /// copied after all, once that is so.
    private var requested: [UUID: YapPhotosSavePolicy.Refusal?] = [:]
    /// Privacy Lock is on, as far as this gate has been told. Kept beside the settings on
    /// disk, which another process, or a write that was already on its way, can change.
    private var isLockedOut: Bool
    /// Which photos are held is on disk. Until it is, any of them may be one that is.
    private var isHoldSaved: Bool
    private let settings: () -> YapSettings

    /// - Parameter settings: the settings as they are saved right now, not a copy taken
    ///   when the photo was: `YapSharedStore.loadSettings`.
    /// - Parameter isHoldSaved: `false` where photos can be held: no request is made then
    ///   before `settleHold` has said that what is held is known.
    public init(settings: @escaping () -> YapSettings, isHoldSaved: Bool = true) {
        self.settings = settings
        self.isHoldSaved = isHoldSaved
        self.isLockedOut = settings().privacyLockEnabled
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    /// Why nothing is copied to Photos right now. Called with the lock held.
    private func standingRefusal(isExplicit: Bool = false) -> YapPhotosSavePolicy.Refusal? {
        if isLockedOut { return .privacyLock }
        let settings = settings()
        return YapPhotosSavePolicy.refusal(
            saveSnapsToPhotos: isExplicit || settings.saveSnapsToPhotos, privacyLockEnabled: settings.privacyLockEnabled
        )
    }

    /// A photo was taken. Returns the ticket its save carries from here on, or `nil` when
    /// it is not to be saved at all. Asked as the shutter is pressed, before the photo is
    /// prepared: Privacy Lock coming on while that goes on then calls this save off too.
    public func begin() -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        guard standingRefusal() == nil else { return nil }
        let ticket = Ticket(id: UUID())
        pending.insert(ticket.id)
        return ticket
    }

    /// The user asked for this one photo to be saved. "Save Snaps to Photos" is about the ones that
    /// are saved by themselves and does not refuse it. Everything else does as ever: Privacy Lock,
    /// being called off, and a hold that is not written down.
    public func beginExplicit() -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        guard standingRefusal(isExplicit: true) == nil else { return nil }
        let ticket = Ticket(id: UUID())
        pending.insert(ticket.id)
        explicit.insert(ticket.id)
        return ticket
    }

    /// Why this save must stop here, or `nil` when it may take its next step. This is for
    /// stopping early, before a wait. It does not allow the request to the Photos library
    /// to be made: only `performIfAuthorized` does.
    public func refusal(for ticket: Ticket) -> YapPhotosSavePolicy.Refusal? {
        lock.lock()
        defer { lock.unlock() }
        guard pending.contains(ticket.id) else { return .cancelled }
        return standingRefusal(isExplicit: explicit.contains(ticket.id)) ?? holdRefusal()
    }

    /// Asked of a save that is under way, and not as one begins: a photo taken meanwhile gets its
    /// ticket, and is copied once what is held is written down. Called with the lock held.
    private func holdRefusal() -> YapPhotosSavePolicy.Refusal? {
        isHoldSaved ? nil : .holdNotSaved
    }

    /// The save's last step. Runs `request`, which makes the request to the Photos
    /// library, when the save may still go on, and returns `nil`; otherwise returns why
    /// not and runs nothing.
    ///
    /// The question and `request` are one step under the gate's lock, the lock
    /// `setPrivacyLock` and `cancelAll` take. Privacy Lock cannot come on between the two,
    /// and a save it called off never gets here, however often the lock was switched in
    /// between. The ticket is used up: a save makes one request, and asks what became of it once
    /// the library is done (`requestEnded`).
    @discardableResult
    public func performIfAuthorized(
        _ ticket: Ticket,
        _ request: () throws -> Void
    ) rethrows -> YapPhotosSavePolicy.Refusal? {
        lock.lock()
        defer { lock.unlock() }
        guard pending.contains(ticket.id) else { return .cancelled }
        if let refusal = standingRefusal(isExplicit: explicit.contains(ticket.id)) ?? holdRefusal() { return refusal }
        pending.remove(ticket.id)
        try request()
        requested.updateValue(nil, forKey: ticket.id)
        return nil
    }

    /// The library is done with the request of this save, and has the photo. Returns why it was not
    /// to have it after all: it was called off, or Privacy Lock came on, or what is held could not
    /// be written down, while the library was at it. `nil` when the copy stays.
    ///
    /// One step under the gate's lock: whatever calls the copy off comes before this and is seen
    /// here, or after it, when the photo was in Photos already.
    public func requestEnded(_ ticket: Ticket) -> YapPhotosSavePolicy.Refusal? {
        lock.lock()
        defer { lock.unlock() }
        return requested.removeValue(forKey: ticket.id) ?? nil
    }

    /// These requests are with the library, and were not to be made. Called with the lock held. The
    /// first reason stands.
    private func regret(_ ids: [UUID], because reason: YapPhotosSavePolicy.Refusal) {
        for id in ids where requested[id] == .some(nil) { requested.updateValue(reason, forKey: id) }
    }

    /// What is held has changed. `write` writes it down and returns whether that is on disk
    /// now; until it has been, no request is made to the Photos library for any photo.
    ///
    /// One step under the gate's lock, like `setPrivacyLock`: a request is made before the
    /// hold changed, or after it is known to be saved, and never while it is being written.
    @discardableResult
    public func settleHold(_ write: () -> Bool) -> Bool {
        settleHold(renewing: [], write) == nil
    }

    /// The same, and when it could not be written, `tickets` are called off in that same step and
    /// each has another in its place (`renew`), which is good for nothing before the hold is on
    /// disk. A save that is told no and is over before anyone else gets to ask here ends its old
    /// ticket, and not the copy that is still due.
    ///
    /// Returns the new ticket of each that has one, and `nil` when the hold is on disk.
    public func settleHold(renewing tickets: [Ticket], _ write: () -> Bool) -> [Ticket: Ticket]? {
        lock.lock()
        defer { lock.unlock() }
        isHoldSaved = write()
        guard !isHoldSaved else { return nil }
        regret(Array(requested.keys), because: .holdNotSaved)
        return tickets.reduce(into: [:]) { $0[$1] = renewed($1) }
    }

    /// Calls `ticket` off, and returns another in its place for the version of the photo that
    /// comes. `nil` when nothing more is to be copied: it was called off already, its request has
    /// been made, or Privacy Lock is on or the switch off. One that only waits for the hold to be
    /// written down has another.
    public func renew(_ ticket: Ticket) -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        return renewed(ticket)
    }

    /// Called with the lock held.
    private func renewed(_ ticket: Ticket) -> Ticket? {
        guard pending.remove(ticket.id) != nil else {
            regret([ticket.id], because: .cancelled)
            return nil
        }
        let isExplicit = explicit.remove(ticket.id) != nil
        guard standingRefusal(isExplicit: isExplicit) == nil else { return nil }
        let next = Ticket(id: UUID())
        pending.insert(next.id)
        if isExplicit { explicit.insert(next.id) }
        return next
    }

    /// The photo is not to be copied. A save that has not made its request makes none, and one that
    /// has finds out as the library is done (`requestEnded`).
    public func callOff(_ ticket: Ticket) {
        lock.lock()
        defer { lock.unlock() }
        explicit.remove(ticket.id)
        if pending.remove(ticket.id) == nil { regret([ticket.id], because: .cancelled) }
    }

    /// The save is over, saved or not.
    public func finish(_ ticket: Ticket) {
        lock.lock()
        pending.remove(ticket.id)
        explicit.remove(ticket.id)
        requested[ticket.id] = nil
        lock.unlock()
    }

    /// Privacy Lock is switched. `write` saves the setting.
    ///
    /// On: from the moment this returns no request is made to the Photos library. The
    /// gate is locked out, every save that is under way is called off, and the setting is
    /// written, all in one step that no `performIfAuthorized` can land in the middle of.
    /// Off: the setting is written first and the gate opened after it, so photos taken
    /// from then on are saved again. The saves that were called off stay called off.
    ///
    /// Returns how many saves were called off.
    @discardableResult
    public func setPrivacyLock(_ enabled: Bool, write: () -> Void = {}) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else {
            write()
            isLockedOut = false
            return 0
        }
        isLockedOut = true
        let count = pending.count
        pending.removeAll()
        explicit.removeAll()
        regret(Array(requested.keys), because: .privacyLock)
        write()
        return count
    }

    /// Every save that is under way is called off. Returns how many.
    @discardableResult
    public func cancelAll() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let count = pending.count
        pending.removeAll()
        explicit.removeAll()
        regret(Array(requested.keys), because: .cancelled)
        return count
    }
}
