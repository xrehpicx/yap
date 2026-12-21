import Foundation

/// One OpenAI chat message. `content` may arrive as a string or an array of `{type:"text"}` parts.
public struct ChatMessage: Equatable, Hashable, Sendable {
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Scheduling priority for GPU inference requests.
/// Higher priority requests jump ahead of queued lower-priority requests.
public enum RequestPriority: Int, Comparable, Equatable, Sendable {
    /// Titles, briefs, covers: never ahead of anything dictation asked for, speculation included.
    case background = -1
    case speculative = 0
    case normal = 1
    case final = 2

    public static func < (lhs: RequestPriority, rhs: RequestPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(rawLabel: String?) {
        switch rawLabel?.lowercased() {
        case "background": self = .background
        case "speculative", "low": self = .speculative
        case "final", "high": self = .final
        default: self = .normal
        }
    }
}

/// The subset of `POST /v1/chat/completions` that `yap-mlx` honours.
public struct ChatCompletionRequest: Equatable, Sendable {
    public var messages: [ChatMessage]
    public var stream = false
    public var temperature: Double = 0.0
    public var topP: Double = 1.0
    public var maxTokens: Int = 256
    /// Text appended after the chat template's assistant header, e.g. `"<think>\n</think>\n"` so
    /// an always-thinking model (LFM 2.5 8B-A1B) answers immediately in non-thinking mode.
    public var assistantPrefill: String?
    /// Forwarded to chat templates that read it (Qwen 3.5, Gemma 4). `nil` leaves the default.
    public var enableThinking: Bool?
    /// Enables exact greedy prompt-lookup speculative decoding (default `true` for temperature == 0).
    public var promptLookup: Bool = true
    /// Optional draft hint text (e.g. previous partial rewrite or raw dictation input) used to seed
    /// prompt-lookup speculation without changing the greedy output distribution.
    public var draftHint: String?
    /// Scheduling priority (`background`, `speculative`, `normal`, `final`).
    public var priority: RequestPriority = .normal
    /// Optional superseding group id (e.g. dictation take id). A newer `requestSeq` in the same
    /// group cancels older queued or in-flight requests in that group.
    public var requestGroup: String?
    /// Monotonic sequence number within `requestGroup`.
    public var requestSeq: Int?

    public static let maxTokensCeiling = 4096

    public init(messages: [ChatMessage]) {
        self.messages = messages
    }

    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notJSONObject
        case missingMessages
        case invalidMessage(Int)

        public var description: String {
            switch self {
            case .notJSONObject: return "request body must be a JSON object"
            case .missingMessages: return "`messages` must be a non-empty array"
            case .invalidMessage(let i): return "messages[\(i)] needs a string `role` and text `content`"
            }
        }
    }

    public static func decode(_ data: Data) throws -> ChatCompletionRequest {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodeError.notJSONObject
        }
        guard let rawMessages = object["messages"] as? [Any], !rawMessages.isEmpty else {
            throw DecodeError.missingMessages
        }
        var messages: [ChatMessage] = []
        for (i, raw) in rawMessages.enumerated() {
            guard let dict = raw as? [String: Any], let role = dict["role"] as? String,
                let content = textContent(dict["content"])
            else { throw DecodeError.invalidMessage(i) }
            messages.append(ChatMessage(role: role, content: content))
        }
        var request = ChatCompletionRequest(messages: messages)
        request.stream = (object["stream"] as? Bool) ?? false
        if let t = number(object["temperature"]) { request.temperature = max(0, min(2, t)) }
        if let p = number(object["top_p"]) { request.topP = max(0.01, min(1, p)) }
        let requestedMax = number(object["max_tokens"]) ?? number(object["max_completion_tokens"])
        if let m = requestedMax { request.maxTokens = max(1, min(maxTokensCeiling, Int(m))) }
        if let prefill = object["assistant_prefill"] as? String, !prefill.isEmpty {
            request.assistantPrefill = prefill
        }
        if let thinking = object["enable_thinking"] as? Bool {
            request.enableThinking = thinking
        } else if let kwargs = object["chat_template_kwargs"] as? [String: Any],
            let thinking = kwargs["enable_thinking"] as? Bool
        {
            request.enableThinking = thinking
        }
        if let lookup = object["prompt_lookup"] as? Bool {
            request.promptLookup = lookup
        }
        if let hint = object["draft_hint"] as? String, !hint.isEmpty {
            request.draftHint = hint
        }
        if let prio = object["priority"] as? String {
            request.priority = RequestPriority(rawLabel: prio)
        }
        if let group = object["request_group"] as? String, !group.isEmpty {
            request.requestGroup = group
        }
        if let seq = number(object["request_seq"]) {
            request.requestSeq = Int(seq)
        }
        return request
    }

