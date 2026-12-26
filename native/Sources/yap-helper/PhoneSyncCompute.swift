import AVFoundation
import Foundation

// Compute offload: a paired iPhone sends its audio (or text) to this Mac's speech models and
// local LLM and gets the transcript back. Nothing an iPhone sends is kept: audio lives in
// memory, a compressed file only for the moment it takes to open it, and `yap.log` hears counts
// and timings, never words.

// MARK: - Wire types (shared with the iPhone's `YapPeerSyncClient`)

enum PhoneSyncComputeRoute {
    static let capabilities = "/v1/compute/capabilities"
    static let transcribe = "/v1/compute/transcribe"
    static let polish = "/v1/compute/polish"
    /// A title for a meeting an iPhone recorded, from its transcript.
    static let meetingTitle = "/v1/compute/meeting-title"
    /// A question to Makima on an iPhone, with the lines it found for it: the same request a Linux server takes.
    static let chat = "/v1/compute/chat"
    /// How far the answer to one is that is being written.
    static let chatProgress = "/v1/compute/chat/progress"
    /// One piece of audio from an iPhone that is using this Mac as its recognizer while it records.
    static let streamChunk = "/v1/compute/stream/chunk"
    static let streamFinish = "/v1/compute/stream/finish"
    static let streamCancel = "/v1/compute/stream/cancel"

    /// The endpoints that take the recognizer or the LLM: answered at a waiting caller's
    /// priority, given longer to answer, and stopped when their caller goes away.
    static func isWork(_ path: String) -> Bool {
        path == transcribe || path == polish || path == meetingTitle || path == chat || path == streamChunk || path == streamFinish
    }
}

/// How `audioBase64` in a transcribe request is encoded.
enum PhoneSyncAudioFormat: String, CaseIterable, Sendable {
    /// AAC in an MPEG-4 file.
    case m4a
    case wav
    /// Raw 16 kHz mono little-endian Int16 samples, no header.
    case pcm16k
}

/// What the app knows about its models right now. Gathered when an iPhone asks, never cached.
struct PhoneSyncComputeStatus: Equatable, Sendable {
    var macModel = PhoneSyncComputeStatus.thisMacModel
    var asrModel = ""
    var asrReady = false
    var formatterReady = false
    var repairReady = false
    var llmModel: String?
    var llmRunning = false
    var llmInstalled = false
    /// "Local AI Polish" is on in this Mac's settings. Off, this Mac polishes for nobody.
    var llmEnabled = false

    /// The chip this Mac runs on ("Apple M4 Max"), which is what tells two Macs apart.
    static let thisMacModel: String = {
        var size = 0
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 {
                let name = PhoneSyncText.clean(String(cString: buffer), limit: 64)
                if !name.isEmpty { return name }
            }
        }
        #if arch(arm64)
            return "Apple Silicon Mac"
        #else
            return "Intel Mac"
        #endif
    }()
}

/// `GET /v1/compute/capabilities`, and `compute` in a `/v1/sync` reply.
struct PhoneSyncComputeCapabilities: Codable, Equatable, Sendable {
    /// "Allow iPhone compute offload" is on. Off, the other compute endpoints answer 403.
    var enabled: Bool
    var macName: String
    var macModel: String
    var asrModel: String
    var asrReady: Bool
    /// The neural filler tagger (`YapFormatter-65M`) is installed.
    var formatterReady: Bool
    /// The neural sentence repairer (`YapRepair-22M`) is installed.
    var repairReady: Bool
    /// The local LLM this Mac polishes with, nil when it has none.
    var llmModel: String?
    var llmRunning: Bool
    /// The engine and the model's weights are both on disk, so polishing downloads nothing.
    var llmInstalled: Bool
    var llmEnabled: Bool
    var supportsAudioFormats: [String]
    /// This Mac is dictating, or already working for an iPhone, so a request sent now would
    /// hear `busy`. Left out by a Mac from before it said so.
    var busy: Bool?
    /// This Mac takes audio a piece at a time (`/v1/compute/stream/…`). Left out by a Mac from
    /// before it did.
    var supportsStreaming: Bool?
    /// The most audio one dictation stream may hold. Left out by a Mac from before it said so,
    /// which holds 60 seconds.
    var maxStreamDictationSeconds: Int?
    /// This Mac answers `/v1/remote/status` and `/v1/remote/action`. Left out by a Mac from
    /// before it did.
    var supportsRemoteSession: Bool?
    /// This Mac answers `/v1/compute/chat`: it has a language model on its disk. Left out by a Mac from before it did.
    var supportsChat: Bool?
    /// Whether Makima does here what an iPhone asks of her now, and why not.
    var __KEEP_MAKIMA_REMOTE__: Makima?

    struct Makima: Codable, Equatable, Sendable {
        var available: Bool
        var reason: String?
    }

    init(enabled: Bool, macName: String, status: PhoneSyncComputeStatus, busy: Bool = false) {
        self.enabled = enabled
        self.macName = macName
        self.busy = busy
        macModel = status.macModel
        asrModel = status.asrModel
        asrReady = status.asrReady
        formatterReady = status.formatterReady
        repairReady = status.repairReady
        llmModel = status.llmModel
        llmRunning = status.llmRunning
        llmInstalled = status.llmInstalled
        llmEnabled = status.llmEnabled
        supportsAudioFormats = PhoneSyncAudioFormat.allCases.map(\.rawValue)
        supportsStreaming = true
        maxStreamDictationSeconds = Int(PhoneSyncProtocol.maxStreamDictationSeconds)
        supportsRemoteSession = true
        supportsChat = status.llmInstalled
    }

    /// Whether a transcription sent now would be taken.
    var available: Bool { enabled && asrReady && busy != true }

    /// Writes `llmModel` as `null` rather than leaving it out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(macName, forKey: .macName)
        try c.encode(macModel, forKey: .macModel)
        try c.encode(asrModel, forKey: .asrModel)
        try c.encode(asrReady, forKey: .asrReady)
        try c.encode(formatterReady, forKey: .formatterReady)
        try c.encode(repairReady, forKey: .repairReady)
        try c.encode(llmModel, forKey: .llmModel)
        try c.encode(llmRunning, forKey: .llmRunning)
        try c.encode(llmInstalled, forKey: .llmInstalled)
        try c.encode(llmEnabled, forKey: .llmEnabled)
        try c.encode(supportsAudioFormats, forKey: .supportsAudioFormats)
        try c.encode(busy ?? false, forKey: .busy)
        try c.encode(supportsStreaming ?? false, forKey: .supportsStreaming)
        try c.encodeIfPresent(maxStreamDictationSeconds, forKey: .maxStreamDictationSeconds)
        try c.encode(supportsRemoteSession ?? false, forKey: .supportsRemoteSession)
        try c.encode(supportsChat ?? false, forKey: .supportsChat)
        try c.encodeIfPresent(__KEEP_MAKIMA_REMOTE__, forKey: .__KEEP_MAKIMA_REMOTE__)
    }
}

/// `POST /v1/compute/transcribe` body. Only `format` and `audioBase64` are required.
struct PhoneSyncTranscribeRequest: Decodable, Equatable, Sendable {
    var requestId: String?
    var format: String
    var sampleRate: Double?
    var audioBase64: String
    var style: String?
    var removeFillers: Bool?
    var cleanRestarts: Bool?
    var smartPunctuation: Bool?
    var autoCapitalization: Bool?
    var enablePolish: Bool?
    /// How long the iPhone still waits for the answer, from when it sent this. Left out by one
    /// that does not say.
    var budgetMs: Int?

    var options: PhoneSyncComputeOptions {
        PhoneSyncComputeOptions(
            style: style.flatMap { DictationStyle(rawValue: $0.lowercased()) } ?? .standard,
            formatting: Formatter.Options(
                removeFillers: removeFillers ?? true, cleanRestarts: cleanRestarts ?? true,
                spokenPunctuation: smartPunctuation ?? true, capitalizeSentences: autoCapitalization ?? true),
            enablePolish: enablePolish ?? true)
    }
}

/// `POST /v1/compute/transcribe` reply.
struct PhoneSyncTranscribeResponse: Codable, Equatable, Sendable {
    struct Timings: Codable, Equatable, Sendable {
        /// Base64 and audio decoding, to 16 kHz mono samples.
        var decode: Int
        /// The recognizer, with its vocabulary check.
        var asr: Int
        /// Everything between the recognizer and the LLM: the formatter, the neural filler
        /// tagger and sentence repairer, vocabulary, learned corrections, replacements.
        var neural: Int
        /// The local LLM, waiting for it to warm included. Zero when it was not asked.
        var polish: Int
        /// From the request reaching the engine to the reply being ready.
        var total: Int
    }

    /// The request's `requestId`, when it sent one.
    var requestId: String?
    var rawText: String
    var formattedText: String
    var macName: String
    var asrModel: String
    var llmModel: String?
    var polishApplied: Bool
    var audioSeconds: Double
    var timingsMs: Timings

    /// Writes `llmModel` as `null` rather than leaving it out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(requestId, forKey: .requestId)
        try c.encode(rawText, forKey: .rawText)
        try c.encode(formattedText, forKey: .formattedText)
        try c.encode(macName, forKey: .macName)
        try c.encode(asrModel, forKey: .asrModel)
        try c.encode(llmModel, forKey: .llmModel)
        try c.encode(polishApplied, forKey: .polishApplied)
        try c.encode(audioSeconds, forKey: .audioSeconds)
        try c.encode(timingsMs, forKey: .timingsMs)
    }
}

/// `POST /v1/compute/polish` body.
struct PhoneSyncPolishRequest: Decodable, Equatable, Sendable {
    var text: String
    var style: String?
}

/// `POST /v1/compute/polish` reply. `polished` false means `formattedText` is the text sent.
struct PhoneSyncPolishResponse: Codable, Equatable, Sendable {
    var formattedText: String
    var polished: Bool
    var macName: String
    var llmModel: String?
    var ms: Int

    /// Writes `llmModel` as `null` rather than leaving it out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formattedText, forKey: .formattedText)
        try c.encode(polished, forKey: .polished)
        try c.encode(macName, forKey: .macName)
        try c.encode(llmModel, forKey: .llmModel)
        try c.encode(ms, forKey: .ms)
    }
}

/// `POST /v1/compute/meeting-title` body.
struct PhoneSyncMeetingTitleRequest: Decodable, Equatable, Sendable {
    /// One `Speaker: text` line per turn.
    var transcript: String
}

/// `POST /v1/compute/meeting-title` reply.
struct PhoneSyncMeetingTitleResponse: Codable, Equatable, Sendable {
    /// Nil when the local LLM had no title worth using. The iPhone then makes its own.
    var title: String?
    var macName: String
    var llmModel: String?
    var ms: Int

    /// Writes `title` and `llmModel` as `null` rather than leaving them out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(macName, forKey: .macName)
        try c.encode(llmModel, forKey: .llmModel)
        try c.encode(ms, forKey: .ms)
    }
}

/// `POST /v1/compute/chat` body.
struct PhoneSyncChatRequest: Decodable, Equatable, Sendable {
    struct Message: Decodable, Equatable, Sendable {
        var role: String
        var content: String
    }

    static let maxBodyBytes = 512 * 1024
    static let maxTextBytes = 256 * 1024
    static let maxMessages = 32
    static let maxTokens = 2_048
    static let timeout: TimeInterval = 90

    var messages: [Message]
    var maxTokens: Int?
    var temperature: Double?
    /// What the iPhone asks after while it waits (`PhoneSyncChatProgress`).
    var streamId: String?

    /// Nil when it is not one this Mac takes.
    var job: PhoneSyncChatJob? {
        guard !messages.isEmpty, messages.count <= Self.maxMessages, messages.last?.role == "user",
              messages.allSatisfy({ ["system", "user", "assistant"].contains($0.role) }),
              messages.reduce(0, { $0 + $1.content.utf8.count }) <= Self.maxTextBytes else { return nil }
        return PhoneSyncChatJob(
            messages: messages.map { ["role": $0.role, "content": $0.content] }, maxTokens: min(max(maxTokens ?? 512, 1), Self.maxTokens),
            temperature: temperature.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? 0)
    }
}

