import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Who writes Lyla's answers in Chats on this Mac.
enum LylaChatWriters {
    /// The language model on this Mac, and the one of macOS when it is not there. Never a paired Linux server:
    /// what Ambient heard here is not sent to one (`ComputeServers`), and the model here can do this.
    static func live(keepsModelWarm: @escaping () -> Bool, isOpen: @escaping @Sendable () -> Bool) -> [YapLylaMeans.Writer] {
        [
            .init(room: .computer) { prompt in
                let job = PhoneSyncChatJob(messages: prompt.messages, maxTokens: YapLylaPrompt.answerTokens, temperature: 0)
                guard isOpen(), let written = try? await PhoneSyncComputePipeline.chat(job, keepServerWarm: keepsModelWarm()) else { return nil }
                return YapLylaDraft(json: written.text).map { ($0, nil) }
            },
            .init(room: .device) { prompt in isOpen() ? await apple(prompt).map { ($0, nil) } : nil },
        ]
    }

    /// Somebody on this Mac can write an answer: its own language model, on its disk already, or the one of macOS.
    /// Without either the lines that fit are the answer.
    static var canWrite: Bool {
        (SpeechRewriter.isEngineAvailable && SpeechRewriter.isModelCachedOnDisk) || YapCatchUpAppleEngine.unavailability == nil
    }

    private static func apple(_ prompt: YapLylaPrompt) async -> YapLylaDraft? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), YapCatchUpAppleEngine.unavailability == nil {
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: prompt.instructions)
            guard let written = try? await session.respond(
                to: prompt.text, generating: LylaWritten.self,
                options: GenerationOptions(temperature: 0, maximumResponseTokens: YapLylaPrompt.answerTokens)
            ).content else { return nil }
            return YapLylaDraft(sentences: written.isAnswered ? written.sentences.map { .init(text: $0.text, lines: $0.lines) } : [])
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable(description: "The answer, each sentence with the lines it comes from")
private struct LylaWritten: Sendable {
    @Generable
    struct Sentence: Sendable {
        @Guide(description: "One short sentence")
        var text: String
        @Guide(description: "Names of the lines it comes from, such as T1", .maximumCount(3))
        var lines: [String]
    }

    /// First, as it is written first: asked only to leave the sentences out, the model writes one to say so.
    @Guide(description: "Whether the lines say what the question asks for")
    var isAnswered: Bool
    @Guide(description: "The answer. Empty when there is none", .maximumCount(4))
    var sentences: [Sentence]
}
#endif
