import Foundation

// `POST /v1/compute/image`: a FLUX.2-Klein picture for an iPhone's sticker, Ambient card or
// meeting cover. Yap never draws people, and an iPhone's prompt is no exception.

// MARK: - Wire types

enum PhoneSyncImageStyle: String, Codable, CaseIterable, Sendable {
    case sticker
    case ambientCard
    case meetingCover

    /// What the style adds to a prompt. Sanitized along with it.
    var direction: String {
        switch self {
        case .sticker: return "one bold centered object, thick clean outline, flat saturated colour, plain dark ground"
        case .ambientCard: return "cinematic atmospheric scene, soft volumetric light, edge-to-edge square framing"
        case .meetingCover: return "editorial macro photography, sculptural materials, edge-to-edge square framing"
        }
    }
}

/// `POST /v1/compute/image` body. Only `prompt` is required.
struct PhoneSyncImageRequest: Decodable, Equatable, Sendable {
    var requestId: String?
    var prompt: String
    /// 1 to 4294967295. The same prompt, style and seed draw the same picture.
    var seed: UInt64?
    var style: String?
}

struct PhoneSyncImageResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var pngBase64: String
    var width: Int
    var height: Int
    var seed: UInt64
    var style: String
    var model: String
    var macName: String
    var elapsedMs: Int
}

// MARK: - The app's side

struct PhoneSyncImageJob: Equatable, Sendable {
    /// Already through `Flux2PromptSanitizer`.
    var prompt: String
    var seed: UInt64
}

struct PhoneSyncImageHost: Sendable {
    /// Returns a PNG.
    typealias ImageGenerator = @Sendable (PhoneSyncImageJob) async throws -> Data

    var state: PhoneSyncParityState.Provider = { PhoneSyncParityState() }
    var generate: ImageGenerator = { _ in throw PhoneSyncParityError.unavailable }

    static func live(state: @escaping PhoneSyncParityState.Provider) -> PhoneSyncImageHost {
        PhoneSyncImageHost(state: state, generate: generateLive)
    }

    static let generateLive: ImageGenerator = { job in
        do {
            // No destination of its own, so a render nobody waits for any more is stopped.
            let result = try await LocalImageGenerator.shared.generate(prompt: job.prompt, seed: job.seed)
            // The renderer leaves the picture and its palette behind. This one is the iPhone's.
            LocalImageGenerator.removeStagingArtifacts(for: result.outputURL)
            return result.pngData
        } catch let error as LocalImageGenerationError {
            // Never its description: it can carry what the renderer printed.
            switch error {
            case .modelNotDownloaded, .binaryUnavailable: throw PhoneSyncParityError.unavailable
            case .busyRecording, .resourceConstrained: throw PhoneSyncParityError.busy
            case .cancelled: throw CancellationError()
            case .generationFailed, .unreadableImage: throw PhoneSyncParityError.failed
            }
        }
    }
}

// MARK: - The endpoint

struct PhoneSyncComputeImageHandler: Sendable {
    static let model = "flux2-klein-4b"
    static let maxPromptCharacters = 500
    static let maxImageBytes = 8 * 1024 * 1024
    static let maxImageSide = 2_048
    /// Within the server's 120 seconds, with room for a worker that has to load its weights.
    static let timeout: TimeInterval = 100

    var host: PhoneSyncImageHost
    var macName: String
    /// One render at a time: whoever asks during one hears `busy`, and nothing queues.
    var jobs = PhoneSyncComputeJobs()
    var timeout = Self.timeout

    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        await PhoneSyncParityWorker.answer {
            let started = Date()
            let body = try PhoneSyncParityRequest.decode(
                PhoneSyncImageRequest.self, from: request, path: PhoneSyncParityRoute.image).get()
            var style = PhoneSyncImageStyle.sticker
            if let raw = body.style {
                guard let asked = PhoneSyncImageStyle(rawValue: raw) else {
                    throw PhoneSyncParityError.invalid("Unsupported style")
                }
                style = asked
            }
            let seed = body.seed ?? UInt64.random(in: 1...UInt64(UInt32.max))
            guard (1...UInt64(UInt32.max)).contains(seed) else {
                throw PhoneSyncParityError.invalid("seed must be from 1 to \(UInt32.max)")
            }
            let job = PhoneSyncImageJob(prompt: try Self.prompt(body.prompt, style: style), seed: seed)

            let worker = PhoneSyncParityWorker(jobs: jobs, state: host.state, policy: .ownContent, timeout: timeout)
            let generate = host.generate
            let image = try await worker.run("compute image") {
                let png = try await generate(job)
                guard let size = Self.size(ofPNG: png) else { throw PhoneSyncParityError.unusableOutput }
                return (png: png, size: size)
            }
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            Log.info("phone sync: compute image \(style.rawValue) → \(image.png.count / 1024) KB in \(ms)ms")
            return .json(200, PhoneSyncImageResponse(
                requestId: PhoneSyncParityRequest.requestID(body.requestId), pngBase64: image.png.base64EncodedString(),
                width: image.size.width, height: image.size.height, seed: seed, style: style.rawValue,
                model: Self.model, macName: macName, elapsedMs: ms))
        }
    }

    /// The prompt to draw. The one way from what an iPhone wrote to the renderer.
    static func prompt(_ raw: String, style: PhoneSyncImageStyle) throws -> String {
        let text = try PhoneSyncParityRequest.text(raw, field: "prompt", limit: maxPromptCharacters)
        guard !PhoneSyncParitySecrets.contains(text) else { throw PhoneSyncParityError.sensitive }
        let plain = try plainWords(text)
        let sanitized = Flux2PromptSanitizer.sanitize("\(plain), \(style.direction)")
        // It replaces what it finds, so nothing should be left. If something is, nothing is drawn.
        guard !Flux2PromptSanitizer.containsHumanReference(sanitized) else {
            throw PhoneSyncParityError.invalid("Yap does not draw people", code: "prompt_rejected")
        }
        return sanitized
    }

    /// The prompt as words the sanitizer can recognize. It looks for whole English words, so
    /// `1girl`, `old_man`, a word with an invisible character in it and one spelled with
    /// lookalike letters would all pass it by.
    static func plainWords(_ text: String) throws -> String {
        let scalars = text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter {
            $0.properties.generalCategory != .format
        }
        var plain = String(String.UnicodeScalarView(scalars)).folding(options: .diacriticInsensitive, locale: nil)
        guard plain.unicodeScalars.allSatisfy({ !$0.properties.isAlphabetic || $0.isASCII }) else {
            throw PhoneSyncParityError.invalid("Describe the picture in English", code: "unsupported_language")
        }
        for boundary in [#"[_\p{Cc}]+"#, #"(?<=[A-Za-z])(?=\d)"#, #"(?<=\d)(?=[A-Za-z])"#, #"(?<=[a-z])(?=[A-Z])"#] {
            plain = plain.replacingOccurrences(of: boundary, with: " ", options: .regularExpression)
        }
        return plain
    }

    /// The size a PNG's header gives, nil when it is not a PNG of a size to send.
    static func size(ofPNG data: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](data.prefix(24))
        guard data.count <= maxImageBytes, data.count > 33,
              bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
              Array(bytes[12..<16]) == Array("IHDR".utf8)
        else { return nil }
        func number(at offset: Int) -> Int { bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) } }
        let (width, height) = (number(at: 16), number(at: 20))
        guard (1...maxImageSide).contains(width), (1...maxImageSide).contains(height) else { return nil }
        return (width, height)
    }
}
