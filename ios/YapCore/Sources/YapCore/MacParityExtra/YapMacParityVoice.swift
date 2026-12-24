import Foundation

// Studio Voice Isolation and the mood ribbon: the two that send a recording to a Mac.

// MARK: - Audio

/// A recording fit to send: WAV or AAC in an MPEG-4 file, at most 25 MB.
public struct YapParityAudio: Equatable, Sendable {
    public static let maxBytes = 25 * 1024 * 1024

    public enum Format: String, Codable, CaseIterable, Sendable {
        case wav, m4a
    }

    public let data: Data
    public let format: Format

    /// Nil for bytes that are not a whole recording in `format`, or too many of them. The same
    /// check for what is sent to a Mac and for what comes back from one.
    public init?(data: Data, format: Format) {
        guard data.count <= Self.maxBytes, YapParityContainer.isValid(data, format) else { return nil }
        self.data = data
        self.format = format
    }

    /// The recording in `file`. Throws `tooLarge` past `maxBytes`, weighed before any of it is
    /// read, and `invalid` for a file that is missing or is not a whole recording in `format`.
    public static func contents(of file: URL, format: Format) throws -> YapParityAudio {
        // A URL remembers a size it was asked for: this one is asked afresh.
        var file = file
        file.removeAllCachedResourceValues()
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw YapMacParityExtraFailure.invalid
        }
        guard size <= maxBytes else { throw YapMacParityExtraFailure.tooLarge }
        guard let data = try? Data(contentsOf: file), let audio = YapParityAudio(data: data, format: format) else {
            throw YapMacParityExtraFailure.invalid
        }
        return audio
    }
}

/// Whether bytes are a whole audio file, from its structure and not from its first bytes alone.
/// Nothing is decoded, and no size out of the file is trusted before it is known to fit. The Mac
/// has the same check (`PhoneSyncParityContainer`), rule for rule.
enum YapParityContainer {
    static let channels = 1...8
    static let sampleRates = 8_000...192_000
    /// MPEG-4 brands a recording may carry, as its own or as one it is compatible with.
    static let brands: Set<String> = [
        "M4A ", "M4B ", "mp41", "mp42", "isom", "iso2", "iso3", "iso4", "iso5", "iso6",
    ]

    static func isValid(_ data: Data, _ format: YapParityAudio.Format) -> Bool {
        data.withUnsafeBytes { bytes in
            switch format {
            case .wav: return isWAV(bytes)
            case .m4a: return isMPEG4(bytes)
            }
        }
    }

    private static func name(_ bytes: UnsafeRawBufferPointer, _ at: Int) -> String {
        String(decoding: bytes[at..<(at + 4)], as: UTF8.self)
    }

