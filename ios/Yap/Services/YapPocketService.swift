import Combine
import Foundation
import SwiftUI
import UIKit
import YapCore

/// The Pocket on Yap's side: dictating into it, changing what is in it, and emptying it.
///
/// What is said into the Pocket is in the Pocket and nowhere else. It is read on this iPhone, never
/// on a paired Mac, and is not in the history, on the clipboard, in a widget or in a sync. With
/// Privacy Lock on, or where nobody can tell, nothing is recorded or shown, and what was on screen or
/// being said goes at once. Emptying it always works.
@MainActor
final class YapPocketService: ObservableObject {
    static let shared = YapPocketService()

    enum Dictation: Equatable {
        case idle
        case listening
        /// Being written out and put away.
        case saving
    }

    /// How many drafts there are. One while nobody may look: there may be some, and the user can
    /// still throw them away.
    @Published private(set) var count = 0
    /// Only while the page is up, and never under Privacy Lock.
    @Published private(set) var drafts: [YapPocketDraft] = []
    @Published private(set) var isLocked = true
    /// Privacy Lock is off, and no settings were ever saved that say so: the user is asked.
    @Published private(set) var needsConfirmation = false
    @Published private(set) var dictation = Dictation.idle
    @Published private(set) var partial = ""
    @Published private(set) var level = 0.0
    /// Why the last thing asked for did not happen.
    @Published var problem: String?

    private static let limit: TimeInterval = 180
    private static let patience: TimeInterval = 8

    private let shared: YapSharedStore
    private let store: YapPocketStore
    private let lock: YapEyesFreeLock
    /// Everything that touches the disk, in the order it was asked for.
    private let queue = DispatchQueue(label: "app.yap.pocket", qos: .userInitiated)
    private var app: YapAppModel { .shared }
    private var subscriptions: Set<AnyCancellable> = []
    private var isPageUp = false
    /// The dictation under way. Whatever comes back for another one is dropped.
    private var ticket: UUID?
    private var timeLimit: Task<Void, Never>?
    private var writing: Task<Void, Never>?
    private weak var sheet: UIViewController?

    private init(shared: YapSharedStore = .shared) {
        self.shared = shared
        store = YapPocketStore(store: shared)
        lock = YapEyesFreeLock(store: shared)
        // `settings` still holds the old value while it is being published.
        app.$settings.map(\.privacyLockEnabled).removeDuplicates().dropFirst()
            .sink { [weak self] isOn in
                if isOn { self?.lockWentOn() }
                DispatchQueue.main.async { self?.reload() }
            }
            .store(in: &subscriptions)
        // A dictation started elsewhere takes the microphone, and this one's recording with it.
        app.$isDictating.filter { $0 }
            .sink { [weak self] _ in self?.wasPreempted() }
            .store(in: &subscriptions)
        // Nothing listens with nobody there. What was said so far is kept.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.finish() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &subscriptions)
        reload()
    }

    private var keep: YapPocketKeep { app.keyboardPreferences.customization.silent.pocketKeep }

    /// What Settings says and what is saved: the app may have heard of the lock before the disk has.
    private var mayBeRead: Bool { !app.settings.privacyLockEnabled && lock.isConfirmedOff }

    // MARK: - What Is in It

    /// The page came up, or went.
    func pageIsUp(_ isUp: Bool) {
        isPageUp = isUp
        if isUp { reload() } else {
            finish()
            drafts = []
            problem = nil
        }
    }

