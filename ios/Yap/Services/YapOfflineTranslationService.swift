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
    @Published var subtitles: YapSubtitleSettings {
        didSet {
            guard subtitles != oldValue else { return }
            subtitles.save(to: defaults)
            forgetSubtitles()
        }
    }
    /// What the last dictation was in, for the chip. `nil` until one has been translated.
    @Published private(set) var lastHeard: YapTranslationLanguage?
    /// Which languages can be translated into a target, by target, as the system last said.
    @Published private(set) var packs: [YapTranslationLanguage: [YapTranslationLanguage: YapTranslationPackStatus]] = [:]
    /// Goes up whenever a turn may have another line under it.
    @Published private(set) var revision = 0

    let engine: YapOfflineTranslationEngine
    private let defaults: UserDefaults
    /// Turns whose language has no pack here.
    private var missing: [UUID: YapTranslationLanguage] = [:]
    private var isTranslatingTurn = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(store: YapSharedStore = .shared) {
        defaults = store.translationDefaults
        dictation = .load(from: defaults)
        subtitles = .load(from: defaults)
        engine = YapOfflineTranslationEngine(
            translator: YapAppleOfflineTranslator(), privacyLockEnabled: store.loadSettings().privacyLockEnabled)
    }

    // MARK: - Privacy

    /// Turning the lock on wipes every translation and subtitle before this returns, and drops
    /// those on their way.
    func setPrivacyLocked(_ isLocked: Bool) {
        engine.setPrivacyLock(isLocked)
        if isLocked {
            missing = [:]
            lastHeard = nil
        }
        revision += 1
    }

    /// Turns that were deleted. Their subtitles go now, and one being made is thrown away.
    func forget(turns ids: some Sequence<UUID>) {
        for id in ids {
            engine.removeSubtitle(turnID: id)
            missing[id] = nil
        }
        revision += 1
    }

    /// The timeline was cleared.
    func forgetSubtitles() {
        engine.clear()
        missing = [:]
        revision += 1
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
        missing = [:]
        revision += 1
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
    func line(for turn: YapTranscriptTurn) -> YapSubtitleLine? {
        guard subtitles.isEnabled else { return nil }
        if let made = engine.subtitle(for: turn), made.targetLanguage == subtitles.target { return .subtitle(made) }
        return missing[turn.id].map { .missingPack($0) }
    }

    /// Makes the line for a turn that is on screen. One at a time, so a long transcript that is
    /// scrolled through does not ask for a hundred at once.
    func makeLine(for turn: YapTranscriptTurn) async {
        guard subtitles.isEnabled, engine.subtitle(for: turn) == nil,
              let source = YapTurnLanguageDetector.language(of: turn.text), source != subtitles.target else { return }
        await takeTurn()
        defer { giveTurn() }
        let settings = subtitles, engine = engine
        guard settings.isEnabled, !Task.isCancelled else { return }
        let line: YapSubtitleLine?
        switch await check(from: source, to: settings.target) {
        case .installed:
            // With a limit, or one that never comes back would hold up all the others.
            line = await YapTranslationDeadline.value(within: 10) {
                await engine.subtitleLine(for: turn, settings: settings, detect: { _ in source })
            } ?? nil
        case .downloadable: line = engine.isLocked ? nil : .missingPack(source.pack(for: settings.target))
        // Not a language Apple has a pack for: there is nothing to tell anybody to install.
        case .unsupported, .unavailable: line = nil
        }
        // Switched off, or to another language, while it was being made.
        guard settings == subtitles, let line else { return }
        if case .missingPack(let language) = line { missing[turn.id] = language } else { missing[turn.id] = nil }
        revision += 1
    }

    private func takeTurn() async {
        if isTranslatingTurn {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            isTranslatingTurn = true
        }
    }

    private func giveTurn() {
        if waiting.isEmpty { isTranslatingTurn = false } else { waiting.removeFirst().resume() }
    }
}
