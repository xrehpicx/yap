import Foundation

// Translating on this iPhone, for a draft in the keyboard and for subtitles under what
// Ambient hears.
//
// Apple's Translation framework does the work, in the app. The engine never asks it for a
// language that is not already downloaded, which is the one case where it would go online.
// What was translated is kept in memory only, and is gone the moment Privacy Lock is on.

// MARK: - Languages

/// A language Yap can translate from or to: "en", "fr-CA", "zh-Hant".
///
/// Two tags are the same language when the language and the script are: a pack for "en-US"
/// does for "en-GB", and "zh-TW" is Traditional Chinese, which Simplified is not.
public struct YapTranslationLanguage: Hashable, Sendable, Codable {
    /// The shortest tag that means the same: "en" for "en-US", "zh-TW" for "zh-Hant-TW".
    public let tag: String
    private let key: String

    /// `nil` for something that is not a language's tag.
    public init?(_ tag: String) {
        self.init(Locale.Language(identifier: tag.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-")))
    }

    public init?(_ language: Locale.Language) {
        guard let code = language.languageCode, code.isISOLanguage, !["und", "mul", "zxx", "mis"].contains(code.identifier) else {
            return nil
        }
        // "zh-TW" does not say which script it means; its long form, "zh-Hant-TW", does.
        let script = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
        self.tag = language.minimalIdentifier
        self.key = [code.identifier(.alpha2) ?? code.identifier, script?.identifier ?? ""].joined(separator: "-").lowercased()
    }

    public var localeLanguage: Locale.Language { Locale.Language(identifier: tag) }

    public static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let language = YapTranslationLanguage(raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a language"))
        }
        self = language
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(tag)
    }
}

// MARK: - Requests and answers

public struct YapTranslationRequest: Hashable, Sendable, YapPrivateContent {
    public let text: String
    public let source: YapTranslationLanguage
    public let target: YapTranslationLanguage
}

public struct YapTranslation: Equatable, Sendable, YapPrivateContent {
    public let originalText: String
    public let translatedText: String
    public let sourceLanguage: YapTranslationLanguage
    public let targetLanguage: YapTranslationLanguage
}

/// A line under a turn: what was said, in the reader's language.
public struct YapBilingualSubtitle: Codable, Equatable, Identifiable, Sendable, YapPrivateContent {
    public let turnID: UUID
    public let originalText: String
    public let translatedText: String
    public let sourceLanguage: YapTranslationLanguage
    public let targetLanguage: YapTranslationLanguage

    public var id: UUID { turnID }
}

public enum YapTranslationFailure: Error, Equatable, Sendable {
    case nothingToTranslate
    case tooLong
    case sameLanguage
    /// These have to be downloaded first. Yap never does that by itself.
    case packsMissing([YapTranslationLanguage])
    case privacyLocked
    /// The user typed on, the turn was deleted, Privacy Lock came on or a pack went, while
    /// this was under way.
    case superseded
    case failed
}

/// Apple's `TranslationSession`, or a stand-in in a test. Only called for languages that are
/// installed, and must never go online. It may find that a pair is not there after all, and
/// throws `YapTranslationFailure.packsMissing` then.
public protocol YapOfflineTranslating: Sendable {
    /// `isWanted` is asked again right before the words are handed to the system: one that had to
    /// wait may find Privacy Lock on, or its turn deleted.
    func translate(_ request: YapTranslationRequest, while isWanted: @escaping @Sendable () -> Bool) async throws -> String
}

/// Leave to put a line under one turn, taken before anything is waited for. A lock, a deletion,
/// a clear or switching subtitles off takes it back, and nothing gives it again: whatever was
/// waiting when that happened has nothing to come back to.
public struct YapSubtitlePass: Equatable, Sendable, YapPrivateContent {
    public let turn: YapTranscriptTurn
    public let source: YapTranslationLanguage
    public let target: YapTranslationLanguage
    fileprivate let wipe: Int
    fileprivate let ticket: YapOfflineTranslationEngine.Ticket
}

// MARK: - Engine

public final class YapOfflineTranslationEngine: @unchecked Sendable {
    public static let maxCharacters = 2_000

