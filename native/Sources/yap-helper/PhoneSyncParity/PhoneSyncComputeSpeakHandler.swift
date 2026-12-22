import AudioToolbox
import Foundation

// `POST /v1/compute/speak`: this Mac's neural voices, for text an iPhone wants to hear. The audio
// goes back in the reply. Nothing is played here, and neither text nor audio touches the disk.

// MARK: - Wire types

/// What the iPhone will do with the audio.
enum PhoneSyncSpeakPurpose: String, Codable, CaseIterable, Sendable {
    /// A line in one ear. Kept level: no acting.
    case whisper
    case hearIt
    case readAloud

    /// Whether Caramel may choose a tone for each phrase.
    var automaticDelivery: Bool { self != .whisper }
}

enum PhoneSyncSpeakFormat: String, Codable, CaseIterable, Sendable {
    /// AAC in an MPEG-4 file.
    case aac
    case wav

    var contentType: String { self == .aac ? "audio/mp4" : "audio/wav" }
}

/// `POST /v1/compute/speak` body. Only `text` is required.
struct PhoneSyncSpeakRequest: Decodable, Equatable, Sendable {
    var requestId: String?
    var text: String
    /// A `TTSEngineID`. This Mac uses another when it does not have this one: `engine` in the
    /// reply says which.
    var engine: String?
    var voice: String?
    var language: String?
    var speed: Double?
    var purpose: String?
    var format: String?
}

struct PhoneSyncSpeakResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var audioBase64: String
    var format: String
    var contentType: String
    var sampleRate: Int
    /// Of the audio as sent, before `playbackRate`.
    var durationSeconds: Double
    var engine: String
    var voice: String?
    /// The speed asked for, within 0.5 to 2.
    var speed: Double
    /// How fast to play the audio to hear it at `speed`: 1 when the engine spoke at that speed
    /// itself, and `speed` when it only has one.
    var playbackRate: Double
    var macName: String
    var elapsedMs: Int
}

// MARK: - The app's side

struct PhoneSyncSpeakJob: Equatable, Sendable {
    var text: String
    /// Engine, voice and language, checked. Never plays.
    var options: SpeakOptions
    var speed: Float
    var purpose: PhoneSyncSpeakPurpose
    /// Caramel's narration plan, and empty for every other engine.
    var phrases: [CaramelNarration.Phrase]
}

struct PhoneSyncSpeakHost: Sendable {
    typealias Synthesizer = @Sendable (PhoneSyncSpeakJob) async throws -> SynthesizedAudio

    var state: PhoneSyncParityState.Provider = { PhoneSyncParityState() }
    /// The engines that can speak now without downloading anything.
    var engines: @Sendable () async -> [TTSEngineID] = { [] }
    var synthesize: Synthesizer = { _ in throw PhoneSyncParityError.unavailable }

    static func live(state: @escaping PhoneSyncParityState.Provider) -> PhoneSyncSpeakHost {
        PhoneSyncSpeakHost(
            state: state, engines: { PhoneSyncParityInventory.installedEngines() }, synthesize: synthesizeLive)
    }

    /// The engines behind Read Aloud, asked for samples rather than sound.
    static let synthesizeLive: Synthesizer = { job in
        do {
            guard job.options.engine == .caramel else {
                let speed = job.speed
                var audio = try await ExpressiveTTS.shared.synthesize(
                    job.text, options: job.options, speedProvider: { speed })
                audio.bakedSpeed = job.options.engine.supportsNativeSpeed ? speed : 1
                return audio
            }
            try job.options.checkAvailability()
            let encoder = JSONEncoder()
            let requests = try job.phrases.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            var audio = SynthesizedAudio(samples: [], sampleRate: TTSEngineID.caramel.sampleRate)
            let limit = Int(PhoneSyncComputeSpeakHandler.maxAudioSeconds) * audio.sampleRate
            // Rate 0: nothing is listening yet, so there is no playback deadline to meet.
            let result = try await CaramelNarration.worker().play(requests: requests, rate: { 0 }) { pcm, _ in
                guard audio.samples.count <= limit else { throw PhoneSyncParityError.failed }
                audio.samples.append(contentsOf: pcm)
            }
            if result == .cancelled { throw CancellationError() }
            guard result == .complete else { throw PhoneSyncParityError.unavailable }
            return audio
        } catch let error as SpeakError {
            throw PhoneSyncComputeSpeakHandler.explain(error)
        }
    }
}

