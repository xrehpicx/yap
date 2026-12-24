import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// A photo, a voice note, a moment or a part of a meeting. Goes inside the op, so it is sealed like the words
/// of a message. The file itself is fetched afterwards, from any device that has it (`YapMeshBlob`).
///
/// It stays the sender's. It says whose it is, and that has to be whoever signed the op.
public struct YapMeshAttachment: Equatable, Sendable, YapperSecret {
    public enum Kind: UInt8, Sendable, CaseIterable {
        case photo = 1
        case voice = 2
        case moment = 3
        case clip = 4
        case video = 5
        case file = 6
        /// All of a meeting: its notes, its words, and its sound when that was chosen. See `YapMeshMeeting`.
        case meeting = 7

        /// Those that a Yap from before files of any size does not know.
        var isLater: Bool { rawValue > 4 }
        /// Opens on a page of its own.
        public var isFile: Bool { isLater }
    }

    /// What was said, by whom as far as the sender chose to say.
    public struct Transcript: Equatable, Sendable, YapperSecret {
        public struct Line: Equatable, Sendable, YapperSecret {
            /// Which of the voices, counted from zero. Nil when it is not told.
            public var voice: Int?
            public var text: String

            public init(voice: Int? = nil, text: String) {
                self.voice = voice
                self.text = text
            }
        }

        static let maxBytes = 24_000
        /// "en". Empty when it is not known.
        public var language: String
        /// "Parakeet".
        public var engine: String
        public var lines: [Line]
        public var text: String { lines.map(\.text).joined(separator: " ") }

        public init(language: String = "", engine: String = "", lines: [Line]) {
            self.language = language
            self.engine = engine
            self.lines = lines
        }

        public init(_ text: String, language: String = "", engine: String = "") {
            self.init(language: language, engine: engine, lines: [Line(text: text)])
        }

        /// Cut at the end when it is too long, never refused for it.
        var data: Data {
            var writer = YapMeshWriter()
            writer.short(language)
            writer.short(engine)
            var left = Self.maxBytes
            var kept: [Line] = []
            for line in lines where left > 0 {
                var text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                while text.utf8.count > left { text.removeLast(max(1, (text.utf8.count - left) / 4)) }
                guard !text.isEmpty else { continue }
                left -= text.utf8.count + 5
                kept.append(Line(voice: line.voice, text: text))
            }
            writer.number(UInt16(kept.count))
            for line in kept {
                writer.byte(line.voice.map { UInt8(clamping: $0) } ?? 255)
                writer.long(Data(line.text.utf8))
            }
            return writer.data
        }

        init(data: Data) throws {
            var reader = YapMeshReader(data)
            language = try reader.short()
            engine = try reader.short()
            let count: UInt16 = try reader.number()
            lines = try (0..<count).map { _ in
                let voice = try reader.byte()
                guard let text = String(data: try reader.long(limit: Self.maxBytes), encoding: .utf8) else { throw YapMesh.Failure.malformed }
                return Line(voice: voice == 255 ? nil : Int(voice), text: text)
            }
            try reader.end()
        }
    }

    /// Whose it is and where it comes from.
    public struct Attribution: Equatable, Sendable, YapperSecret {
        public enum Source: UInt8, Sendable {
            case camera = 1
            case library = 2
            case microphone = 3
            case ambient = 4
            case meeting = 5
        }

        /// The identity key of whoever sent it.
        public var owner: Data
        public var source: Source
        /// When it was taken or said.
        public var time: Date
        public var device: YapperDeviceKind
        /// The name of the meeting.
        public var title: String
        /// Which part of the meeting, in seconds from its beginning.
        public var start: TimeInterval
        public var end: TimeInterval
        /// How many can be heard or are quoted.
        public var voices: Int
        /// Of those the ones that the sender chose to name, in the order of the voices.
        public var names: [String]
        public var ownerID: String { YapperID.id(of: owner) }

        public init(
            owner: Data, source: Source, time: Date, device: YapperDeviceKind, title: String = "", start: TimeInterval = 0,
            end: TimeInterval = 0, voices: Int = 0, names: [String] = []
        ) {
            self.owner = owner
            self.source = source
            self.time = time
            self.device = device
            self.title = title
            self.start = start
            self.end = end
            self.voices = voices
            self.names = names
        }
    }