    private struct State {
        var installed = Set<YapTranslationLanguage>()
        var isLocked: Bool
        /// Goes up whenever answers still on their way are no longer wanted.
        var generation = 0
        /// Goes up whenever every subtitle was wiped. A pack that went does not wipe any.
        var wipes = 0
        var wantsSubtitles = true
        var latestLiveRequest = 0
        var cache: [YapTranslationRequest: YapTranslation] = [:]
        /// Least recently used first.
        var cacheOrder: [YapTranslationRequest] = []
        var subtitles: [UUID: YapBilingualSubtitle] = [:]
        var subtitleOrder: [UUID] = []
        /// Subtitles being made, by turn and by ticket. One whose ticket is gone when its
        /// answer comes belongs to a turn that was deleted.
        var attaching: [UUID: [Int: YapTranslationRequest]] = [:]
        var latestTicket = 0

        /// Whether a subtitle is still wanted. Yes for a translation that is for no turn.
        func isWanted(_ ticket: Ticket?) -> Bool {
            ticket.map { attaching[$0.turnID]?[$0.number] != nil } ?? true
        }

        /// Whether the line `pass` is for may still be made.
        func isCurrent(_ pass: YapSubtitlePass) -> Bool {
            !isLocked && wantsSubtitles && wipes == pass.wipe && isWanted(pass.ticket)
        }

        mutating func forgetText() {
            generation += 1
            wipes += 1
            cache = [:]
            cacheOrder = []
            subtitles = [:]
            subtitleOrder = []
            attaching = [:]
        }
    }

    fileprivate struct Ticket: Equatable, Sendable {
        var turnID: UUID
        var number: Int
    }

    private let translator: any YapOfflineTranslating
    private let cacheLimit: Int
    private let subtitleLimit: Int
    private let lock = NSLock()
    private var state: State

    public init(
        translator: any YapOfflineTranslating, privacyLockEnabled: Bool, cacheLimit: Int = 64, subtitleLimit: Int = 400
    ) {
        self.translator = translator
        self.cacheLimit = max(1, cacheLimit)
        self.subtitleLimit = max(1, subtitleLimit)
        self.state = State(isLocked: privacyLockEnabled)
    }

    // MARK: Packs

    /// The languages that are on this iPhone, as the system says now.
    public func setInstalledPacks(_ languages: [Locale.Language]) {
        let installed = Set(languages.compactMap { YapTranslationLanguage($0) })
        lock.withLock {
            // What a removed pack had translated can stay; what it is still working on cannot.
            if !state.installed.isSubset(of: installed) { state.generation += 1 }
            state.installed = installed
        }
    }

    /// The same, by BCP-47 tag. Tags that are no language are left out.
    public func setInstalledPacks(tags: [String]) {
        setInstalledPacks(tags.compactMap { YapTranslationLanguage($0)?.localeLanguage })
    }

    /// In the order of their tags.
    public var installedPacks: [YapTranslationLanguage] {
        lock.withLock { state.installed }.sorted { $0.tag < $1.tag }
    }

    /// Why this pair cannot be translated now. `nil` when it can.
    public func problem(from source: YapTranslationLanguage, to target: YapTranslationLanguage) -> YapTranslationFailure? {
        lock.withLock { problem(source, target) }
    }

    private func problem(_ source: YapTranslationLanguage, _ target: YapTranslationLanguage) -> YapTranslationFailure? {
        if state.isLocked { return .privacyLocked }
        if source == target { return .sameLanguage }
        let missing = [source, target].filter { !state.installed.contains($0) }
        return missing.isEmpty ? nil : .packsMissing(missing)
    }

    // MARK: Privacy Lock

    /// Turning it on forgets everything translated so far, and drops what is on its way.
    public func setPrivacyLock(_ isEnabled: Bool) {
        lock.withLock {
            state.isLocked = isEnabled
            if isEnabled { state.forgetText() }
        }
    }

    public var isLocked: Bool { lock.withLock { state.isLocked } }

    /// Forgets everything translated so far: Ambient was cleared, or memory is short.
    public func clear() {
        lock.withLock { state.forgetText() }
    }

    /// Switching subtitles off wipes them, and drops those on their way.
    public func setSubtitlesEnabled(_ isEnabled: Bool) {
        lock.withLock {
            state.wantsSubtitles = isEnabled
            if !isEnabled { state.forgetText() }
        }
    }