struct PhoneSyncChatJob: Equatable, Sendable {
    var messages: [[String: String]]
    var maxTokens: Int
    var temperature: Double
}

/// `POST /v1/compute/chat/progress` body.
struct PhoneSyncChatProgressRequest: Decodable, Equatable, Sendable {
    static let maxBodyBytes = 1_024

    var streamId: String
    /// The bytes of it the iPhone has already.
    var have: Int
}

struct PhoneSyncChatProgressResponse: Codable, Equatable, Sendable {
    var content: String
    var isDone: Bool
}

/// What this Mac's language model has written so far of the answers it is on. In memory, for as long as each is being
/// written, and for the iPhone that asked alone.
final class PhoneSyncChatProgress: @unchecked Sendable {
    private struct Key: Hashable { let device: String, stream: String }
    private let lock = NSLock()
    private var texts: [Key: String] = [:]
    /// How long a look waits for more of it.
    static let patience: TimeInterval = 1

    private static func key(_ device: PhoneSyncDevice, _ stream: String) -> Key? {
        UUID(uuidString: stream) == nil ? nil : Key(device: device.deviceId, stream: stream)
    }

    func begin(_ stream: String, for device: PhoneSyncDevice) { set("", stream, device) }

    /// Nothing comes in for one that is over.
    func write(_ text: String, _ stream: String, for device: PhoneSyncDevice) {
        guard let key = Self.key(device, stream) else { return }
        lock.withLock { if texts[key] != nil { texts[key] = text } }
    }

    func end(_ stream: String, for device: PhoneSyncDevice) { set(nil, stream, device) }

    private func set(_ text: String?, _ stream: String, _ device: PhoneSyncDevice) {
        guard let key = Self.key(device, stream) else { return }
        lock.withLock { texts[key] = text }
    }

    /// Nil when it is not being written, or not for this iPhone.
    func text(_ stream: String, for device: PhoneSyncDevice) -> String? {
        Self.key(device, stream).flatMap { key in lock.withLock { texts[key] } }
    }

    /// When there is more than `have` of it, or after `patience`.
    func next(_ stream: String, for device: PhoneSyncDevice, past have: Int) async -> PhoneSyncChatProgressResponse {
        let started = Date()
        while let text = text(stream, for: device) {
            if text.utf8.count > have || Task.isCancelled || Date().timeIntervalSince(started) >= Self.patience {
                return PhoneSyncChatProgressResponse(content: text, isDone: false)
            }
            try? await Task.sleep(for: .milliseconds(40), tolerance: .milliseconds(10))
        }
        return PhoneSyncChatProgressResponse(content: "", isDone: true)
    }
}

/// `POST /v1/compute/chat` reply.
struct PhoneSyncChatResponse: Codable, Equatable, Sendable {
    var content: String
    var llmModel: String?
    var ms: Int
}

/// What a compute endpoint says when it turns a request down. `code` is for the iPhone to act
/// on (`busy` and `unavailable` mean try another Mac or work on the device), `error` to show.
struct PhoneSyncComputeError: Codable, Equatable, Sendable {
    var error: String
    var code: String
}

extension PhoneSyncHTTPResponse {
    static func computeError(_ status: Int, _ message: String, code: String) -> PhoneSyncHTTPResponse {
        json(status, PhoneSyncComputeError(error: message, code: code))
    }
}

// MARK: - Jobs

/// What an iPhone asked for, once its switches are read.
struct PhoneSyncComputeOptions: Equatable, Sendable {
    var style = DictationStyle.standard
    var formatting = Formatter.Options.all
    var enablePolish = true
    /// The recognizer and nothing after it. For a transcript of a conversation, where "period"
    /// is a word somebody said, and for a preview of a take that is still being spoken.
    var recognizeOnly = false

    static let recognizeOnly = PhoneSyncComputeOptions(enablePolish: false, recognizeOnly: true)

    /// The LLM punctuates, capitalizes and removes fillers, so it only runs while the iPhone
    /// wants all three: a polish that undid a switch that is off would be a bug. The same rule
    /// the iPhone applies to its own rewrite.
    var wantsPolish: Bool {
        enablePolish && formatting.removeFillers && formatting.spokenPunctuation && formatting.capitalizeSentences
    }
}

struct PhoneSyncTranscribeJob: Sendable {
    /// 16 kHz mono.
    var samples: [Float]
    var options = PhoneSyncComputeOptions()
    /// The language the iPhone says was spoken, as a tag like `en` or `pt-BR`. The speech models
    /// this Mac has work the language out themselves, so today nothing reads it.
    var language: String?
    /// When the iPhone stops waiting. A polish that could not be done by then is not begun.
    var answerBy: Date?
    /// Asked before each step that takes the recognizer or the LLM. Throws when the job was
    /// stopped or a dictation has started on this Mac, so the step is never entered.
    var checkpoint: @Sendable () async throws -> Void = {}
}

struct PhoneSyncTranscribeOutput: Equatable, Sendable {
    var rawText: String
    var formattedText: String
    var asrModel: String
    var llmModel: String?
    var polishApplied = false
    var asrMs = 0
    var neuralMs = 0
    var polishMs = 0
}

struct PhoneSyncPolishJob: Equatable, Sendable {
    var text: String
    var style = DictationStyle.standard
}

struct PhoneSyncPolishOutput: Equatable, Sendable {
    var text: String
    var polished = false
    var llmModel: String?
}

struct PhoneSyncMeetingTitleJob: Equatable, Sendable {
    var transcript: String
}

struct PhoneSyncMeetingTitleOutput: Equatable, Sendable {
    var title: String?
    var llmModel: String?
}

/// Why this Mac could not do the work. Either way the iPhone falls back cleanly.
enum PhoneSyncComputeFailure: Error, Equatable {
    /// A dictation on this Mac has the recognizer.
    case busy
    /// The speech model is not loaded, or cannot take a second job.
    case unavailable
}

/// The app's side of compute offload. Until the app supplies the real thing, an engine has no
/// models and says so.
struct PhoneSyncComputeHost {
    /// The speech model is loaded. Cheap: `/v1/ping` asks.
    var isReady: @MainActor () -> Bool = { false }
    var status: () async -> PhoneSyncComputeStatus = { PhoneSyncComputeStatus() }
    /// A dictation is being recorded or transcribed on this Mac right now.
    var isInteractiveDictationActive: @MainActor () -> Bool = { false }
    /// The whole dictation pipeline for one take. Throws `PhoneSyncComputeFailure`, or
    /// `CancellationError` when a dictation on this Mac cut it short.
    var transcribe: (PhoneSyncTranscribeJob) async throws -> PhoneSyncTranscribeOutput = { _ in
        throw PhoneSyncComputeFailure.unavailable
    }
    var polish: (PhoneSyncPolishJob) async throws -> PhoneSyncPolishOutput = { job in
        PhoneSyncPolishOutput(text: job.text)
    }
    /// Names an iPhone's meeting. Throws `PhoneSyncComputeFailure.unavailable` without a local LLM.
    var meetingTitle: (PhoneSyncMeetingTitleJob) async throws -> PhoneSyncMeetingTitleOutput = { _ in
        throw PhoneSyncComputeFailure.unavailable
    }
    /// What this Mac's language model writes to an iPhone's prompt. Throws `PhoneSyncComputeFailure.unavailable` without one.
    /// It says what is written so far while it is at it.
    var chat: (PhoneSyncChatJob, @escaping @Sendable (String) -> Void) async throws -> (text: String, model: String?) = { _, _ in
        throw PhoneSyncComputeFailure.unavailable
    }
    /// An iPhone has begun a dictation this Mac will polish when it ends: starts the local LLM
    /// if it is cold. Best effort. Nobody waits for it, and it gives way to a dictation here.
    var prewarmPolish: () async -> Void = {}
    /// How long a request waits for this Mac to stop dictating before it is told `busy`.
    var busyWait: TimeInterval = PhoneSyncProtocol.computeBusyWait
    /// Where a compressed file is put for the moment it takes to open it.
    var temporaryDirectory: URL = FileManager.default.temporaryDirectory
}

/// The compute work in flight. There is one slot, shared by transcriptions and polishes: an
/// iPhone's job never runs beside another one, so two of them cannot hold the recognizer and
/// the LLM against a dictation on this Mac. The job in the slot is stopped the moment such a
/// dictation starts.
final class PhoneSyncComputeJobs: @unchecked Sendable {
    enum Kind: Hashable, Sendable {
        case transcribe
        case polish
        case meetingTitle
        /// A question to Makima.
        case chat
        /// A Quick Catch-Up asked for from an iPhone: the recognizer for audio not yet
        /// transcribed, then the LLM.
        case recap
        /// A look at a take that is still being spoken. Nobody waits for it, and it makes way
        /// for every other kind.
        case preview
    }

    private let lock = NSLock()
    private var running: (id: UUID, kind: Kind)?
    private var cancel: (() -> Void)?
    private var stopped = false

    /// Takes the slot, or nil when a job of either kind holds it.
    func begin(_ kind: Kind) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard running == nil else { return nil }
        let id = UUID()
        running = (id, kind)
        cancel = nil
        stopped = false
        return id
    }

    /// `begin`, for work that does not wait its turn: only a preview is called off for it, and
    /// waited for until it has let go.
    func beginPastPreview(_ kind: Kind) async -> UUID? {
        let started = Date()
        while true {
            if let id = begin(kind) { return id }
            guard current == .preview, Date().timeIntervalSince(started) < PhoneSyncProtocol.streamFinishWait,
                  !Task.isCancelled
            else { return nil }
            cancelPreview()
            try? await Task.sleep(for: .milliseconds(25), tolerance: .milliseconds(5))
        }
    }

    /// How to stop the job. Called at once when the job was already told to stop.
    func attach(_ id: UUID, cancel: @escaping () -> Void) {
        lock.lock()
        let holds = running?.id == id
        let already = holds && stopped
        if holds, !already { self.cancel = cancel }
        lock.unlock()
        if already { cancel() }
    }

    /// Frees the slot. True when the job was stopped for a dictation on this Mac.
    @discardableResult
    func end(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running?.id == id else { return false }
        let wasStopped = stopped
        running = nil
        cancel = nil
        stopped = false
        return wasStopped
    }

    /// The job was told to stop and has not let go of the slot yet.
    func isStopped(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running?.id == id && stopped
    }

    /// Stops the job in flight and returns how many jobs that was. The slot stays taken until
    /// the job has really let go of the recognizer and the LLM.
    @discardableResult
    func cancelAll() -> Int {
        lock.lock()
        guard running != nil, !stopped else {
            lock.unlock()
            return 0
        }
        stopped = true
        let stop = cancel
        cancel = nil
        lock.unlock()
        stop?()
        return 1
    }

    /// Stops the job `id`, and only it: a stream that was cancelled gives up the work it had
    /// under way. False when that job does not hold the slot, or was already told to stop.
    @discardableResult
    func cancel(_ id: UUID) -> Bool {
        lock.lock()
        guard running?.id == id, !stopped else {
            lock.unlock()
            return false
        }
        stopped = true
        let stop = cancel
        cancel = nil
        lock.unlock()
        stop?()
        return true
    }

    /// Stops the job in the slot if it is a preview. The slot is free once it has let go.
    func cancelPreview() {
        lock.lock()
        let id = running?.kind == .preview ? running?.id : nil
        lock.unlock()
        if let id { cancel(id) }
    }

    /// The kind of job in the slot, nil when it is free.
    var current: Kind? {
        lock.lock()
        defer { lock.unlock() }
        return running?.kind
    }

    var isIdle: Bool { current == nil }
    var isBusy: Bool { current != nil }
}

// MARK: - Audio

