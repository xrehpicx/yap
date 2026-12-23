import Foundation
import SwiftUI

// A line under a turn that was said in another language. In memory only: it is not in the
// transcript, not copied with it, and gone when anything locks, the turn is deleted or Yap quits.

struct BilingualSubtitle: Equatable, Sendable {
    let original: String
    let translated: String
    let source: TranslationLanguage
    let target: TranslationLanguage
}

/// Makes the lines and keeps them. Any thread: the locks and deletions that wipe it come from
/// all of them, and are done when the call returns.
final class BilingualSubtitleEngine: @unchecked Sendable {
    struct Turn: Hashable, Sendable {
        let sessionID: String
        let id: String
        let text: String
        /// Ambient's turns are behind Ambient's vault and Privacy Mute; a meeting's are not.
        let isAmbient: Bool
    }

    enum Line: Equatable, Sendable {
        case subtitle(BilingualSubtitle)
        case packMissing(TranslationLanguage)
    }

    enum Lock: Hashable, Sendable {
        case vault, privacyMute, screen, userSession
        var hidesOnlyAmbient: Bool { self == .vault || self == .privacyMute }
    }

    private struct Key: Hashable {
        let sessionID: String
        let id: String
    }

    private struct State {
        var target: TranslationLanguage?
        var locks: Set<Lock> = []
        /// Moments locked by themselves, while the rest of Ambient is not.
        var lockedSessions: Set<String> = []
        /// Sessions that are gone for good. Their rows may be on screen for a moment longer.
        var deletedSessions: Set<String> = []
        /// How many times Ambient is being told to forget right now. Until it has, nobody can say
        /// which turns will be left.
        var forgetting = 0
        /// Goes up whenever answers still on their way are no longer wanted.
        var wipes = 0
        /// The same, for one session.
        var sessionWipes: [String: Int] = [:]
        /// Goes up whenever turns on screen are to be asked about again.
        var generation = 0
        var lines: [Key: (text: String, line: Line)] = [:]
        var order: [Key] = []

        mutating func wipe() {
            wipes += 1
            lines = [:]
            order = []
        }

        mutating func wipe(sessionID: String) {
            sessionWipes[sessionID, default: 0] += 1
            order.removeAll { $0.sessionID == sessionID }
            lines = lines.filter { $0.key.sessionID != sessionID }
        }

        func shows(_ turn: Turn) -> Bool {
            guard target != nil, !deletedSessions.contains(turn.sessionID), !lockedSessions.contains(turn.sessionID),
                  !(turn.isAmbient && forgetting > 0) else { return false }
            return !locks.contains { !$0.hidesOnlyAmbient || turn.isAmbient }
        }

        /// Whether a line begun at `wipes` and `sessionWipes` is still to be made.
        func isWanted(_ turn: Turn, wipes: Int, sessionWipes: Int) -> Bool {
            self.wipes == wipes && self.sessionWipes[turn.sessionID, default: 0] == sessionWipes && shows(turn)
        }
    }

    private let translator: any OfflineTranslating
    private let limit: Int
    private let mutex = NSLock()
    private var state = State()
    private let detect: @Sendable (String) -> TranslationLanguage?
    /// Called after the lines have changed, on whichever thread changed them.
    var onChange: (@Sendable () -> Void)?

    init(
        translator: any OfflineTranslating, limit: Int = 400,
        detect: @escaping @Sendable (String) -> TranslationLanguage? = SpokenLanguageDetector.language(of:)
    ) {
        self.translator = translator
        self.limit = max(1, limit)
        self.detect = detect
    }

    private func change(_ body: (inout State) -> Void) {
        mutex.withLock { body(&state) }
        onChange?()
    }

    /// Nil turns subtitles off, and then nothing is asked of the system.
    func setTarget(_ target: TranslationLanguage?) {
        guard mutex.withLock({ state.target != target }) else { return }
        change {
            $0.target = target
            $0.wipe()
            $0.generation += 1
        }
    }

    /// Coming on wipes every line, whichever lock it is. None come back when it goes off: they
    /// are made again for what is on screen.
    func setLocked(_ lock: Lock, _ isLocked: Bool) {
        guard mutex.withLock({ state.locks.contains(lock) != isLocked }) else { return }
        change {
            if isLocked {
                $0.locks.insert(lock)
                $0.wipe()
            } else {
                $0.locks.remove(lock)
            }
            // What this lock does not hide is made again. What it does hide is refused.
            $0.generation += 1
        }
    }

