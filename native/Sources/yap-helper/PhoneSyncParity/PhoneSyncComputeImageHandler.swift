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
        guard !Flux2PromptSanitizer.containsHumanReference(sanitized),
              sanitized.unicodeScalars.allSatisfy(\.isASCII)
        else {
            throw PhoneSyncParityError.invalid("Yap does not draw people", code: "prompt_rejected")
        }
        return sanitized
    }

    /// The prompt as words the sanitizer can recognize, and nothing else. It looks for whole
    /// English words, so `1girl`, `old_man`, a word with an invisible character in it, one spelled
    /// with lookalike letters and a picture of a person (👩‍💻, 👋, ☺) would all pass it by.
    ///
    /// What may stay is listed, not what may not: every Unicode version brings new people.
    static func plainWords(_ text: String) throws -> String {
        var spelled = ""
        for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            let properties = scalar.properties
            if scalar.isASCII || properties.isAlphabetic {
                spelled.unicodeScalars.append(scalar)
            } else if let words = typography[scalar] {
                spelled += words
            } else {
                switch properties.generalCategory {
                case .format: continue
                // Accents, which the folding below takes off.
                case .nonspacingMark, .spacingMark, .enclosingMark: spelled.unicodeScalars.append(scalar)
                case .dashPunctuation: spelled += "-"
                case .spaceSeparator, .lineSeparator, .paragraphSeparator: spelled += " "
                // A space in the end, but not yet: "wom·an" is one word.
                case .connectorPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
                     .finalPunctuation, .otherPunctuation:
                    spelled += "_"
                default:
                    throw PhoneSyncParityError.invalid(
                        "Describe the picture in words, without emoji or symbols", code: "unsupported_symbols")
                }
            }
        }
        var plain = spelled.folding(options: .diacriticInsensitive, locale: nil)
        guard plain.unicodeScalars.allSatisfy(\.isASCII) else {
            throw PhoneSyncParityError.invalid("Describe the picture in English", code: "unsupported_language")
        }
        plain = joiningSplitWords(plain)
        // The first takes the faces and figures typed with punctuation: `:-)`, `(^_^)`, `\o/`.
        for boundary in [#"[^A-Za-z0-9 ,.'&%-]+"#, #"(?<=[A-Za-z])(?=\d)"#, #"(?<=\d)(?=[A-Za-z])"#, #"(?<=[a-z])(?=[A-Z])"#] {
            plain = plain.replacingOccurrences(of: boundary, with: " ", options: .regularExpression)
        }
        return plain
    }

    /// Puts the words for people that were taken apart ("wo-man", "w.o.m.a.n's", "w o m a n") back
    /// together for the sanitizer to find, and leaves everything else as it was.
    ///
    /// Every run of neighbouring pieces is tried, so it does not matter what is attached to the
    /// word. Across spaces only three or more pieces of one or two letters count: "act or" and
    /// "I'm an" are not an actor and a man. Found words are lowercased, or "wOmAn" would be taken
    /// apart again where its case changes.
    static func joiningSplitWords(_ text: String) -> String {
        var pieces: [Range<String.Index>] = []
        var index = text.startIndex
        while let start = text[index...].firstIndex(where: \.isLetter) {
            index = text[start...].firstIndex { !$0.isLetter } ?? text.endIndex
            pieces.append(start..<index)
        }
        let candidates = pieces.indices.map { first in
            var found: [(word: String, last: Int)] = []
            var (word, longestPiece, isSpaced) = ("", 0, false)
            for last in first..<pieces.count {
                if last > first {
                    let gap = text[pieces[last - 1].upperBound..<pieces[last].lowerBound]
                    isSpaced = isSpaced || gap.contains(where: \.isWhitespace)
                }
                let piece = text[pieces[last]].lowercased()
                word += piece
                longestPiece = max(longestPiece, piece.count)
                if last > first, word.count > maxSplitWordLetters || (isSpaced && longestPiece > 2) { break }
                if !isSpaced || last - first >= 2 { found.append((word, last)) }
            }
            return found
        }
        let people = humanWords(in: Array(Set(candidates.joined().map(\.word)))[...])
        guard !people.isEmpty else { return text }
        var result = ""
        var copied = text.startIndex
        var first = 0
        while first < pieces.count {
            guard let found = candidates[first].last(where: { people.contains($0.word) }) else {
                first += 1
                continue
            }
            result += text[copied..<pieces[first].lowerBound] + found.word
            copied = pieces[found.last].upperBound
            first = found.last + 1
        }
        return result + text[copied...]
    }

    /// Which of these the sanitizer knows. It compiles its patterns every time it is asked, so it
    /// is asked about all of them at once, and about halves only where there is something to find.
    private static func humanWords(in words: ArraySlice<String>) -> Set<String> {
        guard !words.isEmpty, Flux2PromptSanitizer.containsHumanReference(words.joined(separator: "|")) else { return [] }
        guard words.count > 1 else { return Set(words) }
        let middle = words.startIndex + words.count / 2
        return humanWords(in: words[..<middle]).union(humanWords(in: words[middle...]))
    }

    /// Well over the longest word the sanitizer knows.
    private static let maxSplitWordLetters = 24

    /// The symbols an ordinary description has in it, as an iPhone's keyboard types them.
    private static let typography: [Unicode.Scalar: String] = [
        "\u{2018}": "'", "\u{2019}": "'", "\u{2032}": "'", "\u{2212}": "-", "\u{2044}": " ",
        "\u{D7}": " x ", "\u{B0}": " degrees ",
    ]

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
