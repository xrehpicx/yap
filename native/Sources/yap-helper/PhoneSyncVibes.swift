import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Wire format (`GET /v1/vibes`, shared with the iPhone)

enum PhoneSyncVibesLimits {
    static let days = 30
    /// The newest meetings and the newest Ambient moments are listed each on their own count, so
    /// a day of Ambient Listening never pushes the meetings off the list.
    static let meetings = 200
    static let moments = 30
    /// The most samples in one meeting's mood timeline.
    static let timelineSamples = 24
    static let soundsPerItem = 8
    static let soundsPerWindow = 10
    static let highlights = 5
    static let highlightLength = 240
    static let summaryLength = 600
    /// How far back in `history.jsonl` a Vibes request looks.
    static let historyScanLimit = 4000
    /// Transcripts read for one request. Older sessions in the window keep their counts only.
    static let sessionsDigested = 800
    /// A day or a window needs this many of your own mood tags before it is given an archetype.
    static let archetypeSamples = 5
}

struct PhoneSyncVibeColor: Codable, Equatable, Sendable {
    /// `#RRGGBB`.
    var hex: String
    /// sRGB, 0…1.
    var r: Double
    var g: Double
    var b: Double

    init(_ color: CoverColorPalette.RGBColor) {
        hex = color.hex
        r = PhoneSyncVibes.rounded(color.r, places: 4)
        g = PhoneSyncVibes.rounded(color.g, places: 4)
        b = PhoneSyncVibes.rounded(color.b, places: 4)
    }
}

struct PhoneSyncVibePalette: Codable, Equatable, Sendable {
    var dominant: PhoneSyncVibeColor
    var secondary: PhoneSyncVibeColor
    var accent: PhoneSyncVibeColor

    init(_ palette: CoverColorPalette) {
        dominant = PhoneSyncVibeColor(palette.dominant)
        secondary = PhoneSyncVibeColor(palette.secondary)
        accent = PhoneSyncVibeColor(palette.accent)
    }
}

struct PhoneSyncVibeMood: Codable, Equatable, Sendable {
    /// `happy`, `surprised`, `angry`, `sad` or `neutral`.
    var mood: String
    /// What Yap calls it: Upbeat, Excited, Heated, Reflective, Calm.
    var label: String
    var count: Int
    /// Share of the breakdown, 0…1.
    var fraction: Double
}

struct PhoneSyncVibeSound: Codable, Equatable, Sendable {
    var label: String
    var category: String
    var count: Int
}

struct PhoneSyncVibeArchetype: Codable, Equatable, Sendable {
    var title: String
    var summary: String
}

struct PhoneSyncVibeMoodSample: Codable, Equatable, Sendable {
    /// Seconds from the start of the meeting.
    var t: Double
    var mood: String
}

/// The Voice Vibe persona this Mac last wrote, and the cover painted for it.
struct PhoneSyncVibePersona: Codable, Equatable, Sendable {
    var title: String
    var summary: String
    var generatedAt: String?
    var caption: String?
    var palette: PhoneSyncVibePalette?
    var artworkId: String?
    var artworkEtag: String?
}

struct PhoneSyncVibeDay: Codable, Equatable, Sendable {
    /// `yyyy-MM-dd` in this Mac's time zone.
    var date: String
    var title: String
    /// The line under the day's cover.
    var caption: String?
    var dominantMood: String?
    var dominantMoodLabel: String?
    var chillScore: Int?
    /// Your own voice that day: dictations and your turns in meetings.
    var moods: [PhoneSyncVibeMood]
    /// Everyone heard in that day's meetings and Ambient moments.
    var conversationMoods: [PhoneSyncVibeMood]
    var topSounds: [PhoneSyncVibeSound]
    var speakingMinutes: Double
    var listeningMinutes: Double
    var turnCount: Int
    var dictationCount: Int
    var meetingCount: Int
    var ambientCount: Int
    /// Ambient moments the Ambient Vault keeps to this Mac. Nothing else is said about them.
    var lockedCount: Int
    var wordCount: Int
    var archetype: PhoneSyncVibeArchetype?
    var palette: PhoneSyncVibePalette?
    var artworkId: String?
    var artworkEtag: String?
    /// `ambient` for a cover made from what was overheard: the day's Ambient cover, or a photo
    /// an iPhone took in an Ambient moment. `home` for any other. Privacy Lock on the iPhone
    /// hides the first kind.
    var artworkSource: String?
}

struct PhoneSyncVibeMeeting: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var createdAt: String
    /// `yyyy-MM-dd` in this Mac's time zone.
    var date: String?
    var durationSeconds: Double
    var isAmbient: Bool
    /// The Ambient Vault keeps this moment to the Mac: no title, moods, sounds or artwork.
    var isLocked: Bool
    var dominantMood: String?
    var dominantMoodLabel: String?
    var chillScore: Int?
    var moods: [PhoneSyncVibeMood]
    var moodTimeline: [PhoneSyncVibeMoodSample]
    var sounds: [PhoneSyncVibeSound]
    var speakerCount: Int
    var turnCount: Int
    var wordCount: Int
    var speakingSeconds: Double
    var listeningSeconds: Double
    var summary: String?
    var highlights: [String]
    var caption: String?
    var palette: PhoneSyncVibePalette?
    var artworkId: String?
    var artworkEtag: String?
}

struct PhoneSyncVibeWindow: Codable, Equatable, Sendable {
    var days: Int
    var activeDays: Int
    var chillScore: Int?
    /// Chill score against the same number of days before. Only the seven-day window has one.
    var chillChange: Int?
    var dominantMood: String?
    var dominantMoodLabel: String?
    var moods: [PhoneSyncVibeMood]
    var topSounds: [PhoneSyncVibeSound]
    var speakingMinutes: Double
    var listeningMinutes: Double
    var turnCount: Int
    var dictationCount: Int
    var meetingCount: Int
    var ambientCount: Int
    var wordCount: Int
    var archetype: PhoneSyncVibeArchetype?
}

struct PhoneSyncVibeDailyPoint: Codable, Equatable, Sendable {
    var date: String
    var chillScore: Int?
    var dominantMood: String?
    var sampleCount: Int
    var speakingMinutes: Double
}

struct PhoneSyncVibeTrends: Codable, Equatable, Sendable {
    var last7Days: PhoneSyncVibeWindow
    var last30Days: PhoneSyncVibeWindow
    /// One point for each of the last 30 days, oldest first, quiet days included.
    var daily: [PhoneSyncVibeDailyPoint]
}

struct PhoneSyncVibesManifest: Codable, Equatable, Sendable {
    var version = 1
    var generatedAt: String
    var macName: String
    var timeZone: String
    /// The Ambient Vault is on, so every Ambient moment is withheld.
    var ambientLocked: Bool
    /// Some transcripts were not read in time, so their moods and sounds are missing for now.
    /// Asking again later fills them in.
    var isPartial: Bool
    var persona: PhoneSyncVibePersona?
    /// Newest first, days with nothing in them left out.
    var days: [PhoneSyncVibeDay]
    /// Newest first: at most 30 meetings, and at most 30 Ambient moments among them.
    var meetings: [PhoneSyncVibeMeeting]
    var trends: PhoneSyncVibeTrends
}

