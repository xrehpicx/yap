import Combine
import UIKit
import YapCore

/// Lane A, Shorthand: a flick up on Space writes out what was typed short, and a slide up on Return
/// makes a message of fragments (Gist). Both go in at once, and one Delete takes either back.
///
/// `YapShorthandDecoder` and `YapGist` decide what is written. Here is what goes with the keyboard:
/// the user's stubs, what is learned from an expansion that stayed, and the safety chips.
///
/// All of it goes with Privacy Lock, which counts as on until every saved copy of the settings says
/// that it is off: `YapSilentGate` leaves these features to the lane, and the lane asks each time.
@MainActor
final class YapShorthandLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator

    /// What went in last, while Delete would take it back.
    private struct Pending {
        var edit: YapSilentEdit
        /// The text has not changed since for as long as this is the session's.
        var generation: UInt64
        /// The words the user picked themselves.
        var chosen: Set<Int> = []
    }

    private var pending: Pending?
    private var receipts: AnyCancellable?
    /// Another version is taking the place of what went in.
    private var isReplacing = false
    /// The choices that go with the version that is on its way in.
    private var nextChoices: Set<Int> = []

    /// The user's stubs. `nil` until they are read, and with Privacy Lock on.
    private(set) var book: YapStubBook?
    private var isLoading = false
    /// Goes up when what is being read is not to be kept.
    private var loads = 0

    private var showsGistChip = false

    private static let chipID = "gist.write"

    init(host: YapSilentTypingCoordinator) {
        self.host = host
        // Any lane's: they all have safety chips.
        receipts = host.$receipt.sink { [weak self] in self?.receiptWillBe($0) }
    }

    /// The words and habits it goes by are English.
    var actions: Set<YapGestureAction> { host.session?.language.hasPrefix("en") == false ? [] : [.expand, .gist] }

    // MARK: - What There Is to Do

    func answer(to action: YapGestureAction, in context: YapSilentContext) -> YapSilentAnswer {
        guard let decoder = decoder(context.gate) else {
            putAway()
            return .pass
        }
        switch action {
        case .expand: return decoder.expansion(in: context).map(YapSilentAnswer.edit) ?? .pass
        case .gist: return YapGist(in: context)?.edit(in: context, decoder: decoder).map(YapSilentAnswer.edit) ?? .pass
        default: return .pass
        }
    }

    /// `nil` under Privacy Lock: nothing is handed the user's words then.
    private func decoder(_ gate: YapSilentGate) -> YapShorthandDecoder? {
        guard !gate.isPrivacyLocked else { return nil }
        let corrector = host.session?.coordinator.corrector
        return YapShorthandDecoder(
            book: book ?? YapStubBook(), terms: corrector?.vocabularyTerms ?? [],
            prefersCurlyApostrophe: host.session?.coordinator.policy.allowsSmartQuotes ?? false)
    }

    func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? {
        // Also how it hears that the lock went on, or off: the coordinator asks whenever that changes.
        guard !gate.isPrivacyLocked else {
            putAway()
            return nil
        }
        loadBook(gate)
        return YapShorthandTokenGuard(gate: gate, book: book ?? YapStubBook())
    }

    /// Privacy Lock is on, or nobody can tell: what was typed, what went in for it and what was
    /// learned are neither kept nor shown.
    private func putAway() {
        pending = nil
        nextChoices = []
        showsGistChip = false
        dropBook()
        // Another lane's receipt is its own.
        if let source = host.receipt?.source, source == .expand || source == .gist { host.closeReceipt() }
        showChips()
    }

    // MARK: - A Chip for Gist

    /// Only where the user has put something else on both of Return's gestures: a Gist is then a
    /// chip on the bar, which comes with the second fragment.
    var watchesText: Bool {
        guard let session = host.session, host.keyGate.allows(YapSilentFeature.gist) else { return false }
        let customization = session.settings.customization
        return !YapKeyboardGesture.allCases.contains {
            YapGestureResolver.owner(of: $0, map: customization.gestures, silent: customization.silent) == .gist
        }
    }

    func textDidChange(in context: YapSilentContext) {
        let isWanted = (YapGist(in: context)?.beats.count ?? 0) > 1
        guard isWanted != showsGistChip else { return }
        showsGistChip = isWanted
        showChips()
    }

    private func showChips() {
        guard showsGistChip || host.chips.contains(where: { $0.id == Self.chipID }) else { return }
        host.setChips(showsGistChip ? [.init(id: Self.chipID, title: "Gist", symbol: "text.append", action: .gist) { [weak self] in
            self?.host.perform(.gist)
        }] : [], of: "gist")
    }

    // MARK: - After It Went In

    private func receiptWillBe(_ edit: YapSilentEdit?) {
        guard let edit else {
            guard let last = pending, !isReplacing else { return }
            // Whether it was Delete that ended it is only said in a moment.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.pending?.generation == last.generation else { return }
                    self.settle()
                }
            }
            return
        }
        // Another one right behind it: the first has stayed.
        if !isReplacing { settle() }
        guard !host.gate.isPrivacyLocked else {
            pending = nil
            // It is only about to be shown.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if self?.host.gate.isPrivacyLocked == true { self?.putAway() }
                }
            }
            return
        }
        pending = Pending(edit: edit, generation: host.session?.coordinator.editGeneration ?? 0, chosen: isReplacing ? nextChoices : [])
    }

    func editWasUndone(_ edit: YapSilentEdit) {
        guard !isReplacing, let undone = pending else { return }
        pending = nil
        guard undone.edit.source == .expand, mayLearn else { return }
        save(YapStubBook.Lesson(words: undone.edit.words)) { $0.unlearn($1) }
    }

    /// It was still there at the next key.
    private func settle() {
        guard let kept = pending else { return }
        pending = nil
        guard kept.edit.source == .expand, mayLearn else { return }
        save(YapStubBook.Lesson(words: kept.edit.words, chosen: kept.chosen)) { $0.learn($1) }
    }

    /// Nothing is learned in Yap's sandbox, in a private field or one the user asked Yap not to learn
    /// from, or while anything that is saved says that Privacy Lock is on.
    private var mayLearn: Bool {
        guard let session = host.session, !host.isSandbox else { return false }
        let gate = host.gate
        return gate.allows(YapSilentFeature.stubs) && !gate.isPrivacyLocked && gate.hasFullAccess
            && session.coordinator.policy.allowsLearning && session.recentWriting.isLearningEnabled
    }

    /// The user tapped a safety chip: the next of what the word may be goes in, and Delete still
    /// brings back what was typed.
    func chooseNext(for chip: YapSilentSafetyChip) {
        guard let last = pending, let next = chip.alternates.first, let edit = last.edit.choosing(next, for: chip) else {
            host.session?.feedback.refused()
            return
        }
        replace(with: edit, choosing: last.chosen.union([chip.id]))
    }

    /// Takes out what went in last and puts `edit` in, which was made for the same text. Only while
    /// that is the last thing that happened to the text: Delete would otherwise take a letter.
    private func replace(with edit: YapSilentEdit, choosing chosen: Set<Int>) {
        let gate = host.gate
        guard !gate.isPrivacyLocked else {
            putAway()
            host.session?.feedback.refused()
            return
        }
        guard let last = pending, let session = host.session, edit.replaced == last.edit.replaced,
              last.generation == session.coordinator.editGeneration, host.receipt == last.edit,
              gate.allows(edit.source) else {
            host.session?.feedback.refused()
            return
        }
        isReplacing = true
        nextChoices = chosen
        let now = YapKeyboardTypingSession.now()
        let isBack = session.backspaceDown(now: now).contains(.undidReplacement)
        session.backspaceUp(now: now)
        pending = nil
        // The lock may have gone on meanwhile: what was typed is back, and stays.
        if isBack, !host.gate.isPrivacyLocked { host.apply(edit) }
        isReplacing = false
        nextChoices = []
    }

    // MARK: - The User's Stubs

    /// - Parameter again: also when they have been read before. What is known stays until then.
    private func loadBook(_ gate: YapSilentGate, again: Bool = false) {
        guard again || (book == nil && !isLoading), !gate.isPrivacyLocked, gate.hasFullAccess, gate.allows(YapSilentFeature.stubs),
              let store = host.store else { return }
        isLoading = true
        loads += 1
        let load = loads
        Task { [weak self] in
            let read = await Task.detached(priority: .utility) { YapStubStore(store: store).load() }.value
            guard let self, self.loads == load else { return }
            self.isLoading = false
            // One that cannot be read is as good as empty, until the keyboard is up again.
            self.adopt(read ?? self.book ?? YapStubBook())
        }
    }

    private func dropBook() {
        book = nil
        isLoading = false
        loads += 1
    }

    private func adopt(_ next: YapStubBook) {
        guard book != next, !host.gate.isPrivacyLocked else { return }
        book = next
        host.syncTokenGuard()
    }

    private func save(_ lesson: YapStubBook.Lesson, _ change: @escaping @Sendable (inout YapStubBook, YapStubBook.Lesson) -> Void) {
        guard !lesson.isEmpty, let store = host.store else { return }
        let load = loads
        Task { [weak self] in
            let saved = await Task.detached(priority: .utility) {
                try? YapStubStore(store: store).change { change(&$0, lesson) }
            }.value
            guard let self, self.loads == load, let saved else { return }
            self.adopt(saved)
        }
    }

    func reload() {
        let gate = host.gate
        guard !gate.isPrivacyLocked else { return putAway() }
        if gate.allows(YapSilentFeature.telegraph) || gate.allows(YapSilentFeature.stubs) {
            // The first flick is not to wait for the words.
            DispatchQueue.global(qos: .utility).async { YapShorthandDecoder.warm() }
        }
        loadBook(gate, again: true)
    }

    /// What was typed goes, and nothing is learned from it any more. The stubs are not the field's:
    /// they go with Privacy Lock.
    func forget() {
        pending = nil
        showsGistChip = false
        if host.gate.isPrivacyLocked { dropBook() }
    }
}
