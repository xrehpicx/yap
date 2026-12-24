import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// A whole meeting on its way into a chat. The file of its message is:
///
///   "YAPM" ‖ version (1) ‖ length (4) ‖ the notes and the words, as JSON ‖ the sound, when it goes along
///
/// The words come first, so that they are there long before an hour of sound is.
public struct YapMeshMeeting: Codable, Equatable, Sendable, YapperSecret {
    public struct Line: Codable, Equatable, Sendable, YapperSecret {
        public var speaker: String
        public var text: String
        public var time: Date
        /// Said by whoever shares it.
        public var isMe: Bool

        public init(speaker: String, text: String, time: Date, isMe: Bool) {
            self.speaker = speaker
            self.text = text
            self.time = time
            self.isMe = isMe
        }
    }

    /// One unbroken part of the sound: when it began, and where it is in the file.
    public struct Stretch: Codable, Equatable, Sendable {
        public var start: Date
        public var offset: TimeInterval
        public var duration: TimeInterval

        public init(start: Date, offset: TimeInterval, duration: TimeInterval) {
            self.start = start
            self.offset = offset
            self.duration = duration
        }
    }

    public static let mime = "application/x-yap-meeting"
    private static let mark = Data("YAPM".utf8) + [1]
    static let maxWords = 32 * 1_024 * 1_024
    static let maxLines = 100_000

    /// Another one for each copy that is made: it is not the id the meeting has at the sender's.
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var duration: TimeInterval
    public var notes: String
    public var lines: [Line]
    public var stretches: [Stretch]
    public var audioBytes: Int

    public var hasAudio: Bool { audioBytes > 0 }
    public var speakers: [String] {
        lines.reduce(into: []) { if !$0.contains($1.speaker) { $0.append($1.speaker) } }
    }

    public init(
        id: UUID = UUID(), title: String, startedAt: Date, duration: TimeInterval, notes: String, lines: [Line], stretches: [Stretch] = [],
        audioBytes: Int = 0
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.duration = duration
        self.notes = notes
        self.lines = lines
        self.stretches = stretches
        self.audioBytes = audioBytes
    }

    /// "You" is somebody else once it has arrived: whoever shares it goes by name.
    public func named(_ name: String) -> YapMeshMeeting {
        var meeting = self
        meeting.lines = lines.map { $0.isMe ? Line(speaker: name, text: $0.text, time: $0.time, isMe: true) : $0 }
        return meeting
    }

    // MARK: Its file

    public func head() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = .sortedKeys
        let words = try encoder.encode(self)
        guard words.count <= Self.maxWords, lines.count <= Self.maxLines else { throw YapMesh.Failure.tooLarge }
        var writer = YapMeshWriter()
        writer.raw(Self.mark)
        writer.long(words)
        return writer.data
    }

    /// From the beginning of its file, or from all of it.
    public init(head data: Data) throws {
        var reader = YapMeshReader(data)
        guard try reader.take(Self.mark.count) == Self.mark else { throw YapMesh.Failure.unsupportedVersion }
        let words = try reader.long(limit: Self.maxWords), decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let read = try? decoder.decode(YapMeshMeeting.self, from: words) else { throw YapMesh.Failure.malformed }
        guard read.lines.count <= Self.maxLines, read.audioBytes >= 0, read.duration.isFinite, read.duration >= 0,
              read.stretches.count <= 10_000, read.stretches.allSatisfy({ $0.offset.isFinite && $0.duration.isFinite && $0.offset >= 0 && $0.duration >= 0 })
        else { throw YapMesh.Failure.malformed }
        self = read
        title = YapperName.name(read.title)
    }

    /// What goes into the chat: the card in the message, and its file at `url`, which the caller removes afterwards.
    ///
    /// - Parameter audio: the sound, or nil when only the words go.
    public func outgoing(audio: URL?, in folder: URL) throws -> YapMeshOutgoing {
        var meeting = self
        meeting.audioBytes = try audio.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int ?? 0 } ?? 0
        if !meeting.hasAudio { meeting.stretches = [] }
        let head = try meeting.head(), url = folder.appendingPathComponent("meeting-\(UUID().uuidString)")
        do {
            var options: Data.WritingOptions = [.withoutOverwriting]
            #if os(iOS)
            options.insert(.completeFileProtectionUnlessOpen)
            #endif
            try head.write(to: url, options: options)
            if let audio, meeting.hasAudio {
                let from = try FileHandle(forReadingFrom: audio), to = try FileHandle(forWritingTo: url)
                defer {
                    try? from.close()
                    try? to.close()
                }
                try to.seekToEnd()
                try Self.copy(from, to)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        var outgoing = YapMeshOutgoing(kind: .meeting, file: Data(), mime: Self.mime, source: .meeting, time: startedAt)
        outgoing.url = url
        outgoing.headBytes = head.count
        outgoing.title = title
        outgoing.duration = duration
        outgoing.voices = min(speakers.count, 255)
        // A few lines for the card, before anything of the file is there.
        outgoing.caption = String(notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))
        outgoing.maySave = true
        return outgoing
    }

    /// Takes the sound out of the file of a meeting, piece by piece.
    public static func audio(from file: URL, to url: URL) throws {
        let from = try FileHandle(forReadingFrom: file)
        defer { try? from.close() }
        let front = try from.read(upToCount: mark.count + 4) ?? Data()
        var reader = YapMeshReader(front)
        guard try reader.take(mark.count) == mark else { throw YapMesh.Failure.unsupportedVersion }
        let length: UInt32 = try reader.number()
        guard length <= maxWords else { throw YapMesh.Failure.malformed }
        try from.seek(toOffset: UInt64(front.count) + UInt64(length))
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtectionUnlessOpen)
        #endif
        try Data().write(to: url, options: options)
        let to = try FileHandle(forWritingTo: url)
        defer { try? to.close() }
        try copy(from, to)
    }

    private static func copy(_ from: FileHandle, _ to: FileHandle) throws {
        while try autoreleasepool(invoking: {
            guard let piece = try from.read(upToCount: YapMeshBlob.maxPiece), !piece.isEmpty else { return false }
            try to.write(contentsOf: piece)
            return true
        }) {}
    }
}