// MARK: - Where Vibes are read from

/// Everything a Vibes request reads, and what it must not. The defaults withhold all of Ambient.
struct PhoneSyncVibesEnvironment: Sendable {
    var meetingsRoot: URL = MeetingStore.rootDirectory
    var historyURL: URL = Paths.history
    var homeCovers: URL = PhoneSyncVibes.coversDirectory("home")
    var ambientCovers: URL = PhoneSyncVibes.coversDirectory("ambient")
    var vibeCovers: URL = PhoneSyncVibes.coversDirectory("vibes")
    var personaURL: URL = Paths.support.appendingPathComponent("vibe-persona.json")
    /// The Ambient Vault is on, or the live Ambient session reports it locked.
    var ambientVaultLocked = true
    /// False with history off: no dictation is counted.
    var includesDictations = true
    var meetingArtwork = true
    var ambientArtwork = true
    var vibeArtwork = true
    /// How long one request may spend reading transcripts it has not read before.
    var readBudget: TimeInterval = 10
    var calendar: Calendar = .current
    var isSessionEncrypted: @Sendable (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) }
}

enum PhoneSyncVibes {
    static let lockedTitle = "Locked moment"

    static func coversDirectory(_ area: String) -> URL {
        Paths.support.appendingPathComponent(area, isDirectory: true).appendingPathComponent("covers", isDirectory: true)
    }

    static func rounded(_ value: Double, places: Int) -> Double {
        guard value.isFinite else { return 0 }
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }

    static func minutes(_ seconds: Double) -> Double {
        rounded(max(0, seconds) / 60, places: 1)
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// One line, at most `limit` characters.
    static func line(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    static func moods(_ distribution: VibeAnalytics.MoodDistribution) -> [PhoneSyncVibeMood] {
        let order: [MeetingEmotion] = [.neutral, .happy, .surprised, .sad, .angry]
        return order.enumerated()
            .filter { distribution.count(for: $0.element) > 0 }
            .map { index, mood in
                (index, PhoneSyncVibeMood(
                    mood: mood.rawValue, label: mood.label, count: distribution.count(for: mood),
                    fraction: rounded(distribution.fraction(for: mood), places: 3)))
            }
            .sorted { $0.1.fraction != $1.1.fraction ? $0.1.fraction > $1.1.fraction : $0.0 < $1.0 }
            .map(\.1)
    }

    /// Your dictations and your meeting turns as one voice. Calm solo takes are many and count
    /// for little, so they never drown out live conversation (the rule the Vibes page uses).
    static func blend(
        meetings: VibeAnalytics.MoodDistribution, dictations: VibeAnalytics.MoodDistribution
    ) -> VibeAnalytics.MoodDistribution {
        if meetings.total == 0 { return dictations }
        if dictations.total == 0 { return meetings }
        var overall = meetings
        let cap = max(5.0, Double(meetings.total) * VibeAnalytics.maxDictationToMeetingWeightRatio)
        let weight = dictations.effectiveTotal
        overall.merge(dictations, weightScale: weight > cap ? cap / weight : 1)
        return overall
    }
}

// MARK: - Files

/// What says a file is still the one that was read: replaced, rewritten or resized, it differs.
struct PhoneSyncFileStamp: Equatable, Sendable {
    var modified: Double
    var size: Int64
    var inode: UInt64

    /// Nil unless `url` is a regular file. A symbolic link is not, whatever it points at.
    static func of(_ url: URL) -> PhoneSyncFileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return PhoneSyncFileStamp(info)
    }

    init(_ info: stat) {
        modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        size = Int64(info.st_size)
        inode = UInt64(info.st_ino)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// Reads a regular file without following a link, and only while it is still `expected`.
    static func read(_ url: URL, expecting expected: PhoneSyncFileStamp? = nil, limit: Int) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
        if let expected, PhoneSyncFileStamp(info) != expected { return nil }
        return try? handle.readToEnd() ?? Data()
    }
}

// MARK: - Cover art

/// One cover a paired iPhone may fetch: a file this Mac generated, found by this Mac, in one of
/// its own cover folders. The identifier is a hash, so it names nothing and reaches nowhere else.
struct PhoneSyncArtworkEntry: Equatable, Sendable {
    var id: String
    var url: URL
    var stamp: PhoneSyncFileStamp
    var etag: String
    /// The Ambient session folders this cover was drawn from. One sealed later withdraws it.
    var ambientSources: [URL] = []
}

enum PhoneSyncArtwork {
    static let pathPrefix = "/v1/artwork/"
    static let cacheControl = "private, max-age=3600"
    /// A cover no larger than this is sent as it is.
    static let maxBytes = 512 * 1024
    static let maxPixels = 1024
    /// Nothing larger than this is ever opened as a cover.
    static let maxSourceBytes = 48 * 1024 * 1024

    /// 32 lowercase hex characters and nothing else: no dot, no slash, no escape.
    static func isWellFormed(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private static func hex(_ parts: [String]) -> String {
        var hasher = SHA256()
        for part in parts {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0x1F]))
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func id(kind: String, key: String) -> String {
        hex(["yap.artwork.v1", kind, key])
    }

    /// Changes whenever the file does, and whenever how it is sent does.
    static func etag(id: String, stamp: PhoneSyncFileStamp) -> String {
        hex([
            "yap.artwork.etag.v1", id, String(stamp.size), String(stamp.inode),
            String(Int64((stamp.modified * 1_000_000).rounded())), String(maxBytes), String(maxPixels),
        ])
    }

    /// `If-None-Match` names this validator: quoted, bare, weak, in a list, or `*`.
    static func matches(_ header: String?, etag: String) -> Bool {
        guard let header else { return false }
        for raw in header.split(separator: ",") {
            var candidate = raw.trimmingCharacters(in: .whitespaces)
            if candidate == "*" { return true }
            if candidate.hasPrefix("W/") { candidate.removeFirst(2) }
            if candidate.count >= 2, candidate.hasPrefix("\""), candidate.hasSuffix("\"") {
                candidate = String(candidate.dropFirst().dropLast())
            }
            if PhoneSyncCrypto.constantTimeEquals(candidate, etag) { return true }
        }
        return false
    }

    /// `name` inside `directory`, when it is a plain file name of the expected shape that names a
    /// regular file there. A manifest on disk is never trusted to name a path.
    static func file(named name: String, in directory: URL, prefix: String) -> (url: URL, stamp: PhoneSyncFileStamp)? {
        guard !name.isEmpty, name.utf8.count <= 255, name == (name as NSString).lastPathComponent,
              !name.contains("/"), !name.contains("\\"), !name.hasPrefix("."), !name.contains(".."),
              name.hasPrefix(prefix), name.hasSuffix(".png"),
              name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else { return nil }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        guard url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              let stamp = PhoneSyncFileStamp.of(url), stamp.size > 0, stamp.size <= maxSourceBytes
        else { return nil }
        return (url, stamp)
    }

    enum Format {
        case png, jpeg

        var contentType: String { self == .png ? "image/png" : "image/jpeg" }
    }