    func reload() {
        let store = store, keep = keep
        queue.async { [weak self] in
            try? store.removeExpired(keep: keep)
            let read = Result { try store.drafts(keep: keep) }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(read) } }
        }
    }

    private func show(_ read: Result<[YapPocketDraft], Error>) {
        isLocked = !mayBeRead
        needsConfirmation = isLocked && !app.settings.privacyLockEnabled && lock.wasNeverSaved
        guard !isLocked, case .success(let found) = read else {
            drafts = []
            count = 1
            return
        }
        count = found.count
        drafts = isPageUp ? found : []
    }

    /// The user said that Privacy Lock is to be off, where nothing was saved yet.
    func confirmLockIsOff() {
        guard lock.wasNeverSaved, !app.settings.privacyLockEnabled else { return reload() }
        app.saveSettings()
        reload()
    }

    /// Puts a draft in, or a changed one back.
    func save(_ draft: YapPocketDraft) {
        let keep = keep
        change { try $0.save(draft, keep: keep) }
    }

    func remove(_ draft: YapPocketDraft) {
        change { try $0.remove(id: draft.id) }
    }

    func empty() {
        drafts = []
        change { try $0.empty() }
    }

    private func change(_ work: @escaping @Sendable (YapPocketStore) throws -> Void) {
        let store = store, shared = shared
        queue.async { [weak self] in
            let failure: Error?
            do {
                try work(store)
                failure = nil
                shared.announcePocketChange()
            } catch {
                failure = error
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let failure { self?.problem = Self.message(for: failure) }
                    self?.reload()
                }
            }
        }
    }

    private static func message(for error: Error) -> String {
        switch error as? YapPocketError {
        case .privacyLocked: return "Privacy Lock is on."
        case .full: return "Your Pocket is full. Use or delete a draft first."
        case .empty, .storage, nil: return "Yap couldn’t save that. Try again."
        }
    }

    // MARK: - Dictating

    var canDictate: Bool {
        mayBeRead && dictation == .idle && !app.isDictating && app.islandDictation == nil
            && YapVisualCaptureService.shared.captioningID == nil
    }

    func dictate() {
        problem = nil
        guard mayBeRead else {
            isLocked = true
            problem = Self.message(for: YapPocketError.privacyLocked)
            return
        }
        guard dictation == .idle else { return }
        guard canDictate else {
            problem = "The microphone is in use. Finish the other dictation first."
            return
        }
        let id = UUID()
        ticket = id
        dictation = .listening
        partial = ""
        level = 0
        YapHaptics.light()
        yapLog(.app, "pocket.dictate")
        YapNeuralPipeline.prewarmForDictation(settings: app.settings)
        app.speechService.startDictation(
            preferredEngine: app.effectiveSpeechEngine,
            giveUpIfSilentFor: Self.patience,
            // It stays on this iPhone, whatever Settings → Compute says.
            usesPairedMac: false,
            onPartial: { [weak self] partial, level in
                guard let self, self.ticket == id, self.dictation == .listening else { return }
                if !partial.isEmpty { self.partial = partial }
                self.level = level
            },
            onComplete: { [weak self] rawText, _, _ in self?.heard(rawText, id: id) },
            onError: { [weak self] message in
                guard let self, self.ticket == id else { return }
                self.ended()
                self.problem = message
            }
        )
        timeLimit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.limit))
            guard !Task.isCancelled, self?.ticket == id else { return }
            self?.finish()
        }
    }

    /// Done talking: what was said goes in.
    func finish() {
        guard dictation == .listening else { return }
        dictation = .saving
        level = 0
        app.speechService.stopDictation()
    }

    /// Throws away what is being said.
    func cancel() {
        guard dictation != .idle else { return }
        // Once it is being written out, the microphone may be somebody else's.
        if writing == nil { app.speechService.cancelDictation() }
        ended()
    }

    private func wasPreempted() {
        // What was recorded is being written out already, and is not lost.
        guard dictation != .idle, writing == nil else { return }
        ended()
        problem = "Another dictation took the microphone."
    }

    private func ended() {
        ticket = nil
        timeLimit?.cancel()
        timeLimit = nil
        writing?.cancel()
        writing = nil
        dictation = .idle
        partial = ""
        level = 0
    }

    private func heard(_ rawText: String, id: UUID) {
        guard ticket == id else { return }
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            ended()
            problem = "Yap didn’t hear anything."
            return
        }
        guard mayBeRead else { return ended() }
        dictation = .saving
        let options = YapDictationOptions(settings: app.settings, learned: shared.loadLearnedCorrections())
        writing = Task { [weak self] in
            let written = await YapNeuralPipeline.finish(rawText, options: options, source: "pocket")
            guard let self, !Task.isCancelled, self.ticket == id else { return }
            self.ended()
            // The store asks about the lock again, before it writes a word.
            guard self.mayBeRead, let draft = YapPocketDraft(text: written.text) else { return }
            yapLog(.app, "pocket.saved", ["chars": draft.text.count])
            YapHaptics.success()
            self.save(draft)
        }
    }

    /// In the same turn as the switch: nothing said, read or shown is left.
    private func lockWentOn() {
        cancel()
        drafts = []
        isLocked = true
        needsConfirmation = false
        problem = nil
        count = 1
        sheet?.dismiss(animated: false)
    }

    // MARK: - From Shortcuts

    /// The Pocket over whatever Yap is showing, listening already. It waits for a window: the
    /// shortcut may be what started Yap.
    func openAndDictate() async throws {
        // Where nothing says whether it is on, the page asks, and nothing is recorded.
        let asksFirst = !app.settings.privacyLockEnabled && lock.wasNeverSaved
        guard mayBeRead || asksFirst else { throw YapShortcutsRefusal.privacyLocked }
        // Asked for once more while it listens: that is Done.
        guard dictation == .idle else { return finish() }
        if !isPageUp {
            var top: UIViewController?
            for _ in 0..<40 {
                top = Self.topController
                if top != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let top else { throw YapShortcutsRefusal.failed }
            let page = UIHostingController(rootView: YapPocketSheet().environmentObject(app))
            top.present(page, animated: true)
            sheet = page
            if asksFirst { return }
            // It may have gone on since.
            guard mayBeRead else {
                lockWentOn()
                throw YapShortcutsRefusal.privacyLocked
            }
        }
        if !asksFirst { dictate() }
    }

    private static var topController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              var top = (scene.keyWindow ?? scene.windows.first)?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
