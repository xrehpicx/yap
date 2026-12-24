import Foundation

/// Quick Catch-Up by Yap's own local model, when Apple Intelligence is switched off or cannot answer.
struct CatchUpLocalEngine: YapCatchUpEngine {
    /// `(messages, maxTokens, timeoutSeconds)`.
    typealias Completion = @Sendable ([[String: String]], Int, Double) async -> Result<String, YapCatchUpFailure>

    let id = YapCatchUpEngineID.yapLocal
    /// Every model Yap offers reads more than this. The prompt is no longer than Apple's.
    let contextSize = 4_096
    let answerTimeout: TimeInterval = 25
    let totalTimeout: TimeInterval = 45

    let complete: Completion
    let label: @Sendable () -> String?

    var modelName: String? { label() }

    func unavailability(for sample: String) async -> YapCatchUpFailure? { nil }

    func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure> {
        await complete(Self.messages(for: prompt), prompt.maxTokens, answerTimeout)
    }

    /// Nothing holds this model to a schema, so it is told the shape.
    static func messages(for prompt: YapCatchUpPrompt) -> [[String: String]] {
        [
            ["role": "system", "content": prompt.instructions + "\n" + prompt.jsonShape],
            ["role": "user", "content": prompt.text],
        ]
    }

    /// The model `yap-mlx` runs. An engine that has gone to sleep is woken: whoever waits is looking
    /// at a card of quotes meanwhile.
    static func shared(priority: String, requestGroup: String, maxStartSeconds: Double) -> Completion {
        { messages, maxTokens, timeout in
            let engine = SpeechRewriter.shared
            if !(await engine.isRunning) {
                guard SpeechRewriter.isModelCachedOnDisk else { return .failure(.engineUnavailable) }
                guard !Task.isCancelled else { return .failure(.cancelled) }
                guard await engine.ensureReady(maxWaitSeconds: min(maxStartSeconds, timeout), allowDownload: false) else {
                    return .failure(Task.isCancelled ? .cancelled : .engineCold)
                }
            }
            guard !Task.isCancelled else { return .failure(.cancelled) }
            return await engine.completeDetailed(
                messages: messages, maxTokens: maxTokens, temperature: 0.1, timeoutSeconds: timeout, priority: priority,
                requestGroup: requestGroup
            ).mapError { failure in
                switch failure {
                case .engineCold: return .engineCold
                case .timeout: return .timeout
                case .cancelled: return .cancelled
                case .badJSON, .http, .connection: return .failed
                }
            }
        }
    }
}
