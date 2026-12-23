import Combine
import Foundation

// The keyboard's side of "Continue from Mac": where the text comes from, and what is kept
// between two launches. When there is a chip and what it says is `YapContinueFromMacChipEngine`'s.

/// What the shared store has that could be continued here.
struct YapMacHandoff: Sendable {
    /// `nil` with nothing from the Mac, no Mac, or Privacy Lock on.
    var draft: YapMacDraft?
    var pairedMacIDs: Set<String> = []
    var isPrivacyLocked = true
    var handled = YapHandledMacDrafts()

    /// The newest dictation Yap Sync brought over from the Mac. Nothing that was said is read
    /// while Privacy Lock is on, or when there is no telling whether it is.
    ///
    /// Reads and decodes files, so not on the main thread.
    static func load(from store: YapSharedStore) -> YapMacHandoff {
        let files = YapDrawerSharedFiles(store: store)
        guard !files.isPrivacyLocked else { return YapMacHandoff() }
        var handoff = YapMacHandoff(isPrivacyLocked: false)
        guard let state = files.syncState(), let mac = state.primaryMac ?? state.macs.first else { return handoff }
        handoff.pairedMacIDs = Set(state.macs.map(\.id.uuidString))
        handoff.handled = ((try? handledFile(in: store).load()) ?? nil) ?? YapHandledMacDrafts()
        let newest = (try? files.history())?
            .filter { $0.source == .mac }
            .max { $0.createdAt < $1.createdAt }
        guard let newest else { return handoff }
        handoff.draft = YapMacDraft(
            id: newest.id,
            text: newest.formattedText.isEmpty ? newest.rawText : newest.formattedText,
            updatedAt: newest.createdAt,
            // Yap Sync does not say which app it was for.
            category: .other,
            // History only syncs with this one.
            sourceDeviceID: mac.id.uuidString
        )
        return handoff
    }

    /// Identifiers only, beside what the drawers keep.
    static func handledFile(in store: YapSharedStore) -> YapProtectedJSONFile<YapHandledMacDrafts> {
        YapProtectedJSONFile(
            folder: YapDrawerFolder(root: store.containerURL, name: YapEmojiRecentsStore.folderName),
            name: "handled-mac-drafts.json", maximumBytes: 64 * 1_024
        )
    }

    /// Whose a draft is.
    enum Claim: Equatable { case won, lost }

    /// How long a tap waits, on the main thread, while other files of the drawers are being
    /// written. That takes a few milliseconds.
    static let claimWait: TimeInterval = 0.4

    /// Makes a draft this keyboard's to handle, and saves that before it returns. Of all the
    /// keyboards there are, in this process and in others, one wins: whether it was handled
    /// is looked up and written down in one step, with the folder's lock held.
    ///
    /// - Parameter known: what this keyboard handled before. Goes in with it, in case it could
    ///   not be saved then.
    /// - Throws: when it could not be saved. Then it is nobody's.
    static func claim(_ id: UUID, known: YapHandledMacDrafts, in store: YapSharedStore) throws -> Claim {
        let file = handledFile(in: store)
        var folder = file.folder
        folder.lockWait = claimWait
        let claim = try folder.withLock(creating: true) { directory -> Claim in
            var saved = YapHandledMacDrafts()
            do {
                saved = try file.value(in: directory) ?? saved
            } catch YapDrawerStorageError.corrupt, YapDrawerStorageError.oversized {
                // Identifiers only. Left as it is, nothing could be claimed ever again.
            }
            guard !saved.contains(id) else { return .lost }
            // What was saved counts as older, so that it is what goes when there are too many.
            var all = known
            all.merge(saved)
            all.insert(id)
            try file.save(all, in: directory)
            return .won
        }
        guard let claim else { throw YapDrawerStorageError.notSaved }
        return claim
    }
}

/// The chip in the keyboard's bar. Everything it says and gives out goes through the engine,
/// which is asked again for each.
@MainActor
public final class YapContinueFromMacModel: ObservableObject {
    @Published public private(set) var chip: YapContinueFromMacChip?

    private let store: YapSharedStore?
    private let work: YapKeyboardDrawerModel.Worker
    private let clock: @Sendable () -> Date
    private var engine = YapContinueFromMacChipEngine()
    private var field: YapTextFieldTraits?
    private var pairedMacIDs: Set<String> = []
    /// Until the store has said that it is off, it is taken to be on.
    private var isPrivacyLocked = true
    /// It went on while this keyboard was up.
    private var wasLockedHere = false
    /// The keyboard says that it is on, or that it does not know yet. The store is not asked
    /// until it says that it is off.
    private var isHeldByKeyboard = false
    /// The draft the user typed past. It stays away until there is a newer one.
    private var passedOver: UUID?
    private var generation = 0
    /// Yap changes its store many times a minute while Ambient listens: one read at a time,
    /// and one more for whatever changed during it.
    private var isReading = false
    private var needsAnotherRead = false
    private var expiry: Task<Void, Never>?

