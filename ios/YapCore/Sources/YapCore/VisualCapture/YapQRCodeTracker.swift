import Foundation

/// Where a code is in the camera's frame, from 0 to 1.
public struct YapQRCodeBounds: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var area: Double { width * height }
}

/// A code in one frame.
public struct YapQRCodeSighting: Equatable, Sendable {
    public var payload: String
    public var bounds: YapQRCodeBounds

    public init(payload: String, bounds: YapQRCodeBounds) {
        self.payload = payload
        self.bounds = bounds
    }
}

/// When a code counts as seen, and whether it does at all after everything was forgotten. The camera
/// cannot always say when a frame was taken, and its clock may be a little ahead: neither may stop
/// codes from being read.
public enum YapQRCodeFrameTime {
    /// How far ahead of now a frame may say it was taken. Further ahead, its time is no time.
    public static let allowedSkew: TimeInterval = 0.25
    /// How long after a purge a frame that cannot say when it was taken may still be from before it.
    public static let drainWindow: TimeInterval = 0.15

    /// The time to give `YapQRCodeTracker.see`, or `nil` for a code that is dropped. All on one clock.
    ///
    /// - Parameters:
    ///   - captured: When the frame was taken. `nil` when that cannot be told.
    ///   - cutoff: When every code was last forgotten. `nil` when none ever was.
    ///   - isDrained: All that waited on the camera's queue at `cutoff` has been through it.
    public static func resolve(
        captured: TimeInterval?, now: TimeInterval, cutoff: TimeInterval?, isDrained: Bool
    ) -> TimeInterval? {
        if let captured, captured.isFinite, captured <= now + allowedSkew {
            guard let cutoff else { return min(captured, now) }
            // Its clock is ahead, so a frame that waited behind the purge could pass for a later one.
            if captured > now, !isDrained { return nil }
            let taken = min(captured, now)
            return taken > cutoff ? taken : nil
        }
        guard let cutoff else { return now }
        return isDrained && now >= cutoff + drainWindow ? now : nil
    }
}

/// Which code the viewfinder offers. It stays for a moment after the code has left the picture:
/// the iPhone moves as a thumb comes down on the pill. And no other code takes its place just then,
/// or the tap would open what the user has not read.
///
/// It is told the time and has no clock. It keeps the code that is shown, the payment an app is being
/// chosen for and the code that was sent away, and `purge` lets go of all three.
public struct YapQRCodeTracker: Sendable {
    /// How long a code is offered once it is out of the picture.
    public static let grace: TimeInterval = 1.2
    /// How long another code waits after the one that is shown was last seen.
    public static let replacementDelay: TimeInterval = 0.5
    /// How long the marks round it stay when a frame or two miss it.
    public static let outlineGrace: TimeInterval = 0.35

    public struct Shown: Equatable, Sendable {
        public let payload: String
        public let action: YapQRCodeAction
        /// `nil` once it is out of the picture.
        public fileprivate(set) var bounds: YapQRCodeBounds?
    }

    public private(set) var shown: Shown?
    /// The payment whose apps are listed. No other code is offered meanwhile.
    public private(set) var choosing: YapUPIPayload?
    /// A clip is recorded, or something is over the viewfinder: nothing is offered.
    public private(set) var isSuppressed = false
    private var lastSeen: TimeInterval = 0
    /// Sent away, and not offered again before it has been out of the picture.
    private var dismissed: (payload: String, lastSeen: TimeInterval)?
    /// Frames from before this are not looked at: they may still be on their way.
    private var purged: TimeInterval = -.infinity

    public init() {}

    /// The codes in the frame of `now`, which may be none. `now` is when the camera took it, on the
    /// clock of every other time here, and not when word of it came.
    public mutating func see(_ sightings: [YapQRCodeSighting], at now: TimeInterval) {
        guard !isSuppressed, choosing == nil, now > purged else { return }
        if let gone = dismissed {
            if now - gone.lastSeen >= Self.grace {
                dismissed = nil
            } else if sightings.contains(where: { $0.payload == gone.payload }) {
                dismissed?.lastSeen = now
            }
        }
        expire(at: now)
        if let same = sightings.first(where: { $0.payload == shown?.payload }) {
            shown?.bounds = same.bounds
            lastSeen = now
            return
        }
        let candidates = sightings.filter {
            $0.payload != dismissed?.payload && $0.payload.contains { !$0.isWhitespace }
        }
        // The largest is the one the camera is held to.
        guard let next = candidates.max(by: { $0.bounds.area < $1.bounds.area }),
              shown == nil || now - lastSeen >= Self.replacementDelay else { return }
        shown = Shown(payload: next.payload, action: YapQRCodeAction(scanned: next.payload), bounds: next.bounds)
        lastSeen = now
    }

    /// Lets go of a code that has not been seen for long enough.
    public mutating func expire(at now: TimeInterval) {
        guard shown != nil else { return }
        if now - lastSeen >= Self.grace {
            shown = nil
        } else if now - lastSeen >= Self.outlineGrace {
            shown?.bounds = nil
        }
    }

    /// When `expire` next has something to do. The camera says nothing more once a code is gone.
    public var nextExpiry: TimeInterval? {
        guard let shown else { return nil }
        return lastSeen + (shown.bounds == nil ? Self.grace : Self.outlineGrace)
    }

    public mutating func dismiss(at now: TimeInterval) {
        guard let shown else { return }
        dismissed = (shown.payload, now)
        self.shown = nil
    }

    /// Lists the apps for the payment that is shown.
    public mutating func choose() {
        guard case .upi(let payload)? = shown?.action else { return }
        choosing = payload
        shown = nil
    }

    public mutating func endChoice() { choosing = nil }

    /// Forgets every code: Privacy Lock came on, or the camera is gone.
    public mutating func purge(at now: TimeInterval) {
        shown = nil
        choosing = nil
        dismissed = nil
        purged = now
    }

    /// Forgets every code either way: a frame from meanwhile may come only once codes are offered again.
    public mutating func suppress(_ isSuppressed: Bool, at now: TimeInterval) {
        self.isSuppressed = isSuppressed
        purge(at: now)
    }
}
