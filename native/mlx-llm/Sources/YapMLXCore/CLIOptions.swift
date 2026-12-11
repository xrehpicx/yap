import Foundation

/// Command-line options for `yap-mlx`.
public struct CLIOptions: Equatable, Sendable {
    /// Loopback port to bind; `0` picks an ephemeral port (printed as `READY 127.0.0.1:<port>`).
    public var port: UInt16 = 0
    /// Hugging Face repo id, e.g. `mlx-community/Qwen3.5-0.8B-4bit`.
    public var model: String = ""
    /// Root of the on-disk weight cache (`<cache-dir>/<org>/<name>/`).
    public var cacheDir: URL = CLIOptions.defaultCacheDir
    /// Seconds without requests before the process exits and frees all unified memory. `0` disables.
    public var idleTimeout: TimeInterval = 180
    /// Download the weights (JSON progress lines on stdout), then exit without serving.
    public var downloadOnly = false
    /// Exit when this process exits, so a crashed parent never strands GPU memory.
    public var parentPID: Int32?
    public var showHelp = false
    public var showVersion = false

    // MARK: - Stable Audio 3 Music Generation CLI flags

    /// Root of the SA3 Small-Music weight cache (`~/Library/Application Support/yap/models/sa3-small-music/`).
    public var musicCacheDir: URL = SA3BundlePaths.defaultCacheDir
    /// Download the 3 SA3 Small-Music text-to-music safetensors files (JSON progress on stdout), then exit.
    public var downloadMusic = false
    /// Print JSON cache status for SA3 Small-Music, then exit.
    public var musicStatus = false
    /// Delete the cached SA3 Small-Music weights, then exit.
    public var deleteMusic = false
    /// Generate a WAV file for this prompt directly from the CLI, then exit.
    public var generateMusicPrompt: String?
    /// Requested duration in seconds for `--generate-music` (default 30.0).
    public var musicSeconds: Double = SA3Audio.defaultSeconds
    /// Number of flow-matching ping-pong steps for `--generate-music` (default 8).
    public var musicSteps: Int = SA3Audio.defaultSteps
    /// Optional deterministic seed for `--generate-music`.
    public var musicSeed: UInt64?
    /// Optional CFG scale for `--generate-music` (default 1.0).
    public var musicCFGScale: Double = Double(SA3Audio.defaultCFGScale)
    /// Output WAV or PNG file path for `--generate-music` / `--generate-image`.
    public var outputPath: URL?

    // MARK: - FLUX.2-Klein-4B-4bit Image Generation CLI flags

    /// Root of the FLUX.2-Klein-4B-4bit weight cache (`~/Library/Application Support/yap/models/flux2-klein-4b-4bit/`).
    public var imageCacheDir: URL = Flux2BundlePaths.defaultCacheDir
    /// Download FLUX.2-Klein-4B-4bit weights (~4.6 GB, Apache 2.0) with JSON progress on stdout, then exit.
    public var downloadImage = false
    /// Print JSON cache status for FLUX.2-Klein-4B-4bit, then exit.
    public var imageStatus = false
    /// Delete the cached FLUX.2-Klein-4B-4bit weights, then exit.
    public var deleteImage = false
    /// Run standalone FLUX.2-Klein-4B-4bit image generation and exit.
    public var generateImage = false
    /// Keep FLUX.2-Klein-4B-4bit hot in memory and serve JSON-line render requests over stdin/stdout.
    public var serveImage = false
    /// Prompt text for `--generate-image` (supplied via `--prompt <text>` or `--generate-image <text>`).
    public var imagePrompt: String?
    /// Optional explicit local model directory for `--generate-image` / `--serve-image` (via `--model-dir` or `--model`).
    public var imageModelPath: URL?
    /// Output width for `--generate-image` (default 512, rounded to multiple of 16).
    public var imageWidth: Int = Flux2ImageDefaults.defaultWidth
    /// Output height for `--generate-image` (default 512, rounded to multiple of 16).
    public var imageHeight: Int = Flux2ImageDefaults.defaultHeight
    /// Denoising steps for `--generate-image` (default 2, range 1..8).
    public var imageSteps: Int = Flux2ImageDefaults.defaultSteps
    /// Optional deterministic seed for `--generate-image`.
    public var imageSeed: UInt64?

