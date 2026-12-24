import Foundation

// The hardware decks: the look the camera, the Ambient tab, a live meeting and a saved
// conversation are drawn in, and the arithmetic their dials run on.
//
//   Style       `YapHardwareDeckStyle`, kept in `YapSettings.hardwareDeckStyle`
//   Lens dial   which angle each lens stop is engraved at, and the zoom an angle stands for
//   Scrubbing   the place in a recording an angle round the platter stands for
//   Readouts    `24 mm`, `0:14`
//
// Nothing here draws or touches a camera, so all of it can be unit tested. Angles are in
// degrees, clockwise from twelve o'clock, as a clock face is read.

// MARK: - Style

/// Which hardware Yap's decks are drawn as. Chosen in Settings, under Appearance.
public enum YapHardwareDeckStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Anodised black, a recessed platter with a white hub and two lamp rings.
    case monolith
    /// A slate sampler: a black glass screen, a speaker grille and square keys with lamps.
    case teComposer
    /// Matte white: a halo platter, a dot-matrix pill, a jog dial and a red slit.
    case alabaster

    /// What a new install, and one from before the decks, is drawn as.
    public static let `default`: YapHardwareDeckStyle = .monolith

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .monolith: return "Monolith Disc"
        case .teComposer: return "TE Composer"
        case .alabaster: return "Alabaster"
        }
    }

    /// One line under the name on its card in Settings.
    public var tagline: String {
        switch self {
        case .monolith: return "Black platter, white hub"
        case .teComposer: return "Glass screen, square keys"
        case .alabaster: return "Halo platter, dot matrix"
        }
    }

    /// A style a newer build wrote that this one does not have is the default, not an error
    /// that costs the rest of the settings.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapHardwareDeckStyle(rawValue: raw) ?? .default
    }
}

public extension YapSharedStore {
    /// The deck style in the saved settings. Reads `.monolith` until one is chosen.
    var hardwareDeckStyle: YapHardwareDeckStyle {
        loadSettings().hardwareDeckStyle
    }

    /// Saves `style` into the settings, leaving every other setting as it is.
    func saveHardwareDeckStyle(_ style: YapHardwareDeckStyle) {
        var settings = loadSettings()
        guard settings.hardwareDeckStyle != style else { return }
        settings.hardwareDeckStyle = style
        saveSettings(settings)
    }
}

// MARK: - Angles

public enum YapRotary {
    /// Where `(x, y)` is round `(centreX, centreY)`: degrees clockwise from twelve o'clock,
    /// from 0 up to 360. `y` grows downwards, as it does on screen. The centre itself is 0.
    public static func angle(x: Double, y: Double, centreX: Double, centreY: Double) -> Double {
        let dx = x - centreX
        let dy = y - centreY
        guard dx != 0 || dy != 0, dx.isFinite, dy.isFinite else { return 0 }
        let degrees = atan2(dx, -dy) * 180 / .pi
        return degrees < 0 ? degrees + 360 : degrees
    }

    /// How far `(x, y)` is from the centre.
    public static func distance(x: Double, y: Double, centreX: Double, centreY: Double) -> Double {
        ((x - centreX) * (x - centreX) + (y - centreY) * (y - centreY)).squareRoot()
    }

    /// `degrees` as the same direction between -180 (not included) and 180.
    public static func signed(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value <= -180 { value += 360 }
        return value
    }

    /// The shortest way round from `from` to `to`: positive clockwise.
    public static func delta(from: Double, to: Double) -> Double {
        signed(to - from)
    }
}

/// A finger going round a dial. It adds up how far the finger has turned since it came
/// down, across twelve o'clock as well, where the angle itself jumps from 359 to 0.
public struct YapRotaryDrag: Equatable, Sendable {
    /// Degrees turned since the finger came down: positive clockwise, and past 360 when
    /// the finger has gone round more than once.
    public private(set) var turned: Double = 0
    private var last: Double

    public init(startAngle: Double) {
        last = startAngle
    }

    /// The finger is at `angle` now. Returns how far it has turned in all.
    @discardableResult
    public mutating func move(to angle: Double) -> Double {
        turned += YapRotary.delta(from: last, to: angle)
        last = angle
        return turned
    }
}

// MARK: - Lens Dial

