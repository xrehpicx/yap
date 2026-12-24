import Foundation

// Studio Voice Isolation and the mood ribbon: the two endpoints that take a recording.

// MARK: - Audio

/// A recording an iPhone sent, checked to be what it says it is. It lives in memory.
struct PhoneSyncParityAudio: Equatable, Sendable {
    static let maxBytes = 25 * 1024 * 1024
    static let maxBase64Length = (maxBytes + 2) / 3 * 4

    enum Format: String, CaseIterable, Sendable {
        case wav
        /// AAC in an MPEG-4 file.
        case m4a
    }

    var data: Data
    var format: Format

    /// Throws `invalid` for a format this Mac does not read or bytes that are not a whole recording
    /// in it, and `tooLarge` past 25 MB, measured before anything is decoded.
    init(format name: String, base64: String) throws {
        guard let format = Format(rawValue: name.lowercased()) else { throw PhoneSyncParityFailure.invalid }
        guard base64.utf8.count <= Self.maxBase64Length else { throw PhoneSyncParityFailure.tooLarge }
        guard let data = Data(base64Encoded: base64) else { throw PhoneSyncParityFailure.invalid }
        guard data.count <= Self.maxBytes else { throw PhoneSyncParityFailure.tooLarge }
        guard PhoneSyncParityContainer.isValid(data, format) else { throw PhoneSyncParityFailure.invalid }
        self.data = data
        self.format = format
    }
}

/// Whether bytes are a whole audio file, from its structure and not from its first bytes alone.
/// Nothing is decoded, and no size out of the file is trusted before it is known to fit. For what
/// an iPhone sends and for what goes back to it. The iPhone has the same check
/// (`YapParityContainer` in YapCore), word for word, and a test holds the two together.
enum PhoneSyncParityContainer {
    static let channels = 1...8
    static let sampleRates = 8_000...192_000
    /// MPEG-4 brands a recording may carry, as its own or as one it is compatible with.
    static let brands: Set<String> = [
        "M4A ", "M4B ", "mp41", "mp42", "isom", "iso2", "iso3", "iso4", "iso5", "iso6",
    ]

    static func isValid(_ data: Data, _ format: PhoneSyncParityAudio.Format) -> Bool {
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

/// `POST /v1/compute/isolate-voice` body.
struct PhoneSyncIsolateVoiceRequest: Decodable, Sendable {
    var requestId: String?
    /// `wav` or `m4a`.
    var format: String
    var audioBase64: String
    /// What the iPhone made of the recording, for the diff. Without it the cleaned recording is
    /// not transcribed: there is nothing to compare, and no recognizer is needed.
    var transcript: String?
}

/// What the isolator made of a recording.
struct PhoneSyncIsolatedVoice: Equatable, Sendable {
    /// The voices alone, as a file.
    var audio: Data
    var format: PhoneSyncParityAudio.Format
    /// The same as 16 kHz mono samples, for the recognizer.
    var samples: [Float]
    var audioSeconds: Double
    var snrBeforeDb: Double
    var snrAfterDb: Double
}

/// One run of words the two transcripts share, or that only one of them has.
struct PhoneSyncTranscriptChange: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case equal, insert, delete }
    var op: Kind
    var text: String
}

struct PhoneSyncIsolateVoiceResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var format: String
    var audioBase64: String
    /// Empty when the iPhone sent no transcript.
    var cleanedTranscript: String
    /// From the iPhone's transcript to the cleaned one. Empty when it sent none.
    var diff: [PhoneSyncTranscriptChange]
    var audioSeconds: Double
    var snrBeforeDb: Double
    var snrAfterDb: Double
    var snrImprovementDb: Double
    var elapsedMs: Int
}

enum PhoneSyncVoiceIsolation {
    static let maxTranscriptCharacters = 100_000
    /// The most words on either side that are compared one by one. A longer stretch that
    /// differs is replaced whole: comparing two long texts with nothing in common takes minutes.
    static let maxComparedWords = 2_000