    private static func little(_ bytes: UnsafeRawBufferPointer, _ at: Int, _ count: Int) -> Int {
        (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) }
    }

    private static func big(_ bytes: UnsafeRawBufferPointer, _ at: Int) -> Int {
        (0..<4).reduce(0) { $0 << 8 | Int(bytes[at + $1]) }
    }

    // MARK: WAV

    private struct WAVFormat {
        var isFloat: Bool
        var blockAlign: Int
    }

    /// What every extensible format ends with, after the two bytes that name it.
    private static let extensibleTail: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
    ]

    /// PCM or 32-bit float that adds up, or nil. `body` is where the chunk's bytes start.
    private static func wavFormat(_ bytes: UnsafeRawBufferPointer, body: Int, size: Int) -> WAVFormat? {
        guard size >= 16 else { return nil }
        var tag = little(bytes, body, 2)
        if tag == 0xFFFE {
            guard size >= 40, bytes[(body + 26)..<(body + 40)].elementsEqual(extensibleTail) else { return nil }
            tag = little(bytes, body + 24, 2)
        }
        let channelCount = little(bytes, body + 2, 2), rate = little(bytes, body + 4, 4)
        let blockAlign = little(bytes, body + 12, 2), bits = little(bytes, body + 14, 2)
        guard channels.contains(channelCount), sampleRates.contains(rate),
              tag == 1 && [8, 16, 24, 32].contains(bits) || tag == 3 && bits == 32,
              blockAlign == channelCount * bits / 8
        else { return nil }
        return WAVFormat(isFloat: tag == 3, blockAlign: blockAlign)
    }

    private static func isWAV(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 44, name(bytes, 0) == "RIFF", name(bytes, 8) == "WAVE" else { return false }
        let end = little(bytes, 4, 4) + 8
        guard end >= 44, end <= bytes.count else { return false }
        var format: WAVFormat?
        var at = 12
        while at + 8 <= end {
            let size = little(bytes, at + 4, 4), body = at + 8
            guard size <= end - body else { return false }
            switch name(bytes, at) {
            case "fmt ":
                guard format == nil, let found = wavFormat(bytes, body: body, size: size) else { return false }
                format = found
            case "data":
                // Whole frames only: half of one would shift every channel after it.
                guard let format, format.blockAlign > 0, size >= format.blockAlign, size % format.blockAlign == 0 else {
                    return false
                }
                return !format.isFloat || isFinite(bytes, body: body, size: size)
            default: break
            }
            // Chunks start at even bytes.
            at = body + size + size % 2
        }
        return false
    }

    /// No NaN and no infinity: both are the numbers with every bit of the exponent set.
    private static func isFinite(_ bytes: UnsafeRawBufferPointer, body: Int, size: Int) -> Bool {
        for at in stride(from: body, to: body + size - size % 4, by: 4) {
            let bits = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            if bits & 0x7F80_0000 == 0x7F80_0000 { return false }
        }
        return true
    }

    // MARK: MPEG-4

    /// Boxes from the first byte to the last, `ftyp` first, and among them a `moov` and an `mdat`
    /// with something in them.
    private static func isMPEG4(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var found = Set<String>()
        var at = 0
        while at < bytes.count {
            guard bytes.count - at >= 8 else { return false }
            var size = big(bytes, at), header = 8
            if size == 1 {
                // A 64-bit size follows. Nothing this small needs the upper half of it.
                guard bytes.count - at >= 16, big(bytes, at + 8) == 0 else { return false }
                size = big(bytes, at + 12)
                header = 16
            }
            guard size >= header, size <= bytes.count - at else { return false }
            let kind = name(bytes, at + 4)
            if at == 0 {
                guard kind == "ftyp", hasKnownBrand(bytes, body: header, end: size) else { return false }
            }
            if size > header { found.insert(kind) }
            at += size
        }
        return found.isSuperset(of: ["ftyp", "moov", "mdat"])
    }

    /// A brand, its version, and the brands it is compatible with: four bytes each.
    private static func hasKnownBrand(_ bytes: UnsafeRawBufferPointer, body: Int, end: Int) -> Bool {
        guard end - body >= 8, (end - body) % 4 == 0 else { return false }
        return stride(from: body, to: end, by: 4).contains { $0 != body + 4 && brands.contains(name(bytes, $0)) }
    }
}

// MARK: - Isolation

/// Whether a recording is worth sending to a Mac to have its voices isolated.
public enum YapVoiceIsolationPolicy {
    /// Below this a recording is clean enough as it is.
    public static let minimumNoiseScore = 0.35

    public enum Decision: Equatable, Sendable {
        case offload
        case local(Reason)
    }

    public enum Reason: String, Equatable, Sendable {
        case privacyLocked, noMac, noNetwork, tooLarge, cleanEnough
    }

    /// - Parameters:
    ///   - transport: how the Mac is reached. Nil when it is on neither Wi-Fi nor Tailscale.
    ///   - noiseScore: 0 for a silent room, 1 for a voice nobody can make out.
    public static func decide(
        byteCount: Int, noiseScore: Double, transport: YapComputeTransport?, hasMac: Bool, privacyLocked: Bool
    ) -> Decision {
        if privacyLocked { return .local(.privacyLocked) }
        guard hasMac else { return .local(.noMac) }
        guard transport != nil else { return .local(.noNetwork) }
        guard byteCount <= YapParityAudio.maxBytes else { return .local(.tooLarge) }
        guard noiseScore.isFinite, noiseScore >= minimumNoiseScore else { return .local(.cleanEnough) }
        return .offload
    }
}

public struct YapTranscriptChange: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case equal, insert, delete }
    public var op: Kind
    public var text: String

    public init(op: Kind, text: String) {
        self.op = op
        self.text = text
    }
}

