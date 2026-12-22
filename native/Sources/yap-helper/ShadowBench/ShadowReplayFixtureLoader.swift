import AudioToolbox
import Foundation

// MARK: - What is replayed

/// One turn of a conversation, for trying out how speech heard twice is folded.
struct ShadowReplayTurn: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var start: Double
    var end: Double
    /// What recorded it. Only turns of different sources can be the same speech.
    var source: String
    var text: String

    var description: String { "ShadowReplayTurn(\(text.utf8.count) bytes)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// What one side is given. It describes itself without its words, so a stray `print` or a failed
/// assertion does not show them.
struct ShadowReplayInput: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var text: String
    var turns: [ShadowReplayTurn] = []
    /// Mono, at 16 kHz. Nil unless audio was asked for and is there.
    var samples16k: [Float]?

    var description: String { "ShadowReplayInput(\(text.utf8.count) bytes, \(turns.count) turns)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

struct ShadowReplayCase: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var input: ShadowReplayInput
    /// What the output should be, when somebody wrote it down.
    var reference: String?
    /// Strings that must not be in the output.
    var secrets: [String] = []

    var description: String { "ShadowReplayCase(\(input))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

struct ShadowReplayCorpus: Sendable {
    var cases: [ShadowReplayCase] = []
    var counts = ShadowReplayInputCounts()
}

struct ShadowReplayLimits: Sendable {
    /// What to do with more cases than `maxCases`.
    enum Excess: Sendable {
        case refuse
        /// Replay the first `maxCases` and say how many were left out. A history is read newest first.
        case omit
    }

    var maxCases = 2_000
    var excess = Excess.refuse
    var maxFiles = 2_000
    var maxEntries = 20_000
    var maxFileBytes = 32 * 1024 * 1024
    var maxTotalBytes = 128 * 1024 * 1024
    var maxTextBytes = 64 * 1024
    var maxSecretsPerCase = 32
    var maxTurnsPerCase = 256
    var maxAudioSeconds = 300.0
    /// Decoded audio of the whole run: 30 minutes are 115 MB.
    var maxTotalAudioSeconds = 1_800.0
}

// MARK: - Reading

/// Reads what is to be replayed from one folder:
///
/// - `*.fixture.json`: `{"cases": [{"input", "reference"?, "secrets"?, "audio"?, "turns"?}]}`
/// - `*.fixture.jsonl`: one such case per line
/// - `history.jsonl`: Yap's own dictation history, of which only the recognizer's text is used
/// - `transcript.json`, here or one folder down: Yap's own meetings, cut into runs of turns
///
/// Anything else is left alone and counted, except a link: with one in the folder, whatever it is
/// called, nothing is replayed. Names starting with a dot are not looked at. Titles, speakers, dates and apps are never decoded.
struct ShadowReplayFixtureLoader {
    var limits = ShadowReplayLimits()
    var includesAudio = false
    /// Asked before every file. Throws when nothing more may be read.
    var permit: () async throws -> Void

    private static let historyName = "history.jsonl"
    private static let transcriptName = "transcript.json"

    func load(from path: ShadowReplayPath) async throws -> ShadowReplayCorpus {
        try await permit()
        let root = try ShadowReplayFolder.open(path)
        guard try !isSealed(root) else { throw ShadowReplayBlocked(reason: .vaultLocked) }

        var state = State(limits: limits)
        var folders: [[UInt8]] = []
        try await readFiles(in: root, transcriptsOnly: false, into: &state, folders: &folders)
        for name in folders where !state.isFull {
            let folder = try root.child(name)
            if try isSealed(folder) {
                state.corpus.counts.sealedSessionsSkipped += 1
                continue
            }
            var deeper: [[UInt8]] = []
            try await readFiles(in: folder, transcriptsOnly: true, into: &state, folders: &deeper)
        }
        guard state.corpus.counts.filesRead > 0 || state.corpus.counts.sealedSessionsSkipped > 0 else {
            throw ShadowReplayError.noFixtures
        }
        return state.corpus
    }

    /// Whether a session is in the Ambient Vault, going by the envelope every sealed one has.
    private func isSealed(_ folder: ShadowReplayFolder) throws -> Bool {
        try folder.info(Array(AmbientVault.envelopeFileName.utf8)) != nil
    }

    private struct State {
        let limits: ShadowReplayLimits
        var corpus = ShadowReplayCorpus()
        var entries = 0
        var bytes = 0
        var audioSeconds = 0.0
        var isFull = false

        mutating func add(_ item: ShadowReplayCase) throws {
            let texts = [item.input.text, item.reference ?? ""] + item.secrets
            guard texts.allSatisfy({ $0.utf8.count <= limits.maxTextBytes }),
                  item.secrets.count <= limits.maxSecretsPerCase, item.input.turns.count <= limits.maxTurnsPerCase
            else {
                guard limits.excess == .omit else { throw ShadowReplayError.tooMuchData }
                corpus.counts.casesOmitted += 1
                return
            }
            guard corpus.cases.count < limits.maxCases else {
                guard limits.excess == .omit else { throw ShadowReplayError.tooManyFixtures }
                corpus.counts.casesOmitted += 1
                isFull = true
                return
            }
            corpus.cases.append(item)
        }
    }

    private func readFiles(
        in folder: ShadowReplayFolder, transcriptsOnly: Bool, into state: inout State, folders: inout [[UInt8]]
    ) async throws {
        let names = try folder.names(limit: max(0, limits.maxEntries - state.entries))
        state.entries += names.count
        for name in names where name.first != 0x2E {
            // A name that cannot be trusted to mean one file is never opened.
            guard ShadowReplayPath.isSafeName(name), let info = try folder.info(name) else {
                state.corpus.counts.filesIgnored += 1
                continue
            }
            if info.st_mode & S_IFMT == S_IFLNK { throw ShadowReplayError.linkRefused }
            if info.st_mode & S_IFMT == S_IFDIR {
                folders.append(name)
                continue
            }
            let text = String(decoding: name, as: UTF8.self)
            let isFixture = text.hasSuffix(".fixture.json") || text.hasSuffix(".fixture.jsonl")
            guard text == Self.transcriptName || (!transcriptsOnly && (isFixture || text == Self.historyName)) else {
                state.corpus.counts.filesIgnored += 1
                continue
            }
            guard !state.isFull else { continue }
            guard state.corpus.counts.filesRead < limits.maxFiles else { throw ShadowReplayError.tooManyFixtures }
            let data = try await read(name, in: folder, state: &state)
            state.corpus.counts.filesRead += 1
            switch text {
            case Self.historyName: try await addHistory(data, folder, &state)
            case Self.transcriptName: try addTranscript(data, &state)
            default: try await addFixtures(data, isLines: text.hasSuffix("l"), folder, &state)
            }
        }
    }

    private func read(_ name: [UInt8], in folder: ShadowReplayFolder, state: inout State) async throws -> Data {
        try await permit()
        try Task.checkCancellation()
        let data = try folder.read(name, limit: limits.maxFileBytes)
        state.bytes += data.count
        guard state.bytes <= limits.maxTotalBytes else { throw ShadowReplayError.tooMuchData }
        return data
    }

    // MARK: Formats

    private struct FixtureFile: Decodable { var cases: [Fixture] }

    private struct Fixture: Decodable {
        struct Turn: Decodable {
            var start: Double
            var end: Double
            var source: String?
            var text: String
        }
        var input: String?
        var reference: String?
        var secrets: [String]?
        var audio: String?
        var turns: [Turn]?
    }

    private struct HistoryLine: Decodable {
        var text: String
        var raw: String?
        var audioFile: String?
    }

    private struct Transcript: Decodable {
        struct Segment: Decodable {
            var start: Double
            var end: Double
            var text: String
            var channel: String?
            var isPeerMutedRedaction: Bool?
        }
        var segments: [Segment]
    }

    /// The error says that a file is malformed and not where: the decoder's own quotes the file.
    /// Strict, because a second `secrets` or `isPeerMutedRedaction` would otherwise go unnoticed.
    private func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        guard ShadowReplayJSON.isStrict(data), let value = try? JSONDecoder().decode(type, from: data)
        else { throw ShadowReplayError.malformedFixture }
        return value
    }

    private func addFixtures(
        _ data: Data, isLines: Bool, _ folder: ShadowReplayFolder, _ state: inout State
    ) async throws {
        let fixtures: [Fixture]
        if isLines {
            var lines: [Fixture] = []
            for line in data.split(separator: 0x0A) where !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) {
                guard limits.excess == .omit || lines.count <= limits.maxCases else {
                    throw ShadowReplayError.tooManyFixtures
                }
                lines.append(try decode(Fixture.self, Data(line)))
            }
            fixtures = lines
        } else {
            fixtures = try decode(FixtureFile.self, data).cases
        }
        for (index, fixture) in fixtures.enumerated() {
            guard !state.isFull else {
                state.corpus.counts.casesOmitted += fixtures.count - index
                return
            }
            let turns = try (fixture.turns ?? []).map { turn -> ShadowReplayTurn in
                guard isValid(turn.start, turn.end) else { throw ShadowReplayError.malformedFixture }
                return ShadowReplayTurn(
                    start: turn.start, end: turn.end, source: turn.source ?? "", text: turn.text)
            }
            guard fixture.input != nil || !turns.isEmpty || fixture.audio != nil else {
                throw ShadowReplayError.malformedFixture
            }
            var input = ShadowReplayInput(
                text: fixture.input ?? turns.map(\.text).joined(separator: "\n"), turns: turns)
            if includesAudio, let name = fixture.audio {
                input.samples16k = try await audio(Array(name.utf8), in: folder, state: &state)
            }
            try state.add(ShadowReplayCase(input: input, reference: fixture.reference, secrets: fixture.secrets ?? []))
        }
    }

    /// Newest first. What was pasted is not taken for a reference: it is what an earlier Yap made
    /// of the same words, and nobody has said that it is right.
    private func addHistory(_ data: Data, _ folder: ShadowReplayFolder, _ state: inout State) async throws {
        let lines = data.split(separator: 0x0A)
        for (index, line) in lines.reversed().enumerated() {
            guard !state.isFull else {
                state.corpus.counts.casesOmitted += lines.count - index
                return
            }
            guard let entry = try? decode(HistoryLine.self, Data(line)) else {
                state.corpus.counts.linesSkipped += 1
                continue
            }
            var input = ShadowReplayInput(text: entry.raw ?? entry.text)
            guard !input.text.isEmpty else { continue }
            if includesAudio, state.corpus.cases.count < limits.maxCases, let name = entry.audioFile {
                let clips = Array(DictationAudioStore.directoryName.utf8)
                // Clips are gone after a day, and all of them can be.
                if DictationAudioStore.isSafeFilename(name), try folder.info(clips) != nil {
                    input.samples16k = try await audio(Array(name.utf8), in: folder.child(clips), state: &state)
                } else {
                    state.corpus.counts.audioMissing += 1
                }
            }
            try state.add(ShadowReplayCase(input: input))
        }
    }

    private static let turnsPerCase = 32
    /// About 350 words, which is within what one polish request takes.
    private static let bytesPerCase = 2_000

    private func addTranscript(_ data: Data, _ state: inout State) throws {
        var turns: [ShadowReplayTurn] = []
        var bytes = 0
        func flush() throws {
            guard !turns.isEmpty else { return }
            let text = turns.map(\.text).joined(separator: "\n")
            try state.add(ShadowReplayCase(input: ShadowReplayInput(text: text, turns: turns)))
            turns = []
            bytes = 0
        }
        for segment in try decode(Transcript.self, data).segments {
            guard segment.isPeerMutedRedaction != true,
                  segment.text.contains(where: { !$0.isWhitespace }), isValid(segment.start, segment.end)
            else { continue }
            let size = segment.text.utf8.count
            if turns.count >= Self.turnsPerCase || bytes + size > Self.bytesPerCase { try flush() }
            turns.append(ShadowReplayTurn(
                start: segment.start, end: segment.end, source: segment.channel ?? "", text: segment.text))
            bytes += size
        }
        try flush()
    }

    private func isValid(_ start: Double, _ end: Double) -> Bool {
        MacSeamlessWire.isValidOffset(start) && MacSeamlessWire.isValidOffset(end) && end >= start
    }

    /// Nil when the clip is not there. A clip that is there and cannot be read is an error.
    private func audio(
        _ name: [UInt8], in folder: ShadowReplayFolder, state: inout State
    ) async throws -> [Float]? {
        guard try folder.info(name) != nil else {
            state.corpus.counts.audioMissing += 1
            return nil
        }
        let data = try await read(name, in: folder, state: &state)
        let left = min(limits.maxAudioSeconds, limits.maxTotalAudioSeconds - state.audioSeconds)
        let samples = try ShadowReplayAudio.decode(data, maxSeconds: left)
        state.audioSeconds += Double(samples.count) / ShadowReplayAudio.sampleRate
        return samples
    }
}

// MARK: - Audio

/// Decodes a recording that is already in memory, so that no path is ever handed to Core Audio
/// and what is decoded is the file that was checked.
enum ShadowReplayAudio {
    static let sampleRate = 16_000.0

    private final class Source {
        let data: Data
        init(_ data: Data) { self.data = data }
    }

    /// Mono samples at 16 kHz. Throws when there are more than `maxSeconds` of them, whatever
    /// length the file claims to have.
    static func decode(_ data: Data, maxSeconds: Double) throws -> [Float] {
        let maxSamples = maxSeconds.isFinite ? ShadowReplayMath.int(min(max(maxSeconds, 0), 86_400) * sampleRate) : 0
        let source = Source(data)
        return try withExtendedLifetime(source) {
            var opened: AudioFileID?
            let status = AudioFileOpenWithCallbacks(
                Unmanaged.passUnretained(source).toOpaque(),
                { client, position, count, buffer, actual in
                    let data = Unmanaged<Source>.fromOpaque(client).takeUnretainedValue().data
                    guard position >= 0, position <= Int64(data.count) else {
                        actual.pointee = 0
                        return kAudioFilePositionError
                    }
                    let start = Int(position)
                    let length = min(Int(count), data.count - start)
                    data.withUnsafeBytes { bytes in
                        if length > 0 { buffer.copyMemory(from: bytes.baseAddress! + start, byteCount: length) }
                    }
                    actual.pointee = UInt32(length)
                    return noErr
                }, nil,
                { Int64(Unmanaged<Source>.fromOpaque($0).takeUnretainedValue().data.count) }, nil, 0, &opened)
            guard status == noErr, let file = opened else { throw ShadowReplayError.audioUnreadable }
            defer { AudioFileClose(file) }
            var wrapped: ExtAudioFileRef?
            guard ExtAudioFileWrapAudioFileID(file, false, &wrapped) == noErr, let reader = wrapped else {
                throw ShadowReplayError.audioUnreadable
            }
            defer { ExtAudioFileDispose(reader) }
            return try samples(from: reader, maxSamples: maxSamples)
        }
    }

    private static func samples(from reader: ExtAudioFileRef, maxSamples: Int) throws -> [Float] {
        let size = UInt32(MemoryLayout<Float>.size)
        var pcm = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: size, mFramesPerPacket: 1, mBytesPerFrame: size, mChannelsPerFrame: 1,
            mBitsPerChannel: size * 8, mReserved: 0)
        guard ExtAudioFileSetProperty(
            reader, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &pcm) == noErr
        else { throw ShadowReplayError.audioUnreadable }

        var samples: [Float] = []
        var chunk = [Float](repeating: 0, count: 16_384)
        while true {
            var frames = UInt32(chunk.count)
            let status = chunk.withUnsafeMutableBytes { bytes -> OSStatus in
                var buffers = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                return ExtAudioFileRead(reader, &frames, &buffers)
            }
            guard status == noErr else { throw ShadowReplayError.audioUnreadable }
            guard frames > 0 else { return samples }
            guard samples.count + Int(frames) <= maxSamples else { throw ShadowReplayError.tooMuchData }
            samples.append(contentsOf: chunk[0..<Int(frames)].lazy.map { $0.isFinite ? $0 : 0 })
        }
    }
}
