import Combine
import Foundation
import YapCore

/// Translation in Yap, all of it on this iPhone: a finished dictation into the language it is to
/// be pasted in, and subtitles under what was heard in another language. Both are off until they
/// are switched on, and until then this asks the system nothing.
@MainActor
final class YapOfflineTranslationService: ObservableObject {
    static let shared = YapOfflineTranslationService()

    @Published var dictation: YapDictationTranslationSettings {
        didSet { if dictation != oldValue { dictation.save(to: defaults) } }
    }
    var subtitles: YapSubtitleSettings {
        get { board.settings }
        set {
            guard newValue != board.settings else { return }
            newValue.save(to: defaults)
            board.settings = newValue
        }
    }
    /// What the last dictation was in, for the chip. `nil` until one has been translated.
    @Published private(set) var lastHeard: YapTranslationLanguage?
    /// Which languages can be translated into a target, by target, as the system last said.
    @Published private(set) var packs: [YapTranslationLanguage: [YapTranslationLanguage: YapTranslationPackStatus]] = [:]
    /// Goes up whenever a turn may have another line under it.
    @Published private(set) var revision = 0

    let engine: YapOfflineTranslationEngine
    private let board: YapSubtitleBoard
    private let defaults: UserDefaults

    init(store: YapSharedStore = .shared) {
        defaults = store.translationDefaults
        dictation = .load(from: defaults)
        engine = YapOfflineTranslationEngine(
            translator: YapAppleOfflineTranslator(), privacyLockEnabled: store.loadSettings().privacyLockEnabled)
        board = YapSubtitleBoard(engine: engine, settings: .load(from: defaults))
        board.status = { [weak self] in await self?.check(from: $0, to: $1) ?? .unavailable }
        board.onChange = { [weak self] in self?.revision += 1 }
    }

    // MARK: - Privacy

    /// Turning the lock on wipes every translation and subtitle before this returns, and drops
    /// those on their way.
    func setPrivacyLocked(_ isLocked: Bool) {
        board.setPrivacyLocked(isLocked)
        if isLocked { lastHeard = nil }
    }

    /// Turns that were deleted. Their subtitles go now, and one being made is thrown away.
    func forget(turns ids: some Sequence<UUID>) { board.forget(turns: ids) }

    /// The timeline was cleared: `ids` are the turns that were on it.
    func forgetEverything(turns ids: some Sequence<UUID>) {
        board.forget(turns: ids)
        board.clear()
    }

    // MARK: - Packs

    /// Asks the system about one pair, and tells the engine only of what is installed.
    private func check(from source: YapTranslationLanguage, to target: YapTranslationLanguage) async -> YapTranslationPackStatus {
        note(await YapAppleOfflineTranslator.status(from: source, to: target), from: source, to: target)
    }

    @discardableResult
    private func note(
        _ status: YapTranslationPackStatus, from source: YapTranslationLanguage, to target: YapTranslationLanguage
    ) -> YapTranslationPackStatus {
        if packs[target]?[source] != status { packs[target, default: [:]][source] = status }
        let installed = packs.reduce(into: Set<YapTranslationLanguage>()) { all, entry in
            let ready = entry.value.filter { $0.value == .installed }.keys
            if !ready.isEmpty { all.formUnion(ready) ; all.insert(entry.key) }
        }
        if Set(engine.installedPacks) != installed { engine.setInstalledPacks(installed.map(\.localeLanguage)) }
        return status
    }

    /// Every language against `target`, for Settings.
    func refreshPacks(to target: YapTranslationLanguage) async {
        for source in YapTranslationLanguage.offered where source != target {
            guard !Task.isCancelled else { return }
            // One that does not answer will not answer for the others either.
            guard await check(from: source, to: target) != .unavailable else { return }
        }
        board.forgetMissingPacks()
    }

    // MARK: - Dictation

    /// Has iOS load what the dictation will need while the user is still talking.
    func warmUp() {
        guard dictation.isEnabled, let source = dictation.source ?? lastHeard, source != dictation.target else { return }
        let target = dictation.target
        Task {
            guard await check(from: source, to: target) == .installed else { return }
            _ = await engine.translateOnce("1, 2, 3.", from: source, to: target)
        }
    }

    /// The dictation as it is to go out. At once, and untouched, while the switch is off.
    func translateDictation(_ text: String) async -> YapDictationTranslation {
        let settings = dictation, engine = engine
        guard settings.isEnabled, let source = settings.source ?? YapTurnLanguageDetector.language(of: text),
              source != settings.target else {
            return YapDictationTranslation(text: text, outcome: .notNeeded)
        }
        let started = Date()
        let result = await YapTranslationDeadline.value(within: YapTranslationDeadline.dictation) { [weak self] in
            // The pair itself is asked about: each language may be here for the sake of another.
            switch await self?.check(from: source, to: settings.target) {
            case .installed?: return await engine.translateDictation(text, settings: settings, detect: { _ in source })
            case _ where engine.isLocked: return YapDictationTranslation(text: text, outcome: .privacyLocked)
            case .downloadable?:
                return YapDictationTranslation(text: text, outcome: .missingPack(source.pack(for: settings.target)))
            default: return YapDictationTranslation(text: text, outcome: .failed)
            }
        } ?? YapDictationTranslation(text: text, outcome: .failed)
        if case .translated(let language) = result.outcome { lastHeard = language }
        // Which languages, and never a word of it.
        yapLog(.app, "dictation.translate", [
            "from": source.tag, "to": settings.target.tag, "translated": result.isTranslated,
            "ms": Int(Date().timeIntervalSince(started) * 1000)
        ])
        return result
    }

    // MARK: - Subtitles

    /// The line under a turn, if there is one now.
    func line(for turn: YapTranscriptTurn) -> YapSubtitleLine? { board.line(for: turn) }

    /// Makes the line for a turn that is on screen.
    func makeLine(for turn: YapTranscriptTurn) async { await board.makeLine(for: turn) }

    /// Goes up when turns on screen that got no line are to ask again.
    var round: Int { board.round }
}