public struct YapIsolatedVoice: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case mac(name: String)
        case thisPhone
    }

    public var audio: Data
    public var format: YapParityAudio.Format
    /// Nil when nothing transcribed it again.
    public var cleanedTranscript: String?
    public var diff: [YapTranscriptChange]
    /// In decibels. Nil when it was not measured.
    public var snrImprovementDb: Double?
    public var source: Source

    public init(
        audio: Data, format: YapParityAudio.Format, cleanedTranscript: String? = nil, diff: [YapTranscriptChange] = [],
        snrImprovementDb: Double? = nil, source: Source
    ) {
        self.audio = audio
        self.format = format
        self.cleanedTranscript = cleanedTranscript
        self.diff = diff
        self.snrImprovementDb = snrImprovementDb
        self.source = source
    }
}

struct YapIsolateVoiceRequest: Encodable {
    var requestId: String
    var format: String
    var audioBase64: String
    var transcript: String?
}

struct YapIsolateVoiceResponse: Decodable {
    var format: YapParityAudio.Format
    var audioBase64: String
    var cleanedTranscript: String
    var diff: [YapTranscriptChange]
    var snrImprovementDb: Double
}

public extension YapMacParityClient {
    /// Has `mac` isolate the voices of a recording and, when there is a `transcript` to compare
    /// with, transcribe it again.
    ///
    /// A recording here is within the bytes a Mac takes, so with no transcript a Mac that calls
    /// it too large means how long it runs: one from before `too_long` says so for that too.
    func isolateVoice(
        _ audio: YapParityAudio, transcript: String?, on mac: YapPairedMac
    ) async throws -> YapIsolatedVoice {
        let answer: YapIsolateVoiceResponse
        do {
            answer = try await post(
                .isolateVoice,
                YapIsolateVoiceRequest(
                    requestId: UUID().uuidString, format: audio.format.rawValue,
                    audioBase64: audio.data.base64EncodedString(), transcript: transcript),
                to: mac)
        } catch YapMacParityExtraFailure.tooLarge where transcript == nil {
            throw YapMacParityExtraFailure.tooLong
        }
        guard let data = Data(base64Encoded: answer.audioBase64),
              let clean = YapParityAudio(data: data, format: answer.format)
        else { throw YapMacParityExtraFailure.badResponse }
        return YapIsolatedVoice(
            audio: clean.data, format: clean.format, cleanedTranscript: transcript == nil ? nil : answer.cleanedTranscript,
            diff: answer.diff, snrImprovementDb: answer.snrImprovementDb, source: .mac(name: mac.macName))
    }

    /// The same, or this iPhone's own way whenever the Mac is not to be asked or did not manage.
    /// Nobody is shown an error for that. Throws only what `local` throws, or `CancellationError`.
    func isolateVoiceOrFallBack(
        _ audio: Data, format: YapParityAudio.Format, noiseScore: Double, transcript: String?, mac: YapPairedMac?,
        transport: YapComputeTransport?, local: @Sendable (Data, YapParityAudio.Format) async throws -> YapIsolatedVoice
    ) async throws -> YapIsolatedVoice {
        let decision = YapVoiceIsolationPolicy.decide(
            byteCount: audio.count, noiseScore: noiseScore, transport: transport, hasMac: mac != nil,
            privacyLocked: privacyLocked)
        if decision == .offload, let mac, let checked = YapParityAudio(data: audio, format: format) {
            do {
                return try await isolateVoice(checked, transcript: transcript, on: mac)
            } catch {
                if error is CancellationError { throw error }
            }
            try Task.checkCancellation()
        }
        return try await local(audio, format)
    }
}

// MARK: - Mood ribbon

public enum YapMoodTone: String, Codable, CaseIterable, Sendable {
    case happy, surprised, angry, sad, neutral

    /// A tone from a newer Mac reads as neutral.
    public init(from decoder: Decoder) throws {
        self = YapMoodTone(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .neutral
    }
}

/// The mood at one moment of a meeting. `valence` and `energy` are 0...1, 0.5 being neither way.
public struct YapMoodRibbonPoint: Codable, Equatable, Sendable {
    public var offsetSeconds: Double
    public var valence: Double
    public var energy: Double
    public var dominantTone: YapMoodTone