    private static func textContent(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let parts = value as? [[String: Any]] {
            let texts = parts.compactMap { part -> String? in
                guard (part["type"] as? String ?? "text") == "text" else { return nil }
                return part["text"] as? String
            }
            return texts.joined(separator: "\n")
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
}

/// JSON bodies and SSE frames `yap-mlx` sends back, shaped like OpenAI's.
public enum ChatAPI {
    static let completionID = "chatcmpl-yap-mlx"

    public static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
    }

    public static func health(model: String, loaded: Bool) -> Data {
        json(["status": "ok", "model": model, "loaded": loaded])
    }

    public static func error(_ message: String, type: String = "invalid_request_error") -> Data {
        json(["error": ["message": message, "type": type]])
    }

    public static func completion(model: String, content: String, created: Int) -> Data {
        json([
            "id": completionID,
            "object": "chat.completion",
            "created": created,
            "model": model,
            "choices": [
                [
                    "index": 0,
                    "message": ["role": "assistant", "content": content],
                    "finish_reason": "stop",
                ]
            ],
        ])
    }

    /// One `data: {...}\n\n` SSE frame carrying a content delta.
    public static func streamChunk(model: String, content: String, created: Int) -> Data {
        sse(
            json([
                "id": completionID,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model,
                "choices": [["index": 0, "delta": ["content": content], "finish_reason": NSNull()]],
            ]))
    }

    /// The closing frame (empty delta, `finish_reason: "stop"`) followed by `data: [DONE]`.
    public static func streamEnd(model: String, created: Int) -> Data {
        var data = sse(
            json([
                "id": completionID,
                "object": "chat.completion.chunk",
                "created": created,
                "model": model,
                "choices": [["index": 0, "delta": [String: String](), "finish_reason": "stop"]],
            ]))
        data.append(Data("data: [DONE]\n\n".utf8))
        return data
    }

    public static func streamError(_ message: String) -> Data {
        var data = sse(error(message, type: "server_error"))
        data.append(Data("data: [DONE]\n\n".utf8))
        return data
    }

    static func sse(_ payload: Data) -> Data {
        var data = Data("data: ".utf8)
        data.append(payload)
        data.append(Data("\n\n".utf8))
        return data
    }
}

/// Streaming filter that drops `<think>…</think>` reasoning so callers only see the answer.
/// Handles tags split across chunks and a leading unterminated `</think>` (template-primed reasoning).
public struct ThinkFilter: Sendable {
    private var buffer = ""
    private var inThink = false
    private var emittedAnything = false
    private static let open = "<think>"
    private static let close = "</think>"

    public init() {}

    public mutating func feed(_ text: String) -> String {
        buffer += text
        var output = ""
        while true {
            if inThink {
                if let r = buffer.range(of: Self.close) {
                    buffer = String(buffer[r.upperBound...])
                    inThink = false
                    continue
                }
                // Keep only what could be the start of `</think>`.
                buffer = Self.partialSuffix(of: buffer, matching: Self.close)
                return output
            }
            if !emittedAnything && output.isEmpty {
                // Answers start at their first visible character (reasoning leaves blank lines behind).
                buffer = String(buffer.drop(while: { $0.isWhitespace }))
            }
            if let r = buffer.range(of: Self.open) {
                output += buffer[..<r.lowerBound]
                buffer = String(buffer[r.upperBound...])
                inThink = true
                continue
            }
            if !emittedAnything, let r = buffer.range(of: Self.close) {
                // Template opened the reasoning block in the prompt; drop everything up to its end.
                buffer = String(buffer[r.upperBound...])
                continue
            }
            let keep = max(
                Self.partialSuffix(of: buffer, matching: Self.open).count,
                emittedAnything ? 0 : Self.partialSuffix(of: buffer, matching: Self.close).count)
            let emit = String(buffer.dropLast(keep))
            buffer = String(buffer.suffix(keep))
            if !emit.isEmpty {
                output += emit
            }
            if !output.isEmpty { emittedAnything = true }
            return output
        }
    }

    /// Flushes anything held back at the end of the stream (never unterminated reasoning).
    public mutating func finish() -> String {
        defer { buffer = "" }
        return inThink ? "" : buffer
    }

    /// Longest suffix of `text` that is a proper prefix of `token`.
    static func partialSuffix(of text: String, matching token: String) -> String {
        var length = min(text.count, token.count - 1)
        while length > 0 {
            let suffix = String(text.suffix(length))
            if token.hasPrefix(suffix) { return suffix }
            length -= 1
        }
        return ""
    }
}

/// Glob matching for Hugging Face snapshot patterns (`*.safetensors`, `*.json`, `*.jinja`).
public enum SnapshotPatterns {
    public static func matches(_ path: String, patterns: [String]) -> Bool {
        if patterns.isEmpty { return true }
        return patterns.contains { pattern in
            fnmatch(pattern, path, 0) == 0
        }
    }
}

/// JSON lines `--download-only` prints on stdout so Yap's Settings can show real progress.
public enum DownloadEvent: Equatable, Sendable {
    case progress(model: String, completedBytes: Int64, totalBytes: Int64)
    case done(model: String, path: String)
    case failed(model: String, message: String)

    public var jsonLine: String {
        let object: [String: Any]
        switch self {
        case .progress(let model, let done, let total):
            let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
            object = [
                "event": "progress", "model": model, "completed_bytes": done, "total_bytes": total,
                "fraction": (fraction * 1000).rounded() / 1000,
            ]
        case .done(let model, let path):
            object = ["event": "done", "model": model, "path": path, "fraction": 1]
        case .failed(let model, let message):
            object = ["event": "error", "model": model, "message": message]
        }
        return String(decoding: ChatAPI.json(object), as: UTF8.self)
    }
}