    /// The Mac itself is locked, or another user is in front.
    var isMacLocked: Bool { mutex.withLock { state.locks.contains { !$0.hidesOnlyAmbient } } }

    /// One moment was locked, or opened with Touch ID. Locking it wipes its lines and drops those
    /// on their way before this returns, and it gets none until it is opened.
    func setSession(_ sessionID: String, locked: Bool) {
        guard mutex.withLock({ state.lockedSessions.contains(sessionID) != locked }) else { return }
        change {
            if locked {
                $0.lockedSessions.insert(sessionID)
                $0.wipe(sessionID: sessionID)
            } else {
                $0.lockedSessions.remove(sessionID)
                $0.generation += 1
            }
        }
    }

    /// A meeting or a moment is being deleted: its lines go, one being made is thrown away, and
    /// none is made again for rows of it that are still on screen.
    func forget(sessionID: String) {
        change {
            $0.deletedSessions.insert(sessionID)
            $0.wipe(sessionID: sessionID)
        }
    }

    /// It could not be deleted after all.
    func restore(sessionID: String) {
        change {
            $0.deletedSessions.remove(sessionID)
            $0.generation += 1
        }
    }

    /// Ambient is about to forget a stretch of time. Every line goes, and until `endForgetting`
    /// Ambient's turns get none: the rows on screen are not told to ask again before what they
    /// show has been deleted.
    func beginForgetting() {
        change {
            $0.forgetting += 1
            $0.wipe()
        }
    }

    /// It has. `sessionIDs` are the ones that are gone.
    func endForgetting(_ sessionIDs: some Sequence<String>) {
        change {
            for id in sessionIDs {
                $0.deletedSessions.insert(id)
                $0.wipe(sessionID: id)
            }
            $0.forgetting = max(0, $0.forgetting - 1)
            $0.generation += 1
        }
    }

    /// A pack was installed: turns that had none may be asked about again.
    func forgetMissingPacks() {
        change {
            $0.generation += 1
            $0.lines = $0.lines.filter { if case .packMissing = $0.value.line { return false } else { return true } }
            let left = $0.lines
            $0.order.removeAll { left[$0] == nil }
        }
    }

    var target: TranslationLanguage? { mutex.withLock { state.target } }

    var generation: Int { mutex.withLock { state.generation } }

    /// Whether a turn may have a line now. Not while it is locked, or once it is gone.
    func canShow(_ turn: Turn) -> Bool { mutex.withLock { state.shows(turn) } }

    var count: Int { mutex.withLock { state.lines.count } }

    /// The line under a turn. Nil when there is none, and when the turn has been corrected
    /// since: the line would be a translation of something else.
    func line(for turn: Turn) -> Line? {
        mutex.withLock {
            guard state.shows(turn), let made = state.lines[Key(sessionID: turn.sessionID, id: turn.id)],
                  made.text == turn.text else { return nil }
            return made.line
        }
    }

    /// Makes the line for a turn, unless it needs none.
    func makeLine(for turn: Turn) async {
        guard line(for: turn) == nil, let start = mutex.withLock({ () -> (TranslationLanguage, Int, Int)? in
            guard state.shows(turn), let target = state.target else { return nil }
            return (target, state.wipes, state.sessionWipes[turn.sessionID, default: 0])
        }) else { return }
        let (target, wipes, sessionWipes) = start
        guard let source = detect(turn.text), source != target else { return }
        let line: Line
        do {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let translated = try await translator.translateIfInstalled(text, from: source, to: target) { [weak self] in
                guard let self else { return false }
                return self.mutex.withLock { self.state.isWanted(turn, wipes: wipes, sessionWipes: sessionWipes) }
            }
            line = .subtitle(BilingualSubtitle(original: turn.text, translated: translated, source: source, target: target))
        } catch TranslationFailure.packMissing(let language) {
            line = .packMissing(language)
        } catch {
            return
        }
        let key = Key(sessionID: turn.sessionID, id: turn.id)
        let isWanted = mutex.withLock { () -> Bool in
            guard state.isWanted(turn, wipes: wipes, sessionWipes: sessionWipes) else { return false }
            state.lines[key] = (turn.text, line)
            state.order.removeAll { $0 == key }
            state.order.append(key)
            while state.order.count > limit { state.lines[state.order.removeFirst()] = nil }
            return true
        }
        if isWanted { onChange?() }
    }
}

/// The app's subtitles, for its views.
@MainActor
final class BilingualSubtitles: ObservableObject {
    nonisolated static let engine = BilingualSubtitleEngine(translator: AppleOfflineTranslator())
    static let shared = BilingualSubtitles(engine: engine)