    public init(offsetSeconds: Double, valence: Double, energy: Double, dominantTone: YapMoodTone) {
        self.offsetSeconds = offsetSeconds
        self.valence = valence
        self.energy = energy
        self.dominantTone = dominantTone
    }
}

public enum YapMoodRibbonCurve {
    public static let maxPoints = 600

    /// Points fit to draw, whatever a Mac sent: real numbers held to 0...1, in order, one to a
    /// moment.
    public static func normalized(_ points: [YapMoodRibbonPoint]) -> [YapMoodRibbonPoint] {
        var curve: [YapMoodRibbonPoint] = []
        let usable = points.filter {
            $0.offsetSeconds.isFinite && $0.offsetSeconds >= 0 && $0.valence.isFinite && $0.energy.isFinite
        }
        for point in usable.sorted(by: { $0.offsetSeconds < $1.offsetSeconds })
        where curve.last?.offsetSeconds != point.offsetSeconds {
            var point = point
            point.valence = min(1, max(0, point.valence))
            point.energy = min(1, max(0, point.energy))
            curve.append(point)
        }
        guard curve.count > maxPoints else { return curve }
        return (0..<maxPoints).map { curve[$0 * (curve.count - 1) / (maxPoints - 1)] }
    }
}

/// The ribbons worked out so far, by meeting. In memory only, and the oldest go first.
public final class YapMoodRibbonCache: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var curves: [String: [YapMoodRibbonPoint]] = [:]
    private var order: [String] = []

    public init(limit: Int = 64) {
        self.limit = max(1, limit)
    }

    public subscript(meetingID: String) -> [YapMoodRibbonPoint]? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return curves[meetingID]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            order.removeAll { $0 == meetingID }
            curves[meetingID] = newValue
            guard newValue != nil else { return }
            order.append(meetingID)
            if order.count > limit { curves[order.removeFirst()] = nil }
        }
    }

    /// For when a meeting is deleted, or Privacy Lock goes on.
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        curves.removeAll()
        order.removeAll()
    }
}

/// When somebody spoke, in seconds into the meeting. What they said is not sent for a mood.
public struct YapMoodTurn: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

struct YapMoodRibbonRequest: Encodable {
    var requestId: String
    var meetingId: String
    var format: String
    var audioBase64: String
    var turns: [YapMoodTurn]
}

struct YapMoodRibbonResponse: Decodable {
    var meetingId: String
    var points: YapParityLossyList<YapMoodRibbonPoint>
}

public extension YapMacParityClient {
    static let maxMoodTurns = 2_000

    /// The mood of a meeting from start to end, from `cache` when it was worked out before.
    func moodRibbon(
        meetingID: String, audio: YapParityAudio, turns: [YapMoodTurn], on mac: YapPairedMac, cache: YapMoodRibbonCache
    ) async throws -> [YapMoodRibbonPoint] {
        guard !privacyLocked else {
            cache.removeAll()
            throw YapMacParityExtraFailure.privacyLocked
        }
        // The Mac refuses the whole request for one turn that is not one, and so does this. Leaving
        // it out would give a ribbon with a hole in it that nobody was told of.
        guard YapParityText.id(meetingID) != nil, !turns.isEmpty,
              turns.allSatisfy({
                  $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
                      && $0.end <= YapMeetingIntelRequest.maxSeconds
              })
        else { throw YapMacParityExtraFailure.invalid }
        guard turns.count <= Self.maxMoodTurns else { throw YapMacParityExtraFailure.tooLarge }
        // Only now: a request that is not one is refused, whether or not its ribbon is known.
        if let known = cache[meetingID] { return known }
        let answer: YapMoodRibbonResponse = try await post(
            .moodRibbon,
            YapMoodRibbonRequest(
                requestId: UUID().uuidString, meetingId: meetingID, format: audio.format.rawValue,
                audioBase64: audio.data.base64EncodedString(), turns: turns),
            to: mac)
        guard answer.meetingId == meetingID else { throw YapMacParityExtraFailure.badResponse }
        let curve = YapMoodRibbonCurve.normalized(answer.points.elements)
        cache[meetingID] = curve
        return curve
    }
}
