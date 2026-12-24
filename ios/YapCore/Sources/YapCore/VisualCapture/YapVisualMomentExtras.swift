import Foundation

// What a moment can have besides its photo and its words. Each is optional, none is in a record
// from before it, and one that cannot be read costs itself and not the moment.
//
// They stay on this iPhone, but for the look, which goes to the Mac with the photo.

/// What Scan, or the page found in it, says a photo is of. Beside the kind and not in it: the Mac
/// takes four kinds and refuses any other.
public enum YapVisualSubject: String, Codable, CaseIterable, Sendable {
    case whiteboard
    case slide
    case document
    case receipt
    case label
}

/// A photo's bit of motion, and where in what was being recorded it was taken.
public struct YapGlimpse: Codable, Equatable, Sendable {
    /// `<id>.glimpse.mov` inside `visual-moments/`: picture only. Never a path.
    public var filename: String
    /// Where in the motion the photo is.
    public var stillSeconds: Double
    public var durationSeconds: Double
    /// `meeting` or `ambient`, and which. `nil` when nothing was listening.
    public var audioSource: String?
    public var audioSourceId: UUID?
    /// Where in that recording the photo was taken.
    public var audioSecondsAtStill: Double?

    public init(
        filename: String, stillSeconds: Double, durationSeconds: Double, audioSource: String? = nil,
        audioSourceId: UUID? = nil, audioSecondsAtStill: Double? = nil
    ) {
        self.filename = filename
        self.stillSeconds = stillSeconds
        self.durationSeconds = durationSeconds
        self.audioSource = audioSource
        self.audioSourceId = audioSourceId
        self.audioSecondsAtStill = audioSecondsAtStill
    }

    private static let suffix = ".glimpse.mov"

    public static func filename(for id: UUID) -> String {
        id.uuidString.lowercased() + suffix
    }

    /// A UUID and `.glimpse.mov`, nothing else: no slash, no dot-dot.
    public static func isValidFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(suffix), filename.utf8.count == 36 + suffix.utf8.count else { return false }
        return UUID(uuidString: String(filename.dropLast(suffix.count))) != nil
    }
}

/// What is said of a photo or a clip from the locked camera, wherever it is said.
public enum YapLockedCaptureCopy {
    public static let badge = "Captured while locked"
    public static let filter = "Taken while locked"
    /// A phone with a lock on it.
    public static let symbolName = "lock.iphone"
}

/// Who was talking as a photo was taken, and what about. Words: a lock seals them with the rest.
public struct YapSnapContext: Codable, Equatable, Sendable {
    public var people: [String]
    public var topic: String?

    public init(people: [String] = [], topic: String? = nil) {
        self.people = people
        self.topic = topic
    }
}
