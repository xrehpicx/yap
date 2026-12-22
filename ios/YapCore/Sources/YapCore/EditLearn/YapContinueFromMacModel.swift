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
        guard let store else { return }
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
        if isLocked {
            // A read that is still on its way was made before the lock.
            generation += 1
            isPrivacyLocked = true
            wasLockedHere = true
            update()
        } else if wasLockedHere {
            wasLockedHere = false
            refresh()
        }
    }

    /// The chip was tapped. The text to type, once; `nil` when it is no longer to be had.
    public func insert(_ shown: YapContinueFromMacChip) -> String? {
        guard let store else { return nil }
        // Read again: Privacy Lock may have gone on in Yap a moment ago.
        if YapDrawerSharedFiles(store: store).isPrivacyLocked { setPrivacyLocked(true) }
        let text = engine.insert(shown, in: context, now: clock())
        if text != nil { saveHandled() }
        update()
        return text
    }

    /// The chip's own ✕. The same dictation is not offered again.
    public func dismiss(_ shown: YapContinueFromMacChip) {
        engine.dismiss(shown)
        saveHandled()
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

    private func saveHandled() {
        guard let store else { return }
        let handled = engine.handled
        work {
            _ = try? YapMacHandoff.handledFile(in: store).update(default: YapHandledMacDrafts()) { saved in
                // What was saved counts as older, so that it is what goes when there are too many.
                var all = handled
                all.merge(saved)
                saved = all
            }
        }
    }
}
