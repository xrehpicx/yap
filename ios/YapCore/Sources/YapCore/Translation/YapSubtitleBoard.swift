import Foundation

/// The subtitles under the turns on screen: the switch, which lines there are, and the making of
/// more. The app's views read it, and `YapOfflineTranslationEngine` keeps the lines.
///
/// Between a turn asking for its line and the line being there, several things are waited for: the
/// lines before it, what the system says of the pack, and the translation. A turn deleted, a
/// clear, the switch or Privacy Lock during any of them ends it there. The leave to make a line is
/// taken before the first wait, and asked about after each.
@MainActor
public final class YapSubtitleBoard {
    public let engine: YapOfflineTranslationEngine
    public var settings: YapSubtitleSettings {
        didSet {
            guard settings != oldValue else { return }
            engine.setSubtitlesEnabled(settings.isEnabled)
            clear()
        }
    }
    /// Whether a pair is on this iPhone. The engine must know of it by the time this returns.
    public var status: (YapTranslationLanguage, YapTranslationLanguage) async -> YapTranslationPackStatus = { _, _ in .unavailable }
    /// Called whenever a turn may have another line under it.
    public var onChange: () -> Void = {}
    /// Goes up when turns that got no line may be asked about again.
    public private(set) var round = 0

    private let limit: TimeInterval
    /// Turns whose language has no pack here.
    private var missing: [UUID: YapTranslationLanguage] = [:]
    /// Turns that are gone for good. A row may be on screen for a moment longer, and ask.
    private var deleted: Set<UUID> = []
    private var isMaking = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// - Parameter limit: how long one line may take. Without, one that never comes back would
    ///   hold up all the others.
    public init(engine: YapOfflineTranslationEngine, settings: YapSubtitleSettings, limit: TimeInterval = 10) {
        self.engine = engine
        self.settings = settings
        self.limit = limit
        engine.setSubtitlesEnabled(settings.isEnabled)
    }

    // MARK: Wiping

    /// Turning the lock on wipes every line before this returns, and drops those on their way.
    public func setPrivacyLocked(_ isLocked: Bool) {
        let wasLocked = engine.isLocked
        engine.setPrivacyLock(isLocked)
        if isLocked { missing = [:] } else if wasLocked { round += 1 }
        onChange()
    }

    /// Turns that were deleted. They get no line again, whatever was on its way.
    public func forget(turns ids: some Sequence<UUID>) {
        for id in ids {
            engine.removeSubtitle(turnID: id)
            missing[id] = nil
            deleted.insert(id)
        }
        onChange()
    }

    /// Every line goes, and those on their way. The turns are still there.
    public func clear() {
        engine.clear()
        missing = [:]
        onChange()
    }

    /// The packs were looked at again: turns that had none may have one now.
    public func forgetMissingPacks() {
        missing = [:]
        round += 1
        onChange()
    }

    // MARK: Lines

    /// The line under a turn, if there is one now.
    public func line(for turn: YapTranscriptTurn) -> YapSubtitleLine? {
        guard settings.isEnabled, !deleted.contains(turn.id) else { return nil }
        if let made = engine.subtitle(for: turn), made.targetLanguage == settings.target { return .subtitle(made) }
        return missing[turn.id].map { .missingPack($0) }
    }

    /// Makes the line for a turn, unless it needs none. One at a time, so a long transcript that is
    /// scrolled through does not ask for a hundred at once.
    public func makeLine(for turn: YapTranscriptTurn) async {
        guard settings.isEnabled, !deleted.contains(turn.id), engine.subtitle(for: turn) == nil,
              let source = YapTurnLanguageDetector.language(of: turn.text), source != settings.target,
              let pass = engine.beginSubtitle(for: turn, from: source, to: settings.target) else { return }
        defer { engine.endSubtitle(pass) }
        await takeTurn()
        defer { giveTurn() }
        guard isWanted(pass) else { return }
        let status = await status(source, pass.target)
        guard isWanted(pass) else { return }
        switch status {
        case .installed:
            let answer = await YapTranslationDeadline.value(within: limit) { [engine] in await engine.attachSubtitle(pass) }
            guard isWanted(pass) else { return }
            switch answer {
            case .success?: missing[turn.id] = nil
            case .failure(.packsMissing(let languages))?: missing[turn.id] = languages.first
            case .failure?, nil: return
            }
        case .downloadable: missing[turn.id] = source.pack(for: pass.target)
        // Not a language Apple has a pack for: there is nothing to tell anybody to install.
        case .unsupported, .unavailable: return
        }
        onChange()
    }

    private func isWanted(_ pass: YapSubtitlePass) -> Bool {
        settings.isEnabled && settings.target == pass.target && !Task.isCancelled && engine.isCurrent(pass)
    }

    private func takeTurn() async {
        if isMaking { await withCheckedContinuation { waiting.append($0) } } else { isMaking = true }
    }

    private func giveTurn() {
        if waiting.isEmpty { isMaking = false } else { waiting.removeFirst().resume() }
    }
}