    static func format(of data: Data) -> Format? {
        let bytes = [UInt8](data.prefix(8))
        if bytes == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] { return .png }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return .jpeg }
        return nil
    }

    /// The bytes to send: the file itself when it is a small PNG or JPEG, otherwise a JPEG no
    /// wider or taller than 1,024 pixels and no larger than 512 KB. Nil when it is not an image.
    static func prepare(_ data: Data) -> (data: Data, contentType: String)? {
        if data.count <= maxBytes, let format = format(of: data) { return (data, format.contentType) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var smallest: Data?
        for (pixels, quality) in [(maxPixels, 0.85), (maxPixels, 0.72), (maxPixels, 0.58), (768, 0.58), (512, 0.5), (384, 0.4)] {
            guard let encoded = jpeg(from: source, maxPixels: pixels, quality: quality) else { return nil }
            if encoded.count <= maxBytes { return (encoded, Format.jpeg.contentType) }
            smallest = encoded
        }
        return smallest.flatMap { $0.count <= maxBytes ? ($0, Format.jpeg.contentType) : nil }
    }

    private static func jpeg(from source: CGImageSource, maxPixels: Int, quality: Double) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

// MARK: - What one session contributes

/// The few numbers Vibes needs from one transcript, so the transcript is read once per change.
struct PhoneSyncSessionDigest: Equatable, Sendable {
    var conversation = VibeAnalytics.MoodDistribution()
    var yours = VibeAnalytics.MoodDistribution()
    var timeline: [PhoneSyncVibeMoodSample] = []
    var sounds: [PhoneSyncVibeSound] = []
    var turnCount = 0
    var wordCount = 0
    var yourTurns = 0
    var yourWords = 0
    var speakingSeconds = 0.0
    var listeningSeconds = 0.0
    var pace = VibeAnalytics.PaceAccumulator()
    var speakerCount = 0

    /// Only what Vibes counts is decoded: no words, no embeddings, no audio offsets per word.
    private struct Transcript: Decodable {
        struct Speaker: Decodable {
            var id: String
            var displayName: String
            var isYou: Bool

            enum CodingKeys: String, CodingKey { case id, displayName, isYou }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                displayName = (try? c.decodeIfPresent(String.self, forKey: .displayName)) ?? id
                isYou = (try? c.decodeIfPresent(Bool.self, forKey: .isYou)) ?? false
            }
        }

        struct Segment: Decodable {
            var speakerId: String
            var start: Double
            var end: Double
            var text: String
            var channel: String
            var isProvisional: Bool
            var emotion: String?
            var emotionScore: Double?
            var isPeerMuted: Bool

            enum CodingKeys: String, CodingKey {
                case speakerId, start, end, text, channel, isProvisional, emotion, emotionScore, isPeerMutedRedaction
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                speakerId = try c.decode(String.self, forKey: .speakerId)
                start = try c.decode(Double.self, forKey: .start)
                end = try c.decode(Double.self, forKey: .end)
                text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
                channel = (try? c.decodeIfPresent(String.self, forKey: .channel)) ?? ""
                isProvisional = (try? c.decodeIfPresent(Bool.self, forKey: .isProvisional)) ?? false
                emotion = try? c.decodeIfPresent(String.self, forKey: .emotion)
                emotionScore = try? c.decodeIfPresent(Double.self, forKey: .emotionScore)
                isPeerMuted = (try? c.decodeIfPresent(Bool.self, forKey: .isPeerMutedRedaction)) ?? false
            }
        }

        struct Sound: Decodable {
            var label: String
            var category: String

            enum CodingKeys: String, CodingKey { case label, category }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                label = try c.decode(String.self, forKey: .label)
                category = (try? c.decodeIfPresent(String.self, forKey: .category)) ?? "other"
            }
        }

        struct Lossy<Element: Decodable>: Decodable {
            let element: Element?
            init(from decoder: Decoder) throws { element = try? Element(from: decoder) }
        }

        var captureMode: String
        var speakers: [Speaker]
        var segments: [Segment]
        var soundEvents: [Sound]
        var speakerRenames: [String: String]

        enum CodingKeys: String, CodingKey { case captureMode, speakers, segments, soundEvents, speakerRenames }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            captureMode = (try? c.decodeIfPresent(String.self, forKey: .captureMode)) ?? ""
            speakers = ((try? c.decodeIfPresent([Lossy<Speaker>].self, forKey: .speakers)) ?? []).compactMap(\.element)
            segments = try c.decode([Lossy<Segment>].self, forKey: .segments).compactMap(\.element)
            soundEvents = ((try? c.decodeIfPresent([Lossy<Sound>].self, forKey: .soundEvents)) ?? [])
                .compactMap(\.element)
            speakerRenames = (try? c.decodeIfPresent([String: String].self, forKey: .speakerRenames)) ?? [:]
        }
    }

    /// Nil when `data` is not a transcript. `selfNames` are the lowercased names of "Your Voice ID".
    static func make(transcript data: Data, selfNames: Set<String>) -> PhoneSyncSessionDigest? {
        guard let doc = try? JSONDecoder().decode(Transcript.self, from: data) else { return nil }
        var digest = PhoneSyncSessionDigest()
        digest.speakerCount = doc.speakers.count
        let yourIDs = Set(doc.speakers.filter(\.isYou).map(\.id))
        var names: [String: String] = [:]
        for speaker in doc.speakers { names[speaker.id] = speaker.displayName }

        func isYou(_ segment: Transcript.Segment) -> Bool {
            if segment.speakerId == "YOU" || yourIDs.contains(segment.speakerId) { return true }
            if doc.captureMode == MeetingCaptureMode.dualChannel.rawValue,
               segment.channel == MeetingChannel.mic.rawValue
            {
                return true
            }
            guard !selfNames.isEmpty else { return false }
            let renamed = doc.speakerRenames[segment.speakerId].flatMap { $0.isEmpty ? nil : $0 }
            let label = (renamed ?? names[segment.speakerId] ?? segment.speakerId)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return selfNames.contains(label)
        }

        var yourSpans: [Range<Double>] = []
        var otherSpans: [Range<Double>] = []
        var tagged: [(start: Double, mood: MeetingEmotion)] = []
        var span = 0.0
        for segment in doc.segments where !segment.isProvisional && !segment.isPeerMuted {
            guard segment.start.isFinite, segment.end.isFinite else { continue }
            let mine = isYou(segment)
            let duration = max(0, segment.end - segment.start)
            let words = VibeAnalytics.VoiceDNABuilder.wordCount(segment.text)
            span = max(span, segment.end)
            if words > 0 {
                digest.turnCount += 1
                digest.wordCount += words
                if mine {
                    digest.yourTurns += 1
                    digest.yourWords += words
                    digest.pace.add(words: words, seconds: duration)
                }
                if duration > 0 {
                    if mine { yourSpans.append(segment.start..<segment.end) } else { otherSpans.append(segment.start..<segment.end) }
                }
            }
            guard let mood = segment.emotion.flatMap(MeetingEmotion.init(rawValue:)) else { continue }
            // A weak "neutral" is a tag the tagger fell through to, not a reading.
            if mood == .neutral, let score = segment.emotionScore, score < VibeAnalytics.minNeutralConfidence { continue }
            digest.conversation.add(mood)
            if mine { digest.yours.add(mood) }
            tagged.append((max(0, segment.start), mood))
        }
        digest.speakingSeconds = union(yourSpans)
        digest.listeningSeconds = union(otherSpans)
        digest.timeline = timeline(tagged, span: span)
        digest.sounds = PhoneSyncSoundTally(doc.soundEvents.map { ($0.label, $0.category, 1) }).top(Int.max)
        return digest
    }

    /// Seconds covered by `spans`, counting overlapping speech once.
    private static func union(_ spans: [Range<Double>]) -> Double {
        var end = -Double.infinity
        var seconds = 0.0
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            seconds += max(0, span.upperBound - max(end, span.lowerBound))
            end = max(end, span.upperBound)
        }
        return seconds
    }

    /// At most 24 samples across the meeting, each the mood most heard in its stretch.
    private static func timeline(_ tagged: [(start: Double, mood: MeetingEmotion)], span: Double) -> [PhoneSyncVibeMoodSample] {
        guard !tagged.isEmpty else { return [] }
        let count = PhoneSyncVibesLimits.timelineSamples
        let width = max(span / Double(count), 1)
        var buckets = [VibeAnalytics.MoodDistribution](repeating: .init(), count: count)
        for tag in tagged {
            buckets[min(count - 1, max(0, Int(tag.start / width)))].add(tag.mood)
        }
        return buckets.enumerated().compactMap { index, bucket in
            bucket.total > 0
                ? PhoneSyncVibeMoodSample(
                    t: PhoneSyncVibes.rounded(Double(index) * width, places: 1), mood: bucket.dominantMood.rawValue)
                : nil
        }
    }
}

