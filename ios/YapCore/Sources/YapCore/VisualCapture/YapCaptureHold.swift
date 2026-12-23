import Foundation

// The few seconds after the shutter. "Saved to Ambient · Undo · Lock" is up, and until it is
// gone nothing about the photo leaves this iPhone: not to the Mac, not to Photos. So Undo and
// Lock act before there is anything to take back.
//
// Only the user ends that, with Yap in front of them. Time does not pass for a pill while Yap is
// off the screen, and what is held is written down (`YapSharedStore.saveCaptureHold`): iOS ending
// Yap in the background with blocks half placed lets nothing go either.

/// The moments that go nowhere for now, and why each does not.
public struct YapCaptureHold: Codable, Equatable, Sendable {
    /// Why a moment is held until the user says so, with no pill and no page to close for it.
    public enum Reason: String, Codable, Equatable, Sendable {
        /// Yap was ended while its page was open or its blocks were being placed.
        case interrupted
        /// It was to be locked, and could not be.
        case lockFailed
    }

    private enum Pill: Codable, Equatable, Sendable {
        /// Up, and gone by then at the latest.
        case until(Date)
        /// Up as Yap left the screen, with this much of its time left.
        case stopped(TimeInterval)
        /// Its photo is open at full size, for as long as that takes.
        case open
    }

    /// How long past its pill a moment is held at most. A pill that is never heard of again must
    /// not keep a photo from the Mac for good.
    public static let slack: TimeInterval = 2

    private var pills: [UUID: Pill] = [:]
    /// Blocks are being placed on it.
    private var editing: Set<UUID> = []
    private var kept: [UUID: Reason] = [:]
    /// Yap is off the screen. Nothing is let go of until it is back.
    public private(set) var isAway = false

    public init() {}

    public var ids: Set<UUID> { Set(pills.keys).union(editing).union(kept.keys) }
    public var isEmpty: Bool { ids.isEmpty }

    public func isHeld(_ id: UUID, now: Date = Date()) -> Bool {
        if editing.contains(id) || kept[id] != nil { return true }
        switch pills[id] {
        case .until(let end): return now < end
        case .stopped, .open: return true
        case nil: return false
        }
    }

    public func isEditing(_ id: UUID) -> Bool { editing.contains(id) }

    /// Why `id` waits for the user's word. `nil` when it does not.
    public func reason(_ id: UUID) -> Reason? { kept[id] }

    // MARK: Holding

    /// The pill for `id` goes up at `now`, for `duration`.
    public mutating func hold(_ id: UUID, for duration: TimeInterval, now: Date = Date()) {
        let time = max(0, duration) + Self.slack
        pills[id] = isAway ? .stopped(time) : .until(now.addingTimeInterval(time))
    }

    /// The photo was opened from its pill. Held until its page is closed, however long that is.
    public mutating func holdOpen(_ id: UUID) {
        pills[id] = .open
    }

    /// Blocks are being placed on it, wherever it was opened from.
    public mutating func beginEditing(_ id: UUID) {
        editing.insert(id)
    }

    /// Held until the user says what is to become of it (`letGo`).
    public mutating func keep(_ id: UUID, because reason: Reason) {
        kept[id] = reason
    }

    // MARK: Letting Go

    /// The pill is gone, or the page that was opened from it. Whether the moment may go now: only
    /// then is there something to send off.
    ///
    /// Not while Yap is off the screen. Its time then runs out once Yap is back.
    @discardableResult
    public mutating func release(_ id: UUID) -> Bool {
        guard pills[id] != nil else { return false }
        guard !isAway else {
            pills[id] = .stopped(Self.slack)
            return false
        }
        pills[id] = nil
        return !isHeld(id)
    }

    /// The blocks are on, or were given up. Whether the moment may go now.
    @discardableResult
    public mutating func endEditing(_ id: UUID) -> Bool {
        guard editing.remove(id) != nil else { return false }
        if isAway, pills[id] == nil { pills[id] = .stopped(Self.slack) }
        return !isHeld(id)
    }

    /// The user has seen to a moment that was interrupted: it is covered now.
    public mutating func settle(_ id: UUID) {
        if kept[id] == .interrupted { kept[id] = nil }
    }

    /// The user says it may go. Whether it may, and did not before.
    @discardableResult
    public mutating func letGo(_ id: UUID) -> Bool {
        guard kept.removeValue(forKey: id) != nil else { return false }
        return !isHeld(id)
    }

    /// Undone, deleted or locked: there is nothing to hold any more, and nothing to send.
    public mutating func drop(_ id: UUID) {
        pills[id] = nil
        editing.remove(id)
        kept[id] = nil
    }

    // MARK: Off the Screen

    /// Yap leaves the screen, and every pill stops where it is.
    public mutating func leave(now: Date = Date()) {
        isAway = true
        for case (let id, .until(let end)) in pills {
            pills[id] = .stopped(max(Self.slack, end.timeIntervalSince(now)))
        }
    }