/// The camera's lens dial: every stop of the lens picker engraved on the upper half of a
/// dial, and an index that says where the zoom is. Turning the index zooms between the
/// stops, evenly to the eye: halfway from 1× to 2× is 1.4×.
public struct YapLensDial: Equatable, Sendable {
    /// One lens on the dial.
    public struct Stop: Equatable, Sendable, Identifiable {
        public var id: String
        /// What is engraved: `0.5×`, `1×`, `2×`, `5×`.
        public var label: String
        /// The device's zoom factor for it.
        public var rawZoom: Double
        /// Where it is engraved.
        public var angle: Double
    }

    /// The most a dial of four stops is spread: the engraving of the prototype.
    public static let standardSpacing = 38.0
    /// The dial is engraved on its upper half, and no further round than this either side.
    public static let maximumReach = 76.0
    /// An index let go this close to a stop settles on it.
    public static let snapTolerance = 5.0

    public var stops: [Stop]

    /// The dial for the stops of a lens picker, widest first, spread evenly about twelve
    /// o'clock. Four stops sit at -57, -19, 19 and 57 degrees.
    public init(options: [YapCameraLensOption]) {
        let usable = options.filter { $0.rawZoomFactor.isFinite && $0.rawZoomFactor > 0 }
        let angles = Self.angles(count: usable.count)
        stops = zip(usable, angles).map { option, angle in
            Stop(id: option.id, label: option.label + "×", rawZoom: option.rawZoomFactor, angle: angle)
        }
    }

    /// Where `count` stops are engraved.
    public static func angles(count: Int) -> [Double] {
        guard count > 0 else { return [] }
        guard count > 1 else { return [0] }
        let spacing = min(standardSpacing, 2 * maximumReach / Double(count - 1))
        let first = -spacing * Double(count - 1) / 2
        return (0..<count).map { first + spacing * Double($0) }
    }

    public var isEmpty: Bool { stops.isEmpty }

    /// The angles the index can be turned between: the first stop and the last.
    public var range: ClosedRange<Double> {
        (stops.first?.angle ?? 0)...(stops.last?.angle ?? 0)
    }

    public func clamped(_ angle: Double) -> Double {
        guard angle.isFinite else { return range.lowerBound }
        return min(max(angle, range.lowerBound), range.upperBound)
    }

    /// Where the index stands with the camera's zoom at `rawZoom`. A zoom past the last
    /// stop, which a pinch can reach, leaves the index on the last stop.
    public func angle(forRawZoom rawZoom: Double) -> Double {
        guard let first = stops.first, let last = stops.last else { return 0 }
        guard rawZoom.isFinite, rawZoom > first.rawZoom else { return first.angle }
        guard rawZoom < last.rawZoom else { return last.angle }
        for (lower, upper) in zip(stops, stops.dropFirst()) where rawZoom <= upper.rawZoom {
            let span = log(upper.rawZoom / lower.rawZoom)
            guard span > 0 else { return lower.angle }
            let fraction = log(rawZoom / lower.rawZoom) / span
            return lower.angle + (upper.angle - lower.angle) * fraction
        }
        return last.angle
    }

    /// The zoom the index stands for at `angle`.
    public func rawZoom(forAngle angle: Double) -> Double {
        guard let first = stops.first, let last = stops.last else { return 1 }
        let angle = clamped(angle)
        guard angle > first.angle else { return first.rawZoom }
        guard angle < last.angle else { return last.rawZoom }
        for (lower, upper) in zip(stops, stops.dropFirst()) where angle <= upper.angle {
            let span = upper.angle - lower.angle
            guard span > 0 else { return lower.rawZoom }
            let fraction = (angle - lower.angle) / span
            return lower.rawZoom * pow(upper.rawZoom / lower.rawZoom, fraction)
        }
        return last.rawZoom
    }

    /// The stop engraved nearest to `angle`, when one is within `tolerance` degrees of it.
    public func stop(near angle: Double, tolerance: Double) -> Stop? {
        let nearest = stops.min { abs($0.angle - angle) < abs($1.angle - angle) }
        guard let nearest, abs(nearest.angle - angle) <= tolerance else { return nil }
        return nearest
    }

    /// `angle`, or the stop it is close enough to (`snapTolerance`) to settle on.
    public func settled(_ angle: Double) -> Double {
        stop(near: angle, tolerance: Self.snapTolerance)?.angle ?? clamped(angle)
    }