    var cachedCount: Int { lock.withLock { state.cache.count } }
    var attachingCount: Int { lock.withLock { state.attaching.values.reduce(0) { $0 + $1.count } } }

    // MARK: Keyboard Live Translate

    /// The draft in another language. Only the last request made is answered: one the user
    /// has typed past comes back as `.superseded`, however late it arrives.
    public func liveTranslate(
        _ draft: String, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) async -> Result<YapTranslation, YapTranslationFailure> {
        let ticket = lock.withLock {
            state.latestLiveRequest += 1
            return state.latestLiveRequest
        }
        let result = await translate(draft, from: source, to: target)
        let isLatest = lock.withLock { state.latestLiveRequest == ticket }
        return isLatest ? result : .failure(.superseded)
    }

    /// The draft was sent or the drawer closed: whatever is on its way is not wanted.
    public func cancelLiveTranslate() {
        lock.withLock { state.latestLiveRequest += 1 }
    }

    // MARK: Translating

    private enum Start {
        case answered(Result<YapTranslation, YapTranslationFailure>)
        case ask(generation: Int)
    }

    public func translate(
        _ text: String, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) async -> Result<YapTranslation, YapTranslationFailure> {
        await translate(Self.request(text, from: source, to: target), for: nil)
    }

    /// The same, and nothing of it is remembered: a dictation is gone from here once it has been
    /// pasted, so deleting it from the history leaves no copy.
    public func translateOnce(
        _ text: String, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) async -> Result<YapTranslation, YapTranslationFailure> {
        await translate(Self.request(text, from: source, to: target), for: nil, remembers: false)
    }

    private static func request(
        _ text: String, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) -> YapTranslationRequest {
        YapTranslationRequest(text: text.trimmingCharacters(in: .whitespacesAndNewlines), source: source, target: target)
    }

    private func translate(
        _ request: YapTranslationRequest, for pass: YapSubtitlePass?, remembers: Bool = true
    ) async -> Result<YapTranslation, YapTranslationFailure> {
        let generation: Int
        switch start(request, for: pass) {
        case .answered(let result): return result
        case .ask(let current): generation = current
        }
        do {
            let answer = try await translator.translate(request) { [weak self] in
                self?.isWanted(generation: generation, pass: pass) ?? false
            }
            return finish(request, answer: answer, generation: generation, pass: pass, remembers: remembers)
        } catch {
            // Locked or superseded meanwhile comes before what the translator says went wrong.
            let result = finish(request, answer: nil, generation: generation, pass: pass, remembers: false)
            guard case .failure(.failed) = result, let failure = error as? YapTranslationFailure else { return result }
            return .failure(failure)
        }
    }

    private func isWanted(generation: Int, pass: YapSubtitlePass?) -> Bool {
        lock.withLock {
            guard !state.isLocked, state.generation == generation else { return false }
            return pass.map { state.isCurrent($0) } ?? true
        }
    }

    private func start(_ request: YapTranslationRequest, for pass: YapSubtitlePass?) -> Start {
        lock.withLock {
            if state.isLocked { return .answered(.failure(.privacyLocked)) }
            if let pass, !state.isCurrent(pass) { return .answered(.failure(.superseded)) }
            if let problem = problem(request.source, request.target) { return .answered(.failure(problem)) }
            guard !request.text.isEmpty else { return .answered(.failure(.nothingToTranslate)) }
            guard request.text.count <= Self.maxCharacters else { return .answered(.failure(.tooLong)) }
            if let known = state.cache[request] {
                touch(request)
                return .answered(.success(known))
            }
            return .ask(generation: state.generation)
        }
    }

    private func finish(
        _ request: YapTranslationRequest, answer: String?, generation: Int, pass: YapSubtitlePass?, remembers: Bool
    ) -> Result<YapTranslation, YapTranslationFailure> {
        lock.withLock {
            guard !state.isLocked else { return .failure(.privacyLocked) }
            guard state.generation == generation, pass.map({ state.isCurrent($0) }) ?? true else {
                return .failure(.superseded)
            }
            let translated = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !translated.isEmpty else { return .failure(.failed) }
            let translation = YapTranslation(
                originalText: request.text, translatedText: translated,
                sourceLanguage: request.source, targetLanguage: request.target
            )
            guard remembers else { return .success(translation) }
            state.cache[request] = translation
            touch(request)
            while state.cacheOrder.count > cacheLimit { state.cache[state.cacheOrder.removeFirst()] = nil }
            return .success(translation)
        }
    }

