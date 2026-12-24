import Foundation

// The audio of a meeting recorded on this iPhone, kept so its page can play it back.
//
//   Audio      `meeting-audio/<meeting>.m4a` in the app's own Application Support: AAC,
//              16 kHz, one channel. Not in the App Group: nothing but Yap reads it.
//   Timeline   `meeting-audio/<meeting>.json`, which says when each stretch of the audio
//              was recorded. A meeting that was paused has a gap on the wall clock and none
//              in its audio, and this is what puts a turn or a photo at its place in it.
//
// The audio never leaves this iPhone: it is not synced, not sent to a paired Mac and not
// in any log. It goes when its meeting is deleted, when "Keep Meeting Audio" is switched
// off for the meetings after that, and oldest first once the audio kept takes more room
// than `byteBudget`.
//
// Nothing here touches the microphone or a file's contents, so all of it is unit tested.

/// When each stretch of a meeting's audio was recorded.
public struct YapMeetingAudioTimeline: Codable, Equatable, Sendable {
    /// One unbroken stretch of recording.
    public struct Segment: Codable, Equatable, Sendable {
        /// When it began, on the wall clock.
        public var startedAt: Date
        /// Where it begins in the audio, in seconds.
        public var audioOffset: Double
        public var duration: Double

        public init(startedAt: Date, audioOffset: Double, duration: Double) {
            self.startedAt = startedAt
            self.audioOffset = audioOffset
            self.duration = duration
        }

        var endedAt: Date {
            startedAt.addingTimeInterval(duration)
        }
    }

    /// Audio arriving this long after the stretch before it ended begins a new stretch:
    /// the meeting was paused, or a call had the microphone.
    public static let gapThreshold: TimeInterval = 1.0

    public private(set) var segments: [Segment]

    public init(segments: [Segment] = []) {
        self.segments = segments
    }

    /// How long the audio is.
    public var duration: Double {
        segments.last.map { $0.audioOffset + $0.duration } ?? 0
    }

    public var isEmpty: Bool {
        duration <= 0
    }

    /// `seconds` of audio were just recorded, ending at `date`.
    public mutating func append(seconds: Double, endingAt date: Date) {
        guard seconds.isFinite, seconds > 0 else { return }
        let began = date.addingTimeInterval(-seconds)
        if var last = segments.last, began.timeIntervalSince(last.endedAt) < Self.gapThreshold {
            last.duration += seconds
            segments[segments.count - 1] = last
        } else {
            segments.append(Segment(startedAt: began, audioOffset: duration, duration: seconds))
        }
    }

    /// Everything recorded from `date` on is gone. Returns how long the audio is now.
    @discardableResult
    public mutating func cut(from date: Date) -> Double {
        segments = segments.compactMap { segment in
            guard segment.startedAt < date else { return nil }
            var kept = segment
            kept.duration = min(segment.duration, date.timeIntervalSince(segment.startedAt))
            return kept
        }
        return duration
    }

    /// Where in the audio `date` is. A moment while the meeting was paused is where the
    /// audio picks up again; one before the meeting is its beginning, and one after it
    /// its end.
    public func audioTime(for date: Date) -> Double {
        guard let first = segments.first else { return 0 }
        guard date > first.startedAt else { return 0 }
        for segment in segments {
            if date < segment.startedAt {
                return segment.audioOffset
            }
            if date <= segment.endedAt {
                return segment.audioOffset + date.timeIntervalSince(segment.startedAt)
            }
        }
        return duration
    }

    /// When the audio at `seconds` was recorded.
    public func date(forAudioTime seconds: Double) -> Date? {
        guard let last = segments.last else { return nil }
        let seconds = min(max(seconds.isFinite ? seconds : 0, 0), duration)
        let segment = segments.last { $0.audioOffset <= seconds } ?? last
        return segment.startedAt.addingTimeInterval(min(seconds - segment.audioOffset, segment.duration))
    }
}

/// A meeting's audio on its way to its file, which it only gets to once nothing can call it
/// back: somebody nearby in Ghost Mode takes the last moments before they were noticed with
/// them, and those are not to have been on disk. Two megabytes at most, and in memory only.
public struct YapMeetingAudioDelay: Sendable {
    public struct Piece: Equatable, Sendable {
        public var samples: [Float]
        public var endingAt: Date