    static let version: UInt8 = 1
    /// Of any size: the length has eight bytes, and more is said at the end.
    static let largeVersion: UInt8 = 2
    public static let maxThumbnail = 12 * 1_024
    /// Of a file that goes in small pieces, before it is sealed. A larger one goes in large pieces, and its bytes are
    /// never in memory all at once.
    public static let maxBytes = 64 * 1_024 * 1_024
    /// What is fetched without being asked for.
    public static let autoBytes = 5 * 1_024 * 1_024

    public let id: Data
    public var kind: Kind
    public var mime: String
    /// Of the file. Zero when there is none, and all there is to it is in here.
    public var bytes: Int
    /// Of the file as it is sealed.
    var digest: Data
    var key: Data
    public var width: Int
    public var height: Int
    public var duration: TimeInterval
    /// A small JPEG.
    public var thumbnail: Data
    /// 48 values from 0 to 31, or none.
    public var waveform: [UInt8]
    public var transcript: Transcript?
    public var attribution: Attribution
    /// When every device deletes it. Nil for never.
    public var expires: Date?
    /// Whether whoever gets it may keep a copy.
    public var maySave = false
    /// What the file is called. Only of a file.
    public var name = ""
    /// So much from the beginning is fetched without being asked for: the words of a meeting before its sound.
    public var headBytes = 0

    /// Goes in large pieces.
    var isLarge: Bool { kind.isLater || bytes > Self.maxBytes }
    var pieceBytes: Int { isLarge ? YapMeshBlob.maxPiece : YapMeshBlob.pieceBytes }
    var pieces: Int { (bytes + pieceBytes - 1) / pieceBytes }
    var headPieces: Int { min(pieces, (headBytes + pieceBytes - 1) / pieceBytes) }

    init(
        id: Data = YapMesh.randomBytes(16), kind: Kind, mime: String, bytes: Int, digest: Data, key: Data, width: Int = 0, height: Int = 0,
        duration: TimeInterval = 0, thumbnail: Data = Data(), waveform: [UInt8] = [], transcript: Transcript? = nil,
        attribution: Attribution, expires: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.mime = mime
        self.bytes = bytes
        self.digest = digest
        self.key = key
        self.width = width
        self.height = height
        self.duration = duration
        self.thumbnail = thumbnail
        self.waveform = waveform
        self.transcript = transcript
        self.attribution = attribution
        self.expires = expires
    }

    // MARK: Bytes