    /// How a transcript changed, word by word.
    static func diff(from old: String, to new: String) -> [PhoneSyncTranscriptChange] {
        let a = old.split(whereSeparator: \.isWhitespace), b = new.split(whereSeparator: \.isWhitespace)
        var start = 0
        while start < min(a.count, b.count), a[start] == b[start] { start += 1 }
        var tail = 0
        while tail < min(a.count, b.count) - start, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let left = Array(a[start..<(a.count - tail)]), right = Array(b[start..<(b.count - tail)])

        var changes: [PhoneSyncTranscriptChange] = []
        func add<Words: Sequence>(_ op: PhoneSyncTranscriptChange.Kind, _ words: Words) where Words.Element == Substring {
            let text = words.joined(separator: " ")
            guard !text.isEmpty else { return }
            if changes.last?.op == op {
                changes[changes.count - 1].text += " " + text
            } else {
                changes.append(PhoneSyncTranscriptChange(op: op, text: text))
            }
        }

        add(.equal, a[..<start])
        if left.count > maxComparedWords || right.count > maxComparedWords {
            add(.delete, left)
            add(.insert, right)
        } else {
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in right.difference(from: left) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            var i = 0, j = 0
            while i < left.count || j < right.count {
                if i < left.count, removed.contains(i) {
                    add(.delete, [left[i]])
                    i += 1
                } else if j < right.count, inserted.contains(j) {
                    add(.insert, [right[j]])
                    j += 1
                } else {
                    add(.equal, [right[j]])
                    i += 1
                    j += 1
                }
            }
        }
        add(.equal, a[(a.count - tail)...])
        return changes
    }

    /// Speech over background in decibels, from the audio alone: the loud tenth of its 30 ms
    /// frames against the quiet tenth. Held to 0...60, so digital silence is not infinity.
    static func estimatedSNR(_ samples: [Float], sampleRate: Double = 16_000) -> Double {
        let frame = max(1, Int(sampleRate * 0.03))
        var levels: [Double] = []
        var index = 0
        while index + frame <= samples.count {
            var sum = 0.0
            for i in index..<(index + frame) where samples[i].isFinite { sum += Double(samples[i]) * Double(samples[i]) }
            levels.append(sum / Double(frame))
            index += frame
        }
        guard levels.count >= 10 else { return 0 }
        levels.sort()
        let noise = max(levels[levels.count / 10], 1e-12), speech = max(levels[levels.count * 9 / 10], 1e-12)
        return decibels(10 * log10(speech / noise))
    }

    static func decibels(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (min(60, max(0, value)) * 10).rounded() / 10
    }
}

extension PhoneSyncParityHandler {
    func isolateVoice(_ request: PhoneSyncIsolateVoiceRequest) async throws -> PhoneSyncIsolateVoiceResponse {
        let started = Date()
        guard (request.transcript?.count ?? 0) <= PhoneSyncVoiceIsolation.maxTranscriptCharacters else {
            throw PhoneSyncParityFailure.tooLarge
        }
        let audio = try PhoneSyncParityAudio(format: request.format, base64: request.audioBase64)
        let host = host
        let (voice, words) = try await inComputeSlot(.transcribe) {
            let voice = try await host.isolateVoice(audio)
            try Task.checkCancellation()
            return (voice, request.transcript == nil ? "" : try await host.transcribe(voice.samples))
        }
        guard !voice.audio.isEmpty, voice.audio.count <= PhoneSyncParityAudio.maxBytes,
              PhoneSyncParityContainer.isValid(voice.audio, voice.format)
        else { throw PhoneSyncParityFailure.unavailable }
        let before = PhoneSyncVoiceIsolation.decibels(voice.snrBeforeDb)
        let after = PhoneSyncVoiceIsolation.decibels(voice.snrAfterDb)
        let cleaned = String(words.prefix(PhoneSyncVoiceIsolation.maxTranscriptCharacters))
        return PhoneSyncIsolateVoiceResponse(
            requestId: PhoneSyncParityText.id(request.requestId), format: voice.format.rawValue,
            audioBase64: voice.audio.base64EncodedString(), cleanedTranscript: cleaned,
            diff: request.transcript.map { PhoneSyncVoiceIsolation.diff(from: $0, to: cleaned) } ?? [],
            audioSeconds: voice.audioSeconds.isFinite ? max(0, voice.audioSeconds) : 0, snrBeforeDb: before,
            snrAfterDb: after, snrImprovementDb: ((after - before) * 10).rounded() / 10,
            elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started))
    }
}