/// Turns what an iPhone sent into 16 kHz mono samples.
enum PhoneSyncAudioDecoder {
    enum Failure: Error, Equatable {
        /// Not audio this Mac can read.
        case invalid
        case tooShort
        case tooLong
        /// The temporary file could not be written. This Mac's problem, not the iPhone's.
        case storage
    }

    static let sampleRate = 16_000.0
    static let minSeconds = 0.05
    static let maxSeconds = PhoneSyncProtocol.maxComputeAudioSeconds
    /// The sample rates a file may claim. Outside these it is not a recording of speech, and a
    /// rate of 1 Hz would ask for a gigabyte to hold one block of it at 16 kHz.
    static let sourceSampleRates = 8_000.0...192_000.0
    /// The most frames one block of a conversion holds, on either side of it: 256 KB a channel.
    static let maxChunkFrames: AVAudioFrameCount = 65_536
    /// The most room set aside for samples before any are decoded: a minute. A file's header
    /// says how long it is, and a header can say anything.
    static let maxReservedSamples = 60 * 16_000

    /// How many frames to read and to write in one block of a conversion from `sourceRate` to
    /// 16 kHz. Neither is ever more than `maxChunkFrames`, whatever the rate, so no buffer is
    /// sized by a number that came out of a file.
    static func chunkFrames(sourceRate: Double) -> (input: AVAudioFrameCount, output: AVAudioFrameCount) {
        let slack = 1_024.0
        let ceiling = Double(maxChunkFrames)
        guard sourceRate.isFinite, sourceRate > 0 else { return (1, maxChunkFrames) }
        let ratio = sampleRate / sourceRate
        let input = min(16_384, max(1, ((ceiling - slack) / ratio).rounded(.down)))
        let output = min(ceiling, (input * ratio).rounded(.up) + slack)
        return (AVAudioFrameCount(input), AVAudioFrameCount(output))
    }

    static func decode(
        _ data: Data, format: PhoneSyncAudioFormat, temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> [Float] {
        switch format {
        case .pcm16k: return try pcm16k(data)
        case .m4a, .wav: return try file(data, pathExtension: format.rawValue, directory: temporaryDirectory)
        }
    }

    /// One piece of a stream as 16 kHz mono samples, held to `maxSeconds` before and while it
    /// is decoded. A piece may be shorter than anything worth recognizing: it is part of a take.
    static func decodeStream(
        _ data: Data, format: PhoneSyncStreamAudioFormat, sampleRate: Double?, maxSeconds: TimeInterval,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> [Float] {
        switch format {
        case .pcm16:
            return try pcm16(data, sampleRate: sampleRate ?? self.sampleRate, maxSeconds: maxSeconds)
        case .wav, .m4a:
            return try file(
                data, pathExtension: format.rawValue, directory: temporaryDirectory, minSeconds: 0,
                maxSeconds: maxSeconds)
        }
    }

    private static func check(
        frames: Int, sampleRate: Double, minSeconds: TimeInterval = PhoneSyncAudioDecoder.minSeconds,
        maxSeconds: TimeInterval = PhoneSyncAudioDecoder.maxSeconds
    ) throws {
        let seconds = Double(frames) / sampleRate
        guard frames > 0, seconds >= minSeconds else { throw Failure.tooShort }
        guard seconds <= maxSeconds else { throw Failure.tooLong }
    }

    /// Raw little-endian Int16 mono at `rate`, as 16 kHz samples. The rate is checked before
    /// anything is sized by it, and the length before anything is converted.
    static func pcm16(_ data: Data, sampleRate rate: Double, maxSeconds: TimeInterval) throws -> [Float] {
        guard data.count % 2 == 0, rate.isFinite, sourceSampleRates.contains(rate) else { throw Failure.invalid }
        let count = data.count / 2
        try check(frames: count, sampleRate: rate, minSeconds: 0, maxSeconds: maxSeconds)
        var words = [Int16](repeating: 0, count: count)
        _ = words.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        let samples = words.map { Float(Int16(littleEndian: $0)) / 32768 }
        return rate == sampleRate ? samples : try resample(samples, from: rate)
    }

    /// Where the converter's input block has got to in the samples it is fed from.
    private final class Cursor {
        var offset = 0
    }

    /// Mono samples at `rate` as 16 kHz, a block at a time: no buffer here is sized by the rate.
    static func resample(_ samples: [Float], from rate: Double) throws -> [Float] {
        guard sourceSampleRates.contains(rate),
              let source = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target)
        else { throw Failure.invalid }
        let (inputFrames, outputFrames) = chunkFrames(sourceRate: rate)
        let expected = Int((Double(samples.count) * sampleRate / rate).rounded(.up))
        var converted: [Float] = []
        converted.reserveCapacity(min(maxReservedSamples, expected + 1_024))
        let cursor = Cursor()
        while true {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outputFrames) else {
                throw Failure.invalid
            }
            var problem: NSError?
            let status = converter.convert(to: output, error: &problem) { _, inputStatus in
                let left = samples.count - cursor.offset
                guard left > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: inputFrames),
                      let channel = input.floatChannelData
                else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let frames = min(left, Int(inputFrames))
                samples.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    channel[0].update(from: base + cursor.offset, count: frames)
                }
                input.frameLength = AVAudioFrameCount(frames)
                cursor.offset += frames
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, problem == nil else { throw Failure.invalid }
            let frames = Int(output.frameLength)
            if frames > 0, let data = output.floatChannelData {
                converted.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames))
            }
            // Never more than was asked for, whatever the converter makes of its input.
            guard converted.count <= expected + Int(sampleRate) else { throw Failure.invalid }
            if status == .endOfStream || (frames == 0 && cursor.offset >= samples.count) { break }
        }
        return converted
    }

    /// Raw little-endian Int16 at 16 kHz mono: straight to samples, nothing touches the disk.
    static func pcm16k(_ data: Data) throws -> [Float] {
        guard data.count % 2 == 0 else { throw Failure.invalid }
        let count = data.count / 2
        try check(frames: count, sampleRate: sampleRate)
        var words = [Int16](repeating: 0, count: count)
        _ = words.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return words.map { Float(Int16(littleEndian: $0)) / 32768 }
    }

    /// A compressed or WAV file. `AVAudioFile` reads from a path, so the bytes go into a file
    /// only this user can read, and its name is removed as soon as the file is open: nothing
    /// an iPhone said is left on disk, whichever way this returns and even if Yap is killed
    /// halfway through. `written` is told where the file is while it still has a name (tests).
    static func file(
        _ data: Data, pathExtension: String, directory: URL,
        minSeconds: TimeInterval = PhoneSyncAudioDecoder.minSeconds,
        maxSeconds: TimeInterval = PhoneSyncAudioDecoder.maxSeconds, written: (URL) -> Void = { _ in }
    ) throws -> [Float] {
        let url = directory.appendingPathComponent("yap-compute-\(UUID().uuidString).\(pathExtension)")
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.storage }
        defer { unlink(url.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            throw Failure.storage
        }
        written(url)
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw Failure.invalid
        }
        unlink(url.path)
        return try resample(file, minSeconds: minSeconds, maxSeconds: maxSeconds)
    }

    /// What the converter's input block shares with the loop around it.
    private final class Feed {
        var ended = false
        var failed = false
    }

    /// Reads `file` to the end as 16 kHz mono, a block at a time.
    static func resample(
        _ file: AVAudioFile, minSeconds: TimeInterval = PhoneSyncAudioDecoder.minSeconds,
        maxSeconds: TimeInterval = PhoneSyncAudioDecoder.maxSeconds
    ) throws -> [Float] {
        let source = file.processingFormat
        let channels = Int(source.channelCount)
        // Before anything is allocated: the rate decides how big every buffer below is.
        guard sourceSampleRates.contains(source.sampleRate), (1...2).contains(channels), file.length >= 0 else {
            throw Failure.invalid
        }
        // The length is known before anything is decoded, so ten hours is refused at once.
        try check(
            frames: Int(file.length), sampleRate: source.sampleRate, minSeconds: minSeconds, maxSeconds: maxSeconds)
        // The rate changes here and the channels are averaged below, so a stereo file is the
        // mean of its two sides and never just the left one.
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: source.channelCount, interleaved: false),
            let converter = AVAudioConverter(from: source, to: target)
        else { throw Failure.invalid }

        let ratio = sampleRate / source.sampleRate
        let (inputFrames, outputFrames) = chunkFrames(sourceRate: source.sampleRate)
        let limit = Int(maxSeconds * sampleRate) + Int(sampleRate)
        var samples: [Float] = []
        samples.reserveCapacity(min(maxReservedSamples, Int((Double(file.length) * ratio).rounded(.up)) + 1_024))
        let feed = Feed()
        while true {
            // A job stopped for a dictation on this Mac stops decoding too.
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outputFrames) else {
                throw Failure.invalid
            }
            var problem: NSError?
            let status = converter.convert(to: output, error: &problem) { _, inputStatus in
                guard !feed.ended, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: inputFrames) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: inputFrames)
                } catch {
                    // Reading past the end throws on some files; anything else is a broken one.
                    feed.failed = file.framePosition < file.length
                    feed.ended = true
                }
                guard !feed.ended, input.frameLength > 0 else {
                    feed.ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, problem == nil, !feed.failed else { throw Failure.invalid }
            let frames = Int(output.frameLength)
            if frames > 0, let data = output.floatChannelData {
                if channels == 1 {
                    samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames))
                } else {
                    let left = UnsafeBufferPointer(start: data[0], count: frames)
                    let right = UnsafeBufferPointer(start: data[1], count: frames)
                    samples.append(contentsOf: zip(left, right).map { ($0 + $1) / 2 })
                }
            }
            // A file that holds more than its header said is still held to the limit, a block
            // at a time: it is never decoded whole and measured afterwards.
            guard samples.count <= limit else { throw Failure.tooLong }
            if status == .endOfStream || (status == .inputRanDry && feed.ended) || (frames == 0 && feed.ended) { break }
        }
        try check(frames: samples.count, sampleRate: sampleRate, minSeconds: minSeconds, maxSeconds: maxSeconds)
        return samples
    }
}

// MARK: - The pipeline on this Mac

/// Runs an iPhone's take through what a dictation on this Mac goes through: the warm
/// recognizer with this Mac's vocabulary, the formatter, the neural filler tagger and sentence
/// repairer, learned corrections, the local LLM, then replacements and snippets. The Mac's
/// screen plays no part: it has nothing to do with what was said to an iPhone.
enum PhoneSyncComputePipeline {
    /// What a job needs from the app, read in one turn of the main thread as the job starts.
    struct Context {
        var transcriber: Transcriber
        var config: Config
        var learned: LearnedRules
        var speakerTerms: [String]
        var personalTerms: [String]
    }

    /// The most words one LLM pass is given when a long text is polished a piece at a time.
    static let polishPieceWords = 300
    /// How long polishing a long text may take in all. What is left when it runs out stays as sent.
    static let longPolishBudget: TimeInterval = 20
    /// Where an iPhone's request waits in the local LLM's queue: behind everything this Mac
    /// asks for itself. `low` is the lowest `yap-mlx` knows (its name for `speculative`); a
    /// label it does not know, `background` among them, would count as `normal`.
    static let llmPriority = "low"
    /// The same for a dictation somebody is waiting for. It goes ahead of what this Mac does in
    /// the background (Ambient, meeting briefs, titles, covers: all `normal` or lower there). It
    /// is level with a dictation on this Mac, which stops an iPhone's work before it begins.
    static let dictationLLMPriority = "final"
    /// What is left of the time an iPhone waits, for the rest of the pipeline and the way back.
    static let answerMargin: TimeInterval = 0.5
    /// A polish with less time than this seldom comes to an end.
    static let minimumPolishTime: TimeInterval = 1