    /// Yap is back in front of the user, and the pills go on with the time they had left: how
    /// long that is for each.
    public mutating func comeBack(now: Date = Date()) -> [UUID: TimeInterval] {
        isAway = false
        var left: [UUID: TimeInterval] = [:]
        for case (let id, .stopped(let time)) in pills {
            pills[id] = .until(now.addingTimeInterval(time))
            left[id] = time
        }
        return left
    }

    /// What was written down, in a process that has only just started, of the moments that are
    /// still here and could still go somewhere. A pill has a little time left once Yap is in front of the user. A photo that
    /// was open or being covered waits for the user's word: nobody has said it was done.
    public func afterRelaunch(existing: Set<UUID>) -> YapCaptureHold {
        var hold = YapCaptureHold()
        hold.isAway = true
        for id in ids where existing.contains(id) {
            if let reason = kept[id] {
                hold.kept[id] = reason
            } else if editing.contains(id) || pills[id] == .open {
                hold.kept[id] = .interrupted
            } else if case .stopped(let time)? = pills[id] {
                hold.pills[id] = .stopped(max(Self.slack, time))
            } else {
                hold.pills[id] = .stopped(YapCaptureUndo.savedDuration)
            }
        }
        return hold
    }

    // MARK: Sending

    /// The photos that may be sent now: not held, and with nothing of an earlier version still
    /// to be taken back from the Mac. The Mac deletes every version of a photo it is asked to
    /// drop, so one sent before that has been answered would be deleted with the old one.
    public func sendable(
        _ pending: [YapVisualMoment], waitingRemovals: Set<UUID>, now: Date = Date()
    ) -> [YapVisualMoment] {
        pending.filter {
            !isHeld($0.id, now: now) && !waitingRemovals.contains($0.id) && $0.protection?.unfinished == nil
        }
    }
}

public extension YapSharedStore {
    private static var captureHoldFilename: String { "yap.shared.captureHold.v1.json" }

    /// Ids and times, and nothing of what is in a photo.
    func saveCaptureHold(_ hold: YapCaptureHold) {
        guard let data = try? JSONEncoder().encode(hold) else { return }
        try? writeFile(data, named: Self.captureHoldFilename)
    }

    /// What was held as Yap was last ended (`YapCaptureHold.afterRelaunch`). `nil` when nothing was.
    /// Throws when that cannot be told, as before the iPhone was first unlocked.
    func loadCaptureHold() throws -> YapCaptureHold? {
        guard let data = try readFile(named: Self.captureHoldFilename), !data.isEmpty,
              let saved = try? JSONDecoder().decode(YapCaptureHold.self, from: data) else { return nil }
        // One the Mac has already, as it is, has nothing to wait for.
        return saved.afterRelaunch(existing: Set(pendingVisualMoments().map(\.id)))
    }
}

// MARK: - Copies to Photos

/// Which copy to Photos is which moment's, from the shutter until it is made.
///
/// A copy carries the bytes the photo had as it set out, and iOS may take its time with it. So a
/// ticket is good for one version of the photo: the moment it is covered, locked or deleted, the
/// ticket is called off at the gate (`YapPhotoSaveGate`), which is what makes the request, and no
/// bytes from before can reach Photos any more.
public struct YapMomentPhotoSaves {
    public typealias Ticket = YapPhotoSaveGate.Ticket

    private let gate: YapPhotoSaveGate
    private var tickets: [UUID: Ticket] = [:]

    public init(gate: YapPhotoSaveGate) {
        self.gate = gate
    }

    public func ticket(for id: UUID) -> Ticket? { tickets[id] }

    public mutating func take(_ ticket: Ticket, for id: UUID) {
        tickets[id] = ticket
    }

    /// The photo is not what it was. Its ticket is called off, and the version that comes gets
    /// one of its own, unless nothing may be copied any more.
    ///
    /// Returns the ticket that was called off: what was running under it is to be stopped.
    @discardableResult
    public mutating func supersede(_ id: UUID) -> Ticket? {
        guard let old = tickets.removeValue(forKey: id) else { return nil }
        // Asked for before the old one goes, and while it is still good: a copy that Privacy Lock
        // called off in the meantime does not come back under another ticket.
        if gate.refusal(for: old) == nil { tickets[id] = gate.begin() }
        gate.finish(old)
        return old
    }

    /// No copy of `id` is made. Returns the ticket it had.
    @discardableResult
    public mutating func callOff(_ id: UUID) -> Ticket? {
        guard let old = tickets.removeValue(forKey: id) else { return nil }
        gate.finish(old)
        return old
    }

    /// The copy was made, or could not be.
    public mutating func ended(_ ticket: Ticket) {
        tickets = tickets.filter { $0.value != ticket }
    }

    public mutating func removeAll() {
        tickets.values.forEach(gate.finish)
        tickets.removeAll()
    }
}

// MARK: - The Shutter

/// One shutter for both: a tap is a photo, a hold is a clip, and a finger that slides up while
/// it holds leaves the clip running by itself until the next tap.
///
/// The on-screen shutter, the volume buttons and the Camera Control all go through it, so they
/// cannot come to mean different things.
public struct YapShutterPress: Equatable, Sendable {
    /// A press longer than this is a hold.
    public static let holdDelay: TimeInterval = 0.32
    /// How far up the finger goes to lock the clip, in points.
    public static let lockDistance: Double = 56

