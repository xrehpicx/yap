import Foundation

// The few seconds after the shutter. "Saved to Ambient · Undo · Lock" is up, and until it is
// gone nothing about the photo leaves this iPhone: not to the Mac, not to Photos. So Undo and
// Lock act before there is anything to take back.

/// The moments whose pill is still up.
///
/// Each is held until its pill is gone (`release`), or its time is up: a pill that is never
/// heard of again must not keep a photo from the Mac for good.
public struct YapCaptureHold: Equatable, Sendable {
    /// How long past its pill a moment is held at most.
    public static let slack: TimeInterval = 2

    private var until: [UUID: Date] = [:]

    public init() {}

    public var isEmpty: Bool { until.isEmpty }
    public var ids: Set<UUID> { Set(until.keys) }

    /// The pill for `id` goes up at `now`, for `duration`.
    public mutating func hold(_ id: UUID, for duration: TimeInterval, now: Date = Date()) {
        until[id] = now.addingTimeInterval(max(0, duration) + Self.slack)
    }

    public func isHeld(_ id: UUID, now: Date = Date()) -> Bool {
        until[id].map { now < $0 } ?? false
    }

    /// The pill is gone. Whether the moment was being held: only then is there something to
    /// send off.
    @discardableResult
    public mutating func release(_ id: UUID) -> Bool {
        until.removeValue(forKey: id) != nil
    }

    /// Yap is on its way off the screen, and every pill with it.
    public mutating func releaseAll() -> Set<UUID> {
        defer { until = [:] }
        return ids
    }

    /// The photos that may be sent now: not held, and with nothing of an earlier version still
    /// to be taken back from the Mac. The Mac deletes every version of a photo it is asked to
    /// drop, so one sent before that has been answered would be deleted with the old one.
    public func sendable(
        _ pending: [YapVisualMoment], waitingRemovals: Set<UUID>, now: Date = Date()
    ) -> [YapVisualMoment] {
        pending.filter { !isHeld($0.id, now: now) && !waitingRemovals.contains($0.id) }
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