    public var isMusicCLIMode: Bool {
        downloadMusic || musicStatus || deleteMusic || generateMusicPrompt != nil
    }

    public var isImageCLIMode: Bool {
        downloadImage || imageStatus || deleteImage || generateImage || serveImage
    }

    public init() {}

    public static let version = "1.0.0"

    public static var defaultCacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/models/mlx", isDirectory: true)
    }

    public static let usage = """
        usage: yap-mlx --model <hf-repo-id> [options]
               yap-mlx --download-music | --music-status | --delete-music [--music-cache-dir <dir>]
               yap-mlx --generate-music "<prompt>" [--seconds 15] [--steps 8] [--seed N] --output /path/out.wav
               yap-mlx --download-image | --image-status | --delete-image [--image-cache-dir <dir>]
               yap-mlx --generate-image [--model <dir>] --prompt "<text>" [--steps 2] [--width 512] [--height 512] [--seed N] --output /path/out.png
               yap-mlx --serve-image [--model-dir <dir>] [--parent-pid <pid>]

        Serves an on-device MLX language model (with optional Stable Audio 3 Small-Music and
        FLUX.2-Klein-4B-4bit image generation) on a loopback HTTP endpoint, or runs standalone
        music / image generation and weight management.

        options:
          --model <id|path>         Hugging Face repo id (or local model dir for --generate-image)
          --port <port>             Port on 127.0.0.1 (default 0: ephemeral, printed as READY 127.0.0.1:<port>)
          --cache-dir <dir>         LLM weight cache (default ~/Library/Application Support/yap/models/mlx)
          --music-cache-dir <dir>   SA3 music cache (default ~/Library/Application Support/yap/models/sa3-small-music)
          --image-cache-dir <dir>   FLUX.2 image cache (default ~/Library/Application Support/yap/models/flux2-klein-4b-4bit)
          --idle-timeout <secs>     Exit after this long without requests (default 180, 0 = never)
          --download-only           Download LLM weights with JSON progress lines on stdout, then exit
          --download-music          Download SA3 Small-Music weights (3 files, ~1.05 GB), then exit
          --music-status            Print SA3 Small-Music cache status as JSON, then exit
          --delete-music            Delete cached SA3 Small-Music weights, then exit
          --generate-music <prompt> Generate stereo 44.1 kHz WAV music directly and exit
          --download-image          Download FLUX.2-Klein-4B-4bit weights (~4.6 GB, Apache 2.0), then exit
          --image-status            Print FLUX.2-Klein-4B-4bit cache status as JSON, then exit
          --delete-image            Delete cached FLUX.2-Klein-4B-4bit weights, then exit
          --generate-image [prompt] Generate a 512x512 PNG directly with FLUX.2-Klein-4B-4bit and exit
          --serve-image             Keep FLUX.2-Klein-4B-4bit warm and serve JSON-line requests on stdin/stdout
          --model-dir <dir>         Explicit local model directory for --serve-image / --generate-image
          --prompt <text>           Prompt text for --generate-image
          --width <px>              Image width for --generate-image (128..1024, default 512)
          --height <px>             Image height for --generate-image (128..1024, default 512)
          --seconds <secs>          Duration for --generate-music (1..384, default 30)
          --steps <n>               Sampling steps (default 8 for music, 2 for image)
          --seed <uint64>           Deterministic seed for --generate-music / --generate-image
          --cfg <scale>             Classifier-free guidance scale (default 1.0)
          --output <path>           Output WAV or PNG path
          --parent-pid <pid>        Exit when this process exits
          --version                 Print the version
          -h, --help                Show this help

        endpoints:
          GET  /health                 {"status":"ok","model":"...","loaded":true|false}
          POST /v1/chat/completions    OpenAI-compatible, JSON or `stream: true` SSE
          POST /v1/load                Load the LLM now (returns once it is ready)
          POST /v1/unload              Drop the LLM and clear the GPU cache
          GET  /v1/audio/music         SA3 Small-Music cache status JSON
          POST /v1/audio/music         Generate stereo 44.1 kHz WAV music (or status JSON)
          GET  /v1/images/status       FLUX.2-Klein-4B-4bit cache status JSON
          POST /v1/images/generations  Generate a 512x512 PNG with FLUX.2-Klein-4B-4bit
        """

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingValue(String)
        case invalidValue(String, String)
        case unknownFlag(String)
        case missingModel

        public var description: String {
            switch self {
            case .missingValue(let flag): return "missing value for \(flag)"
            case .invalidValue(let flag, let value): return "invalid value for \(flag): \(value)"
            case .unknownFlag(let flag): return "unknown option: \(flag)"
            case .missingModel: return "--model is required"
            }
        }
    }

    /// Parses `arguments` (without the executable name). Accepts `--flag value` and `--flag=value`.
    public static func parse(_ arguments: [String]) throws -> CLIOptions {
        var options = CLIOptions()
        var index = 0
        var rawModelArg: String?
        var explicitSteps: Int?
        var explicitSeed: UInt64?
        func value(for flag: String, inline: String?) throws -> String {
            if let inline { return inline }
            index += 1
            guard index < arguments.count else { throw ParseError.missingValue(flag) }
            return arguments[index]
        }
        while index < arguments.count {
            let raw = arguments[index]
            var flag = raw
            var inline: String?
            if raw.hasPrefix("--"), let eq = raw.firstIndex(of: "=") {
                flag = String(raw[..<eq])
                inline = String(raw[raw.index(after: eq)...])
            }
            switch flag {
            case "-h", "--help":
                options.showHelp = true
            case "--version":
                options.showVersion = true
            case "--download-only":
                options.downloadOnly = true
            case "--model":
                let v = try value(for: flag, inline: inline).trimmingCharacters(in: .whitespaces)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                rawModelArg = v
            case "--port":
                let v = try value(for: flag, inline: inline)
                guard let port = UInt16(v) else { throw ParseError.invalidValue(flag, v) }
                options.port = port
            case "--cache-dir":
                let v = try value(for: flag, inline: inline)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.cacheDir = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true)
            case "--idle-timeout":
                let v = try value(for: flag, inline: inline)
                guard let seconds = TimeInterval(v), seconds >= 0, seconds.isFinite else {
                    throw ParseError.invalidValue(flag, v)
                }
                options.idleTimeout = seconds
            case "--parent-pid":
                let v = try value(for: flag, inline: inline)
                guard let pid = Int32(v), pid > 0 else { throw ParseError.invalidValue(flag, v) }
                options.parentPID = pid
            case "--music-cache-dir":
                let v = try value(for: flag, inline: inline)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.musicCacheDir = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true)
            case "--download-music":
                options.downloadMusic = true
            case "--music-status":
                options.musicStatus = true
            case "--delete-music":
                options.deleteMusic = true
            case "--generate-music":
                let v = try value(for: flag, inline: inline).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.generateMusicPrompt = v
            case "--image-cache-dir":
                let v = try value(for: flag, inline: inline)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.imageCacheDir = URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true)
            case "--download-image":
                options.downloadImage = true
            case "--image-status":
                options.imageStatus = true
            case "--delete-image":
                options.deleteImage = true
            case "--serve-image":
                options.serveImage = true
            case "--model-dir":
                let v = try value(for: flag, inline: inline).trimmingCharacters(in: .whitespaces)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                let expanded = (v as NSString).expandingTildeInPath
                options.imageModelPath = URL(fileURLWithPath: expanded, isDirectory: true)
            case "--generate-image":
                options.generateImage = true
                if let inline {
                    let trimmed = inline.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw ParseError.invalidValue(flag, inline) }
                    options.imagePrompt = trimmed
                } else if index + 1 < arguments.count && !arguments[index + 1].hasPrefix("-") {
                    index += 1
                    let trimmed = arguments[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw ParseError.invalidValue(flag, arguments[index]) }
                    options.imagePrompt = trimmed
                }
            case "--prompt":
                let v = try value(for: flag, inline: inline).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.imagePrompt = v
            case "--width":
                let v = try value(for: flag, inline: inline)
                guard let w = Int(v), w >= Flux2ImageDefaults.minDimension, w <= Flux2ImageDefaults.maxDimension else {
                    throw ParseError.invalidValue(flag, v)
                }
                options.imageWidth = Flux2ImageDefaults.sanitizeDimension(w)
            case "--height":
                let v = try value(for: flag, inline: inline)
                guard let h = Int(v), h >= Flux2ImageDefaults.minDimension, h <= Flux2ImageDefaults.maxDimension else {
                    throw ParseError.invalidValue(flag, v)
                }
                options.imageHeight = Flux2ImageDefaults.sanitizeDimension(h)
            case "--seconds":
                let v = try value(for: flag, inline: inline)
                guard let secs = Double(v), secs.isFinite, secs >= 1.0, secs <= SA3Audio.maxSeconds else {
                    throw ParseError.invalidValue(flag, v)
                }
                options.musicSeconds = secs
            case "--steps":
                let v = try value(for: flag, inline: inline)
                guard let steps = Int(v), steps >= 1, steps <= 50 else {
                    throw ParseError.invalidValue(flag, v)
                }
                explicitSteps = steps
            case "--seed":
                let v = try value(for: flag, inline: inline)
                guard let seed = UInt64(v) else { throw ParseError.invalidValue(flag, v) }
                explicitSeed = seed
            case "--cfg":
                let v = try value(for: flag, inline: inline)
                guard let cfg = Double(v), cfg.isFinite else { throw ParseError.invalidValue(flag, v) }
                options.musicCFGScale = cfg
            case "--output", "-o":
                let v = try value(for: flag, inline: inline)
                guard !v.isEmpty else { throw ParseError.invalidValue(flag, v) }
                options.outputPath = URL(fileURLWithPath: (v as NSString).expandingTildeInPath)
            default:
                throw ParseError.unknownFlag(raw)
            }
            index += 1
        }

        if let steps = explicitSteps {
            options.musicSteps = steps
            if options.isImageCLIMode {
                guard steps >= Flux2ImageDefaults.minSteps, steps <= Flux2ImageDefaults.maxSteps else {
                    throw ParseError.invalidValue("--steps", "\(steps)")
                }
                options.imageSteps = steps
            }
        }
        if let seed = explicitSeed {
            options.musicSeed = seed
            options.imageSeed = seed
        }

        if let rawModel = rawModelArg {
            if options.isImageCLIMode {
                // In image mode, `--model` may be a local directory path or a repo ID.
                let expanded = (rawModel as NSString).expandingTildeInPath
                if rawModel.hasPrefix("/") || rawModel.hasPrefix("~") || rawModel.hasPrefix(".")
                    || FileManager.default.fileExists(atPath: expanded)
                {
                    options.imageModelPath = URL(fileURLWithPath: expanded, isDirectory: true)
                } else if isValidRepoID(rawModel) {
                    options.model = rawModel
                } else {
                    throw ParseError.invalidValue("--model", rawModel)
                }
            } else {
                guard isValidRepoID(rawModel) else { throw ParseError.invalidValue("--model", rawModel) }
                options.model = rawModel
            }
        }

        if options.generateImage && (options.imagePrompt ?? "").isEmpty {
            throw ParseError.missingValue("--prompt")
        }

        if !options.showHelp && !options.showVersion && !options.isMusicCLIMode && !options.isImageCLIMode && options.model.isEmpty {
            throw ParseError.missingModel
        }
        return options
    }

    /// `org/name` with only characters Hugging Face allows, so ids can never escape the cache dir.
    public static func isValidRepoID(_ id: String) -> Bool {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }
}

/// On-disk layout of the MLX weight cache, shared with `yap-helper` (see `LocalLLMModels.swift`).
public enum ModelCacheLayout {
    /// Written after every file of a snapshot finished downloading.
    public static let completeMarker = ".yap-complete"

    public static func directory(for repoID: String, in cacheDir: URL) -> URL {
        var url = cacheDir
        for part in repoID.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: true)
        }
        return url
    }

    public static func isComplete(_ repoID: String, in cacheDir: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: directory(for: repoID, in: cacheDir).appendingPathComponent(completeMarker).path)
    }
}