    /// The stop the index passed or landed on going from `from` to `to`: where the dial
    /// clicks. The one nearest to where it ends up when it passed several at once. `nil`
    /// when the index did not move, and when it only moved off a stop.
    public func detent(from: Double, to: Double) -> Stop? {
        guard from != to else { return nil }
        let low = min(from, to)
        let high = max(from, to)
        let passed = stops.filter { stop in
            // Leaving a stop is no click. Arriving on one, or passing over it, is.
            stop.angle != from && stop.angle >= low && stop.angle <= high
        }
        return passed.min { abs($0.angle - to) < abs($1.angle - to) }
    }
}

// MARK: - Focal Length and Quality

/// What the camera deck says beside the dial: the focal length of the lens in use, as it
/// would be on a full-frame camera, and how sharp a clip is.
public enum YapCameraReadout {
    /// The main lens of an iPhone: 1× is 24 mm.
    public static let mainLensMillimetres = 24.0

    /// The lenses an iPhone has, by what the lens picker calls them.
    private static let namedLenses: [(factor: Double, millimetres: Int)] = [
        (0.5, 13), (1, 24), (2, 48), (2.5, 65), (3, 77), (5, 120)
    ]

    /// The focal length at `displayFactor` (0.5, 1, 1.4, 5). On a stop it is the lens's own
    /// (13, 24, 48, 77, 120); between stops it follows the zoom.
    public static func millimetres(forDisplayFactor displayFactor: Double) -> Int {
        guard displayFactor.isFinite, displayFactor > 0 else { return Int(mainLensMillimetres) }
        if let lens = namedLenses.first(where: { abs($0.factor - displayFactor) <= $0.factor * 0.02 }) {
            return lens.millimetres
        }
        return max(1, Int((mainLensMillimetres * displayFactor).rounded()))
    }

    /// `13 mm`, `24 mm`, `48 mm`, `120 mm`.
    public static func focalLength(forDisplayFactor displayFactor: Double) -> String {
        "\(millimetres(forDisplayFactor: displayFactor)) mm"
    }

    /// What a clip is recorded as.
    public enum VideoQuality: String, Codable, Sendable, CaseIterable {
        case uhd4K = "4K"
        case hd1080 = "HD"
        case hd720 = "720P"

        /// The quality a frame `height` pixels on its short side is.
        public init(shortSide: Int) {
            if shortSide >= 2_160 {
                self = .uhd4K
            } else if shortSide >= 1_080 {
                self = .hd1080
            } else {
                self = .hd720
            }
        }
    }

    /// The whole readout: `24 mm` for a photo, `24 mm · 4K` for a clip. The front camera
    /// has no lens stops and says `Front`.
    ///
    /// - Parameters:
    ///   - displayFactor: the zoom as the user counts it, or `nil` on the front camera.
    ///   - isVideo: the camera is set to Video.
    ///   - videoQuality: what a clip is recorded as.
    public static func line(
        displayFactor: Double?,
        isVideo: Bool,
        videoQuality: VideoQuality
    ) -> String {
        let lens = displayFactor.map(focalLength(forDisplayFactor:)) ?? "Front"
        return isVideo ? "\(lens) · \(videoQuality.rawValue)" : lens
    }