    /// When an iPhone that waits `budgetMs` from `started` gives up. Nil when it did not say.
    static func answerBy(budgetMs: Int?, from started: Date) -> Date? {
        guard let budgetMs, budgetMs > 0 else { return nil }
        return started.addingTimeInterval(min(Double(budgetMs) / 1000, 120))
    }

    /// How long a polish may take in all, for an iPhone that stops waiting at `answerBy`. Nil
    /// when there is too little time: the text then goes out as it is, and in time.
    static func polishAllowance(answerBy: Date?, now: Date = Date()) -> TimeInterval? {
        guard let answerBy else { return PhoneSyncProtocol.computePolishWait }
        let left = answerBy.timeIntervalSince(now) - answerMargin
        return left >= minimumPolishTime ? min(left, PhoneSyncProtocol.computePolishWait) : nil
    }

    static func milliseconds(since date: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(date) * 1000).rounded()))
    }

    /// What `yap.log` hears about a transcription. It is given numbers and nothing else, so
    /// nothing that was said can be in it.
    static func transcribeLogLine(
        audioSeconds: Double, words: Int, totalMs: Int, decodeMs: Int, asrMs: Int, neuralMs: Int, polishMs: Int
    ) -> String {
        "phone sync: compute transcribe \(String(format: "%.1f", audioSeconds))s audio → \(words) words in "
            + "\(totalMs)ms (decode=\(decodeMs)ms, asr=\(asrMs)ms, neural=\(neuralMs)ms, polish=\(polishMs)ms)"
    }

    /// The same for a polish.
    static func polishLogLine(words: Int, ms: Int, polished: Bool) -> String {
        "phone sync: compute polish \(words) words in \(ms)ms (\(polished ? "polished" : "unchanged"))"
    }

    /// The same for a meeting's title: whether there was one, never what it says.
    static func meetingTitleLogLine(words: Int, ms: Int, titled: Bool) -> String {
        "phone sync: compute meeting title \(words) words in \(ms)ms (\(titled ? "titled" : "no title"))"
    }

    static func status(model: ModelID?, asrReady: Bool, localPolish: Bool) async -> PhoneSyncComputeStatus {
        let configured = SpeechRewriter.currentBackend
        let active = await SpeechRewriter.shared.activeBackend
        return PhoneSyncComputeStatus(
            asrModel: model?.displayName ?? "", asrReady: asrReady,
            formatterReady: DisfluencyCleaner.shared.isAvailable, repairReady: SentenceRepairer.shared.isAvailable,
            llmModel: (active ?? configured)?.label, llmRunning: active != nil,
            llmInstalled: configured != nil && SpeechRewriter.isModelCachedOnDisk, llmEnabled: localPolish)
    }

    static func transcribe(_ job: PhoneSyncTranscribeJob, context: Context) async throws -> PhoneSyncTranscribeOutput {
        let config = context.config
        let learned = context.learned
        let profile = FileTranscription(
            config: config, arguments: [], extra: [], loadLearned: { learned },
            loadSpeakers: { context.speakerTerms }, loadPersonal: { context.personalTerms })
        let transcriber = context.transcriber

        let asrStarted = Date()
        var plan: VocabularyPlan?
        if !profile.specs.isEmpty, await transcriber.supportsVocabulary {
            plan = await transcriber.prepareVocabulary(
                specs: profile.specs, classBTriggers: profile.learned.classBTriggers)
        }
        try Task.checkCancellation()
        try await job.checkpoint()
        let transcript: Transcriber.Transcript
        do {
            transcript = try await transcriber.transcribeDetached(job.samples, plan: plan, names: profile.names)
        } catch is Transcriber.BusyWithLiveTake {
            throw PhoneSyncComputeFailure.busy
        }
        var output = PhoneSyncTranscribeOutput(
            rawText: transcript.text, formattedText: "", asrModel: transcriber.model.displayName,
            asrMs: milliseconds(since: asrStarted))
        try Task.checkCancellation()
        try await job.checkpoint()
        if job.options.recognizeOnly {
            output.formattedText = transcript.text
            return output
        }

        let neuralStarted = Date()
        let formatted = format(transcript, profile: profile, itn: config.enableITN, options: job.options.formatting)
        var text = formatted.text
        output.neuralMs = milliseconds(since: neuralStarted)
        try Task.checkCancellation()

        if job.options.wantsPolish, config.localPolish, !text.isEmpty {
            try await job.checkpoint()
            if let allowance = polishAllowance(answerBy: job.answerBy) {
                let polishStarted = Date()
                let polished = await polish(
                    text, style: job.options.style, hints: formatted.hints, wait: allowance,
                    isStrict: job.answerBy != nil, priority: dictationLLMPriority)
                output.polishApplied = polished != text
                text = polished
                output.polishMs = milliseconds(since: polishStarted)
                try Task.checkCancellation()
            } else {
                Log.info("phone sync: compute polish skipped (too little time left)")
            }
        }
        if config.localPolish { output.llmModel = await llmLabel() }

        // Replacements and snippets go last, as in a dictation on this Mac, so the LLM never
        // sees or rewrites an expansion.
        let replaceStarted = Date()
        output.formattedText = profile.replacements.apply(to: text)
        output.neuralMs += milliseconds(since: replaceStarted)
        return output
    }

    /// The text steps between the recognizer and the LLM.
    static func format(
        _ transcript: Transcriber.Transcript, profile: FileTranscription, itn: Bool, options: Formatter.Options
    ) -> (text: String, hints: [(heard: String, intended: String)]) {
        let processed = Dictation.process(
            from: transcript.text, format: true, screen: profile.vocabulary, inlineCode: false,
            learned: profile.learned, acoustic: transcript.acoustic, itn: itn, options: options)
        // The iPhone closes a take itself when it formats one (`YapTextFormatter.finish`), by its own switches.
        var text = processed.text
        if options.capitalizeSentences { text = Formatter.capitalizingPronoun(text) }
        if options.spokenPunctuation { text = Formatter.closingSentence(text, anyThreeWords: true) }
        return (text, processed.learned.hints.map { (heard: $0.heard, intended: $0.intended) })
    }

    /// The local LLM this Mac would polish with, running or not.
    static func llmLabel() async -> String? {
        if let active = await SpeechRewriter.shared.activeBackend { return active.label }
        return SpeechRewriter.currentBackend?.label
    }

    /// Starts the local LLM in the background if it is cold, and returns at once. Never downloads
    /// one, and does nothing for an engine that is running or on its way. `wanted` is asked again
    /// right before anything is launched.
    static func prewarmEngine(while wanted: @escaping @MainActor @Sendable () -> Bool) async {
        await SpeechRewriter.shared.prewarm(while: wanted)
    }

    /// Waits for the local LLM, starting it if it is cold, for at most `wait` seconds. False at
    /// once when there is no engine, or when its weights would have to be downloaded.
    static func engineReady(within wait: TimeInterval) async -> Bool {
        await SpeechRewriter.shared.ensureReady(maxWaitSeconds: wait, allowDownload: false)
    }

    /// One guarded LLM pass. A cold engine is started and waited for, for at most `wait`
    /// seconds; it keeps warming after that, so the next request finds it ready. Text the
    /// rewriter would leave alone anyway (under its five words, say) waits for nothing. The text
    /// comes back unchanged when there is no engine, when its weights would have to be
    /// downloaded, or when the edit fails the rewriter's checks.
    ///
    /// `isStrict`: `wait` is for the engine and the pass together. Otherwise an engine that took
    /// all of it still gets a moment for the pass.
    static func polish(
        _ text: String, style: DictationStyle, hints: [(heard: String, intended: String)] = [],
        wait: TimeInterval = PhoneSyncProtocol.computePolishWait, isStrict: Bool = false,
        priority: String = llmPriority,
        engineReady: (TimeInterval) async -> Bool = { await PhoneSyncComputePipeline.engineReady(within: $0) }
    ) async -> String {
        guard !Task.isCancelled, DictationRewriter.shouldPolish(text) else { return text }
        let started = Date()
        guard await engineReady(wait), !Task.isCancelled else { return text }
        let left = max(isStrict ? 0 : 1.5, wait - Date().timeIntervalSince(started))
        guard !isStrict || left >= minimumPolishTime / 2 else { return text }
        return await DictationRewriter.polish(
            text, style: style, hints: hints, timeoutSeconds: left, priority: priority,
            logsRejectedWords: false)
    }

    /// `POST /v1/compute/polish`: the same guarded pass over text an iPhone already has, a
    /// piece at a time when it is longer than one pass takes.
    static func polish(_ job: PhoneSyncPolishJob, localPolish: Bool) async -> PhoneSyncPolishOutput {
        guard localPolish else { return PhoneSyncPolishOutput(text: job.text) }
        let result = await polishLong(job.text, budget: longPolishBudget) { piece in
            await polish(piece, style: job.style)
        }
        return PhoneSyncPolishOutput(text: result.text, polished: result.changed, llmModel: await llmLabel())
    }

    /// `POST /v1/compute/meeting-title`: the title this Mac would give a meeting of its own, with
    /// the same prompt and the same checks. Never downloads a model for it, and waits in the
    /// LLM's queue behind everything this Mac asks for itself.
    static func meetingTitle(
        _ job: PhoneSyncMeetingTitleJob, keepServerWarm: Bool
    ) async throws -> PhoneSyncMeetingTitleOutput {
        guard SpeechRewriter.isEngineAvailable, SpeechRewriter.isModelCachedOnDisk else {
            throw PhoneSyncComputeFailure.unavailable
        }
        guard let excerpt = MeetingTitleGenerator.buildContextExcerpt(transcript: job.transcript) else {
            return PhoneSyncMeetingTitleOutput()
        }
        let title = await MeetingTitleGenerator.generate(
            excerpt: excerpt, keepServerWarm: keepServerWarm, timeoutSeconds: 6,
            maxWaitSeconds: PhoneSyncProtocol.computeTitleWait, allowDownload: false, priority: llmPriority)
        try Task.checkCancellation()
        return PhoneSyncMeetingTitleOutput(title: title, llmModel: await llmLabel())
    }

    /// `POST /v1/compute/chat`, with the model that is on this Mac's disk. Never downloads one.
    ///
    /// - Parameter onText: what is written so far, while it is being written.
    static func chat(
        _ job: PhoneSyncChatJob, keepServerWarm: Bool, onText: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> (text: String, model: String?) {
        guard SpeechRewriter.isEngineAvailable, SpeechRewriter.isModelCachedOnDisk,
              await MeetingTitleServerLease.shared.acquire(
                  keepServerWarm: keepServerWarm, maxWaitSeconds: PhoneSyncProtocol.computeTitleWait, allowDownload: false)
        else { throw PhoneSyncComputeFailure.unavailable }
        let text = await SpeechRewriter.shared.completeStreaming(
            messages: job.messages, maxTokens: job.maxTokens, temperature: job.temperature, timeoutSeconds: PhoneSyncChatRequest.timeout,
            priority: llmPriority, onText: onText)
        let model = await llmLabel()
        await MeetingTitleServerLease.shared.release()
        try Task.checkCancellation()
        guard let text else { throw PhoneSyncComputeFailure.unavailable }
        return (text, model)
    }

    /// Polishes text of any length: line by line, and a long line a few sentences at a time,
    /// so line breaks stay where they were. Stops asking when `budget` runs out or the task is
    /// cancelled; what was not reached stays as it was sent.
    static func polishLong(
        _ text: String, budget: TimeInterval, pieceWords: Int = polishPieceWords,
        polish: (String) async -> String
    ) async -> (text: String, changed: Bool) {
        let deadline = Date().addingTimeInterval(budget)
        var changed = false
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            guard line.contains(where: { !$0.isWhitespace }) else {
                lines.append(line)
                continue
            }
            var done: [String] = []
            for piece in pieces(of: line, limit: pieceWords) {
                guard Date() < deadline, !Task.isCancelled else {
                    done.append(piece)
                    continue
                }
                let polished = await polish(piece)
                if polished != piece { changed = true }
                done.append(polished)
            }
            lines.append(done.joined(separator: " "))
        }
        return (lines.joined(separator: "\n"), changed)
    }

    /// `line` whole when it is short enough, otherwise cut after the last sentence that ends
    /// within every `limit` words (or at `limit` words, when a sentence runs longer than that).
    static func pieces(of line: String, limit: Int) -> [String] {
        let words = line.split(whereSeparator: \.isWhitespace)
        guard limit > 0, words.count > limit else { return [line] }
        var pieces: [String] = []
        var start = 0
        while words.count - start > limit {
            let window = words[start..<(start + limit)]
            let sentenceEnd = window.lastIndex { word in word.last.map { ".!?…".contains($0) } ?? false }
            let cut = sentenceEnd.map { $0 + 1 } ?? (start + limit)
            pieces.append(words[start..<cut].joined(separator: " "))
            start = cut
        }
        if start < words.count { pieces.append(words[start...].joined(separator: " ")) }
        return pieces
    }
}

