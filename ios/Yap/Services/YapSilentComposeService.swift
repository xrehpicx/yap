import Foundation
import YapCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Writes a message whole, for Gist and the Reply Pad, on this iPhone's own model. What to ask it
/// is up to `YapStancePromptBuilder`.
///
/// `YapSilentComposer` checks every answer. Unless every saved copy of the settings has Privacy Lock
/// off, before and after, nothing is asked and there is no text. The model is here and not in the keyboard, which is not to carry
/// it: a Gist there is `YapGist`'s own, made at once.
@MainActor
final class YapSilentComposeService {
    static let shared = YapSilentComposeService()

    private let store: YapSharedStore
    private let model: any YapOnDeviceTextModel

    init(store: YapSharedStore = .shared, model: any YapOnDeviceTextModel = YapSystemTextModel()) {
        self.store = store
        self.model = model
    }

    /// Whether there is a model, and it may be asked.
    var isAvailable: Bool { composer().isAvailable }

    /// The message. Without the model a Gist is its fragments as sentences, and a reply is empty;
    /// `rejection` says why. Under Privacy Lock both are empty. Cancelling the task gives up on the model.
    ///
    /// - Parameter heard: lines of Ambient's that are about the message being answered. None unless
    ///   the user has that on.
    func compose(_ request: YapSilentComposeRequest, heard: [String] = []) async -> YapDraftResult {
        await composer(heard: heard).compose(request)
    }

    private func composer(heard: [String] = []) -> YapSilentComposer {
        YapSilentComposer(model: model, prompts: YapStancePromptBuilder(heard: heard), store: store)
    }
}

/// Apple's on-device model, for one message at a time.
struct YapSystemTextModel: YapOnDeviceTextModel {
    private struct Unavailable: Error {}

    var isAvailable: Bool { YapOnDeviceRewriter.availability == .available }

    func respond(to prompt: YapOnDevicePrompt) async throws -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            // A session of its own each time: nothing of one message is there for the next.
            let session = LanguageModelSession(instructions: prompt.instructions)
            let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: prompt.maxTokens)
            return try await session.respond(to: prompt.prompt, options: options).content
        }
        #endif
        throw Unavailable()
    }
}
