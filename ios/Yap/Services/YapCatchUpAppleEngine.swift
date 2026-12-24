import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(YapCore)
import YapCore
#endif

/// Quick Catch-Up by the model that is part of macOS and iOS. It runs on this device and nothing
/// leaves it: `SystemLanguageModel` is the only one ever asked, never the one in Apple's cloud.
///
/// In the two app targets only (`native/Sources/yap-helper/Meeting/CatchUp` and `ios/Yap/Services`,
/// the same file), so that no extension carries a language model.
final class YapCatchUpAppleEngine: YapCatchUpEngine, @unchecked Sendable {
    /// Leave to show the model something private. Nil while something is locked; what it returns
    /// says whether that is still so when the answer is there.
    typealias Pass = @Sendable () -> (@Sendable () -> Bool)?

    let id = YapCatchUpEngineID.appleIntelligence
    let modelName: String? = nil
    let answerTimeout: TimeInterval = 25
    let totalTimeout: TimeInterval = 60

    private let isWanted: @Sendable () -> Bool
    private let pass: Pass

    init(isWanted: @escaping @Sendable () -> Bool, pass: @escaping Pass) {
        self.isWanted = isWanted
        self.pass = pass
    }

    /// Why the model cannot be used on this device now, whatever Yap's own settings say.
    static var unavailability: YapCatchUpFailure? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.deviceNotEligible): return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled): return .notEnabled
            case .unavailable(.modelNotReady): return .modelNotReady
            @unknown default: return .engineUnavailable
            }
        }
        #endif
        return .unsupportedOS
    }

    /// For under the switch in Settings.
    static var statusText: String {
        switch unavailability {
        case nil: return "Available"
        case .deviceNotEligible: return "Not supported on this device"
        case .notEnabled: return "Turned off in System Settings"
        case .modelNotReady: return "Still downloading"
        case .unsupportedOS:
            #if os(macOS)
            return "Needs macOS 26"
            #else
            return "Needs iOS 26"
            #endif
        default: return "Not available right now"
        }
    }

    var contextSize: Int {
        // The SDK of Xcode 26.3 does not have it yet.
        #if canImport(FoundationModels) && compiler(>=6.3)
        if #available(macOS 26.0, iOS 26.0, *) { return SystemLanguageModel.default.contextSize }
        #endif
        return 4_096
    }

    func unavailability(for sample: String) async -> YapCatchUpFailure? {
        guard isWanted() else { return .optedOut }
        guard pass() != nil else { return .privacyClosed }
        if let why = Self.unavailability { return why }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *), let language = Self.language(of: sample),
           !SystemLanguageModel.default.supportsLocale(Locale(identifier: language)) { return .unsupportedLanguage }
        #endif
        return nil
    }

    /// "es", when it is clear: a few words are easily taken for another language.
    private static func language(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, likelihood) = recognizer.languageHypotheses(withMaximum: 1).first, language != .undetermined, likelihood > 0.8 else { return nil }
        return language.rawValue
    }

    /// Left to itself the model answers in the language of its instructions. This is the wording
    /// Apple gives for another one, and it has to be said on both sides of the lines.
    private static func localized(_ prompt: YapCatchUpPrompt) -> (instructions: String, text: String) {
        guard let code = language(of: prompt.sample), code != "en",
              let name = Locale(identifier: "en").localizedString(forLanguageCode: code) else { return (prompt.instructions, prompt.text) }
        return ("The person's locale is \(code). You MUST respond in \(name).\n" + prompt.instructions + "\nYou MUST write in \(name).",
                prompt.text + "\nYou MUST write every \"text\" and the \"gist\" in \(name).")
    }

    func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure> {
        guard isWanted() else { return .failure(.optedOut) }
        guard let isStillOpen = pass() else { return .failure(.privacyClosed) }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let answer: Result<String, YapCatchUpFailure>
            do {
                // Every prompt gets a session of its own: what one said is never context for the next.
                let (instructions, text) = Self.localized(prompt)
                let session = LanguageModelSession(model: .default, instructions: instructions)
                let schema = try Self.schema(for: prompt.answer)
                let options = (YapCatchUpGreedy.self as any YapCatchUpOptions.Type).make(prompt.maxTokens)
                answer = .success(try await session.respond(to: text, schema: schema, options: options).content.jsonString)
            } catch {
                // Which kind of error is all there is to say: its description can quote the text.
                answer = .failure(Task.isCancelled ? .cancelled : .classify(String(reflecting: error)))
            }
            // Told apart: after a lock or a Forget nobody else is asked, after the switch the next one is.
            guard isStillOpen() else { return .failure(.privacyClosed) }
            return isWanted() ? answer : .failure(.optedOut)
        }
        #endif
        _ = isStillOpen
        return .failure(.unsupportedOS)
    }

    #if canImport(FoundationModels)
    /// Built at run time and not with `@Generable`: the macro is a plug-in of one compiler, and Yap
    /// is built with two.
    @available(macOS 26.0, iOS 26.0, *)
    private static func schema(for answer: YapCatchUpPrompt.Answer) throws -> GenerationSchema {
        func property(_ name: String, _ description: String, _ schema: DynamicGenerationSchema) -> DynamicGenerationSchema.Property {
            DynamicGenerationSchema.Property(name: name, description: description, schema: schema)
        }
        let text = DynamicGenerationSchema(type: String.self)
        let item = DynamicGenerationSchema(name: "Item", properties: [
            property("turn", "id of the one line it comes from, like t17", text),
            property("text", "one short sentence that starts with the name on that line", text),
        ])
        func list(_ limit: Int) -> DynamicGenerationSchema {
            DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Item"), minimumElements: 0, maximumElements: limit)
        }
        let root: DynamicGenerationSchema
        switch answer {
        case .card:
            root = DynamicGenerationSchema(name: "CatchUp", properties: [
                property("gist", "what just happened, one or two short sentences", text),
                property("forYou", "put to the listener by somebody else", list(3)),
                property("decisions", "settled by several people", list(3)),
                property("openThreads", "unanswered questions and things to do", list(3)),
                property("positions", "what else people said, want or worry about", list(4)),
            ])
        case .notes:
            root = DynamicGenerationSchema(name: "Notes", properties: [property("notes", "the notes", list(6))])
        }
        return try GenerationSchema(root: root, dependencies: [item])
    }
    #endif
}

#if canImport(FoundationModels)
/// `init(sampling:)` is the spelling every SDK has. The newest calls it deprecated in favour of a
/// name the older one does not know, so it is reached through a protocol, without a warning on either.
@available(macOS 26.0, iOS 26.0, *)
private protocol YapCatchUpOptions {
    static func make(_ maxTokens: Int) -> GenerationOptions
}

@available(macOS 26.0, iOS 26.0, *)
private enum YapCatchUpGreedy: YapCatchUpOptions {
    @available(*, deprecated, message: "GenerationOptions(sampling:), for the older SDK")
    static func make(_ maxTokens: Int) -> GenerationOptions {
        GenerationOptions(sampling: .greedy, temperature: nil, maximumResponseTokens: maxTokens)
    }
}
#endif