    private static func milliseconds(_ seconds: TimeInterval) -> UInt32 {
        seconds.isFinite ? UInt32(clamping: Int64((min(max(seconds, 0), 4_000_000) * 1_000).rounded())) : 0
    }

    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(isLarge ? Self.largeVersion : Self.version)
        writer.raw(id)
        writer.byte(kind.rawValue)
        isLarge ? writer.number(UInt64(clamping: bytes)) : writer.number(UInt32(clamping: bytes))
        writer.raw(digest)
        writer.raw(key)
        writer.short(mime)
        writer.number(UInt32(clamping: width))
        writer.number(UInt32(clamping: height))
        writer.number(Self.milliseconds(duration))
        writer.long(thumbnail)
        writer.long(waveform.isEmpty ? Data() : YapMeshWaveform.pack(waveform))
        writer.long(transcript?.data ?? Data())
        writer.raw(attribution.owner)
        writer.byte(attribution.source.rawValue)
        writer.number(YapMesh.milliseconds(attribution.time))
        writer.byte(attribution.device.rawValue)
        writer.short(YapperName.name(attribution.title))
        writer.number(Self.milliseconds(attribution.start))
        writer.number(Self.milliseconds(attribution.end))
        writer.byte(UInt8(clamping: attribution.voices))
        let names = attribution.names.prefix(min(attribution.voices, 16)).map(YapperName.name)
        writer.byte(UInt8(names.count))
        names.forEach { writer.short($0) }
        writer.number(expires.map(YapMesh.milliseconds) ?? 0)
        writer.byte(maySave ? 1 : 0)
        if isLarge {
            writer.short(name)
            writer.number(UInt64(clamping: headBytes))
        }
        return writer.data
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        let version = try reader.byte()
        guard [Self.version, Self.largeVersion].contains(version) else { throw YapMesh.Failure.unsupportedVersion }
        id = try reader.take(16)
        guard let kind = Kind(rawValue: try reader.byte()) else { throw YapMesh.Failure.unsupportedVersion }
        self.kind = kind
        func number() throws -> Int { Int(try reader.number() as UInt32) }
        bytes = version == Self.largeVersion ? Int(try reader.bounded()) : try number()
        // Said the one way there is for it, and no more pieces than can be counted.
        guard kind.isLater || bytes > Self.maxBytes ? version == Self.largeVersion : version == Self.version,
              bytes / YapMeshBlob.maxPiece < Int(UInt32.max) else { throw YapMesh.Failure.tooLarge }
        digest = try reader.take(32)
        key = try reader.take(YapMesh.keyBytes)
        mime = try reader.short()
        width = try number()
        height = try number()
        duration = TimeInterval(try number()) / 1_000
        thumbnail = try reader.long(limit: Self.maxThumbnail)
        let waveform = try reader.long(limit: YapMeshWaveform.packedBytes)
        self.waveform = waveform.isEmpty ? [] : try YapMeshWaveform.unpack(waveform)
        let transcript = try reader.long(limit: YapMeshOp.maxBody)
        self.transcript = transcript.isEmpty ? nil : try Transcript(data: transcript)
        let owner = try reader.take(YapMesh.keyBytes)
        guard let source = Attribution.Source(rawValue: try reader.byte()) else { throw YapMesh.Failure.unsupportedVersion }
        let time = YapMesh.date(try reader.bounded())
        guard let device = YapperDeviceKind(rawValue: try reader.byte()) else { throw YapMesh.Failure.unsupportedVersion }
        let title = YapperName.name(try reader.short())
        let start = TimeInterval(try number()) / 1_000, end = TimeInterval(try number()) / 1_000
        let voices = Int(try reader.byte()), named = try reader.byte()
        guard named <= 16, Int(named) <= voices else { throw YapMesh.Failure.malformed }
        let names = try (0..<named).map { _ in YapperName.name(try reader.short()) }
        attribution = Attribution(
            owner: owner, source: source, time: time, device: device, title: title, start: start, end: end, voices: voices, names: names)
        let expires = try reader.bounded()
        self.expires = expires == 0 ? nil : YapMesh.date(expires)
        // Whether it may be kept. Anything but yes is no.
        maySave = try reader.byte() == 1
        if version == Self.largeVersion {
            name = YapMeshWords.fileName(try reader.short())
            headBytes = min(Int(try reader.bounded()), bytes)
        }
        // What a later Yap puts after this is left alone.
    }
}

/// Something of one's own that is about to go into a chat.
public struct YapMeshOutgoing: Sendable, YapperSecret {
    public var kind: YapMeshAttachment.Kind
    /// Empty when there is no file, or when it is at `url`.
    public var file: Data
    /// Read from there piece by piece, and never whole into memory. Left as it is.
    public var url: URL?
    public var name = ""
    public var headBytes = 0
    public var maySave = false
    public var mime: String
    public var width = 0
    public var height = 0
    public var duration: TimeInterval = 0
    public var thumbnail = Data()
    public var waveform: [UInt8] = []
    public var transcript: YapMeshAttachment.Transcript?
    public var source: YapMeshAttachment.Attribution.Source
    public var time: Date
    public var title = ""
    public var start: TimeInterval = 0
    public var end: TimeInterval = 0
    public var voices = 0
    public var names: [String] = []
    public var expires: Date?
    public var caption = ""

    public init(kind: YapMeshAttachment.Kind, file: Data, mime: String, source: YapMeshAttachment.Attribution.Source, time: Date) {
        self.kind = kind
        self.file = file
        self.mime = mime
        self.source = source
        self.time = time
    }
}