    /// `0:14`, `12:05`: how long a clip has been recording, or lasts.
    public static func clock(_ seconds: Double) -> String {
        let whole = Int(min(max(seconds.isFinite ? seconds : 0, 0), YapPlaybackTimeline.longest).rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

// MARK: - Scrubbing a Saved Conversation

/// The scrub platter of a saved conversation: the whole recording is once round, from
/// twelve o'clock clockwise back to twelve o'clock.
public enum YapPlaybackScrub {
    /// Where in a recording `duration` seconds long the playhead is at `seconds`, as an
    /// angle from 0 to 360.
    public static func angle(forTime seconds: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, seconds.isFinite else { return 0 }
        return min(max(seconds / duration, 0), 1) * 360
    }

    /// The place in the recording that `angle` stands for.
    public static func time(forAngle angle: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, angle.isFinite else { return 0 }
        return min(max(angle / 360, 0), 1) * duration
    }

    /// A finger dragging the playhead, which was at `startAngle` when it came down and has
    /// turned `turned` degrees since. The playhead stops at either end: dragged on past
    /// the end of the recording it stays there, and does not come round to the beginning.
    public static func angle(startAngle: Double, turned: Double) -> Double {
        guard startAngle.isFinite, turned.isFinite else { return 0 }
        return min(max(startAngle + turned, 0), 360)
    }

    /// Which of the turns, by when each began, is being said at `seconds`: the last one
    /// that has begun. `nil` before the first.
    public static func activeIndex(at seconds: Double, starts: [Double]) -> Int? {
        var active: Int?
        for (index, start) in starts.enumerated() where start <= seconds {
            if active == nil || start >= starts[active!] {
                active = index
            }
        }
        return active
    }

    /// How far apart two badges `diameter` across have to stand on a circle of `radius`,
    /// in degrees, for `gap` to be left between them in a straight line.
    public static func pinSeparation(diameter: Double, gap: Double, radius: Double) -> Double {
        guard radius > 0, diameter + gap > 0 else { return 0 }
        return 2 * asin(min(1, (diameter + gap) / (2 * radius))) * 180 / .pi
    }

    /// Where the pins stand off the rim, given where each belongs (`angles`, in any
    /// order). Pins closer together than `minimumSeparation` are moved apart about the
    /// middle of where they belong, as little as it takes, so none sits on top of another,
    /// over twelve o'clock included, where the end of the recording meets its beginning.
    /// They keep the order they are in, and none is moved off the ends of the recording.
    /// The same pins always end up in the same places. Returned in the order they came.
    public static func pinAngles(_ angles: [Double], minimumSeparation: Double) -> [Double] {
        guard angles.count > 1, minimumSeparation > 0 else { return angles.map(clampedAngle) }
        let order = angles.indices.sorted {
            let (a, b) = (clampedAngle(angles[$0]), clampedAngle(angles[$1]))
            return a == b ? $0 < $1 : a < b
        }
        let wanted = order.map { clampedAngle(angles[$0]) }
        // More pins than fit at that spacing are spread evenly instead.
        let separation = min(minimumSeparation, 360 / Double(wanted.count))
        var placed = spread(wanted, separation: separation, within: 0...360)
        if placed[placed.count - 1] - placed[0] > 360 - separation {
            // The last would touch the first across twelve o'clock.
            placed = spread(wanted, separation: separation, within: separation / 2...360 - separation / 2)
        }
        var result = angles
        for (rank, index) in order.enumerated() {
            result[index] = placed[rank]
        }
        return result
    }

    /// `wanted`, ascending, moved the least it takes (least squares) to be `separation`
    /// apart inside `range`: pins that crowd each other are gathered into a group, which
    /// is centred on where its pins belong.
    private static func spread(_ wanted: [Double], separation: Double, within range: ClosedRange<Double>) -> [Double] {
        // With the spacing taken out of each, all that is left to ask is that none comes
        // before the one in front of it.
        var groups: [(sum: Double, count: Int)] = []
        for (index, angle) in wanted.enumerated() {
            groups.append((angle - Double(index) * separation, 1))
            while groups.count > 1 {
                let last = groups[groups.count - 1]
                let before = groups[groups.count - 2]
                guard before.sum / Double(before.count) > last.sum / Double(last.count) else { break }
                groups.removeLast(2)
                groups.append((before.sum + last.sum, before.count + last.count))
            }
        }
        let highest = max(range.lowerBound, range.upperBound - Double(wanted.count - 1) * separation)
        return groups
            .flatMap { Array(repeating: $0.sum / Double($0.count), count: $0.count) }
            .enumerated()
            .map { min(max($1, range.lowerBound), highest) + Double($0) * separation }
    }

    private static func clampedAngle(_ angle: Double) -> Double {
        guard angle.isFinite else { return 0 }
        return min(max(angle, 0), 360)
    }
}

// MARK: - Level History

/// The microphone's level over the last while, for a deck's level bars: the newest on the
/// right, older ones moving left and falling off the end.
public struct YapDeckLevelHistory: Equatable, Sendable {
    public private(set) var levels: [Double]
    public let capacity: Int

    public init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
        levels = []
    }

    /// Adds the level heard just now, 0 to 1.
    public mutating func push(_ level: Double) {
        let level = level.isFinite ? min(max(level, 0), 1) : 0
        levels.append(level)
        if levels.count > capacity {
            levels.removeFirst(levels.count - capacity)
        }
    }

    public mutating func reset() {
        levels.removeAll(keepingCapacity: true)
    }

    /// `count` levels for `count` bars, oldest first: the newest heard, padded on the left
    /// with silence until there are that many.
    public func bars(_ count: Int) -> [Double] {
        guard count > 0 else { return [] }
        let recent = Array(levels.suffix(count))
        return Array(repeating: 0, count: count - recent.count) + recent
    }
}

/// The lamp ring of the hour platter: one lamp for each stretch of the hour, lit when
/// something was heard in it.
public struct YapDeckHourRing: Equatable, Sendable {
    /// The loudest heard in each stretch of the hour, 0 to 1.
    public private(set) var buckets: [Double]
    /// The hour the buckets are of, counted from 1970.
    public private(set) var hour: Int

    public init(lamps: Int = 90) {
        buckets = Array(repeating: 0, count: max(1, lamps))
        hour = -1
    }

    /// Something was heard at `level` at `date`. A new hour starts the ring afresh.
    public mutating func record(level: Double, at date: Date) {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, level.isFinite else { return }
        let currentHour = Int((seconds / 3_600).rounded(.down))
        if currentHour != hour {
            hour = currentHour
            buckets = Array(repeating: 0, count: buckets.count)
        }
        let intoHour = seconds - Double(currentHour) * 3_600
        let index = min(buckets.count - 1, max(0, Int(intoHour / 3_600 * Double(buckets.count))))
        buckets[index] = max(buckets[index], min(max(level, 0), 1))
    }

    public mutating func reset() {
        hour = -1
        buckets = Array(repeating: 0, count: buckets.count)
    }

    /// How far round the hour `date` is: 0 at the top of the hour, 180 at half past.
    public static func sweep(at date: Date) -> Double {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite else { return 0 }
        let intoHour = seconds - (seconds / 3_600).rounded(.down) * 3_600
        return intoHour / 3_600 * 360
    }
}

// MARK: - Recording a Clip

/// What the camera is set to take.
public enum YapCaptureMedia: String, Codable, CaseIterable, Identifiable, Sendable {
    case photo
    case video

    public var id: String { rawValue }

    public var title: String {
        self == .photo ? "Photo" : "Video"
    }
}

/// Whether a clip is recorded with sound.
///
/// The camera's own session never has a microphone unless a clip with sound is being
/// recorded, and it never gets one while Yap is using the microphone for anything else:
/// Ambient Listening, a meeting, a dictation, the keyboard's voice bridge. A clip taken
/// then is the picture alone, and what was said is in the recording that was already
/// running. So taking a clip cannot interrupt, reroute or end that recording.
public enum YapClipAudio {
    public enum Track: Equatable, Sendable {
        case sound
        /// The picture alone, and why.
        case pictureOnly(Reason)
    }

    public enum Reason: String, Equatable, Sendable {
        /// Yap is listening or recording, and keeps the microphone.
        case recorderHasMicrophone = "recorder"
        /// Yap may not use the microphone.
        case microphoneDenied = "denied"
        /// The switch on the shutter is on Silent, as it is to begin with.
        case chosen
    }

    /// - Parameters:
    ///   - isMicrophoneInUse: Yap has the microphone right now, or is about to.
    ///   - isMicrophoneAuthorized: Yap may use the microphone.
    public static func track(isMicrophoneInUse: Bool, isMicrophoneAuthorized: Bool) -> Track {
        if isMicrophoneInUse { return .pictureOnly(.recorderHasMicrophone) }
        if !isMicrophoneAuthorized { return .pictureOnly(.microphoneDenied) }
        return .sound
    }

    /// Whether the camera gives the audio session back when a clip ends. Only when the
    /// camera was the one that switched it on, and nothing has started listening since:
    /// a meeting begun from the Action Button while the clip was running has the session
    /// now, and switching it off would end that meeting's audio.
    public static func releasesAudioSession(activatedByClip: Bool, isMicrophoneInUse: Bool) -> Bool {
        activatedByClip && !isMicrophoneInUse
    }

    /// The longest a clip runs before it is ended and saved.
    public static let maximumSeconds: Double = 180
    /// A clip shorter than this is a slip of the finger, and is not kept.
    public static let minimumSeconds: Double = 0.4

    /// A word on the camera when a clip has no sound, so it is no surprise later.
    public static func notice(for track: Track) -> String? {
        switch track {
        case .sound: return nil
        case .pictureOnly(.recorderHasMicrophone), .pictureOnly(.chosen): return "Silent"
        case .pictureOnly(.microphoneDenied): return "No mic"
        }
    }

    /// The same with the reason, for VoiceOver.
    public static func explanation(for track: Track) -> String? {
        switch track {
        case .sound: return nil
        case .pictureOnly(.recorderHasMicrophone): return "Clips have no sound: Yap is already recording it"
        case .pictureOnly(.microphoneDenied): return "Clips have no sound: microphone access is off"
        case .pictureOnly(.chosen): return "Clips have no sound: sound is switched off"
        }
    }
}

/// A saved conversation laid out along its length, for the scrub platter: how long it is,
/// when each turn was said, and how much was said in each part of it.
///
/// Times are seconds from the conversation's start, on the wall clock: that is how a turn,
/// a mark and a photo say when they were.
public struct YapPlaybackTimeline: Equatable, Sendable {
    /// One turn's place in the conversation.
    public struct Turn: Equatable, Sendable {
        public var start: Double
        /// Where it is taken to end: when the next one begins, or after as long as its
        /// words take to say, whichever comes first.
        public var end: Double
        public var words: Int
    }

    /// How fast people talk, for how long a turn is taken to last: a turn records when it
    /// was written down, not how long it took to say.
    public static let wordsPerSecond = 2.6

    /// The latest anything in a conversation is taken to be, in seconds: some thirty years.
    /// A time beyond it is a broken date, and is kept from overflowing what is worked out
    /// from it.
    public static let longest: Double = 1_000_000_000

    /// `seconds` as a time in a conversation: from 0 to `longest`, and 0 for no number.
    private static func bounded(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(seconds, 0), longest) : 0
    }

    /// How long the conversation is: once round the platter.
    public var span: Double
    public var turns: [Turn]

    /// - Parameters:
    ///   - duration: how long the conversation is known to have lasted.
    ///   - turns: each turn's offset and how many words it has, in the order they were said.
    ///   - others: the offsets of everything else pinned to it: marks, photos, clips.
    public init(duration: Double, turns: [(offset: Double, words: Int)], others: [Double] = []) {
        var laid: [Turn] = []
        for (index, turn) in turns.enumerated() {
            let start = Self.bounded(turn.offset)
            let spoken = Double(max(1, turn.words)) / Self.wordsPerSecond + 0.5
            var end = Self.bounded(start + spoken)
            if index + 1 < turns.count, turns[index + 1].offset > start {
                end = min(end, turns[index + 1].offset)
            }
            laid.append(Turn(start: start, end: max(end, start), words: max(0, turn.words)))
        }
        self.turns = laid
        // Never shorter than what is in it: the last turn, the last photo.
        let latest = (laid.map(\.end) + others.map(Self.bounded)).max() ?? 0
        span = max(Self.bounded(duration), latest)
    }

    public var starts: [Double] {
        turns.map(\.start)
    }

    /// The turn being said at `seconds`. `nil` before the first.
    public func activeIndex(at seconds: Double) -> Int? {
        YapPlaybackScrub.activeIndex(at: seconds, starts: starts)
    }

    /// How much was said in each of `buckets` equal parts of the conversation, from 0 for
    /// silence to 1 for the busiest part.
    public func density(buckets: Int) -> [Double] {
        guard buckets > 0 else { return [] }
        var counts = Array(repeating: 0.0, count: buckets)
        let width = span / Double(buckets)
        // `span` and `turns` can be set from outside, to anything. A span too short to be
        // divided has a width of nothing.
        guard width.isFinite, width > 0 else { return counts }
        /// The part `seconds` is in: kept within them before it is made a whole number.
        func part(at seconds: Double) -> Int {
            let place = seconds / width
            return place.isNaN ? 0 : Int(min(max(place, 0), Double(buckets - 1)))
        }
        for turn in turns where turn.words > 0 {
            let first = part(at: turn.start)
            let last = max(first, part(at: turn.end - 0.001))
            // Its words are spread over the parts it was said in.
            let share = Double(turn.words) / Double(last - first + 1)
            for bucket in first...last {
                counts[bucket] += share
            }
        }
        guard let busiest = counts.max(), busiest > 0 else { return counts }
        // The square root keeps a quiet part visible beside a busy one.
        return counts.map { ($0 / busiest).squareRoot() }
    }
}