// MARK: - The endpoint

struct PhoneSyncComputeSpeakHandler: Sendable {
    static let maxCharacters = 4_000
    static let maxVoiceLength = 64
    static let speeds = 0.5...2.0
    static let maxAudioSeconds: TimeInterval = 10 * 60
    /// The most encoded audio a reply holds, before base64.
    static let maxAudioBytes = 16 * 1024 * 1024
    static let timeout: TimeInterval = 60
    /// Who speaks when the engine asked for cannot.
    static let engineOrder: [TTSEngineID] = [
        .phonon, .caramel, .kokoro, .supertonic3, .neutts, .chatterboxNano, .chatterbox,
    ]

    var host: PhoneSyncSpeakHost
    var macName: String
    var jobs = PhoneSyncComputeJobs()
    var timeout = Self.timeout

    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        await PhoneSyncParityWorker.answer {
            let started = Date()
            let body = try PhoneSyncParityRequest.decode(
                PhoneSyncSpeakRequest.self, from: request, path: PhoneSyncParityRoute.speak).get()
            // Before this Mac says which engines it has.
            if let refusal = PhoneSyncParityPolicy.ownContent.refusal(await host.state()) {
                throw PhoneSyncParityRejection(refusal.response)
            }
            let format = try Self.option(body.format, default: PhoneSyncSpeakFormat.aac, field: "format")
            let job = try Self.job(for: body, available: await host.engines())

            let worker = PhoneSyncParityWorker(jobs: jobs, state: host.state, policy: .ownContent, timeout: timeout)
            let synthesize = host.synthesize
            let spoken = try await worker.run("compute speak") {
                let audio = try await synthesize(job)
                try Task.checkCancellation()
                return (audio: audio, data: try Self.encode(audio, as: format))
            }
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            Log.info("phone sync: compute speak \(job.text.count) characters → "
                + "\(String(format: "%.1f", spoken.audio.duration))s audio in \(ms)ms (\(job.options.engine.rawValue))")
            let baked = spoken.audio.bakedSpeed > 0 ? spoken.audio.bakedSpeed : 1
            return .json(200, PhoneSyncSpeakResponse(
                requestId: PhoneSyncParityRequest.requestID(body.requestId),
                audioBase64: spoken.data.base64EncodedString(), format: format.rawValue,
                contentType: format.contentType, sampleRate: spoken.audio.sampleRate,
                durationSeconds: (spoken.audio.duration * 1000).rounded() / 1000, engine: job.options.engine.rawValue,
                voice: job.options.resolvedSpeaker, speed: Self.rounded(job.speed),
                playbackRate: Self.rounded(job.speed / baked), macName: macName, elapsedMs: ms))
        }
    }

    private static func rounded(_ value: Float) -> Double { (Double(value) * 1000).rounded() / 1000 }

    private static func option<Option: RawRepresentable>(
        _ raw: String?, default fallback: Option, field: String
    ) throws -> Option where Option.RawValue == String {
        guard let raw else { return fallback }
        guard let option = Option(rawValue: raw) else { throw PhoneSyncParityError.invalid("Unsupported \(field)") }
        return option
    }

    /// What to synthesize, or why not.
    static func job(for body: PhoneSyncSpeakRequest, available: [TTSEngineID]) throws -> PhoneSyncSpeakJob {
        let text = try PhoneSyncParityRequest.text(body.text, field: "text", limit: maxCharacters)
        guard !PhoneSyncParitySecrets.contains(text) else { throw PhoneSyncParityError.sensitive }
        let purpose = try option(body.purpose, default: PhoneSyncSpeakPurpose.hearIt, field: "purpose")
        let rate = body.speed ?? 1
        guard rate.isFinite else { throw PhoneSyncParityError.invalid("speed must be a number") }
        let speed = Float(min(max(rate, speeds.lowerBound), speeds.upperBound))
        let requested = try body.engine.map { raw -> TTSEngineID in
            guard let engine = TTSEngineID(rawValue: raw.lowercased()) else {
                throw PhoneSyncParityError.invalid("Unknown engine", code: "unknown_engine")
            }
            return engine
        }
        guard (body.voice ?? "").utf8.count <= maxVoiceLength, (body.language ?? "").utf8.count <= 16 else {
            throw PhoneSyncParityError.invalid("voice or language is too long")
        }

        let language = body.language.map { $0.lowercased() } ?? "en"
        guard let engine = pick(requested, language: language, available: available) else {
            throw PhoneSyncParityError.unavailable
        }
        // A voice belongs to the engine it was chosen for. Another engine speaks in its own.
        let keepsVoice = requested == nil || requested == engine
        // Phonon looks a voice up by name when it loads, so only a name on its list gets that far.
        if engine == .phonon, keepsVoice, let voice = body.voice, engine.canonicalSpeaker(voice) == nil {
            throw PhoneSyncParityError.invalid("Unknown voice", code: "unknown_voice")
        }
        let options: SpeakOptions
        do {
            options = try SpeakOptions(
                engine: engine, automaticDelivery: purpose.automaticDelivery, speaker: keepsVoice ? body.voice : nil,
                language: body.language, speed: speed, play: false
            ).validated()
        } catch let error as SpeakError {
            throw explain(error)
        }

        var phrases: [CaramelNarration.Phrase] = []
        if engine == .caramel {
            phrases = CaramelNarration.plan(
                SpeechFormatter.cleanScreen(text), voice: options.resolvedSpeaker ?? "female",
                automatic: options.automaticDelivery)
            // The limit `CaramelNarration.requests` keeps to.
            guard !phrases.isEmpty, phrases.allSatisfy({ $0.text.utf8.count <= 1024 }) else {
                throw PhoneSyncParityError.invalid("The text cannot be spoken", code: "unspeakable_text")
            }
        }
        return PhoneSyncSpeakJob(text: text, options: options, speed: speed, purpose: purpose, phrases: phrases)
    }

    static func pick(_ requested: TTSEngineID?, language: String, available: [TTSEngineID]) -> TTSEngineID? {
        ([requested].compactMap { $0 } + engineOrder).first {
            available.contains($0) && $0.languages.contains(language)
        }
    }

    /// A `SpeakError` in words fit to send. Its own can name what was asked for.
    static func explain(_ error: SpeakError) -> PhoneSyncParityError {
        switch error {
        case .unknownSpeaker, .speakerNotSupported: return .invalid("Unknown voice", code: "unknown_voice")
        case .unsupportedLanguage: return .invalid("Unsupported language", code: "unsupported_language")
        case .emptyText: return .invalid("The text cannot be spoken", code: "unspeakable_text")
        case .requiresMacOS15, .caramelUnavailable: return .unavailable
        default: return .failed
        }
    }

    static func encode(_ audio: SynthesizedAudio, as format: PhoneSyncSpeakFormat) throws -> Data {
        guard !audio.samples.isEmpty, (8_000...48_000).contains(audio.sampleRate) else {
            throw PhoneSyncParityError.unusableOutput
        }
        let tooLarge = PhoneSyncParityError(status: 413, message: "The audio is too long to send", code: "too_large")
        guard audio.duration <= maxAudioSeconds else { throw tooLarge }
        let data: Data
        switch format {
        case .wav:
            guard audio.samples.count * 2 + 44 <= maxAudioBytes else { throw tooLarge }
            data = WAVFile.data(samples: audio.samples, sampleRate: audio.sampleRate)
        case .aac:
            guard let encoded = PhoneSyncAACEncoder.encode(audio.samples, sampleRate: audio.sampleRate) else {
                throw PhoneSyncParityError.failed
            }
            data = encoded
        }
        guard data.count <= maxAudioBytes else { throw tooLarge }
        return data
    }
}

