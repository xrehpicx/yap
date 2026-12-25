import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(YapMesh)
import YapMesh
#endif
#if os(macOS)
import Security
#endif

/// Lyla's answers by Apple's models: the one on this device, and the one Apple runs in Private Cloud Compute. They
/// write a word at a time and look things up by themselves, with the tools below.
///
/// In the two app targets only (`ios/Yap/Services` and `native/Sources/yap-helper`, the same file), so that no
/// extension carries a language model.
enum YapLylaAppleEngine {
    enum Model: Sendable { case device, cloud }

    /// Why a model of Apple's cannot be asked now, in a few plain words for Settings. Nil when it can.
    static func obstacle(_ model: Model) -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, macOS 26.0, *) else { return needs(26) }
        switch model {
        case .device:
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.deviceNotEligible): return "Apple Intelligence isn’t supported here."
            case .unavailable(.appleIntelligenceNotEnabled): return "Apple Intelligence is off."
            case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading."
            @unknown default: return "Apple Intelligence isn’t available right now."
            }
        case .cloud:
            #if compiler(>=6.4)
            guard #available(iOS 27.0, macOS 27.0, *) else { return needs(27) }
            // Asked first: the model says that it is available to an app that may not use it, and ends that app when
            // it is asked for something.
            guard mayUseCloud else { return notYet }
            let cloud = PrivateCloudComputeLanguageModel()
            switch cloud.availability {
            case .available: return cloud.quotaUsage.isLimitReached ? "Today’s limit for Private Cloud Compute is used up." : nil
            case .unavailable(.deviceNotEligible): return "Private Cloud Compute isn’t supported here."
            default: return "Private Cloud Compute isn’t available right now."
            }
            #else
            return notYet
            #endif
        }
        #else
        return needs(model == .cloud ? 27 : 26)
        #endif
    }

    private static let notYet = "Private Cloud Compute isn’t available in this version of Yap yet."

    private static func needs(_ version: Int) -> String {
        #if os(macOS)
        return "Needs macOS \(version)."
        #else
        return "Needs iOS \(version)."
        #endif
    }

    /// Yap was signed with Apple's leave to use Private Cloud Compute: `com.apple.developer.private-cloud-compute`,
    /// which Apple gives to a developer who asks for it. An iPhone app cannot read what it was signed with, so
    /// `YapPrivateCloudCompute` in its Info.plist goes in together with the entitlement. Without either, never.
    static let mayUseCloud: Bool = {
        #if os(macOS)
        guard let me = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(me, "com.apple.developer.private-cloud-compute" as CFString, nil) as? Bool == true
        #else
        return Bundle.main.object(forInfoDictionaryKey: "YapPrivateCloudCompute") as? Bool == true
        #endif
    }()

    /// What it writes, told as far as it is. Nil when it could not: not there, over a limit, too much to read, or it
    /// would not. Somebody else is asked then.
    @MainActor
    static func answer(_ model: Model, _ toolbox: YapLylaToolbox, show: @escaping @MainActor (String) -> Bool) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, macOS 26.0, *), obstacle(model) == nil, toolbox.isOpen else { return nil }
        for round in 0..<2 {
            // After it was stopped for asking on and on, or had too much to read, once more: with the lines it has by
            // then, no tools, and without what was said before.
            guard let session = made(model, toolbox, isLast: round > 0) else { return nil }
            do {
                var written = ""
                let text = toolbox.prompt.text(toolbox.lines)
                let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: YapLylaPrompt.answerTokens)
                for try await part in session.streamResponse(to: text, options: options) {
                    written = part.content
                    guard !Task.isCancelled, show(written) else { return nil }
                }
                return Task.isCancelled || !toolbox.isOpen ? nil : written
            } catch {
                guard !Task.isCancelled, toolbox.isOpen, toolbox.shortcut == nil, round == 0, isWorthAnother(error) else { return nil }
            }
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private static func isWorthAnother(_ error: Error) -> Bool {
        if let called = error as? LanguageModelSession.ToolCallError { return called.underlyingError as? YapLylaToolbox.Stop == .enough }
        if case .exceededContextWindowSize = error as? LanguageModelSession.GenerationError { return true }
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *), case .contextSizeExceeded = error as? LanguageModelError { return true }
        #endif
        return false
    }

    @available(iOS 26.0, macOS 26.0, *)
    @MainActor
    private static func made(_ model: Model, _ toolbox: YapLylaToolbox, isLast: Bool) -> LanguageModelSession? {
        var tools: [any Tool] = isLast ? [] : [YapLylaRecentTool(toolbox: toolbox), YapLylaSearchTool(toolbox: toolbox)]
        if !isLast, toolbox.canRunOnMac { tools.append(YapLylaShortcutTool(toolbox: toolbox)) }
        // What was said before goes in as what was said, and not as something to read.
        func said(_ text: String) -> [Transcript.Segment] { [.text(.init(content: text))] }
        var entries: [Transcript.Entry] = [.instructions(.init(
            segments: said(toolbox.prompt.instructions), toolDefinitions: tools.map { Transcript.ToolDefinition(tool: $0) }))]
        if !isLast {
            for one in toolbox.prompt.memory.exchanges {
                entries.append(.prompt(.init(segments: said(one.question))))
                entries.append(.response(.init(assetIDs: [], segments: said(one.answer))))
            }
        }
        let transcript = Transcript(entries: entries)
        switch model {
        case .device:
            // What it reads is the user's own record. As it comes, the model will not say that "we have to shoot before
            // six": this is the setting Apple has for text that somebody brings along.
            let own = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            return LanguageModelSession(model: own, tools: tools, transcript: transcript)
        case .cloud:
            #if compiler(>=6.4)
            if #available(iOS 27.0, macOS 27.0, *), mayUseCloud {
                return LanguageModelSession(model: PrivateCloudComputeLanguageModel(), tools: tools, transcript: transcript)
            }
            #endif
            return nil
        }
    }
    #endif
}