    public init(
        store: YapSharedStore?, worker: YapKeyboardDrawerModel.Worker? = nil, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.clock = clock
        work = worker ?? { DispatchQueue.global(qos: .utility).async(execute: $0) }
    }

    private var context: YapContinueFromMacContext {
        YapContinueFromMacContext(
            isPrivacyLocked: isPrivacyLocked,
            // The Mac's vault seals Ambient. A dictation is never in it, and one that is here
            // was sent by the Mac itself.
            isVaultLocked: false,
            field: field,
            pairedMacIDs: pairedMacIDs
        )
    }

    /// Looks for something new from the Mac. When the keyboard appears, and when Yap has
    /// changed its store.
    public func refresh() {
        guard let store, !isHeldByKeyboard else { return }
        guard !isReading else {
            needsAnotherRead = true
            return
        }
        isReading = true
        let asked = generation
        work { [weak self] in
            let handoff = YapMacHandoff.load(from: store)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isReading = false
                    if self.generation == asked { self.take(handoff) }
                    guard self.needsAnotherRead else { return }
                    self.needsAnotherRead = false
                    self.refresh()
                }
            }
        }
    }

    private func take(_ handoff: YapMacHandoff) {
        isPrivacyLocked = handoff.isPrivacyLocked
        pairedMacIDs = handoff.pairedMacIDs
        engine.adopt(handled: handoff.handled)
        if let draft = handoff.draft, draft.id != passedOver {
            engine.receive(draft, in: context, now: clock())
        }
        update()
    }

    /// The field the cursor is in. `nil` for one that did not say what it is.
    public func setField(_ field: YapTextFieldTraits?) {
        guard self.field != field else { return }
        self.field = field
        update()
    }

    /// Turning it on takes the chip away at once, and the text behind it with it. Turning it
    /// off brings nothing back by itself: the store is asked again.
    public func setPrivacyLocked(_ isLocked: Bool) {
        isHeldByKeyboard = isLocked
        if isLocked {
            lock()
        } else if wasLockedHere {
            wasLockedHere = false
            refresh()
        }
    }

    private func lock() {
        // A read that is still on its way was made before the lock.
        generation += 1
        isPrivacyLocked = true
        wasLockedHere = true
        update()
    }

    /// The chip was tapped. The text to type, once; `nil` when it is no longer to be had.
    ///
    /// Once for every keyboard there is: another one, in another app, may show the same chip.
    /// So the draft is claimed in the shared store first, here and not on the worker, and the
    /// text is only given out to the one that got it.
    public func insert(_ shown: YapContinueFromMacChip) -> String? {
        guard let store else { return nil }
        // Read again: Privacy Lock may have gone on in Yap a moment ago.
        if YapDrawerSharedFiles(store: store).isPrivacyLocked { lock() }
        defer { update() }
        let now = clock()
        guard engine.chip(in: context, now: now) == shown else { return nil }
        switch try? YapMacHandoff.claim(shown.id, known: engine.handled, in: store) {
        case .won:
            return engine.insert(shown, in: context, now: now)
        case .lost:
            engine.dismiss(shown)
            return nil
        case nil:
            // It could be typed twice then. The chip stays, for another tap.
            return nil
        }
    }

    /// The chip's own ✕. The same dictation is not offered again.
    public func dismiss(_ shown: YapContinueFromMacChip) {
        // At once, as for a tap on it: no other keyboard may type it after this.
        if let store {
            let known = engine.handled
            let claim: @Sendable () -> YapMacHandoff.Claim? = {
                try? YapMacHandoff.claim(shown.id, known: known, in: store)
            }
            // Could not be saved just now. Nothing waits for it, so once more in the background.
            if claim() == nil { work { _ = claim() } }
        }
        engine.dismiss(shown)
        update()
    }

    /// The user typed instead. The bar goes back to its suggestions.
    public func passOver() {
        guard let chip else { return }
        passedOver = chip.id
        engine.dropWaiting()
        update()
    }

    /// The keyboard is going away. It holds no text from the Mac while it is.
    public func end() {
        generation += 1
        needsAnotherRead = false
        passedOver = nil
        engine.dropWaiting()
        update()
    }

    private func update() {
        let next = engine.chip(in: context, now: clock())
        if chip != next { chip = next }
        expiry?.cancel()
        expiry = nil
        guard let end = engine.expiresAt else { return }
        let wait = max(end.timeIntervalSince(clock()), 0) + 0.05
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }
}