// MARK: - AAC in memory

/// Mono samples as an AAC-LC `.m4a`, at their own rate and without a file: CoreAudio reads and
/// writes through callbacks on a buffer. `FileDescriptorAACEncoder` does the same on a
/// descriptor, and only at 16 kHz, which would take the top off these voices.
enum PhoneSyncAACEncoder {
    private final class Buffer {
        var data = Data()
    }

    static func encode(_ samples: [Float], sampleRate: Int) -> Data? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatMPEG4AAC
        format.mSampleRate = Double(sampleRate)
        format.mChannelsPerFrame = 1
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &format) == noErr else {
            return nil
        }
        // CoreAudio holds `buffer` unretained, and is done with it when the file is closed.
        let buffer = Buffer()
        let written = withExtendedLifetime(buffer) { () -> Bool in
            var created: AudioFileID?
            guard AudioFileInitializeWithCallbacks(
                Unmanaged.passUnretained(buffer).toOpaque(), read, write, getSize, setSize, kAudioFileM4AType,
                &format, [], &created) == noErr, let file = created
            else { return false }
            let encoded = encode(samples, sampleRate: sampleRate, into: file)
            // Closing writes the tables that make the file playable.
            return AudioFileClose(file) == noErr && encoded
        }
        return written && !buffer.data.isEmpty ? buffer.data : nil
    }

    private static func encode(_ samples: [Float], sampleRate: Int, into file: AudioFileID) -> Bool {
        var wrapped: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(file, true, &wrapped) == noErr, let encoder = wrapped else { return false }
        let bytes = UInt32(MemoryLayout<Float>.size)
        var pcm = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: bytes, mFramesPerPacket: 1,
            mBytesPerFrame: bytes, mChannelsPerFrame: 1, mBitsPerChannel: bytes * 8, mReserved: 0)
        var written = ExtAudioFileSetProperty(
            encoder, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &pcm) == noErr
        var offset = 0
        // Copied a block at a time, so a sample that is not a number never reaches the encoder.
        while written, offset < samples.count {
            var block = samples[offset..<min(offset + 65_536, samples.count)].map { sample -> Float in
                sample.isFinite ? max(-1, min(1, sample)) : 0
            }
            let frames = block.count
            written = block.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return ExtAudioFileWrite(encoder, UInt32(frames), &list) == noErr
            }
            offset += frames
        }
        // Disposing writes the last packets.
        return ExtAudioFileDispose(encoder) == noErr && written
    }

    /// Where `count` bytes from `position` end, nil when that is nowhere a clip could reach.
    private static func end(_ position: Int64, _ count: UInt32) -> Int? {
        let limit = Int64(PhoneSyncComputeSpeakHandler.maxAudioBytes) * 2
        guard position >= 0, position <= limit, Int64(count) <= limit - position else { return nil }
        return Int(position) + Int(count)
    }

    private static func buffer(_ context: UnsafeMutableRawPointer) -> Buffer {
        Unmanaged<Buffer>.fromOpaque(context).takeUnretainedValue()
    }

    private static let read: AudioFile_ReadProc = { context, position, count, out, actual in
        actual.pointee = 0
        guard let end = PhoneSyncAACEncoder.end(position, count) else { return kAudioFilePositionError }
        let data = PhoneSyncAACEncoder.buffer(context).data
        let available = min(end, data.count)
        guard Int(position) < available else { return noErr }
        data.copyBytes(to: out.assumingMemoryBound(to: UInt8.self), from: Int(position)..<available)
        actual.pointee = UInt32(available - Int(position))
        return noErr
    }

    private static let write: AudioFile_WriteProc = { context, position, count, source, actual in
        actual.pointee = 0
        guard let end = PhoneSyncAACEncoder.end(position, count) else { return kAudioFilePositionError }
        let buffer = PhoneSyncAACEncoder.buffer(context)
        if buffer.data.count < end { buffer.data.append(Data(count: end - buffer.data.count)) }
        buffer.data.replaceSubrange(Int(position)..<end, with: source, count: Int(count))
        actual.pointee = count
        return noErr
    }

    private static let getSize: AudioFile_GetSizeProc = { Int64(PhoneSyncAACEncoder.buffer($0).data.count) }

    private static let setSize: AudioFile_SetSizeProc = { context, size in
        guard let end = PhoneSyncAACEncoder.end(size, 0) else { return kAudioFilePositionError }
        let buffer = PhoneSyncAACEncoder.buffer(context)
        if end < buffer.data.count {
            buffer.data.removeSubrange(end...)
        } else {
            buffer.data.append(Data(count: end - buffer.data.count))
        }
        return noErr
    }
}