/// Counts sounds by label, however the label was capitalised.
struct PhoneSyncSoundTally {
    private var counts: [String: PhoneSyncVibeSound] = [:]

    init(_ sounds: [(label: String, category: String, count: Int)] = []) {
        for sound in sounds { add(label: sound.label, category: sound.category, count: sound.count) }
    }

    mutating func add(label raw: String, category: String, count: Int) {
        let label = PhoneSyncText.clean(raw, limit: 64)
        guard !label.isEmpty, count > 0 else { return }
        let key = label.lowercased()
        if counts[key] != nil {
            counts[key]?.count += count
        } else {
            let cleaned = PhoneSyncText.clean(category, limit: 32)
            counts[key] = PhoneSyncVibeSound(label: label, category: cleaned.isEmpty ? "other" : cleaned, count: count)
        }
    }

    mutating func add(_ sounds: [PhoneSyncVibeSound]) {
        for sound in sounds { add(label: sound.label, category: sound.category, count: sound.count) }
    }

    func top(_ limit: Int) -> [PhoneSyncVibeSound] {
        Array(counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.label < $1.label }.prefix(limit))
    }
}

// MARK: - Store

/// Builds the Vibes manifest and serves the covers it lists. It keeps what it parsed for as long
/// as the files stay the same, runs only when an iPhone asks, and never writes to disk.
final class PhoneSyncVibesStore: @unchecked Sendable {
    private struct Summary: Decodable {
        var id: String
        var title: String
        var createdAt: String
        var status: String
        var durationSeconds: Double
        var speakerCount: Int
        var wordCount: Int
        var isAmbient: Bool
        /// What sealing writes into the summary it leaves behind.
        var isEncrypted: Bool

        enum CodingKeys: String, CodingKey {
            case id, title, createdAt, status, durationSeconds, speakerCount, wordCount, isAmbient, isEncrypted
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
            createdAt = try c.decode(String.self, forKey: .createdAt)
            status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? ""
            durationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
            speakerCount = (try? c.decodeIfPresent(Int.self, forKey: .speakerCount)) ?? 0
            wordCount = (try? c.decodeIfPresent(Int.self, forKey: .wordCount)) ?? 0
            isAmbient = (try? c.decodeIfPresent(Bool.self, forKey: .isAmbient)) ?? false
            isEncrypted = (try? c.decodeIfPresent(Bool.self, forKey: .isEncrypted)) ?? false
        }
    }

    private struct Session {
        var directory: URL
        var summary: Summary
        var created: Date
        var day: String
        var locked: Bool
        var isAmbient: Bool
    }

    private struct Dictation {
        var date: Date
        var words: Int
        var seconds: Double?
        var mood: MeetingEmotion?
    }

    private struct Cover {
        var palette: PhoneSyncVibePalette?
        var caption: String?
    }

    /// One day, or several added together.
    private struct Tally {
        var dictations = VibeAnalytics.MoodDistribution()
        var yourMeetings = VibeAnalytics.MoodDistribution()
        var conversation = VibeAnalytics.MoodDistribution()
        var sounds = PhoneSyncSoundTally()
        var pace = VibeAnalytics.PaceAccumulator()
        var speakingSeconds = 0.0
        var listeningSeconds = 0.0
        var turns = 0
        var words = 0
        var yourTurns = 0
        var yourWords = 0
        var dictationCount = 0
        var meetings = 0
        var ambient = 0
        var locked = 0
        var activeDays = 0
        /// The Ambient session folders counted here, for the day's Ambient cover.
        var ambientSources: [URL] = []

        var isEmpty: Bool { dictationCount == 0 && meetings == 0 && ambient == 0 && locked == 0 }

        /// Your voice on one day: the daily chart on the Vibes page adds the two as they are.
        var yoursPlain: VibeAnalytics.MoodDistribution {
            var sum = yourMeetings
            sum.merge(dictations)
            return sum
        }

        mutating func add(_ other: Tally) {
            dictations.merge(other.dictations)
            yourMeetings.merge(other.yourMeetings)
            conversation.merge(other.conversation)
            sounds.add(other.sounds.top(Int.max))
            pace.merge(other.pace)
            speakingSeconds += other.speakingSeconds
            listeningSeconds += other.listeningSeconds
            turns += other.turns
            words += other.words
            yourTurns += other.yourTurns
            yourWords += other.yourWords
            dictationCount += other.dictationCount
            meetings += other.meetings
            ambient += other.ambient
            locked += other.locked
            activeDays += other.isEmpty ? 0 : 1
        }

        func archetype(for mood: VibeAnalytics.MoodDistribution) -> PhoneSyncVibeArchetype? {
            guard mood.total >= PhoneSyncVibesLimits.archetypeSamples else { return nil }
            var dna = VibeAnalytics.VoiceDNA()
            dna.wordsPerMinute = pace.wordsPerMinute
            dna.avgWordsPerTurn = yourTurns >= 3 ? Int((Double(yourWords) / Double(yourTurns)).rounded()) : nil
            let found = VibeAnalytics.archetype(for: mood, dna: dna)
            return PhoneSyncVibeArchetype(title: found.title, summary: found.tagline)
        }
    }

    private struct Built {
        var manifest: PhoneSyncVibesManifest
        var artwork: [String: PhoneSyncArtworkEntry]
    }

