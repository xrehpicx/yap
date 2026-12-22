import Foundation
import YapCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Stage 5 of the dictation pipeline: Apple's on-device language model, asked to lightly
/// polish a dictation with exactly the prompt and few-shot examples Yap for Mac uses
/// (`YapDictationRewriter`).
///
/// It only produces an answer. Whether the answer is used is decided in YapCore, by
/// `YapDictationRewriter.validate`: anything but `.accept` and the text from the earlier
/// stages is kept as it was. Nothing leaves the iPhone, and nothing that was said is logged.
enum YapOnDeviceRewriter {
    /// Whether the model can be used right now, for Settings and the diagnostic log.
    static var availability: YapLanguageModelAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(.deviceNotEligible):
                return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled):
                return .notEnabled
            case .unavailable(.modelNotReady):
                return .modelNotReady
            @unknown default:
                return .unknown
            }
        }
        #endif
        return .unsupportedOS
    }

    /// Gets the model into memory while the user is still talking, so the polish at the end
    /// starts from a warm model. Returns at once; does nothing when there is no model.
    ///
    /// One session is made here, with the Mac's prompt and examples already in it, and kept.
    /// `respond(to:)` then uses that very session, so everything the model worked out about
    /// the prompt while warming up is still there when the text arrives.
    static func prewarm(style: YapDictationStyle = .standard) {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return }
            Task.detached(priority: .utility) {
                let key = SessionKey(system: YapDictationRewriter.systemPrompt, examples: YapDictationRewriter.fewShotMessages)
                let held = SessionSlot.shared.session(for: key) {
                    makeSession(system: key.system, examples: key.examples)
                }
                // `Clean:` and the opening delimiter: read before there is any text.
                held.session.prewarm(promptPrefix: Prompt(YapDictationRewriter.promptPrefix(style: style)))
                held.markWarmed()
            }
        }
        #endif
    }

    /// Called when a dictation stops. After a long one the model may have gone back to
    /// sleep, so the session that is waiting is woken once more while the words are being
    /// transcribed. It never makes a session, and does nothing after a short dictation:
    /// warming the model at the very moment it is asked to answer only slows the answer.
    static func rewarmAfterLongDictation(style: YapDictationStyle = .standard) {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard let held = SessionSlot.shared.waiting(), held.needsRewarming else { return }
            held.markWarmed()
            Task.detached(priority: .userInitiated) {
                held.session.prewarm(promptPrefix: Prompt(YapDictationRewriter.promptPrefix(style: style)))
            }
        }
        #endif
    }

    /// Lets go of the warmed session: the dictation it was for was cancelled.
    static func discardPrewarmedSession() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            SessionSlot.shared.clear()
        }
        #endif
    }

    /// Asks the model for its answer to `request`, giving up after a wait that grows with
    /// the length of the dictation (`YapRewriteTimeout`).
    static func respond(to request: YapDictationRewriter.Request) async -> YapRewriteResponse {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return .unavailable }
            return await race(request)
        }
        #endif
        return .unavailable
    }

    /// Asks the model to name a meeting (`YapMeetingTitle.modelRequest`). The session kept warm
    /// for the next dictation is left where it is.
    static func title(for request: YapDictationRewriter.Request) async -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return nil }
            if case .text(let answer) = await race(request, usesWarmedSession: false) { return answer }
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    /// The Mac's chat transcript, turn for turn: the system prompt as instructions, then each
    /// few-shot example as a prompt and the answer it should get.
    @available(iOS 26.0, *)
    private static func makeSession(system: String, examples: [[String: String]]) -> LanguageModelSession {
        var entries: [Transcript.Entry] = [
            .instructions(Transcript.Instructions(
                segments: [.text(Transcript.TextSegment(content: system))],
                toolDefinitions: []
            ))
        ]
        for example in examples {
            guard let content = example["content"] else { continue }
            let segment = Transcript.Segment.text(Transcript.TextSegment(content: content))
            if example["role"] == "assistant" {
                entries.append(.response(Transcript.Response(assetIDs: [], segments: [segment])))
            } else {
                entries.append(.prompt(Transcript.Prompt(segments: [segment])))
            }
        }
        return LanguageModelSession(model: .default, tools: [], transcript: Transcript(entries: entries))
    }

    /// Builds the generation options through `init(sampling:)`, the one spelling every SDK
    /// Yap is built with has. The newest SDK marks it deprecated in favour of a name the
    /// older one does not know, so it is reached through a protocol: the same call, and a
    /// build with no warning in it on either.
    @available(iOS 26.0, *)
    private protocol GreedyOptionsMaking {
        static func make(maximumResponseTokens: Int) -> GenerationOptions
    }

    @available(iOS 26.0, *)
    private enum GreedyOptions: GreedyOptionsMaking {
        @available(*, deprecated, message: "Uses GenerationOptions(sampling:) for SDK compatibility.")
        static func make(maximumResponseTokens: Int) -> GenerationOptions {
            GenerationOptions(sampling: .greedy, temperature: nil, maximumResponseTokens: maximumResponseTokens)
        }
    }

    /// What a session was built from. A session can only be reused for a request that
    /// has the same instructions and examples.
    private struct SessionKey: Equatable {
        var system: String
        var examples: [[String: String]]
    }

    /// A session, passed between the warm-up and the request that uses it.
    @available(iOS 26.0, *)
    private final class HeldSession: @unchecked Sendable {
        /// A model that has not been used for this long may have been unloaded again.
        private static let idleTime: TimeInterval = 20

        let session: LanguageModelSession
        let key: SessionKey
        private let lock = NSLock()
        private var warmedAt = Date()

        init(session: LanguageModelSession, key: SessionKey) {
            self.session = session
            self.key = key
        }

        func markWarmed() {
            lock.lock()
            warmedAt = Date()
            lock.unlock()
        }

        var needsRewarming: Bool {
            lock.lock()
            defer { lock.unlock() }
            return Date().timeIntervalSince(warmedAt) > Self.idleTime
        }
    }

    /// Holds the one warmed session between `prewarm()` and the request it is for.
    ///
    /// A session is used for one dictation and then let go: its transcript would otherwise
    /// grow with every dictation until it no longer fitted the model's context.
    @available(iOS 26.0, *)
    private final class SessionSlot: @unchecked Sendable {
        static let shared = SessionSlot()

        private let lock = NSLock()
        private var held: HeldSession?

        /// The session being kept for `key`, made with `make` if there is none.
        func session(for key: SessionKey, make: () -> LanguageModelSession) -> HeldSession {
            lock.lock()
            defer { lock.unlock() }
            if let held, held.key == key {
                return held
            }
            let fresh = HeldSession(session: make(), key: key)
            held = fresh
            return fresh
        }

        /// Hands over the warmed session if it fits `key`, and forgets it either way: one
        /// that does not fit this dictation will not fit the next one better.
        func take(for key: SessionKey) -> HeldSession? {
            lock.lock()
            defer { lock.unlock() }
            let current = held
            held = nil
            return current?.key == key ? current : nil
        }

        /// The session that is being kept, if there is one. It stays where it is.
        func waiting() -> HeldSession? {
            lock.lock()
            defer { lock.unlock() }
            return held
        }

        func clear() {
            lock.lock()
            held = nil
            lock.unlock()
        }
    }

    /// Whichever comes first: the model's answer, or the timeout.
    @available(iOS 26.0, *)
    private static func race(
        _ request: YapDictationRewriter.Request,
        usesWarmedSession: Bool = true
    ) async -> YapRewriteResponse {
        let answer = YapOneAnswer<YapRewriteResponse>()
        let timeout = YapRewriteTimeout.seconds(for: request.input)
        let key = SessionKey(system: request.system, examples: request.examples)
        // The session that was warmed while the user talked. With learned hints in the
        // instructions it does not fit, and a new one is made for this dictation alone.
        let warmed = usesWarmedSession ? SessionSlot.shared.take(for: key) : nil
        let reused = warmed != nil
        let held = warmed ?? HeldSession(session: makeSession(system: request.system, examples: request.examples), key: key)

        let generation = Task.detached(priority: .userInitiated) {
            // Greedy decoding: the Mac asks for temperature 0. The same text always gets the
            // same polish, and the model has no room to be creative.
            let options = (GreedyOptions.self as GreedyOptionsMaking.Type).make(maximumResponseTokens: request.maxTokens)
            do {
                let response = try await held.session.respond(to: request.prompt, options: options)
                answer.give(.text(response.content))
            } catch {
                if Task.isCancelled {
                    answer.give(.timedOut)
                    return
                }
                // The kind of failure only. Told apart by name, because the SDKs Yap is
                // built with spell these errors differently.
                switch YapRewriteFailure.classify(String(reflecting: error)) {
                case .throttled:
                    // iOS is holding the model back: too many requests, or Yap is in the
                    // background. Nothing is wrong, and nothing is logged as an error.
                    answer.give(.throttled)
                case .contextLimit, .other:
                    answer.give(.failed)
                }
            }
        }
        let timer = Task.detached {
            try? await Task.sleep(for: .milliseconds(Int(timeout * 1000)))
            guard !Task.isCancelled else { return }
            answer.give(.timedOut)
            generation.cancel()
        }
        let response = await withTaskCancellationHandler {
            await answer.wait()
        } onCancel: {
            generation.cancel()
            answer.give(.timedOut)
        }
        timer.cancel()
        // The session has this dictation in its transcript now, or failed: never used again.
        yapLog(.app, "polish.session", [
            "reused": reused,
            "timeout_ms": Int(timeout * 1000),
            "outcome": String(describing: response).components(separatedBy: "(").first
        ])
        return response
    }
    #endif
}

