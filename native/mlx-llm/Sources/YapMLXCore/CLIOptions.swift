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
    public var idleTimeout: TimeInterval = 600
    /// Download the weights (JSON progress lines on stdout), then exit without serving.
    public var downloadOnly = false
    /// Exit when this process exits, so a crashed parent never strands GPU memory.
    public var parentPID: Int32?
    public var showHelp = false
    public var showVersion = false

    public init() {}

    public static let version = "1.0.0"

    public static var defaultCacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/yap/models/mlx", isDirectory: true)
    }

    public static let usage = """
        usage: yap-mlx --model <hf-repo-id> [options]

        Serves an on-device MLX language model on a loopback OpenAI-compatible endpoint.

        options:
          --model <id>            Hugging Face repo id (e.g. mlx-community/Qwen3.5-0.8B-4bit)
          --port <port>           Port on 127.0.0.1 (default 0: ephemeral, printed as READY 127.0.0.1:<port>)
          --cache-dir <dir>       Weight cache (default ~/Library/Application Support/yap/models/mlx)
          --idle-timeout <secs>   Exit after this long without requests (default 600, 0 = never)
          --download-only         Download weights with JSON progress lines on stdout, then exit
          --parent-pid <pid>      Exit when this process exits
          --version               Print the version
          -h, --help              Show this help

        endpoints:
          GET  /health                 {"status":"ok","model":"...","loaded":true|false}
          POST /v1/chat/completions    OpenAI-compatible, JSON or `stream: true` SSE
          POST /v1/load                Load the model now (returns once it is ready)
          POST /v1/unload              Drop the model and clear the GPU cache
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
                guard isValidRepoID(v) else { throw ParseError.invalidValue(flag, v) }
                options.model = v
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
            default:
                throw ParseError.unknownFlag(raw)
            }
            index += 1
        }
        if !options.showHelp && !options.showVersion && options.model.isEmpty {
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