// MARK: - Mood ribbon

/// `POST /v1/compute/mood-ribbon` body.
struct PhoneSyncMoodRibbonRequest: Decodable, Sendable {
    struct Turn: Decodable, Equatable, Sendable {
        var start: Double
        var end: Double
    }

    var requestId: String?
    var meetingId: String
    var format: String
    var audioBase64: String
    /// When somebody spoke. What they said is not asked for: a mood is read from the voice.
    var turns: [Turn]
}

struct PhoneSyncMoodJob: Equatable, Sendable {
    var audio: PhoneSyncParityAudio
    var turns: [PhoneSyncMoodRibbonRequest.Turn]
}

/// The mood at one moment. `valence` and `energy` are 0...1, 0.5 being neither way.
struct PhoneSyncMoodRibbonPoint: Codable, Equatable, Sendable {
    var offsetSeconds: Double
    var valence: Double
    var energy: Double
    var dominantTone: MeetingEmotion
}

struct PhoneSyncMoodRibbonResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var meetingId: String
    var points: [PhoneSyncMoodRibbonPoint]
    var elapsedMs: Int
}

enum PhoneSyncMoodRibbon {
    static let maxTurns = 2_000
    static let maxPoints = 600
    static let maxSeconds: Double = 24 * 60 * 60

    /// A curve fit to draw: numbers that are numbers, within 0...1, in order, one to a moment, and
    /// no more of them than a phone is wide.
    static func normalized(_ points: [PhoneSyncMoodRibbonPoint]) -> [PhoneSyncMoodRibbonPoint] {
        var curve: [PhoneSyncMoodRibbonPoint] = []
        let usable = points.filter {
            $0.offsetSeconds.isFinite && (0...maxSeconds).contains($0.offsetSeconds) && $0.valence.isFinite
                && $0.energy.isFinite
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

    /// Where a mood sits, leaning further from the middle the surer the model is of it.
    static func point(
        at offset: Double, tone: MeetingEmotion, confidence: Double, loudness: Double
    ) -> PhoneSyncMoodRibbonPoint {
        let target: (valence: Double, energy: Double)
        switch tone {
        case .happy: target = (0.9, 0.7)
        case .surprised: target = (0.7, 0.9)
        case .angry: target = (0.1, 0.9)
        case .sad: target = (0.15, 0.2)
        case .neutral: target = (0.5, 0.4)
        }
        let sure = min(1, max(0, confidence))
        // Conversational speech has an RMS of about 0.1.
        let level = min(1, max(0, loudness / 0.2))
        return PhoneSyncMoodRibbonPoint(
            offsetSeconds: offset, valence: 0.5 + (target.valence - 0.5) * sure,
            energy: 0.7 * (0.5 + (target.energy - 0.5) * sure) + 0.3 * level, dominantTone: tone)
    }
}

extension PhoneSyncParityHandler {
    func moodRibbon(_ request: PhoneSyncMoodRibbonRequest) async throws -> PhoneSyncMoodRibbonResponse {
        let started = Date()
        guard let meetingId = PhoneSyncParityText.id(request.meetingId), !request.turns.isEmpty,
              request.turns.allSatisfy({
                  $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
                      && $0.end <= PhoneSyncMoodRibbon.maxSeconds
              })
        else { throw PhoneSyncParityFailure.invalid }
        guard request.turns.count <= PhoneSyncMoodRibbon.maxTurns else { throw PhoneSyncParityFailure.tooLarge }
        let job = PhoneSyncMoodJob(
            audio: try PhoneSyncParityAudio(format: request.format, base64: request.audioBase64), turns: request.turns)
        let analyze = host.analyzeMood
        let points = try await inComputeSlot(.transcribe) { try await analyze(job) }
        return PhoneSyncMoodRibbonResponse(
            requestId: PhoneSyncParityText.id(request.requestId), meetingId: meetingId,
            points: PhoneSyncMoodRibbon.normalized(points),
            elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started))
    }
}
