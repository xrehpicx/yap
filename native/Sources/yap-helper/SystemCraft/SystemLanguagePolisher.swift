import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The language model that is part of macOS, as Yap uses it. Tests bring their own.
protocol SystemLanguageModelClient: Sendable {
    var isAvailable: Bool { get }
    /// Reads `history` ahead of the text that will follow it. Returns at once.
    func prewarm(history: [[String: String]])
    /// Lets go of a session that was prepared and not used.
    func discardPrepared()
    /// The model's answer to `prompt` after `history`, from a session that nothing else was said in.
    func respond(to prompt: String, history: [[String: String]], maxTokens: Int) async throws -> String
}

/// Stands in for `yap-mlx` while that is loading or was never downloaded, with the model macOS 26
/// brings along: nothing to download, and nothing leaves this Mac.
///
/// It only answers. `DictationRewriter` is the one caller, and puts every answer past the same
/// guard as the local model's. Neither the text nor the answer is ever logged, here or there.
///
/// Closed until the app opens it, so that a test or a command never reaches the real model.
final class SystemLanguagePolisher: @unchecked Sendable {
    static let shared = SystemLanguagePolisher()

    private let lock = NSLock()
    private var client: (any SystemLanguageModelClient)?
    private var pass: @Sendable () -> MacPrivacyPass? = { nil }
    /// The answers that are being waited for.
    private var asked: [UUID: FirstAnswer<String>] = [:]

    /// `pass` is asked for before a request: nil turns it down, and one that is not valid any more
    /// when the answer comes has the answer thrown away.
    func open(_ client: (any SystemLanguageModelClient)?, pass: @escaping @Sendable () -> MacPrivacyPass?) {
        lock.withLock {
            self.client = client
            self.pass = pass
        }
    }

    func close() {
        invalidate()
        open(nil, pass: { nil })
    }

    /// Something was locked or forgotten: whoever waits for an answer gets none, the requests are
    /// cancelled, and so is a session that was waiting for its text.
    func invalidate() {
        let (client, waiting) = lock.withLock {
            defer { asked = [:] }
            return (self.client, Array(asked.values))
        }
        waiting.forEach { $0.give(nil) }
        client?.discardPrepared()
    }

    private var usable: (client: any SystemLanguageModelClient, pass: MacPrivacyPass)? {
        let (client, pass) = lock.withLock { (self.client, self.pass) }
        guard let client, let pass = pass(), client.isAvailable else { return nil }
        return (client, pass)
    }

    /// Whether it would answer now.
    var isOpen: Bool { usable != nil }

    /// Warms the model while the user is still talking, when Yap's own cannot be asked.
    func prewarm(isEngineRunning: (@Sendable () async -> Bool)? = nil) {
        guard lock.withLock({ client != nil }) else { return }
        Task.detached(priority: .userInitiated) { [self] in
            let isRunning = if let isEngineRunning { await isEngineRunning() } else { await SpeechRewriter.shared.isRunning }
            guard !isRunning, let client = usable?.client else { return }
            client.prewarm(history: DictationRewriter.staticMessages)
        }
    }

    /// The model's raw answer to the last of `messages`, or nil. Not safe to use as it is.
    func complete(messages: [[String: String]], maxTokens: Int, timeoutSeconds: Double) async -> String? {
        guard let (client, pass) = usable, let last = messages.last, last["role"] == "user", let prompt = last["content"] else { return nil }
        let history = Array(messages.dropLast()), id = UUID(), first = FirstAnswer<String>()
        lock.withLock { asked[id] = first }
        defer { lock.withLock { asked[id] = nil } }
        // From here on `invalidate` finds it. A lock just before that is seen by the pass.
        guard pass.isValid else { return nil }
        let answer: String? = await first.within(timeoutSeconds) {
            // Which error is all there is to say: its description can quote the text.
            do { return try await client.respond(to: prompt, history: history, maxTokens: maxTokens) } catch { return nil }
        }
        // Locked or forgotten while it was thinking, even if that is over, or switched off.
        return pass.isValid && isOpen ? answer : nil
    }

    /// The model of this Mac, or nil before macOS 26.
    static func systemClient() -> (any SystemLanguageModelClient)? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return AppleLanguageModelClient() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
final class AppleLanguageModelClient: SystemLanguageModelClient, @unchecked Sendable {
    /// A session that has read its history and waits for its one text.
    private struct Prepared {
        let history: [[String: String]]
        let session: LanguageModelSession
    }

    private let lock = NSLock()
    private var prepared: Prepared?

    var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    func prewarm(history: [[String: String]]) {
        let session: LanguageModelSession = lock.withLock {
            if let prepared, prepared.history == history { return prepared.session }
            let fresh = Self.session(after: history)
            prepared = Prepared(history: history, session: fresh)
            return fresh
        }
        session.prewarm()
    }

    func discardPrepared() { lock.withLock { prepared = nil } }

    func respond(to prompt: String, history: [[String: String]], maxTokens: Int) async throws -> String {
        // Every text gets a session of its own, prepared or not: what one said is never context
        // for the next.
        let waiting: Prepared? = lock.withLock {
            defer { prepared = nil }
            return prepared
        }
        let session = waiting.flatMap { $0.history == history ? $0.session : nil } ?? Self.session(after: history)
        return try await session.respond(to: prompt, options: Self.greedy(maxTokens)).content
    }

    private static func session(after history: [[String: String]]) -> LanguageModelSession {
        let entries: [Transcript.Entry] = history.compactMap { message in
            guard let content = message["content"] else { return nil }
            let segments: [Transcript.Segment] = [.text(Transcript.TextSegment(content: content))]
            switch message["role"] {
            case "system": return .instructions(Transcript.Instructions(segments: segments, toolDefinitions: []))
            case "assistant": return .response(Transcript.Response(assetIDs: [], segments: segments))
            default: return .prompt(Transcript.Prompt(segments: segments))
            }
        }
        return LanguageModelSession(model: .default, tools: [], transcript: Transcript(entries: entries))
    }

    /// `init(sampling:)` is the spelling every SDK has. The macOS 27 one calls it deprecated in
    /// favour of `samplingMode`, which the macOS 26 one does not know, so it is reached through a
    /// protocol: the same call, without a warning on either.
    private static func greedy(_ maxTokens: Int) -> GenerationOptions {
        (GreedyOptions.self as any GreedyOptionsMaking.Type).make(maxTokens)
    }
}

@available(macOS 26.0, *)
private protocol GreedyOptionsMaking {
    static func make(_ maxTokens: Int) -> GenerationOptions
}

@available(macOS 26.0, *)
private enum GreedyOptions: GreedyOptionsMaking {
    @available(*, deprecated, message: "GenerationOptions(sampling:), for the macOS 26 SDK")
    static func make(_ maxTokens: Int) -> GenerationOptions {
        GenerationOptions(sampling: .greedy, temperature: nil, maximumResponseTokens: maxTokens)
    }
}
#endif