    private func touch(_ request: YapTranslationRequest) {
        state.cacheOrder.removeAll { $0 == request }
        state.cacheOrder.append(request)
    }

    // MARK: Ambient subtitles

    /// To be asked for before the first `await` on the way to a line, and given back with
    /// `endSubtitle`. `nil` while Privacy Lock is on or subtitles are off.
    public func beginSubtitle(
        for turn: YapTranscriptTurn, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) -> YapSubtitlePass? {
        lock.withLock {
            guard !state.isLocked, state.wantsSubtitles else { return nil }
            state.latestTicket += 1
            let ticket = Ticket(turnID: turn.id, number: state.latestTicket)
            state.attaching[turn.id, default: [:]][ticket.number] = Self.request(turn.text, from: source, to: target)
            return YapSubtitlePass(turn: turn, source: source, target: target, wipe: state.wipes, ticket: ticket)
        }
    }

    /// To be asked again after every `await`.
    public func isCurrent(_ pass: YapSubtitlePass) -> Bool { lock.withLock { state.isCurrent(pass) } }

    public func endSubtitle(_ pass: YapSubtitlePass) {
        lock.withLock {
            state.attaching[pass.turn.id]?[pass.ticket.number] = nil
            if state.attaching[pass.turn.id]?.isEmpty == true { state.attaching[pass.turn.id] = nil }
        }
    }

    /// Translates a turn and keeps the line for it.
    @discardableResult
    public func attachSubtitle(
        to turn: YapTranscriptTurn, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) async -> Result<YapBilingualSubtitle, YapTranslationFailure> {
        guard let pass = beginSubtitle(for: turn, from: source, to: target) else {
            return .failure(isLocked ? .privacyLocked : .superseded)
        }
        defer { endSubtitle(pass) }
        return await attachSubtitle(pass)
    }

    /// The same, for a line that was begun earlier. Nothing is asked of the system for a pass that
    /// was taken back, and nothing is kept for one that is taken back meanwhile.
    public func attachSubtitle(_ pass: YapSubtitlePass) async -> Result<YapBilingualSubtitle, YapTranslationFailure> {
        let turn = pass.turn
        switch await translate(Self.request(turn.text, from: pass.source, to: pass.target), for: pass) {
        case .failure(let failure): return .failure(failure)
        case .success(let translation):
            let subtitle = YapBilingualSubtitle(
                turnID: turn.id, originalText: turn.text, translatedText: translation.translatedText,
                sourceLanguage: pass.source, targetLanguage: pass.target
            )
            return keep(subtitle, pass: pass) ? .success(subtitle) : .failure(.superseded)
        }
    }

    private func keep(_ subtitle: YapBilingualSubtitle, pass: YapSubtitlePass) -> Bool {
        lock.withLock {
            guard state.isCurrent(pass) else { return false }
            state.subtitles[subtitle.turnID] = subtitle
            state.subtitleOrder.removeAll { $0 == subtitle.turnID }
            state.subtitleOrder.append(subtitle.turnID)
            while state.subtitleOrder.count > subtitleLimit { state.subtitles[state.subtitleOrder.removeFirst()] = nil }
            return true
        }
    }

    /// The line under a turn. `nil` when there is none, and when the turn has been corrected
    /// since: the line would be a translation of something else.
    public func subtitle(for turn: YapTranscriptTurn) -> YapBilingualSubtitle? {
        lock.withLock { state.subtitles[turn.id] }.flatMap { $0.originalText == turn.text ? $0 : nil }
    }

    /// The turn was deleted. What the cache has of it goes too, and a translation of it that
    /// is still on its way is dropped when it comes. Those of other turns go on.
    public func removeSubtitle(turnID: UUID) {
        lock.withLock {
            var texts = Set((state.attaching.removeValue(forKey: turnID) ?? [:]).values.map(\.text))
            if let gone = state.subtitles.removeValue(forKey: turnID) {
                state.subtitleOrder.removeAll { $0 == turnID }
                texts.insert(gone.originalText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard !texts.isEmpty else { return }
            state.cacheOrder.removeAll { texts.contains($0.text) }
            state.cache = state.cache.filter { !texts.contains($0.key.text) }
        }
    }
}