    /// How much one request reads. Serving a cover needs to know which covers there are, not
    /// what was said, so it reads no transcript and no notes.
    private enum Depth {
        case everything, coversOnly
    }

    /// What the store has read from disk since it was made. Tests only.
    struct Work: Equatable, Sendable {
        var transcriptsParsed = 0
        var imagesPrepared = 0
    }

    private final class Image {
        let data: Data
        let contentType: String

        init(data: Data, contentType: String) {
            self.data = data
            self.contentType = contentType
        }
    }

    /// One request at a time reads the disk, off the caller's thread. The rest wait and then
    /// find everything cached. Everything below is touched only on this queue.
    private let queue = DispatchQueue(label: "yap.phone-sync.vibes", qos: .utility)
    private var done = Work()
    private var summaries: [String: (stamp: PhoneSyncFileStamp, summary: Summary)] = [:]
    private var digests: [String: (stamp: PhoneSyncFileStamp, names: Set<String>, digest: PhoneSyncSessionDigest)] = [:]
    private var covers: [String: (stamp: PhoneSyncFileStamp, cover: Cover)] = [:]
    private var history: (url: URL, stamp: PhoneSyncFileStamp, dictations: [Dictation])?
    private var voices: (url: URL, stamp: PhoneSyncFileStamp, names: Set<String>)?
    private let images: NSCache<NSString, Image> = {
        let cache = NSCache<NSString, Image>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    func manifest(
        environment: PhoneSyncVibesEnvironment, macName: String, now: Date
    ) async -> PhoneSyncVibesManifest {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: build(environment, macName: macName, now: now, depth: .everything).manifest)
            }
        }
    }

    /// The cover `id` names, or why not. The list of covers is worked out afresh each time, so a
    /// cover the Ambient Vault has since locked, or a file that was swapped, is no longer served.
    func artwork(
        id: String, ifNoneMatch: String?, environment: PhoneSyncVibesEnvironment, now: Date
    ) async -> PhoneSyncHTTPResponse {
        guard PhoneSyncArtwork.isWellFormed(id) else { return .error(400, "Invalid artwork id") }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: serve(id: id, ifNoneMatch: ifNoneMatch, environment: environment, now: now))
            }
        }
    }

    var work: Work {
        queue.sync { done }
    }

    private func serve(
        id: String, ifNoneMatch: String?, environment: PhoneSyncVibesEnvironment, now: Date
    ) -> PhoneSyncHTTPResponse {
        let missing = PhoneSyncHTTPResponse.error(404, "Not found")
        guard let entry = build(environment, macName: "", now: now, depth: .coversOnly).artwork[id],
              !entry.ambientSources.contains(where: environment.isSessionEncrypted),
              PhoneSyncFileStamp.of(entry.url) == entry.stamp
        else { return missing }
        let quoted = "\"\(entry.etag)\""
        if PhoneSyncArtwork.matches(ifNoneMatch, etag: entry.etag) {
            return .notModified(etag: quoted, cacheControl: PhoneSyncArtwork.cacheControl)
        }
        if let ready = images.object(forKey: entry.etag as NSString) {
            return .binary(ready.data, contentType: ready.contentType, etag: quoted, cacheControl: PhoneSyncArtwork.cacheControl)
        }
        guard let raw = PhoneSyncFileStamp.read(entry.url, expecting: entry.stamp, limit: PhoneSyncArtwork.maxSourceBytes),
              let ready = PhoneSyncArtwork.prepare(raw)
        else { return missing }
        done.imagesPrepared += 1
        images.setObject(
            Image(data: ready.data, contentType: ready.contentType), forKey: entry.etag as NSString,
            cost: ready.data.count)
        return .binary(ready.data, contentType: ready.contentType, etag: quoted, cacheControl: PhoneSyncArtwork.cacheControl)
    }

    // MARK: Reading

    /// Every finished session under the meetings folder, newest first. A sealed Ambient moment,
    /// or any Ambient moment while the vault is on, is listed as locked and read no further.
    private func sessions(_ environment: PhoneSyncVibesEnvironment) -> [Session] {
        let root = environment.meetingsRoot
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var found: [Session] = []
        var seen = Set<String>()
        for name in names where !name.hasPrefix(".") {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            guard PhoneSyncFileStamp.isDirectory(directory) else { continue }
            let enveloped = environment.isSessionEncrypted(directory)
            let file = directory.appendingPathComponent("summary.json")
            guard let stamp = PhoneSyncFileStamp.of(file) else { continue }
            let summary: Summary
            if let cached = summaries[file.path], cached.stamp == stamp {
                summary = cached.summary
            } else {
                guard let data = PhoneSyncFileStamp.read(file, expecting: stamp, limit: 4 * 1024 * 1024),
                      let decoded = try? JSONDecoder().decode(Summary.self, from: data)
                else { continue }
                summaries[file.path] = (stamp, decoded)
                summary = decoded
            }
            seen.insert(file.path)
            guard summary.status == MeetingSessionStatus.completed.rawValue,
                  let created = PageLoading.parseISO8601Date(summary.createdAt)
            else { continue }
            // Sealed by its envelope, or by what its own summary says should the envelope go missing.
            let sealed = enveloped || summary.isEncrypted
            let isAmbient = sealed || summary.isAmbient
            found.append(Session(
                directory: directory, summary: summary, created: created,
                day: PhoneSyncVibes.dayKey(for: created, calendar: environment.calendar),
                locked: sealed || (isAmbient && environment.ambientVaultLocked), isAmbient: isAmbient))
        }
        summaries = summaries.filter { seen.contains($0.key) }
        return found.sorted { $0.created != $1.created ? $0.created > $1.created : $0.summary.id < $1.summary.id }
    }

    /// The lowercased names of the voice profiles marked as the user's own.
    private func selfNames(_ environment: PhoneSyncVibesEnvironment) -> Set<String> {
        struct Profile: Decodable {
            var name: String
            var isSelf: Bool?
        }
        let url = environment.meetingsRoot.appendingPathComponent("voiceprints.json")
        guard let stamp = PhoneSyncFileStamp.of(url) else {
            voices = nil
            return []
        }
        if let voices, voices.url == url, voices.stamp == stamp { return voices.names }
        let profiles = PhoneSyncFileStamp.read(url, expecting: stamp, limit: 64 * 1024 * 1024)
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        let names = Set(profiles.filter { $0.isSelf == true }
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        voices = (url, stamp, names)
        return names
    }

    /// What a session's transcript adds up to. `mayRead` false means only what is already known:
    /// `unread` then says the transcript is there and still has to be read.
    private func digest(
        for session: Session, selfNames: Set<String>, mayRead: Bool
    ) -> (digest: PhoneSyncSessionDigest?, unread: Bool) {
        guard !session.locked else { return (nil, false) }
        let file = session.directory.appendingPathComponent("transcript.json")
        guard let stamp = PhoneSyncFileStamp.of(file) else {
            digests.removeValue(forKey: file.path)
            return (nil, false)
        }
        if let cached = digests[file.path], cached.stamp == stamp, cached.names == selfNames {
            return (cached.digest, false)
        }
        guard mayRead else { return (nil, true) }
        done.transcriptsParsed += 1
        guard let data = PhoneSyncFileStamp.read(file, expecting: stamp, limit: 256 * 1024 * 1024),
              let made = PhoneSyncSessionDigest.make(transcript: data, selfNames: selfNames)
        else { return (nil, false) }
        digests[file.path] = (stamp, selfNames, made)
        return (made, false)
    }

    /// Your own recent dictations. Other people's takes are left out, as on the Vibes page.
    private func dictations(_ environment: PhoneSyncVibesEnvironment) -> [Dictation] {
        guard environment.includesDictations, let stamp = PhoneSyncFileStamp.of(environment.historyURL) else {
            history = nil
            return []
        }
        if let history, history.url == environment.historyURL, history.stamp == stamp { return history.dictations }
        let entries = History.entries(limit: PhoneSyncVibesLimits.historyScanLimit, from: environment.historyURL)
        let reduced = entries.compactMap { entry -> Dictation? in
            guard entry.isByMe, let date = entry.date else { return nil }
            let mood = entry.parsedEmotion.flatMap { value in
                value == .neutral && (entry.emotionScore ?? 1) < VibeAnalytics.minNeutralConfidence ? nil : value
            }
            return Dictation(
                date: date, words: VibeAnalytics.VoiceDNABuilder.wordCount(entry.text),
                seconds: entry.audioSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, mood: mood)
        }
        history = (environment.historyURL, stamp, reduced)
        return reduced
    }

    /// A cover's colours and caption, read from the files beside it. Nothing is written back.
    private func cover(at url: URL, stamp: PhoneSyncFileStamp) -> Cover {
        if let cached = covers[url.path], cached.stamp == stamp { return cached.cover }
        var palette: CoverColorPalette?
        let sidecar = CoverColorPalette.sidecarURL(for: url)
        if let saved = PhoneSyncFileStamp.of(sidecar), saved.modified + 0.01 >= stamp.modified,
           let data = PhoneSyncFileStamp.read(sidecar, limit: 64 * 1024)
        {
            palette = try? JSONDecoder().decode(CoverColorPalette.self, from: data)
        }
        if palette == nil, let data = PhoneSyncFileStamp.read(url, expecting: stamp, limit: PhoneSyncArtwork.maxSourceBytes) {
            palette = CoverColorPalette.extract(fromPNGData: data)
        }
        let meta = PhoneSyncFileStamp.read(CoverImageMetadata.sidecarURL(for: url), limit: 64 * 1024)
            .flatMap { try? JSONDecoder().decode(CoverImageMetadata.self, from: $0) }
        let caption = meta.map { PhoneSyncVibes.line($0.line, limit: PhoneSyncVibesLimits.highlightLength) }
        let cover = Cover(
            palette: palette.map(PhoneSyncVibePalette.init), caption: caption?.isEmpty == false ? caption : nil)
        covers[url.path] = (stamp, cover)
        return cover
    }

    /// The brief's summary and decisions, then the moments the user pinned.
    private func notes(in directory: URL) -> (summary: String?, highlights: [String]) {
        var summary: String?
        var highlights: [String] = []
        func keep(_ text: String) {
            let line = PhoneSyncVibes.line(text, limit: PhoneSyncVibesLimits.highlightLength)
            guard !line.isEmpty, !highlights.contains(line), highlights.count < PhoneSyncVibesLimits.highlights else { return }
            highlights.append(line)
        }
        let panels = MeetingAgentPanelStore.panelsURL(in: directory)
        if PhoneSyncFileStamp.of(panels) != nil,
           let brief = MeetingAgentPanelStore.loadSurface(in: directory)?.panels
               .first(where: { $0.id == MeetingBriefGenerator.panelId })
        {
            for block in brief.blocks {
                switch block {
                case .markdown(let text) where text.id == "summary":
                    let line = PhoneSyncVibes.line(text.text, limit: PhoneSyncVibesLimits.summaryLength)
                    if !line.isEmpty { summary = line }
                case .list(let list) where list.id == "decisions":
                    list.items.forEach { keep($0.text) }
                default:
                    break
                }
            }
        }
        if PhoneSyncFileStamp.of(directory.appendingPathComponent("moments.json")) != nil {
            for moment in MeetingStore.loadMoments(in: directory) where moment.displayNote != MeetingMoment.fallbackNote {
                keep(moment.displayNote)
            }
        }
        return (summary, highlights)
    }

    // MARK: Building

    private func build(
        _ environment: PhoneSyncVibesEnvironment, macName: String, now: Date, depth: Depth
    ) -> Built {
        let detailed = depth == .everything
        let calendar = environment.calendar
        let today = calendar.startOfDay(for: now)
        let dayCount = PhoneSyncVibesLimits.days
        // Index 0 is today.
        let dayDates = (0..<dayCount).compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        let dayKeys = dayDates.map { PhoneSyncVibes.dayKey(for: $0, calendar: calendar) }
        var indexOfDay: [String: Int] = [:]
        for (index, key) in dayKeys.enumerated() { indexOfDay[key] = index }
        var tallies = [Tally](repeating: Tally(), count: dayKeys.count)
        var artwork: [String: PhoneSyncArtworkEntry] = [:]

        // Read for a cover too: a day is listed, and its cover served, when anything happened on it.
        for dictation in dictations(environment) {
            guard let index = indexOfDay[PhoneSyncVibes.dayKey(for: dictation.date, calendar: calendar)] else { continue }
            tallies[index].dictationCount += 1
            tallies[index].words += dictation.words
            if dictation.words > 0 {
                tallies[index].yourTurns += 1
                tallies[index].yourWords += dictation.words
            }
            tallies[index].speakingSeconds += dictation.seconds ?? 0
            tallies[index].pace.add(words: dictation.words, seconds: dictation.seconds)
            if let mood = dictation.mood {
                // Calm is how people talk to a text cursor, so a calm take counts for a fifth.
                tallies[index].dictations.add(mood, weight: mood == .neutral ? VibeAnalytics.dictationCalmWeight : 1)
            }
        }

        let all = sessions(environment)
        var meetingCount = 0
        var momentCount = 0
        let listed = all.filter { session in
            if session.isAmbient {
                momentCount += 1
                return momentCount <= PhoneSyncVibesLimits.moments
            }
            meetingCount += 1
            return meetingCount <= PhoneSyncVibesLimits.meetings
        }
        var digestOf: [String: PhoneSyncSessionDigest] = [:]
        var partial = false
        if detailed {
            let names = selfNames(environment)
            var wanted = Set(listed.map(\.directory.path))
            for session in all where indexOfDay[session.day] != nil && wanted.count < PhoneSyncVibesLimits.sessionsDigested {
                wanted.insert(session.directory.path)
            }
            // Newest first, so the meetings on show are read before the days behind them. A first
            // request on a Mac with years of meetings stops at its budget and says it is partial.
            let deadline = Date().addingTimeInterval(max(0, environment.readBudget))
            // Every request reads at least one, so asking again always gets further.
            let before = done.transcriptsParsed
            for session in all where wanted.contains(session.directory.path) {
                let found = digest(
                    for: session, selfNames: names,
                    mayRead: done.transcriptsParsed == before || Date() < deadline)
                if found.unread {
                    partial = true
                } else if let digest = found.digest {
                    digestOf[session.directory.path] = digest
                }
            }
            let kept = Set(all.map { $0.directory.appendingPathComponent("transcript.json").path })
            digests = digests.filter { kept.contains($0.key) }
        }

        for session in all {
            guard let index = indexOfDay[session.day] else { continue }
            if session.locked {
                tallies[index].locked += 1
                continue
            }
            if session.isAmbient {
                tallies[index].ambient += 1
                tallies[index].ambientSources.append(session.directory)
            } else {
                tallies[index].meetings += 1
            }
            guard let digest = digestOf[session.directory.path] else {
                tallies[index].words += session.summary.wordCount
                continue
            }
            tallies[index].yourMeetings.merge(digest.yours)
            tallies[index].conversation.merge(digest.conversation)
            tallies[index].sounds.add(digest.sounds)
            tallies[index].pace.merge(digest.pace)
            tallies[index].speakingSeconds += digest.speakingSeconds
            tallies[index].listeningSeconds += digest.listeningSeconds
            tallies[index].turns += digest.turnCount
            tallies[index].words += digest.wordCount
            tallies[index].yourTurns += digest.yourTurns
            tallies[index].yourWords += digest.yourWords
        }

        var seenCovers = Set<String>()
        func register(
            kind: String, key: String, file: (url: URL, stamp: PhoneSyncFileStamp), ambientSources: [URL] = []
        ) -> (cover: Cover, id: String, etag: String) {
            let id = PhoneSyncArtwork.id(kind: kind, key: key)
            let etag = PhoneSyncArtwork.etag(id: id, stamp: file.stamp)
            artwork[id] = PhoneSyncArtworkEntry(
                id: id, url: file.url, stamp: file.stamp, etag: etag, ambientSources: ambientSources)
            seenCovers.insert(file.url.path)
            return (cover(at: file.url, stamp: file.stamp), id, etag)
        }

        // Meetings.
        let meetings = listed.map { session -> PhoneSyncVibeMeeting in
            var item = PhoneSyncVibeMeeting(
                id: session.summary.id, title: PhoneSyncVibes.lockedTitle, createdAt: session.summary.createdAt,
                date: session.day, durationSeconds: PhoneSyncVibes.rounded(max(0, session.summary.durationSeconds), places: 1),
                isAmbient: session.isAmbient, isLocked: session.locked, moods: [], moodTimeline: [], sounds: [],
                speakerCount: 0, turnCount: 0, wordCount: 0, speakingSeconds: 0, listeningSeconds: 0, highlights: [])
            // Locked: nothing more is said about it, and no cover is attached or registered to be served.
            guard !session.locked else { return item }
            let title = PhoneSyncVibes.line(session.summary.title, limit: 200)
            item.title = title.isEmpty ? (session.isAmbient ? "Ambient moment" : "Untitled meeting") : title
            item.speakerCount = session.summary.speakerCount
            item.wordCount = session.summary.wordCount
            if let digest = digestOf[session.directory.path] {
                item.moods = PhoneSyncVibes.moods(digest.conversation)
                if digest.conversation.total > 0 {
                    item.dominantMood = digest.conversation.dominantMood.rawValue
                    item.dominantMoodLabel = digest.conversation.dominantMood.label
                    item.chillScore = digest.conversation.chillScore
                }
                item.moodTimeline = digest.timeline
                item.sounds = Array(digest.sounds.prefix(PhoneSyncVibesLimits.soundsPerItem))
                item.speakerCount = max(item.speakerCount, digest.speakerCount)
                item.turnCount = digest.turnCount
                item.wordCount = digest.wordCount
                item.speakingSeconds = PhoneSyncVibes.rounded(digest.speakingSeconds, places: 1)
                item.listeningSeconds = PhoneSyncVibes.rounded(digest.listeningSeconds, places: 1)
            }
            if detailed {
                let found = notes(in: session.directory)
                item.summary = found.summary
                item.highlights = found.highlights
            }
            let shown = session.isAmbient ? environment.ambientArtwork : environment.meetingArtwork
            if shown, let file = PhoneSyncArtwork.file(
                named: LocalImageGenerator.meetingCoverURL(meetingDirectory: session.directory).lastPathComponent,
                in: session.directory, prefix: "cover-")
            {
                // Named after the folder, which is the one thing two sessions cannot share.
                let art = register(
                    kind: "meeting", key: session.directory.lastPathComponent, file: file,
                    ambientSources: session.isAmbient ? [session.directory] : [])
                item.caption = art.cover.caption
                item.palette = art.cover.palette
                item.artworkId = art.id
                item.artworkEtag = art.etag
            }
            return item
        }

        // Days.
        let titles = DateFormatter()
        titles.locale = Locale(identifier: "en_US_POSIX")
        titles.calendar = calendar
        titles.timeZone = calendar.timeZone
        titles.dateFormat = "EEEE, MMM d"
        // A cover folder that is a link to somewhere else is not one of this Mac's cover folders.
        func files(in directory: URL) -> Set<String> {
            guard PhoneSyncFileStamp.isDirectory(directory) else { return [] }
            return Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        }
        let homeFiles = files(in: environment.homeCovers)
        let ambientFiles = files(in: environment.ambientCovers)
        let tags = [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion]

        func saved<Value: Decodable>(_ url: URL, among files: Set<String>) -> Value? {
            guard files.contains(url.lastPathComponent) else { return nil }
            return PhoneSyncFileStamp.read(url, limit: 1024 * 1024).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
        }

        // A photo an iPhone sent from an Ambient moment is the Ambient Vault's. While the vault is
        // locked, or once that moment is sealed, it is no day's cover here: not listed, not served.
        func withheld(_ entry: HomeDayCoverVersion) -> Bool {
            PhoneSyncMediaDayCover.isWithheld(
                entry, ambientVaultLocked: environment.ambientVaultLocked, meetingsRoot: environment.meetingsRoot,
                isSessionEncrypted: environment.isSessionEncrypted)
        }

        var days: [PhoneSyncVibeDay] = []
        // A day with nothing else in it is still listed when a photo from an iPhone is its cover.
        for (index, key) in dayKeys.enumerated()
        where !tallies[index].isEmpty
            || PhoneSyncMediaDayCover.holdsPhoto(
                dayKey: key, in: environment.homeCovers, among: homeFiles, withheld: withheld)
        {
            let tally = tallies[index]
            let yours = tally.yoursPlain
            let felt = yours.total > 0 ? yours : tally.conversation
            var day = PhoneSyncVibeDay(
                date: key, title: titles.string(from: dayDates[index]),
                moods: PhoneSyncVibes.moods(yours), conversationMoods: PhoneSyncVibes.moods(tally.conversation),
                topSounds: tally.sounds.top(PhoneSyncVibesLimits.soundsPerItem),
                speakingMinutes: PhoneSyncVibes.minutes(tally.speakingSeconds),
                listeningMinutes: PhoneSyncVibes.minutes(tally.listeningSeconds), turnCount: tally.turns,
                dictationCount: tally.dictationCount, meetingCount: tally.meetings, ambientCount: tally.ambient,
                lockedCount: tally.locked, wordCount: tally.words, archetype: tally.archetype(for: yours))
            if felt.total > 0 {
                day.dominantMood = felt.dominantMood.rawValue
                day.dominantMoodLabel = felt.dominantMood.label
                day.chillScore = felt.chillScore
            }

            // The Home cover is drawn from how much was dictated, the Ambient one from what was
            // overheard. The Ambient cover is withheld on any day the vault has a hand in.
            var art: (cover: Cover, id: String, etag: String)?
            var caption: String?
            for tag in tags where art == nil {
                let url = HomeDayCoverEvolution.manifestURL(dayKey: key, versionTag: tag, directory: environment.homeCovers)
                guard let home: HomeDayCoverManifest = saved(url, among: homeFiles),
                      PhoneSyncMediaDayCover.isTrustworthy(home, dayKey: key), let entry = home.currentEntry,
                      !withheld(entry),
                      let file = PhoneSyncArtwork.file(named: entry.fileName, in: environment.homeCovers, prefix: "home-")
                else { continue }
                // Registered with its Ambient session, so sealing that session later withdraws it.
                let session = entry.fromAmbient == true
                    ? entry.ambientSessionId.flatMap(PhoneSyncMedia.sessionComponent) : nil
                art = register(
                    kind: "day", key: key, file: file,
                    ambientSources: session.map { [environment.meetingsRoot.appendingPathComponent($0, isDirectory: true)] } ?? [])
                caption = entry.captionLine
                day.artworkSource = entry.fromAmbient == true ? "ambient" : "home"
            }
            let ambientShown = environment.ambientArtwork && !environment.ambientVaultLocked && tally.locked == 0
                && !tally.ambientSources.isEmpty
            for tag in tags where art == nil && ambientShown {
                let url = AmbientDayCoverEvolution.manifestURL(
                    dayKey: key, versionTag: tag, directory: environment.ambientCovers)
                guard let ambient: AmbientDayCoverManifest = saved(url, among: ambientFiles),
                      let entry = ambient.currentEntry,
                      let file = PhoneSyncArtwork.file(named: entry.fileName, in: environment.ambientCovers, prefix: "day-")
                else { continue }
                art = register(kind: "day", key: key, file: file, ambientSources: tally.ambientSources)
                caption = entry.line
                day.artworkSource = "ambient"
            }
            if let art {
                let line = PhoneSyncVibes.line(caption ?? "", limit: PhoneSyncVibesLimits.highlightLength)
                day.caption = line.isEmpty ? art.cover.caption : line
                day.palette = art.cover.palette
                day.artworkId = art.id
                day.artworkEtag = art.etag
            }
            days.append(day)
        }

        // Trends.
        func window(_ range: Range<Int>, previous: Range<Int>? = nil) -> PhoneSyncVibeWindow {
            func total(_ range: Range<Int>) -> Tally {
                var sum = Tally()
                for index in range where index < tallies.count { sum.add(tallies[index]) }
                return sum
            }
            let sum = total(range)
            let yours = PhoneSyncVibes.blend(meetings: sum.yourMeetings, dictations: sum.dictations)
            var item = PhoneSyncVibeWindow(
                days: range.count, activeDays: sum.activeDays, moods: PhoneSyncVibes.moods(yours),
                topSounds: sum.sounds.top(PhoneSyncVibesLimits.soundsPerWindow),
                speakingMinutes: PhoneSyncVibes.minutes(sum.speakingSeconds),
                listeningMinutes: PhoneSyncVibes.minutes(sum.listeningSeconds), turnCount: sum.turns,
                dictationCount: sum.dictationCount, meetingCount: sum.meetings, ambientCount: sum.ambient,
                wordCount: sum.words, archetype: sum.archetype(for: yours))
            guard yours.total > 0 else { return item }
            item.chillScore = yours.chillScore
            item.dominantMood = yours.dominantMood.rawValue
            item.dominantMoodLabel = yours.dominantMood.label
            if let previous {
                let before = total(previous)
                let earlier = PhoneSyncVibes.blend(meetings: before.yourMeetings, dictations: before.dictations)
                if earlier.total > 0 { item.chillChange = yours.chillScore - earlier.chillScore }
            }
            return item
        }
        let daily = dayKeys.indices.reversed().map { index -> PhoneSyncVibeDailyPoint in
            let yours = tallies[index].yoursPlain
            return PhoneSyncVibeDailyPoint(
                date: dayKeys[index], chillScore: yours.total > 0 ? yours.chillScore : nil,
                dominantMood: yours.total > 0 ? yours.dominantMood.rawValue : nil, sampleCount: yours.total,
                speakingMinutes: PhoneSyncVibes.minutes(tallies[index].speakingSeconds))
        }
        let trends = PhoneSyncVibeTrends(
            last7Days: window(0..<min(7, dayKeys.count), previous: 7..<min(14, dayKeys.count)),
            last30Days: window(0..<dayKeys.count), daily: daily)

        // Persona.
        var persona: PhoneSyncVibePersona?
        if PhoneSyncFileStamp.of(environment.personaURL) != nil,
           let cached = VibePersonaGenerator.loadCached(from: environment.personaURL)
        {
            persona = PhoneSyncVibePersona(
                title: PhoneSyncVibes.line(cached.title, limit: 120),
                summary: PhoneSyncVibes.line(cached.tagline, limit: PhoneSyncVibesLimits.summaryLength),
                generatedAt: cached.generatedAt)
        }
        struct VibeCover: Decodable {
            var archetypeTitle: String
            var fileName: String
            var line: String?
        }
        let vibeFiles = files(in: environment.vibeCovers)
        for tag in tags where environment.vibeArtwork {
            let url = environment.vibeCovers.appendingPathComponent("vibe-self-\(tag)-manifest.json")
            guard let vibe: VibeCover = saved(url, among: vibeFiles),
                  let file = PhoneSyncArtwork.file(named: vibe.fileName, in: environment.vibeCovers, prefix: "vibe-self-")
            else { continue }
            let art = register(kind: "vibe", key: "self", file: file)
            var found = persona ?? PhoneSyncVibePersona(
                title: PhoneSyncVibes.line(vibe.archetypeTitle, limit: 120), summary: "")
            let line = PhoneSyncVibes.line(vibe.line ?? "", limit: PhoneSyncVibesLimits.highlightLength)
            found.caption = line.isEmpty ? art.cover.caption : line
            found.palette = art.cover.palette
            found.artworkId = art.id
            found.artworkEtag = art.etag
            persona = found
            break
        }

        if detailed { covers = covers.filter { seenCovers.contains($0.key) } }
        let manifest = PhoneSyncVibesManifest(
            generatedAt: PhoneSyncDictations.timestamp(now), macName: macName,
            timeZone: calendar.timeZone.identifier, ambientLocked: environment.ambientVaultLocked,
            isPartial: partial, persona: persona, days: days, meetings: meetings, trends: trends)
        return Built(manifest: manifest, artwork: artwork)
    }
}