// MARK: - Streams (shared with the iPhone's `YapPeerSyncClient`)

// An iPhone that records a dictation, an Ambient episode or a meeting can send its audio here
// a piece at a time and never run a speech model of its own. A dictation gathers on this Mac
// until the iPhone says it is finished; an Ambient or meeting piece is recognized as it arrives
// and dropped, so hours of it hold nothing here. Every piece is small, every stream is bounded,
// and one nobody finishes is forgotten by itself.

/// What a stream is for, which decides whether its audio gathers.
enum PhoneSyncStreamMode: String, CaseIterable, Sendable {
    /// Gathers until `finish`, then goes through the dictation pipeline once, whole.
    case dictation
    /// Each piece is a stretch of speech: recognized at once, never kept.
    case ambient
    case meeting

    var gathers: Bool { self == .dictation }
}

/// How `audioBase64` in a piece of a stream is encoded.
enum PhoneSyncStreamAudioFormat: String, CaseIterable, Sendable {
    /// Raw mono little-endian Int16 samples at the request's `sampleRate`, no header.
    case pcm16
    case wav
    /// AAC in an MPEG-4 file.
    case m4a

    /// `pcm16k`, the name `/v1/compute/transcribe` gives the same samples at 16 kHz, is taken too.
    init?(wire: String) {
        let name = wire.lowercased()
        if let format = PhoneSyncStreamAudioFormat(rawValue: name) {
            self = format
        } else if name == PhoneSyncAudioFormat.pcm16k.rawValue {
            self = .pcm16
        } else {
            return nil
        }
    }
}

/// `POST /v1/compute/stream/chunk` body. `isSpeech` is the only field that may be left out.
struct PhoneSyncStreamChunkRequest: Decodable, Equatable, Sendable {
    var sessionId: String
    /// Counts up within a stream. One at or below the last one taken is acknowledged and ignored.
    var seq: Int
    var mode: String
    var format: String
    var sampleRate: Double?
    var audioBase64: String
    /// What the iPhone's own voice detector made of this piece. False means nobody spoke, so
    /// nothing is recognized for it.
    var isSpeech: Bool?
}

/// `POST /v1/compute/stream/chunk` reply for a dictation: the piece was added.
struct PhoneSyncStreamDictationChunk: Codable, Equatable, Sendable {
    var sessionId: String
    var seq: Int
    /// What the take so far read as when this Mac last had a moment to look: the piece itself is
    /// answered without waiting for that. Empty until then, and never the last word: `finish`
    /// recognizes the whole take again.
    var partialText: String
    /// Bytes of audio this piece added. Zero for one sent twice.
    var acceptedBytes: Int
    var bufferedSeconds: Double
    /// True for a piece this Mac already had. Left out otherwise.
    var duplicate: Bool?
}

/// `POST /v1/compute/stream/chunk` reply for Ambient or a meeting: what the piece said.
struct PhoneSyncStreamSpeechChunk: Codable, Equatable, Sendable {
    var sessionId: String
    var seq: Int
    var text: String
    var durationSeconds: Double
    var elapsedMs: Int
    /// True for a piece this Mac already had. Left out otherwise.
    var duplicate: Bool?
}

/// `POST /v1/compute/stream/finish` body. Only `sessionId` and `mode` are required.
struct PhoneSyncStreamFinishRequest: Decodable, Equatable, Sendable {
    var sessionId: String
    var mode: String
    /// False for the recognizer's words as they are. Otherwise the whole dictation pipeline.
    var applyPolish: Bool?
    var language: String?
    /// How long the iPhone still waits for the answer, from when it sent this. Left out by one
    /// that does not say.
    var budgetMs: Int?
}

/// `POST /v1/compute/stream/finish` reply. The stream is gone whatever this says. The iPhone
/// reads it as `YapComputeStreamFinishResponse`, where `polishedText` and `modelUsed` may be
/// `null` and a `polishedText` that is there means the LLM had the last word.
struct PhoneSyncStreamFinishResponse: Codable, Equatable, Sendable {
    /// Where the time went, in milliseconds.
    struct Timings: Codable, Equatable, Sendable {
        /// For the compute slot, a preview letting go of it included.
        var wait: Int
        var asr: Int
        var neural: Int
        var polish: Int
        var total: Int
    }

    var sessionId: String
    /// The recognizer's words.
    var rawText: String
    /// What the local LLM made of them. Nil unless it was asked to and changed the text: never
    /// the recognizer's words again, or the iPhone could not tell whether polish ran.
    var polishedText: String?
    /// The speech model, and the local LLM after a `+` when it changed the text. Nil when no
    /// model was asked, as for a take with nothing in it.
    var modelUsed: String?
    var elapsedMs: Int
    var audioSeconds: Double
    var polishApplied: Bool
    /// Left out when nothing was recognized.
    var timingsMs: Timings?

    /// Writes `polishedText` and `modelUsed` as `null` rather than leaving them out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(rawText, forKey: .rawText)
        try c.encode(polishedText, forKey: .polishedText)
        try c.encode(modelUsed, forKey: .modelUsed)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(audioSeconds, forKey: .audioSeconds)
        try c.encode(polishApplied, forKey: .polishApplied)
        try c.encodeIfPresent(timingsMs, forKey: .timingsMs)
    }

    /// What a finished take is told. `output` nil is a take with nothing in it. `polishedText`
    /// is there only when polish was asked for and the LLM changed the text.
    static func make(
        sessionId: String, output: PhoneSyncTranscribeOutput?, applyPolish: Bool, elapsedMs: Int, audioSeconds: Double,
        waitMs: Int = 0
    ) -> PhoneSyncStreamFinishResponse {
        let polished = applyPolish && output?.polishApplied == true
        var models: [String] = []
        if let asr = output?.asrModel, !asr.isEmpty { models.append(asr) }
        if polished, let llm = output?.llmModel, !llm.isEmpty { models.append(llm) }
        return PhoneSyncStreamFinishResponse(
            sessionId: sessionId, rawText: output?.rawText ?? "", polishedText: polished ? output?.formattedText : nil,
            modelUsed: models.isEmpty ? nil : models.joined(separator: " + "), elapsedMs: elapsedMs,
            audioSeconds: audioSeconds, polishApplied: polished,
            timingsMs: output.map {
                Timings(wait: waitMs, asr: $0.asrMs, neural: $0.neuralMs, polish: $0.polishMs, total: elapsedMs)
            })
    }
}

/// `POST /v1/compute/stream/cancel` body.
struct PhoneSyncStreamCancelRequest: Decodable, Equatable, Sendable {
    var sessionId: String
}

/// `POST /v1/compute/stream/cancel` reply. `cancelled` false means there was nothing to cancel.
struct PhoneSyncStreamCancelResponse: Codable, Equatable, Sendable {
    var sessionId: String
    var cancelled: Bool
}

enum PhoneSyncStream {
    /// A stream's name as the iPhone chose it: letters, digits, `-` and `_` (a UUID is one),
    /// at most 64 of them. Anything else is refused, never cleaned up into something it was not.
    static func sessionID(_ raw: String) -> String? {
        let bytes = raw.utf8
        guard !bytes.isEmpty, bytes.count <= PhoneSyncProtocol.maxStreamSessionIDLength,
              bytes.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                      || byte == 0x2D || byte == 0x5F
              })
        else { return nil }
        return raw
    }

    /// A language tag like `en` or `pt-BR`, or nil for anything that is not one.
    static func language(_ raw: String) -> String? {
        let bytes = raw.utf8
        guard (2...35).contains(bytes.count),
              bytes.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                      || byte == 0x2D
              })
        else { return nil }
        return raw
    }

    static func seconds(_ samples: Int) -> Double {
        (Double(samples) / PhoneSyncAudioDecoder.sampleRate * 100).rounded() / 100
    }

    /// What `yap.log` hears when a stream ends. Numbers and nothing else.
    static func finishLogLine(mode: PhoneSyncStreamMode, audioSeconds: Double, words: Int, ms: Int) -> String {
        "phone sync: stream \(mode.rawValue) finished \(String(format: "%.1f", audioSeconds))s audio → "
            + "\(words) words in \(ms)ms"
    }

    /// Where the time of a finished dictation went.
    static func stagesLogLine(_ timings: PhoneSyncStreamFinishResponse.Timings) -> String {
        "phone sync: stream dictation stages wait=\(timings.wait)ms asr=\(timings.asr)ms "
            + "neural=\(timings.neural)ms polish=\(timings.polish)ms total=\(timings.total)ms"
    }

    /// The same for one Ambient or meeting piece.
    static func chunkLogLine(mode: PhoneSyncStreamMode, audioSeconds: Double, words: Int, ms: Int) -> String {
        "phone sync: stream \(mode.rawValue) piece \(String(format: "%.1f", audioSeconds))s audio → "
            + "\(words) words in \(ms)ms"
    }
}

/// The streams this Mac holds: at most `maxSessions` of them, each an iPhone's own, each bounded,
/// and each dropped after `idleTimeout` with nobody adding to it. Audio is the only thing here
/// worth anything, and it is in exactly one place at a time: a stream's buffer, or the one job
/// finishing it.
final class PhoneSyncStreamStore: @unchecked Sendable {
    /// A stream belongs to the iPhone that started it. Another paired iPhone that guesses its
    /// name finds nothing under it.
    struct Key: Hashable, Sendable {
        var deviceId: String
        var sessionId: String
    }

    /// What a stream has taken so far, as a request finds it.
    struct State: Equatable, Sendable {
        var lastSeq: Int?
        var bufferedSamples = 0
        var partialText = ""
        /// What the last Ambient or meeting piece said, for that piece sent again.
        var lastReply: Reply?
    }

    struct Reply: Equatable, Sendable {
        var text: String
        var seconds: Double
    }

    struct Ticket: Sendable {
        /// Which stream of this name: a new one under an old name has another.
        var token: UUID
        var state: State
    }

    enum Opened {
        case stream(Ticket)
        /// The stream is there, and is of another kind.
        case wrongMode
        /// `maxSessions` streams are held already.
        case full
        /// This Mac is dictating. No stream was started, and none was touched.
        case dictating
    }

    enum Appended: Equatable {
        /// `isFirstAcceptedChunk` is true for one piece of a stream and no other, however many
        /// arrive at once: it is settled in the step that adds the piece.
        case added(State, previewDue: Bool, isFirstAcceptedChunk: Bool)
        case duplicate(State)
        /// The stream would hold more than `maxSeconds`. Nothing was added.
        case tooLong
        /// The stream was cancelled, finished or dropped meanwhile.
        case gone
        /// This Mac is dictating. Nothing was added.
        case dictating
    }

    enum Recorded: Equatable {
        case kept
        /// The stream was cancelled, finished or dropped meanwhile.
        case gone
        /// This Mac is dictating. Nothing was kept.
        case dictating
    }

    enum Taken {
        /// The stream's audio, now only here, and the job it had under way.
        case stream(samples: [Float], job: UUID?)
        case wrongMode
        case missing
        /// This Mac is dictating: the stream was dropped instead, its audio overwritten. The job
        /// it had under way is the caller's to stop.
        case dictating(job: UUID?)
    }

