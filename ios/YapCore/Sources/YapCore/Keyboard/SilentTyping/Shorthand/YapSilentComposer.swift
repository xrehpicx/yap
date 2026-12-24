import Foundation

/// `YapDraftTasks`' prompts, and none at all under Privacy Lock: also for a Gist, which Yap could
/// write out without the model.
public struct YapSilentComposePrompts: YapSilentPromptBuilder {
    public init() {}

    public func prompt(
        for request: YapSilentComposeRequest, privacyLockEnabled: Bool
    ) -> Result<YapOnDevicePrompt, YapDraftRejection> {
        guard !privacyLockEnabled else { return .failure(.privacyLocked) }
        return YapDraftTasks.prompt(draft: request.draft, transform: request.transform, privacyLockEnabled: false).map { made in
            guard case .gist = request else { return made }
            var made = made
            made.instructions += " There is one fragment on each line. Keep their order, and add no greeting, no name, no time"
                + " and no thanks that is not in them."
            return made
        }
    }
}

/// Writes a message whole on this iPhone's model: a Gist, or an answer from the Reply Pad.
///
/// The model is handed over by Yap (`YapSilentComposeService`): the keyboard carries none.
///
/// Every answer is checked before anyone sees it, and nothing of it is logged. With Privacy Lock on,
/// or when there is no telling, there is no text at all, not even the fragments': that is asked
/// before there is a prompt, whoever makes it, before the model is given it, and again when the model
/// has answered or failed.
public struct YapSilentComposer: Sendable {
    /// Longer than this nobody waits for a message.
    public static let defaultPatience: TimeInterval = 8

    private let model: any YapOnDeviceTextModel
    private let prompts: any YapSilentPromptBuilder
    private let patience: TimeInterval
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameter isPrivacyLocked: `true` as well when there is no telling.
    public init(
        model: any YapOnDeviceTextModel, prompts: any YapSilentPromptBuilder = YapSilentComposePrompts(),
        patience: TimeInterval = YapSilentComposer.defaultPatience, isPrivacyLocked: @escaping @Sendable () -> Bool
    ) {
        self.model = model
        self.prompts = prompts
        self.patience = patience
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// Goes by what `store` has saved: only a lock that every copy says is off is off.
    public init(
        model: any YapOnDeviceTextModel, prompts: any YapSilentPromptBuilder = YapSilentComposePrompts(), store: YapSharedStore
    ) {
        self.init(model: model, prompts: prompts) { !store.isPrivacyLockConfirmedOff() }
    }

    public var isAvailable: Bool { model.isAvailable && !isPrivacyLocked() }

    /// What there is without the model: a Gist's fragments as sentences, and no answer at all.
    /// Not for Privacy Lock: `compose` is what asks for that.
    static func fallback(for request: YapSilentComposeRequest) -> String {
        switch request {
        case .gist(let beats): return YapGist.message(from: beats)
        case .reply: return ""
        }
    }

    /// `rejection` says why the text is not the model's. For `.privacyLocked` it is empty.
    public func compose(_ request: YapSilentComposeRequest) async -> YapDraftResult {
        let nothing = YapDraftResult(text: "", rejection: .privacyLocked)
        func keep(_ reason: YapDraftRejection) -> YapDraftResult {
            // Asked here, so that no way out of this writes the fragments out under the lock.
            guard reason != .privacyLocked, !isPrivacyLocked() else { return nothing }
            return YapDraftResult(text: Self.fallback(for: request), rejection: reason)
        }
        guard !isPrivacyLocked() else { return nothing }
        let prompt: YapOnDevicePrompt
        switch prompts.prompt(for: request, privacyLockEnabled: false) {
        case .success(let made): prompt = made
        case .failure(let reason): return keep(reason)
        }
        guard model.isAvailable else { return keep(.modelUnavailable) }
        // The lock may have gone on while the prompt was made.
        guard !isPrivacyLocked() else { return nothing }
        guard let response = await answer(to: prompt) else { return keep(.modelFailed) }
        guard !isPrivacyLocked() else { return nothing }
        switch YapDraftTasks.resolve(response, draft: request.draft, transform: request.transform) {
        case .failure(let reason): return keep(reason)
        case .success(let text):
            if case .gist(let beats) = request, Self.addsWhatNobodySaid(text, beats: beats) { return keep(.changedFacts) }
            return YapDraftResult(text: text, rejection: nil)
        }
    }

    /// The model's answer, or `nil` when it fails or takes too long.
    private func answer(to prompt: YapOnDevicePrompt) async -> String? {
        let answer = YapOneAnswer<String?>()
        let model = model, patience = patience, isPrivacyLocked = isPrivacyLocked
        let asking = Task {
            // This may begin a while after it was asked for.
            guard !isPrivacyLocked() else { return answer.give(nil) }
            answer.give(try? await model.respond(to: prompt))
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(patience, 0) * 1e9))
            if !Task.isCancelled { answer.give(nil) }
        }
        let response = await withTaskCancellationHandler { await answer.wait() } onCancel: { answer.give(nil) }
        asking.cancel()
        timer.cancel()
        return response
    }

    /// A name, a day or a time in the message that is in none of the fragments, or more or fewer
    /// "not"s than they have. That the message says no somewhere, as they do, is not enough:
    /// "order without me" is no reason for "I'm not running late".
    static func addsWhatNobodySaid(_ text: String, beats: [String]) -> Bool {
        func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map { YapShorthandToken(String($0)).core } }
        func negations(_ words: [String]) -> Int {
            words.filter { YapShorthandSafety.isNegation(YapKeyboardEditDistance.normalized($0)) }.count
        }
        guard negations(words(text)) == negations(beats.flatMap(words)) else { return true }
        let said = Set(beats.flatMap(words).map(YapKeyboardEditDistance.normalized))
        var isFirst = true
        for (word, raw) in zip(words(text), text.split(whereSeparator: \.isWhitespace)) {
            defer { isFirst = raw.last.map(YapTextClass.sentenceTerminators.contains) ?? false }
            let key = YapKeyboardEditDistance.normalized(word)
            if said.contains(key) || said.contains(key.hasSuffix("'s") ? String(key.dropLast(2)) : key) { continue }
            switch YapShorthandSafety.kind(of: isFirst ? key : word) {
            case .time?, .name?: return true
            case .negation?, nil: break
            }
        }
        return false
    }
}