#if canImport(FoundationModels)
/// What was going on in a time.
@available(iOS 26.0, macOS 26.0, *)
struct YapLylaRecentTool: Tool {
    let toolbox: YapLylaToolbox
    let name = "listRecentActivity"
    let description = "Lists the meetings, moments, notes and photos of a time, from the user's journal."

    @Generable
    struct Arguments {
        @Guide(description: "today, yesterday, this week, last week or last N days")
        var range: String
    }

    func call(arguments: Arguments) async throws -> String { try await toolbox.run(.recent(range: arguments.range)) }
}

/// What was said about something, or by somebody. On an iPhone also what a paired Mac has.
@available(iOS 26.0, macOS 26.0, *)
struct YapLylaSearchTool: Tool {
    let toolbox: YapLylaToolbox
    let name = "searchJournal"
    let description = "Searches the user's journal for a subject or a person. For anything the lines you have do not say."

    @Generable
    struct Arguments {
        @Guide(description: "The subject in a few words. Empty for everything")
        var query: String
        @Guide(description: "Whose words, by name. Empty for everybody")
        var person: String
        @Guide(description: "today, yesterday, this week, last week, last N days, or empty for any time")
        var range: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await toolbox.run(.search(query: arguments.query, person: arguments.person, range: arguments.range))
    }
}

/// Asks the user whether a Shortcut is to be run on their Mac. It runs nothing: it ends the answer, and the chat asks.
@available(iOS 26.0, macOS 26.0, *)
struct YapLylaShortcutTool: Tool {
    let toolbox: YapLylaToolbox
    let name = "runOnMac"
    let description = "Asks the user to confirm running a Shortcut on their Mac. Only when the user asks for a Shortcut to be run."

    @Generable
    struct Arguments {
        @Guide(description: "The name of the Shortcut, as the user said it")
        var shortcutName: String
    }

    func call(arguments: Arguments) async throws -> String { try await toolbox.run(.shortcut(name: arguments.shortcutName)) }
}
#endif