    /// Whether this Mac is dictating, as the steps that take a piece or end a stream ask it:
    /// with the lock held, so the look and the step are one, and nothing else happens to a
    /// stream between them. The engine asks from the main actor, where a dictation begins.
    typealias Dictating = () -> Bool

    private final class Session {
        let token = UUID()
        let mode: PhoneSyncStreamMode
        var samples: [Float] = []
        var state = State()
        /// How much of `samples` the preview in `state.partialText` has read.
        var previewedSamples = 0
        /// What previews made of the first `settledSamples`. That audio is not read for one again.
        var settledText = ""
        var settledSamples = 0
        /// A preview is reading this stream.
        var isPreviewing = false
        /// Somebody spoke in the newest piece. An iPhone that is only sending what it has left
        /// says nobody did, and no preview is begun for it.
        var wantsPreview = false
        var touchedAt: Date
        /// Requests working on this stream right now. One with any is not dropped as idle.
        var requests = 0
        /// The compute job a request has under way for it.
        var job: UUID?

        init(mode: PhoneSyncStreamMode, now: Date) {
            self.mode = mode
            touchedAt = now
        }

        /// Overwrites the audio before letting go of it. The buffer is this stream's alone
        /// (a preview reads a copy of its own), so nothing is copied to do it.
        func wipe() {
            samples.withUnsafeMutableBufferPointer { buffer in
                buffer.update(repeating: 0)
            }
            samples = []
            state = State()
            previewedSamples = 0
            settledText = ""
            settledSamples = 0
            wantsPreview = false
        }
    }

    let maxSessions: Int
    let idleTimeout: TimeInterval
    let maxSamples: Int
    private let now: () -> Date
    private let lock = NSLock()
    private var sessions: [Key: Session] = [:]
    /// Streams being finished: out of `sessions`, their audio with the one job that has it. Each
    /// still counts as one of `maxSessions` until that job is done, so finishing a stream is
    /// not a way to hold more audio here than two streams' worth.
    private var finishing: [Key: UUID?] = [:]
    /// Streams cancelled while they were being finished.
    private var cancelledFinishes: Set<Key> = []
    private var sweepPending = false

    init(
        now: @escaping () -> Date = Date.init, maxSessions: Int = PhoneSyncProtocol.maxStreamSessions,
        idleTimeout: TimeInterval = PhoneSyncProtocol.streamIdleTimeout,
        maxSeconds: TimeInterval = PhoneSyncProtocol.maxStreamDictationSeconds
    ) {
        self.now = now
        self.maxSessions = maxSessions
        self.idleTimeout = idleTimeout
        maxSamples = Int(maxSeconds * PhoneSyncAudioDecoder.sampleRate)
    }

    // MARK: Reading (tests, and the log)

    /// How many streams are held, the ones being finished included.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count + finishing.count
    }

    /// Samples held in every stream's buffer together.
    var bufferedSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.reduce(0) { $0 + $1.samples.count }
    }

    func state(of key: Key) -> State? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[key]?.state
    }

    /// Whether the stream a request was working on is still there, and still that one.
    func holds(_ key: Key, token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions[key]?.token == token
    }

    // MARK: A request's turn

    /// Finds the stream or starts it, and counts the request as working on it until `close`.
    /// Streams nobody touched for `idleTimeout` are dropped first, so one of them never keeps
    /// a new one out. With this Mac dictating no stream is started and none is touched.
    func open(_ key: Key, mode: PhoneSyncStreamMode, unless dictating: Dictating = { false }) -> Opened {
        let now = now()
        lock.lock()
        defer { lock.unlock() }
        guard !dictating() else { return .dictating }
        evictLocked(now: now)
        if let session = sessions[key] {
            guard session.mode == mode else { return .wrongMode }
            session.requests += 1
            session.touchedAt = now
            return .stream(Ticket(token: session.token, state: session.state))
        }
        // A stream being finished under this name is still that stream until it is done.
        guard finishing[key] == nil, sessions.count + finishing.count < maxSessions else { return .full }
        let session = Session(mode: mode, now: now)
        session.requests = 1
        sessions[key] = session
        scheduleSweepLocked()
        return .stream(Ticket(token: session.token, state: session.state))
    }

    /// The request is done with the stream. One that never took a piece (its first was refused)
    /// is not kept: a stream exists from the first piece this Mac accepted.
    func close(_ key: Key, token: UUID) {
        let now = now()
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[key], session.token == token else { return }
        session.requests = max(0, session.requests - 1)
        session.touchedAt = now
        if session.requests == 0, session.state.lastSeq == nil {
            session.wipe()
            sessions[key] = nil
        }
    }

    /// Adds a piece to a dictation, unless it was sent before, there is no room for it, or this
    /// Mac is dictating: then nothing is added, and nothing about the stream changes.
    func append(
        _ key: Key, token: UUID, seq: Int, samples: [Float], isSpeech: Bool = true,
        unless dictating: Dictating = { false }
    ) -> Appended {
        lock.lock()
        defer { lock.unlock() }
        guard !dictating() else { return .dictating }
        guard let session = sessions[key], session.token == token else { return .gone }
        if let last = session.state.lastSeq, seq <= last { return .duplicate(session.state) }
        guard session.samples.count + samples.count <= maxSamples else { return .tooLong }
        let isFirst = session.state.lastSeq == nil
        let count = session.samples.count + samples.count
        if count > session.samples.capacity {
            // A minute at a time. Left to itself the buffer doubles, and one of ten minutes
            // would take up the room of twenty.
            session.samples.reserveCapacity(min(maxSamples, count + Int(60 * PhoneSyncAudioDecoder.sampleRate)))
        }
        session.samples.append(contentsOf: samples)
        session.state.lastSeq = seq
        session.state.bufferedSamples = session.samples.count
        session.wantsPreview = isSpeech
        return .added(session.state, previewDue: previewIsDue(session), isFirstAcceptedChunk: isFirst)
    }

    /// Enough was said since the last preview for another.
    private func previewIsDue(_ session: Session) -> Bool {
        let unread = session.samples.count - session.previewedSamples
        return session.wantsPreview
            && Double(unread) >= PhoneSyncProtocol.streamPreviewSeconds * PhoneSyncAudioDecoder.sampleRate
    }

    /// The stretch of a dictation one preview reads.
    struct PreviewWindow: Equatable, Sendable {
        /// Its own memory, so the stream's buffer stays the stream's alone and can be overwritten
        /// in place when it is dropped.
        var samples: [Float]
        /// Where it ends in the take.
        var end: Int
        /// The window is full. What it says is settled, and the next one begins where it ends.
        var isFull: Bool
    }

    /// The next preview's audio: what was said since the last full window, and never more than
    /// `streamPreviewWindowSeconds`. Nil when no preview is due or one is under way. Whoever takes
    /// it gives it back with `endPreview`.
    func beginPreview(_ key: Key, token: UUID) -> PreviewWindow? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[key], session.token == token, !session.isPreviewing, previewIsDue(session)
        else { return nil }
        let limit = Int(PhoneSyncProtocol.streamPreviewWindowSeconds * PhoneSyncAudioDecoder.sampleRate)
        let start = session.settledSamples
        let isFull = session.samples.count - start >= limit
        let end = isFull
            ? Self.quietestCut(in: session.samples, from: start, limit: start + limit) : session.samples.count
        session.isPreviewing = true
        return PreviewWindow(
            samples: session.samples.withUnsafeBufferPointer { Array($0[start..<end]) }, end: end, isFull: isFull)
    }

    /// The preview is over, with what it read or nil. False when the stream is gone.
    @discardableResult
    func endPreview(_ key: Key, token: UUID, window: PreviewWindow, text: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[key], session.token == token else { return false }
        session.isPreviewing = false
        guard let text else { return true }
        let words = [session.settledText, text].filter { !$0.isEmpty }.joined(separator: " ")
        session.previewedSamples = window.end
        session.state.partialText = words
        if window.isFull {
            session.settledText = words
            session.settledSamples = window.end
        }
        return true
    }

    /// The middle of the quietest tenth of a second in the last quarter of `start..<limit`, so
    /// that a window does not end in the middle of a word when it can be helped.
    static func quietestCut(in samples: [Float], from start: Int, limit: Int) -> Int {
        let frame = Int(PhoneSyncAudioDecoder.sampleRate / 10)
        var best = (energy: Float.infinity, cut: limit)
        var at = limit - (limit - start) / 4
        samples.withUnsafeBufferPointer { buffer in
            while at + frame <= limit {
                var energy: Float = 0
                for index in at..<(at + frame) { energy += buffer[index] * buffer[index] }
                if energy < best.energy { best = (energy, at + frame / 2) }
                at += frame
            }
        }
        return best.cut
    }

    /// Remembers what an Ambient or meeting piece said, so the same piece sent again is
    /// answered without being recognized again. Not while this Mac is dictating: then the piece
    /// is not counted, and nothing about the stream changes.
    func record(
        _ key: Key, token: UUID, seq: Int, reply: Reply, unless dictating: Dictating = { false }
    ) -> Recorded {
        lock.lock()
        defer { lock.unlock() }
        guard !dictating() else { return .dictating }
        guard let session = sessions[key], session.token == token else { return .gone }
        if let last = session.state.lastSeq, seq <= last { return .kept }
        session.state.lastSeq = seq
        session.state.lastReply = reply
        return .kept
    }

    /// The last look before an answer that takes nothing new (a piece this Mac already has, the
    /// end of a stream): false when this Mac is dictating.
    func mayAnswer(unless dictating: Dictating) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !dictating()
    }

    /// Notes the compute job a request started for the stream, so cancelling the stream stops
    /// it. False when the stream is gone: the job is the caller's to give back.
    func beginWork(_ key: Key, token: UUID, job: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[key], session.token == token else { return false }
        session.job = job
        return true
    }

    func endWork(_ key: Key, token: UUID, job: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[key], session.token == token, session.job == job else { return }
        session.job = nil
    }

    // MARK: The end of a stream

    /// Takes the stream out, audio and all, in one step: from here on only the caller has it,
    /// and a piece that arrives late finds no stream to add to. The stream keeps its place
    /// among `maxSessions` until `finished`. With this Mac dictating there is no end to give
    /// the stream: it is dropped here and now, whatever kind it is.
    func take(_ key: Key, mode: PhoneSyncStreamMode, unless dictating: Dictating = { false }) -> Taken {
        let now = now()
        lock.lock()
        defer { lock.unlock() }
        guard !dictating() else { return .dictating(job: cancelLocked(key).job) }
        evictLocked(now: now)
        guard let session = sessions[key] else { return .missing }
        guard session.mode == mode else { return .wrongMode }
        sessions[key] = nil
        finishing[key] = .some(nil)
        let samples = session.samples
        session.samples = []
        return .stream(samples: samples, job: session.job)
    }

    /// The compute job finishing the stream, so cancelling the stream stops that too. False
    /// when the stream was cancelled before the job got its turn: the job is not to start.
    func setFinishJob(_ key: Key, job: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard finishing[key] != nil, !cancelledFinishes.contains(key) else { return false }
        finishing[key] = .some(job)
        return true
    }

    /// The stream was cancelled while it was being finished.
    func finishWasCancelled(_ key: Key) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledFinishes.contains(key)
    }

    /// The stream is finished and its audio let go of: its place is free.
    func finished(_ key: Key) {
        lock.lock()
        defer { lock.unlock() }
        finishing[key] = nil
        cancelledFinishes.remove(key)
    }

    /// Drops the stream and overwrites its audio. Returns whether there was one, and the
    /// compute job it had under way, for the caller to stop.
    func cancel(_ key: Key) -> (found: Bool, job: UUID?) {
        lock.lock()
        defer { lock.unlock() }
        return cancelLocked(key)
    }

    private func cancelLocked(_ key: Key) -> (found: Bool, job: UUID?) {
        if let session = sessions[key] {
            let job = session.job
            session.wipe()
            sessions[key] = nil
            return (true, job)
        }
        if let job = finishing[key] {
            cancelledFinishes.insert(key)
            return (true, job)
        }
        return (false, nil)
    }

    /// Drops every stream, as when compute offload is switched off. Returns the jobs to stop.
    func purge() -> [UUID] {
        lock.lock()
        defer { lock.unlock() }
        var jobs = sessions.values.compactMap(\.job) + finishing.values.compactMap { $0 }
        jobs = Array(Set(jobs))
        for session in sessions.values { session.wipe() }
        sessions.removeAll()
        cancelledFinishes.formUnion(finishing.keys)
        return jobs
    }

    /// Drops the streams nobody has touched for `idleTimeout`, and returns how many that was.
    @discardableResult
    func evictExpired() -> Int {
        let now = now()
        lock.lock()
        defer { lock.unlock() }
        return evictLocked(now: now)
    }

    @discardableResult
    private func evictLocked(now: Date) -> Int {
        let expired = sessions.filter { $0.value.requests == 0 && now.timeIntervalSince($0.value.touchedAt) >= idleTimeout }
        for (key, session) in expired {
            session.wipe()
            sessions[key] = nil
        }
        if !expired.isEmpty { Log.info("phone sync: dropped \(expired.count) idle stream(s)") }
        return expired.count
    }

    /// One look later on, so a stream its iPhone walked away from is dropped without anyone
    /// having to ask for anything. Scheduled only while there is a stream to drop.
    private func scheduleSweepLocked() {
        guard !sweepPending, !sessions.isEmpty else { return }
        sweepPending = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + idleTimeout + 0.5) { [weak self] in
            guard let self else { return }
            let now = self.now()
            self.lock.lock()
            self.sweepPending = false
            self.evictLocked(now: now)
            self.scheduleSweepLocked()
            self.lock.unlock()
        }
    }
}