    @Published private(set) var target: TranslationLanguage?
    /// Goes up whenever a turn may have another line under it.
    @Published private(set) var revision = 0
    let engine: BilingualSubtitleEngine
    private var isMaking = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(engine: BilingualSubtitleEngine) {
        self.engine = engine
        engine.onChange = { [weak self] in
            Task { @MainActor in self?.revision += 1 }
        }
    }

    /// Follows the settings. The engine at once, on any thread; the views a moment later.
    nonisolated static func configure(_ config: Config) {
        let next = config.ambientBilingualSubtitlesEnabled ? TranslationLanguage(config.ambientBilingualSubtitleTarget) : nil
        engine.setTarget(next)
        Task { @MainActor in
            let now = engine.target
            if shared.target != now { shared.target = now }
        }
    }

    /// One at a time, so a long transcript that is scrolled through does not ask for a hundred
    /// at once. A row that has left the screen by its turn is skipped.
    func makeLine(for turn: BilingualSubtitleEngine.Turn) async {
        guard engine.canShow(turn) else { return }
        if isMaking { await withCheckedContinuation { waiting.append($0) } } else { isMaking = true }
        defer { if waiting.isEmpty { isMaking = false } else { waiting.removeFirst().resume() } }
        guard !Task.isCancelled else { return }
        // With a limit, or one that never comes back would hold up all the others.
        let engine = engine
        _ = await TranslationDeadline.value(within: 10) { await engine.makeLine(for: turn) }
    }
}

// MARK: - Views

/// The turn as it was, and its subtitle under it. While subtitles are off it is only the turn.
private struct BilingualSubtitleModifier: ViewModifier {
    let segment: MeetingSegment
    let sessionID: String
    let isAmbient: Bool
    let size: CGFloat
    @ObservedObject private var subtitles = BilingualSubtitles.shared

    private struct Wanted: Equatable {
        let turn: BilingualSubtitleEngine.Turn
        let target: TranslationLanguage?
        let generation: Int
    }

    private var turn: BilingualSubtitleEngine.Turn {
        .init(sessionID: sessionID, id: segment.id, text: segment.text, isAmbient: isAmbient)
    }

    func body(content: Content) -> some View {
        if subtitles.target != nil, !segment.isPeerMuted {
            let line = subtitles.engine.line(for: turn)
            VStack(alignment: .leading, spacing: 2) {
                content
                switch line {
                case .subtitle(let subtitle)?:
                    Text(subtitle.translated)
                        .font(.system(size: size))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .help("\(subtitle.source.displayName()) → \(subtitle.target.displayName()), translated on this Mac")
                        .accessibilityLabel("Translation: \(subtitle.translated)")
                case .packMissing(let language)?:
                    Text("Install offline \(language.displayName()) pack in Settings for subtitles")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                case nil:
                    EmptyView()
                }
            }
            // Asked again after a wipe: the generation has gone up then.
            .task(id: Wanted(turn: turn, target: subtitles.target, generation: subtitles.engine.generation)) {
                // The words of a turn still being said change several times a second.
                if segment.isProvisional { try? await Task.sleep(for: .milliseconds(700)) }
                guard !Task.isCancelled else { return }
                await subtitles.makeLine(for: turn)
            }
        } else {
            content
        }
    }
}

extension View {
    func bilingualSubtitle(for segment: MeetingSegment, sessionID: String, isAmbient: Bool, size: CGFloat) -> some View {
        modifier(BilingualSubtitleModifier(segment: segment, sessionID: sessionID, isAmbient: isAmbient, size: size))
    }
}

/// One click turns subtitles on or off, beside the transcript they are for.
struct BilingualSubtitleToggle: View {
    let store: AppStore

    var body: some View {
        let isOn = store.config.ambientBilingualSubtitlesEnabled
        let target = TranslationLanguage(store.config.ambientBilingualSubtitleTarget) ?? .english
        Button {
            store.updateConfig { $0.ambientBilingualSubtitlesEnabled.toggle() }
        } label: {
            Image(systemName: isOn ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 11))
                .foregroundStyle(isOn ? Color.primary : Color.secondary)
                .frame(width: 18, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOn ? "Subtitles in \(target.displayName()) are on" : "Show \(target.displayName()) subtitles under other languages, translated on this Mac")
        .accessibilityLabel("Offline subtitles")
        .accessibilityValue(isOn ? "On" : "Off")
    }
}