        public init(samples: [Float], endingAt: Date) {
            self.samples = samples
            self.endingAt = endingAt
        }
    }

    public static let standard = YapGhostWindowEngine.reach

    private var pieces: [Piece] = []
    /// Zero writes everything as it comes: nobody is listened for.
    public var seconds: TimeInterval
    private let sampleRate: Double

    public init(seconds: TimeInterval = Self.standard, sampleRate: Double = YapMeetingAudioFiles.sampleRate) {
        self.seconds = seconds
        self.sampleRate = sampleRate
    }

    public var isEmpty: Bool { pieces.isEmpty }
    public var duration: Double { pieces.reduce(0) { $0 + Double($1.samples.count) } / sampleRate }

    public mutating func append(_ piece: Piece) {
        pieces.append(piece)
    }

    /// What is old enough to be written, oldest first.
    public mutating func due(at now: Date) -> [Piece] {
        guard seconds > 0 else { return takeAll() }
        let count = pieces.prefix { now.timeIntervalSince($0.endingAt) >= seconds }.count
        defer { pieces.removeFirst(count) }
        return Array(pieces.prefix(count))
    }

    /// The meeting is over: all of it.
    public mutating func takeAll() -> [Piece] {
        defer { pieces = [] }
        return pieces
    }

    public mutating func removeAll() {
        pieces = []
    }

    /// Everything recorded from `cutoff` on is gone, to the sample.
    public mutating func cut(from cutoff: Date) {
        pieces = pieces.compactMap { piece in
            let after = piece.endingAt.timeIntervalSince(cutoff)
            guard after > 0 else { return piece }
            let kept = piece.samples.count - Int((after * sampleRate).rounded(.up))
            guard kept > 0 else { return nil }
            return Piece(samples: Array(piece.samples.prefix(kept)), endingAt: cutoff)
        }
    }
}

/// How a file is put under data protection, and how it is looked up whether it is. The
/// store asks this and not the disk itself, so that a disk that refuses can be tested.
struct YapFileProtector: Sendable {
    /// Puts the file at a URL in `YapMeetingAudioStore.protection`.
    var protect: @Sendable (URL) throws -> Void
    /// Whether the file at a URL is in that class or a stricter one. Not when the disk
    /// does not say.
    var isProtected: @Sendable (URL) -> Bool

    static let disk = YapFileProtector(
        protect: { url in
            try FileManager.default.setAttributes(
                [.protectionKey: YapMeetingAudioStore.protection], ofItemAtPath: url.path
            )
        },
        isProtected: { url in
            if let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType {
                return [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication].contains(type)
            }
            // A Simulator only answers this way. A fresh URL: one that has been asked
            // keeps its answer.
            let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileProtectionKey])
            guard let type = values?.fileProtection else { return false }
            return [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication].contains(type)
        }
    )
}

/// The folder meetings' audio is kept in: what each file is called, how it is protected on
/// disk, and how it goes.
///
/// A meeting's audio is kept protected or not at all: when either of its files cannot be
/// put under `protection`, both are deleted.
public struct YapMeetingAudioStore: Sendable {
    /// A file of a meeting could not be protected, and the meeting's audio and timeline
    /// have been deleted.
    public struct ProtectionError: Error, Equatable, Sendable {
        public init() {}
    }

    /// Encrypted until the iPhone is unlocked for the first time after it starts. Nothing
    /// stricter: a meeting goes on being recorded with the iPhone locked, and a file under
    /// `.complete` cannot be written then.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    public let directory: URL
    private let protector: YapFileProtector

    public init(directory: URL) {
        self.init(directory: directory, protector: .disk)
    }

    init(directory: URL, protector: YapFileProtector) {
        self.directory = directory
        self.protector = protector
    }

    public func audioURL(for meeting: UUID) -> URL {
        directory.appendingPathComponent(YapMeetingAudioFiles.audioFilename(for: meeting), isDirectory: false)
    }

    public func timelineURL(for meeting: UUID) -> URL {
        directory.appendingPathComponent(YapMeetingAudioFiles.timelineFilename(for: meeting), isDirectory: false)
    }