// MARK: - Streams: the endpoints

extension PhoneSyncEngine {
    /// "Allow iPhone compute offload" is off: 503, and `disabled` for the iPhone to act on.
    static let streamDisabled = PhoneSyncHTTPResponse.computeError(
        503, "Compute offload is disabled on this Mac", code: "disabled")
    private static let streamCancelled = PhoneSyncHTTPResponse.computeError(
        409, "The stream was cancelled", code: "cancelled")
    private static let streamWrongMode = PhoneSyncHTTPResponse.computeError(
        409, "The stream was started in another mode", code: "mode_mismatch")
    private static let streamNotReady = PhoneSyncHTTPResponse.computeError(
        503, "The speech model is not ready on this Mac", code: "unavailable")

    /// `POST /v1/compute/stream/{chunk,finish,cancel}` from a paired iPhone.
    func computeStream(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        switch request.path {
        case PhoneSyncComputeRoute.streamChunk: return await streamChunk(request, device: device)
        case PhoneSyncComputeRoute.streamFinish: return await streamFinish(request, device: device)
        default: return streamCancel(request, device: device)
        }
    }

    /// Drops every stream and stops what was being done for them.
    func stopStreams() {
        for job in streams.purge() { computeJobs.cancel(job) }
    }

    private func streamKey(_ sessionId: String, device: PhoneSyncDevice) -> PhoneSyncStreamStore.Key {
        PhoneSyncStreamStore.Key(deviceId: device.deviceId.lowercased(), sessionId: sessionId)
    }

    private static func decodeFailure(_ error: Error) -> PhoneSyncHTTPResponse {
        switch error {
        case PhoneSyncAudioDecoder.Failure.tooShort:
            return .computeError(400, "The piece holds no audio", code: "audio_too_short")
        case PhoneSyncAudioDecoder.Failure.tooLong:
            let limit = Int(PhoneSyncProtocol.maxStreamChunkSeconds)
            return .computeError(400, "A piece is at most \(limit) seconds of audio", code: "audio_too_long")
        case PhoneSyncAudioDecoder.Failure.storage:
            Log.info("phone sync: stream piece failed (storage)")
            return .computeError(500, "Transcription failed on this Mac", code: "failed")
        default:
            return .computeError(400, "The audio could not be read", code: "invalid_audio")
        }
    }

    /// One piece of a stream. A dictation's is added to what the stream holds; an Ambient or
    /// meeting one is recognized now and dropped. Either way the audio is only in memory, and
    /// the log hears how long it was, never what was said.
    private func streamChunk(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard request.body.count <= PhoneSyncProtocol.maxStreamChunkBodyBytes else {
            return .computeError(413, "Request body is larger than 2 MB", code: "too_large")
        }
        let allowed = await MainActor.run {
            let config = host.readConfig()
            return (enabled: config.phoneSyncComputeEnabled, polishes: config.localPolish,
                    ready: host.compute.isReady(), dictating: host.compute.isInteractiveDictationActive())
        }
        guard allowed.enabled else {
            stopStreams()
            return Self.streamDisabled
        }
        guard var body = try? JSONDecoder().decode(PhoneSyncStreamChunkRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard let sessionId = PhoneSyncStream.sessionID(body.sessionId) else {
            return .computeError(400, "sessionId must be 1 to 64 letters, digits, - or _", code: "invalid_session")
        }
        guard body.seq >= 0 else {
            return .computeError(400, "seq must not be negative", code: "invalid_request")
        }
        guard let mode = PhoneSyncStreamMode(rawValue: body.mode.lowercased()) else {
            return .computeError(400, "Unsupported mode", code: "unsupported_mode")
        }
        guard let format = PhoneSyncStreamAudioFormat(wire: body.format) else {
            return .computeError(400, "Unsupported audio format", code: "unsupported_format")
        }
        // Before anything is decoded: the rate decides how much room the samples will take.
        if format == .pcm16 {
            guard let rate = body.sampleRate, rate.isFinite, rate == rate.rounded(),
                  PhoneSyncAudioDecoder.sourceSampleRates.contains(rate)
            else {
                return .computeError(
                    400, "pcm16 audio needs a sampleRate from 8000 to 192000", code: "invalid_request")
            }
        }
        guard !body.audioBase64.isEmpty else {
            return .computeError(400, "audioBase64 is empty", code: "invalid_audio")
        }
        // This Mac is dictating: no piece is taken, of any kind. Nothing is decoded, no stream is
        // started and none is added to. The iPhone still has the piece.
        guard !allowed.dictating else { return streamBusyDictating("\(mode.rawValue) piece") }
        guard allowed.ready else { return Self.streamNotReady }

        // The stream is found or started before the audio is decoded, so a third stream is
        // turned away without this Mac doing any work for it. Not by a Mac that began dictating
        // since it was asked above: none is started for a piece that will not be taken.
        let key = streamKey(sessionId, device: device)
        let ticket: PhoneSyncStreamStore.Ticket
        let opened = await beforeDictation { [streams] dictating in
            streams.open(key, mode: mode, unless: dictating)
        }
        switch opened {
        case .stream(let found): ticket = found
        case .dictating: return streamBusyDictating("\(mode.rawValue) piece")
        case .wrongMode: return Self.streamWrongMode
        case .full:
            Log.info("phone sync: stream declined (\(streams.maxSessions) held already)")
            return .computeError(503, "This Mac is already taking \(streams.maxSessions) streams", code: "busy")
        }
        defer { streams.close(key, token: ticket.token) }

        // A piece this Mac already has is acknowledged as it was, and nothing is decoded. Not by
        // a Mac that began dictating since it was asked above: that one answers `busy` here too.
        if let last = ticket.state.lastSeq, body.seq <= last {
            guard await beforeDictation({ [streams] dictating in streams.mayAnswer(unless: dictating) }) else {
                return streamBusyDictating("\(mode.rawValue) piece")
            }
            return Self.duplicate(sessionId: sessionId, seq: body.seq, mode: mode, state: ticket.state, started: started)
        }

        let encoded = body.audioBase64
        body.audioBase64 = ""
        let samples: [Float]
        let bytes: Int
        do {
            guard let audio = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !audio.isEmpty else {
                throw PhoneSyncAudioDecoder.Failure.invalid
            }
            bytes = audio.count
            samples = try PhoneSyncAudioDecoder.decodeStream(
                audio, format: format, sampleRate: body.sampleRate, maxSeconds: PhoneSyncProtocol.maxStreamChunkSeconds,
                temporaryDirectory: host.compute.temporaryDirectory)
        } catch {
            return Self.decodeFailure(error)
        }

        if mode.gathers {
            return await streamGather(
                key, ticket: ticket, sessionId: sessionId, body: body, samples: samples, bytes: bytes, started: started,
                polishes: allowed.polishes)
        }
        return await streamRecognize(
            key, ticket: ticket, sessionId: sessionId, mode: mode, body: body, samples: samples, started: started)
    }

    private static func duplicate(
        sessionId: String, seq: Int, mode: PhoneSyncStreamMode, state: PhoneSyncStreamStore.State, started: Date
    ) -> PhoneSyncHTTPResponse {
        if mode.gathers {
            return .json(200, PhoneSyncStreamDictationChunk(
                sessionId: sessionId, seq: seq, partialText: state.partialText, acceptedBytes: 0,
                bufferedSeconds: PhoneSyncStream.seconds(state.bufferedSamples), duplicate: true))
        }
        // The last piece sent again hears what it said. An older one was answered long ago.
        let reply = seq == state.lastSeq ? state.lastReply : nil
        return .json(200, PhoneSyncStreamSpeechChunk(
            sessionId: sessionId, seq: seq, text: reply?.text ?? "", durationSeconds: reply?.seconds ?? 0,
            elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started), duplicate: true))
    }

    /// Runs `step` on the main actor, and hands it the question of whether this Mac is dictating.
    /// A dictation begins on the main actor, so none can begin while `step` runs: what `step`
    /// does to a stream it does wholly before a dictation, or it finds the dictation and does
    /// nothing. Asking first and acting afterwards, from another thread, would leave a moment
    /// between the two for a dictation to begin in. Every step that takes a piece or ends a
    /// stream goes through here, so `busy` always means nothing was taken, and 200 always means
    /// this Mac was not dictating when it was.
    private func beforeDictation<T: Sendable>(
        _ step: @escaping @Sendable (_ dictating: PhoneSyncStreamStore.Dictating) -> T
    ) async -> T {
        await MainActor.run { step { self.host.compute.isInteractiveDictationActive() } }
    }

    /// This Mac is dictating, so a piece or the end of a stream is turned away: `busy`, at once,
    /// with nothing waited for. Whatever an iPhone still had under way here is stopped too, in
    /// case the dictation began without `interactiveDictationBegan` having been told.
    private func streamBusyDictating(_ what: String) -> PhoneSyncHTTPResponse {
        interactiveDictationBegan()
        Log.info("phone sync: stream \(what) declined (busy)")
        return Self.computeBusy
    }