    public enum Action: Equatable, Sendable {
        case takePhoto
        case startClip
        case lockClip
        case stopClip
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case pressed(since: TimeInterval)
        /// The clip runs for as long as the shutter is held.
        case holding
        /// It runs by itself.
        case locked
        /// The press that ends a locked clip.
        case ending
    }

    private var phase: Phase = .idle

    public init() {}

    public var isPressed: Bool {
        switch phase {
        case .pressed, .holding, .ending: return true
        case .idle, .locked: return false
        }
    }

    public var isRecording: Bool { phase == .holding || isLocked }
    public var isLocked: Bool { phase == .locked || phase == .ending }

    public mutating func began(at time: TimeInterval) {
        switch phase {
        case .idle: phase = .pressed(since: time)
        case .locked: phase = .ending
        case .pressed, .holding, .ending: break
        }
    }

    /// Time has passed with the shutter down: at `holdDelay` it becomes a clip.
    public mutating func held(at time: TimeInterval) -> Action? {
        guard case .pressed(let since) = phase, time - since >= Self.holdDelay - 0.001 else { return nil }
        phase = .holding
        return .startClip
    }

    /// The finger is `up` points above where it came down.
    public mutating func moved(up: Double) -> Action? {
        guard phase == .holding, up >= Self.lockDistance else { return nil }
        phase = .locked
        return .lockClip
    }

    public mutating func ended() -> Action? {
        switch phase {
        case .pressed:
            phase = .idle
            return .takePhoto
        case .holding, .ending:
            phase = .idle
            return .stopClip
        case .idle, .locked:
            // The finger that locked the clip has let go.
            return nil
        }
    }

    /// The press was taken away: a sheet came up, or iOS called it off. No photo is taken, and
    /// a clip that was being held ends and is kept.
    public mutating func cancelled() -> Action? {
        switch phase {
        case .pressed:
            phase = .idle
            return nil
        case .holding:
            phase = .idle
            return .stopClip
        case .ending:
            phase = .locked
            return nil
        case .idle, .locked:
            return nil
        }
    }

    /// The clip runs hands-free from the start: VoiceOver's "Record Clip".
    public mutating func startLocked() -> Action? {
        guard phase == .idle else { return nil }
        phase = .locked
        return .startClip
    }

    /// The clip has ended by itself: it reached its longest, or iOS took the camera.
    public mutating func clipEnded() {
        if isRecording { phase = .idle }
    }
}

/// Whether the next clip has sound, said on the shutter before it begins.
///
/// Silent unless the user has switched it on, and always while Yap is listening: the
/// microphone and its audio session are the recording's.
public struct YapClipSound: Equatable, Sendable {
    public var track: YapClipAudio.Track
    /// The switch on the ring does something.
    public var canToggle: Bool
    /// What is said when there is no choice.
    public var label: String?

    public init(wantsSound: Bool, isMeetingActive: Bool, isMicrophoneInUse: Bool, isMicrophoneDenied: Bool) {
        canToggle = false
        if isMeetingActive {
            track = .pictureOnly(.recorderHasMicrophone)
            label = Self.meetingLabel
        } else if isMicrophoneInUse {
            track = .pictureOnly(.recorderHasMicrophone)
            label = "Silent · Yap is listening"
        } else if wantsSound, isMicrophoneDenied {
            track = .pictureOnly(.microphoneDenied)
            label = "Silent · microphone access is off"
        } else {
            track = wantsSound ? .sound : .pictureOnly(.chosen)
            canToggle = true
            label = nil
        }
    }

    public static let meetingLabel = "Silent · meeting keeps recording"

    public var hasSound: Bool { track == .sound }
    public var title: String { hasSound ? "Sound" : "Silent" }
    public var symbolName: String { hasSound ? "mic.fill" : "mic.slash.fill" }
}

// MARK: - Surfaces

/// The camera's two surfaces. Capture keeps a photo or a clip; Scan reads what is in front of
/// it and keeps nothing.
public enum YapCameraSurface: String, CaseIterable, Identifiable, Sendable {
    case capture
    case scan

    public var id: String { rawValue }

    public var title: String {
        self == .capture ? "Capture" : "Scan"
    }

    public var symbolName: String {
        self == .capture ? "camera" : "text.viewfinder"
    }

    /// The surface a swipe over the deck leads to: left goes on, right goes back.
    public func after(swipe translation: Double) -> YapCameraSurface {
        guard abs(translation) >= 40 else { return self }
        return translation < 0 ? .scan : .capture
    }

    /// `yap://camera/scan` and `yap://camera?surface=scan`. `nil` for a link that is not the
    /// camera's.
    public init?(link url: URL) {
        guard url.scheme?.lowercased() == "yap", url.host?.lowercased() == "camera" else { return nil }
        let named = url.pathComponents.first { $0 != "/" }
            ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "surface" }?.value
        self = named.flatMap { YapCameraSurface(rawValue: $0.lowercased()) } ?? .capture
    }
}