    /// Makes the folder: protected, so that what is made in it is from its first byte, and
    /// not in a backup, so that the audio stays on this iPhone.
    public func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: Self.protection]
        )
        // It may have been there already, without.
        try protector.protect(directory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(values)
    }

    /// Protects a meeting's audio file. Called as soon as the file is there, before
    /// anything is written to it. Throws `ProtectionError` when it cannot be, with the
    /// meeting's files deleted.
    public func protectAudio(for meeting: UUID) throws {
        try protect(audioURL(for: meeting), of: meeting)
    }

    /// Writes a meeting's timeline, protected from its first byte. Throws `ProtectionError`
    /// when it cannot be, with the meeting's files deleted. Any other error is a write that
    /// failed, on a full disk say: what was there before is still there, and protected.
    public func saveTimeline(_ timeline: YapMeetingAudioTimeline, for meeting: UUID) throws {
        let url = timelineURL(for: meeting)
        try JSONEncoder().encode(timeline).write(
            to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        try protect(url, of: meeting)
    }

    /// A meeting's audio and when each stretch of it was recorded. `nil` when none was kept,
    /// and when it was kept by an older Yap without protection and cannot be given it now:
    /// it is deleted then.
    public func stored(for meeting: UUID) -> (url: URL, timeline: YapMeetingAudioTimeline)? {
        let url = audioURL(for: meeting)
        guard protectExisting(meeting),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: timelineURL(for: meeting)),
              let timeline = try? JSONDecoder().decode(YapMeetingAudioTimeline.self, from: data),
              !timeline.isEmpty else { return nil }
        return (url, timeline)
    }

    /// Deletes a meeting's audio and its timeline.
    public func remove(meeting: UUID) {
        for url in [audioURL(for: meeting), timelineURL(for: meeting)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Deletes what `YapMeetingAudioFiles.evictions` says goes, and what is left without
    /// protection and cannot be given it. Returns how many meetings lost their audio.
    @discardableResult
    public func prune(meetings: Set<UUID>, recording: UUID?, budget: Int = YapMeetingAudioFiles.byteBudget) -> Int {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        var stored: [UUID: YapMeetingAudioFiles.Stored] = [:]
        for url in files {
            guard let meeting = YapMeetingAudioFiles.meeting(ofFilename: url.lastPathComponent) else { continue }
            let values = try? url.resourceValues(forKeys: keys)
            var item = stored[meeting] ?? YapMeetingAudioFiles.Stored(meeting: meeting, bytes: 0, modified: .distantPast)
            item.bytes += values?.fileSize ?? 0
            item.modified = max(item.modified, values?.contentModificationDate ?? .distantPast)
            stored[meeting] = item
        }
        let gone = YapMeetingAudioFiles.evictions(
            stored: Array(stored.values), meetings: meetings, recording: recording, budget: budget
        )
        gone.forEach(remove)
        // The one being recorded was protected when its file was made, and is being written.
        let unprotected = Set(stored.keys).subtracting(gone).filter { $0 != recording && !protectExisting($0) }
        return gone.count + unprotected.count
    }

    /// Protects a file of `meeting`, and looks that it is: a disk can take the class and
    /// not keep it. Otherwise the meeting's files go.
    private func protect(_ url: URL, of meeting: UUID) throws {
        try? protector.protect(url)
        guard protector.isProtected(url) else {
            remove(meeting: meeting)
            throw ProtectionError()
        }
    }

    /// Protects those of a meeting's files that are there and are not protected. One in a
    /// stricter class is left in it. `false` when one could not be, and they are gone.
    private func protectExisting(_ meeting: UUID) -> Bool {
        for url in [audioURL(for: meeting), timelineURL(for: meeting)]
        where FileManager.default.fileExists(atPath: url.path) && !protector.isProtected(url) {
            do {
                try protect(url, of: meeting)
            } catch {
                return false
            }
        }
        return true
    }
}

/// Whether a saved meeting may be played, asked by every player before it loads or plays
/// anything, and the one place that stops them all.
///
/// Privacy Lock shuts it: what is playing stops and is unloaded there and then, whichever
/// page it is on, and nothing plays until the lock is off again. It starts shut, until the
/// app has read its settings.
@MainActor
public final class YapMeetingPlaybackGate {
    public static let shared = YapMeetingPlaybackGate()

    private struct Player {
        weak var owner: AnyObject?
        let unload: @MainActor () -> Void
    }

    public private(set) var isLocked: Bool
    private var players: [Player] = []

    public init(isLocked: Bool = true) {
        self.isLocked = isLocked
    }

    /// `unload` stops `owner` and lets go of its audio. It must not hold on to `owner`.
    public func register(_ owner: AnyObject, unload: @escaping @MainActor () -> Void) {
        players.removeAll { $0.owner == nil || $0.owner === owner }
        players.append(Player(owner: owner, unload: unload))
    }

    /// Privacy Lock is on, or off. On, every player is stopped before this returns.
    public func setLocked(_ locked: Bool) {
        isLocked = locked
        if locked {
            unloadAll()
        }
    }

    /// Stops every player and unloads its audio: the lock came on, or the audio is being
    /// deleted, and a player would go on playing a file that is gone.
    public func unloadAll() {
        players.removeAll { $0.owner == nil }
        players.forEach { $0.unload() }
    }
}

/// Whether anything of Yap's own is being played for somebody to hear: a meeting, a summary read
/// aloud, a brief, a quote at the ear, a clip. Each player says so itself when it is asked, so
/// it does not matter what it is heard on, or whether it wanted the proximity sensor.
///
/// Not the short sounds a button makes. Other apps are the audio session's to tell of.
@MainActor
public final class YapAudiblePlayback {
    public static let shared = YapAudiblePlayback()

    private struct Player {
        weak var owner: AnyObject?
        let isPlaying: @MainActor () -> Bool
    }

    private var players: [Player] = []

    public init() {}

    /// `isPlaying` is asked for as long as `owner` is there. It must not hold on to `owner`.
    public func register(_ owner: AnyObject, isPlaying: @escaping @MainActor () -> Bool) {
        players.removeAll { $0.owner == nil || $0.owner === owner }
        players.append(Player(owner: owner, isPlaying: isPlaying))
    }

    public var isPlaying: Bool {
        players.contains { $0.owner != nil && $0.isPlaying() }
    }
}

/// Where a meeting's audio is kept, and which of it goes when there is too much.
public enum YapMeetingAudioFiles {
    public static let directoryName = "meeting-audio"
    /// The most room all meetings' audio takes on this iPhone. About seventy hours.
    public static let byteBudget = 1024 * 1024 * 1024
    /// What the audio is recorded as: speech, at the rate Yap listens at.
    public static let sampleRate = 16_000.0
    public static let bitRate = 32_000

    public static func audioFilename(for meeting: UUID) -> String {
        "\(meeting.uuidString.lowercased()).m4a"
    }

    public static func timelineFilename(for meeting: UUID) -> String {
        "\(meeting.uuidString.lowercased()).json"
    }

    /// The meeting a file in the directory belongs to. `nil` for anything else that is there.
    public static func meeting(ofFilename filename: String) -> UUID? {
        guard filename.hasSuffix(".m4a") || filename.hasSuffix(".json"),
              let stem = filename.split(separator: ".").first, stem.utf8.count == 36 else { return nil }
        return UUID(uuidString: String(stem))
    }

    /// One meeting's audio as it is on disk.
    public struct Stored: Equatable, Sendable {
        public var meeting: UUID
        public var bytes: Int
        public var modified: Date

        public init(meeting: UUID, bytes: Int, modified: Date) {
            self.meeting = meeting
            self.bytes = bytes
            self.modified = modified
        }
    }

    /// The meetings whose audio goes: every one that is no longer a meeting here, and then
    /// the oldest, until what is left fits in `budget`. The one being recorded is never
    /// among them.
    public static func evictions(
        stored: [Stored],
        meetings: Set<UUID>,
        recording: UUID?,
        budget: Int = byteBudget
    ) -> [UUID] {
        var gone: [UUID] = []
        var kept: [Stored] = []
        for item in stored {
            if item.meeting == recording || meetings.contains(item.meeting) {
                kept.append(item)
            } else {
                gone.append(item.meeting)
            }
        }
        var total = kept.reduce(0) { $0 + $1.bytes }
        for item in kept.sorted(by: { $0.modified < $1.modified }) where total > max(0, budget) {
            guard item.meeting != recording else { continue }
            gone.append(item.meeting)
            total -= item.bytes
        }
        return gone
    }
}