    /// A dictation's piece: added to the stream and answered at once. The take so far is looked at
    /// afterwards, when this Mac has nothing else to do. A dictation on this Mac turns the piece away, as it does every other
    /// piece: asked again here, since decoding the audio took a moment, and in the one step that
    /// adds the piece, so a dictation cannot begin between the asking and the adding.
    ///
    /// With `polishes`, the first piece taken starts the LLM beside the stream, so it is warm by
    /// the time the iPhone lets go of the button.
    private func streamGather(
        _ key: PhoneSyncStreamStore.Key, ticket: PhoneSyncStreamStore.Ticket, sessionId: String,
        body: PhoneSyncStreamChunkRequest, samples: [Float], bytes: Int, started: Date, polishes: Bool
    ) async -> PhoneSyncHTTPResponse {
        let appended = await beforeDictation { [streams] dictating in
            streams.append(
                key, token: ticket.token, seq: body.seq, samples: samples, isSpeech: body.isSpeech != false,
                unless: dictating)
        }
        switch appended {
        case .dictating:
            return streamBusyDictating("dictation piece")
        case .gone:
            return Self.streamCancelled
        case .duplicate(let state):
            return Self.duplicate(sessionId: sessionId, seq: body.seq, mode: .dictation, state: state, started: started)
        case .tooLong:
            let limit = Int(PhoneSyncProtocol.maxStreamDictationSeconds)
            return .computeError(400, "A dictation stream holds at most \(limit) seconds", code: "audio_too_long")
        case .added(let state, let previewDue, let isFirstAcceptedChunk):
            if polishes, isFirstAcceptedChunk {
                let compute = host.compute
                Task(priority: .userInitiated) { await compute.prewarmPolish() }
            }
            // The iPhone sends its next piece when it has this answer, so nothing is waited for.
            if previewDue {
                Task.detached(priority: .utility) { [self] in await streamPreview(key, token: ticket.token) }
            }
            return .json(200, PhoneSyncStreamDictationChunk(
                sessionId: sessionId, seq: body.seq, partialText: state.partialText, acceptedBytes: bytes,
                bufferedSeconds: PhoneSyncStream.seconds(state.bufferedSamples)))
        }
    }

    /// Reads the end of the take so far for as long as there is more of it to read, if the one
    /// compute slot is free this instant. One at a time, since there is one slot. It never waits
    /// for that, runs below everything a person is waiting for, makes way for every other job, and
    /// is stopped the moment the stream is finished or a dictation starts on this Mac. The next
    /// piece's answer carries what it read.
    private func streamPreview(_ key: PhoneSyncStreamStore.Key, token: UUID) async {
        let compute = host.compute
        while let id = await admitCompute(.preview, wait: 0) {
            guard streams.beginWork(key, token: token, job: id), let window = streams.beginPreview(key, token: token)
            else {
                streams.endWork(key, token: token, job: id)
                computeJobs.end(id)
                return
            }
            let outcome = await runCompute(id, priority: .utility) { checkpoint in
                try await compute.transcribe(
                    PhoneSyncTranscribeJob(samples: window.samples, options: .recognizeOnly, checkpoint: checkpoint))
            }
            streams.endWork(key, token: token, job: id)
            var text: String?
            if case .finished(let output) = outcome {
                text = output.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard streams.endPreview(key, token: token, window: window, text: text), text != nil else { return }
        }
    }

    /// An Ambient or meeting piece: recognized now, with the one compute slot, and dropped. This
    /// Mac dictating means `busy` and nothing kept: the iPhone still has the piece, and sends it
    /// again or recognizes it itself. That holds for a piece nobody spoke in as much as for one
    /// the recognizer read: each is counted in the same step that asks whether this Mac is
    /// dictating, so none is answered by a Mac that began dictating after the piece arrived.
    private func streamRecognize(
        _ key: PhoneSyncStreamStore.Key, ticket: PhoneSyncStreamStore.Ticket, sessionId: String,
        mode: PhoneSyncStreamMode, body: PhoneSyncStreamChunkRequest, samples: [Float], started: Date
    ) async -> PhoneSyncHTTPResponse {
        let seconds = PhoneSyncStream.seconds(samples.count)
        func answer(_ text: String) async -> PhoneSyncHTTPResponse {
            let reply = PhoneSyncStreamStore.Reply(text: text, seconds: seconds)
            let recorded = await beforeDictation { [streams] dictating in
                streams.record(key, token: ticket.token, seq: body.seq, reply: reply, unless: dictating)
            }
            switch recorded {
            case .dictating:
                // Not counted: a stream this piece would have begun is not kept (`close`).
                return streamBusyDictating("\(mode.rawValue) piece")
            case .gone:
                return Self.streamCancelled
            case .kept:
                return .json(200, PhoneSyncStreamSpeechChunk(
                    sessionId: sessionId, seq: body.seq, text: text, durationSeconds: seconds,
                    elapsedMs: PhoneSyncComputePipeline.milliseconds(since: started)))
            }
        }
        // Nobody spoke, or there is too little to make a word of: nothing to ask the recognizer.
        if body.isSpeech == false || Double(samples.count) < PhoneSyncAudioDecoder.minSeconds * PhoneSyncAudioDecoder.sampleRate {
            return await answer("")
        }
        guard let id = await admitCompute(.transcribe) else {
            Log.info("phone sync: stream \(mode.rawValue) piece declined (busy)")
            return Self.computeBusy
        }
        guard streams.beginWork(key, token: ticket.token, job: id) else {
            computeJobs.end(id)
            return Self.streamCancelled
        }
        let compute = host.compute
        let outcome = await runCompute(id) { checkpoint in
            try await compute.transcribe(
                PhoneSyncTranscribeJob(samples: samples, options: .recognizeOnly, checkpoint: checkpoint))
        }
        streams.endWork(key, token: ticket.token, job: id)
        switch outcome {
        case .finished(let output):
            let text = output.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = await answer(text)
            if reply.status == 200 {
                Log.info(PhoneSyncStream.chunkLogLine(
                    mode: mode, audioSeconds: seconds, words: PhoneSyncText.wordCount(text),
                    ms: PhoneSyncComputePipeline.milliseconds(since: started)))
            }
            return reply
        case .interrupted:
            // Stopped because its stream was cancelled, or because this Mac started dictating.
            guard streams.holds(key, token: ticket.token) else { return Self.streamCancelled }
            Log.info("phone sync: stream \(mode.rawValue) piece \(Self.interruption())")
            return Self.computeBusy
        case .failed(let error):
            return Self.transcribeFailure(error)
        }
    }

    /// The end of a stream. The stream is taken out whole before anything else happens, so its
    /// audio is in one place, here, and is gone when this returns, whatever it returns. A
    /// dictation goes through the pipeline once, as a take sent whole would; an Ambient or
    /// meeting stream has nothing left to recognize, since each piece was answered as it came.
    private func streamFinish(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        let started = Date()
        let allowed = await MainActor.run {
            (enabled: host.readConfig().phoneSyncComputeEnabled, ready: host.compute.isReady())
        }
        guard allowed.enabled else {
            stopStreams()
            return Self.streamDisabled
        }
        guard let body = try? JSONDecoder().decode(PhoneSyncStreamFinishRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard let sessionId = PhoneSyncStream.sessionID(body.sessionId) else {
            return .computeError(400, "sessionId must be 1 to 64 letters, digits, - or _", code: "invalid_session")
        }
        guard let mode = PhoneSyncStreamMode(rawValue: body.mode.lowercased()) else {
            return .computeError(400, "Unsupported mode", code: "unsupported_mode")
        }
        var language: String?
        if let raw = body.language, !raw.isEmpty {
            guard let tag = PhoneSyncStream.language(raw) else {
                return .computeError(400, "language must be a tag like en or pt-BR", code: "invalid_request")
            }
            language = tag
        }

        let key = streamKey(sessionId, device: device)
        // This Mac is dictating: `busy` at once, without waiting for the dictation to end. The
        // stream is gone whatever a finish says, so its audio is overwritten and let go of.
        // Asked in the one step that takes the stream out, so a dictation cannot begin between
        // the asking and the taking.
        let taken = await beforeDictation { [streams] dictating in
            streams.take(key, mode: mode, unless: dictating)
        }
        let audio: PhoneSyncStreamAudio
        switch taken {
        case .dictating(let job):
            if let job { computeJobs.cancel(job) }
            return streamBusyDictating("finish")
        case .missing:
            return .computeError(404, "No such stream", code: "unknown_session")
        case .wrongMode:
            return Self.streamWrongMode
        case .stream(let samples, let job):
            audio = PhoneSyncStreamAudio(samples)
            // A preview still running for it gives the slot back to the take itself.
            if let job { computeJobs.cancel(job) }
        }
        defer {
            audio.discard()
            streams.finished(key)
        }

        let seconds = PhoneSyncStream.seconds(audio.count)
        let applyPolish = body.applyPolish != false
        var waitMs = 0
        func done(_ output: PhoneSyncTranscribeOutput?) async -> PhoneSyncHTTPResponse {
            // One last look, for every end there is: an empty take, a stream with nothing to
            // gather, a take the recognizer has just read. A dictation that began since the
            // stream was taken out means `busy`; the stream and its audio are gone either way.
            guard await beforeDictation({ [streams] dictating in streams.mayAnswer(unless: dictating) }) else {
                return streamBusyDictating("finish")
            }
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            Log.info(PhoneSyncStream.finishLogLine(
                mode: mode, audioSeconds: seconds, words: PhoneSyncText.wordCount(output?.formattedText ?? ""), ms: ms))
            let answer = PhoneSyncStreamFinishResponse.make(
                sessionId: sessionId, output: output, applyPolish: applyPolish, elapsedMs: ms, audioSeconds: seconds,
                waitMs: waitMs)
            if let timings = answer.timingsMs { Log.info(PhoneSyncStream.stagesLogLine(timings)) }
            return .json(200, answer)
        }
        // Nothing gathered, or nothing long enough to hold a word: an empty take, not an error.
        guard mode.gathers, Double(audio.count) >= PhoneSyncAudioDecoder.minSeconds * PhoneSyncAudioDecoder.sampleRate
        else { return await done(nil) }
        guard allowed.ready else { return Self.streamNotReady }
        let asked = Date()
        guard let id = await admitCompute(.transcribe, slotWait: PhoneSyncProtocol.streamFinishWait) else {
            Log.info("phone sync: stream finish declined (busy)")
            return Self.computeBusy
        }
        waitMs = PhoneSyncComputePipeline.milliseconds(since: asked)
        guard streams.setFinishJob(key, job: id) else {
            computeJobs.end(id)
            return Self.streamCancelled
        }

        let compute = host.compute
        let options = applyPolish ? PhoneSyncComputeOptions() : PhoneSyncComputeOptions.recognizeOnly
        let answerBy = PhoneSyncComputePipeline.answerBy(budgetMs: body.budgetMs, from: started)
        let outcome = await runCompute(id) { checkpoint async throws -> PhoneSyncTranscribeOutput in
            // The job takes the audio and nothing else keeps it, so it is gone when the job is.
            guard let samples = audio.take() else { throw CancellationError() }
            return try await compute.transcribe(
                PhoneSyncTranscribeJob(
                    samples: samples, options: options, language: language, answerBy: answerBy, checkpoint: checkpoint))
        }
        switch outcome {
        case .finished(let output):
            return await done(output)
        case .interrupted:
            guard !streams.finishWasCancelled(key) else { return Self.streamCancelled }
            Log.info("phone sync: stream finish \(Self.interruption())")
            return Self.computeBusy
        case .failed(let error):
            return Self.transcribeFailure(error)
        }
    }

    /// Drops a stream at once: its audio is overwritten and let go of, and whatever was being
    /// done for it is stopped. Answered even with compute offload switched off, since letting
    /// go of audio is never something to refuse.
    private func streamCancel(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncStreamCancelRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard let sessionId = PhoneSyncStream.sessionID(body.sessionId) else {
            return .computeError(400, "sessionId must be 1 to 64 letters, digits, - or _", code: "invalid_session")
        }
        let (found, job) = streams.cancel(streamKey(sessionId, device: device))
        if let job { computeJobs.cancel(job) }
        if found { Log.info("phone sync: stream cancelled") }
        return .json(200, PhoneSyncStreamCancelResponse(sessionId: sessionId, cancelled: found))
    }
}

/// The audio of a stream being finished. The job takes it and nothing else keeps it; if no job
/// ever does, it is overwritten and let go of here.
final class PhoneSyncStreamAudio: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float]?
    let count: Int

    init(_ samples: [Float]) {
        self.samples = samples
        count = samples.count
    }

    func take() -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        let taken = samples
        samples = nil
        return taken
    }

    func discard() {
        lock.lock()
        defer { lock.unlock() }
        samples?.withUnsafeMutableBufferPointer { buffer in
            buffer.update(repeating: 0)
        }
        samples = nil
    }
}
