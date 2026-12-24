import Foundation

// A long exposure without a tripod: the viewfinder's frames of one, two or four seconds, laid on top of
// each other and averaged. What stands still stays sharp, and what moves becomes a trail.
//
// How many frames, how large, how much memory and when not at all is settled here. The frames are laid
// on each other by `YapFrameAligner`.

/// How long the shutter stays open. Off each time the camera is opened: nobody who takes it out for one
/// quick photo waits four seconds for it.
public enum YapLongExposureLength: Int, CaseIterable, Sendable {
    case off = 0
    case one = 1
    case two = 2
    case four = 4

    /// Those there is a key for.
    public static let choices: [YapLongExposureLength] = [.one, .two, .four]

    public var seconds: TimeInterval { TimeInterval(rawValue) }
    public var label: String { self == .off ? "Off" : "\(rawValue)s" }
    public var spoken: String { self == .off ? "Off" : rawValue == 1 ? "1 second" : "\(rawValue) seconds" }
}

/// Why there is no long exposure now. An ordinary photo is taken in its place.
public enum YapLongExposureRefusal: Equatable, Sendable {
    /// This camera gives no frames beside its photos and clips.
    case noFrames
    case tooWarm
    case littleMemory

    public var hint: String {
        switch self {
        case .noFrames: return "No long exposure on this camera. Took a photo."
        case .tooWarm: return "Too warm for a long exposure. Took a photo."
        case .littleMemory: return "Not enough memory for a long exposure. Took a photo."
        }
    }
}

public enum YapLongExposurePolicy {
    // MARK: Memory

    /// The longer side of what is averaged. Yap keeps photos of 1,600.
    public static let longEdge = 1_920
    /// The average so far and the next one, and never a third.
    public static let bufferCount = 2
    /// Four half floats: sixty frames of 8 bits would round the shadows away.
    public static let bytesPerPixel = 8
    public static let maximumBufferBytes = 48 * 1_024 * 1_024
    /// Those buffers, and what drawing into them takes.
    public static let minimumFreeBytes: UInt64 = 200 * 1_024 * 1_024

    public static func bufferBytes(width: Int, height: Int) -> Int {
        width * height * bytesPerPixel * bufferCount
    }

    /// How large the average is for frames of this size, settled before the first of them is taken. Never
    /// larger than they are. `nil` for frames that are none.
    public static func size(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard (2...32_768).contains(width), (2...32_768).contains(height) else { return nil }
        let whole = Double(max(width, height))
        // A square of 1,920 would be over the limit, so the number of pixels counts as well.
        let mostPixels = Double(maximumBufferBytes / (bytesPerPixel * bufferCount))
        let scale = min(1, Double(longEdge) / whole, (mostPixels / (Double(width) * Double(height))).squareRoot())
        func side(_ value: Int) -> Int { max(2, Int((Double(value) * scale).rounded(.down)) / 2 * 2) }
        return (side(width), side(height))
    }

    // MARK: Whether

    /// - Parameter freeBytes: what Yap can still take before iOS ends it. `nil` when there is no telling.
    public static func refusal(givesFrames: Bool, pressure: YapCameraPressure, freeBytes: UInt64?) -> YapLongExposureRefusal? {
        guard givesFrames else { return .noFrames }
        guard pressure < .serious else { return .tooWarm }
        if let freeBytes, freeBytes < minimumFreeBytes { return .littleMemory }
        return nil
    }

    // MARK: Frames

    /// The press itself shakes the iPhone, and the exposure takes a few frames to stand still.
    public static let settleTime: TimeInterval = 0.25
    /// Fewer than this and there is next to no trail: the photo is kept, and the user is told.
    public static let minimumFrames = 6
    /// With no frame for this long after it should have ended, it ends with what there is.
    public static let grace: TimeInterval = 1.5

    /// The most frames a second that are looked at.
    public static func frameRate(for pressure: YapCameraPressure) -> Double {
        switch pressure {
        case .nominal: return 30
        case .fair: return 15
        case .serious, .critical, .shutdown: return 0
        }
    }

    public static func frameLimit(for length: YapLongExposureLength, pressure: YapCameraPressure) -> Int {
        Int((length.seconds * frameRate(for: pressure)).rounded())
    }

    /// How much the `count`th frame counts in the average, so that in the end each counts the same.
    public static func weight(ofFrame count: Int) -> Double { 1 / Double(max(1, count)) }

    // MARK: Exposure

    /// How long the shutter of one frame may stay open: until the next one, and no longer than the sensor can.
    ///
    /// `nil` when the time between two frames is not known. The sensor's own longest is no stand-in for it:
    /// a second for each frame leaves next to none of them.
    public static func longestShutter(frameDuration: TimeInterval, sensorLongest: TimeInterval) -> TimeInterval? {
        guard frameDuration.isFinite, frameDuration > 0, sensorLongest.isFinite, sensorLongest > 0 else { return nil }
        return min(frameDuration, sensorLongest)
    }

    /// The same brightness with the shutter of every frame open for as long as the frames are apart, or as
    /// near to it as the sensor's least sensitivity allows: a car's light is a line then, and not dots.
    ///
    /// `nil` when these are no numbers, and the exposure is held as it is.
    public static func shutter(
        duration: TimeInterval, iso: Double, minimumISO: Double, longestDuration: TimeInterval
    ) -> (duration: TimeInterval, iso: Double)? {
        guard [duration, iso, minimumISO, longestDuration].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        guard duration < longestDuration, iso > minimumISO else { return (duration, max(iso, minimumISO)) }
        let light = duration * iso
        let lowest = max(minimumISO, light / longestDuration)
        return (min(longestDuration, light / lowest), lowest)
    }
}

/// One long exposure as it goes: which frames are wanted, how many were kept, and when it is over. By a
/// clock that does not go back.
public struct YapLongExposureRun: Equatable, Sendable {
    public let length: YapLongExposureLength
    public let frameLimit: Int
    private let interval: TimeInterval
    /// When the first frame that is wanted may come.
    private let opensAt: TimeInterval
    private var startedAt: TimeInterval?
    private var lastFrameAt: TimeInterval?
    public private(set) var kept = 0
    public private(set) var dropped = 0

    public init(length: YapLongExposureLength, pressure: YapCameraPressure, now: TimeInterval) {
        self.length = length
        frameLimit = YapLongExposurePolicy.frameLimit(for: length, pressure: pressure)
        let rate = YapLongExposurePolicy.frameRate(for: pressure)
        interval = rate > 0 ? 1 / rate : .infinity
        opensAt = now + YapLongExposurePolicy.settleTime
    }

    /// Whether the frame that is here now is to be looked at.
    public mutating func wants(frameAt now: TimeInterval) -> Bool {
        guard now >= opensAt, !isOver(at: now) else { return false }
        // Frames do not come evenly: one that is nearly due is due.
        if let lastFrameAt, now - lastFrameAt < interval * 0.75 { return false }
        lastFrameAt = now
        if startedAt == nil { startedAt = now }
        return true
    }

    public mutating func took(isKept: Bool) {
        if isKept { kept += 1 } else { dropped += 1 }
    }

    public func isOver(at now: TimeInterval) -> Bool {
        guard frameLimit > 0 else { return true }
        guard let startedAt else { return false }
        return kept + dropped >= frameLimit || now - startedAt >= length.seconds
    }

    /// The iPhone moved too much for the exposure that was asked for.
    public var isShort: Bool { kept < YapLongExposurePolicy.minimumFrames || dropped > kept }
}
