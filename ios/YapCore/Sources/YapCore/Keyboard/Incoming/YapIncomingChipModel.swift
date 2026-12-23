import Combine
import Foundation

/// The clipboard, as far as the chip goes. The keyboard's is `UIPasteboard`.
///
/// Both answers come on the main thread. Only `read` may make iOS tell the user that something
/// was pasted, or ask them first: it is called for a tap on the chip and for nothing else.
@MainActor
public protocol YapIncomingClipboard: AnyObject {
    var changeCount: Int { get }
    /// What kind of thing is there, as iOS makes it out. Never the thing, nor what the app that
    /// copied it says of it.
    func detect(_ answer: @escaping @MainActor (_ patterns: Set<YapClipboardPattern>) -> Void)
    /// `nil` as well for what the app that copied it marked as a password: that can only be asked
    /// now, and it is refused without being read.
    func read(_ answer: @escaping @MainActor (String?) -> Void)
}

/// The keyboard's side of the chip that is not the Mac's: where it comes from, and what is
/// remembered of it. When there is one and what it says is `YapIncomingChipEngine`'s.
@MainActor
public final class YapIncomingChipModel: ObservableObject {
    @Published public private(set) var chip: YapIncomingChip?
    /// The user typed on past the chip: it steps back to its symbol, beside the suggestions.
    @Published public private(set) var isTucked = false

    /// The clipboard and the App Group can be reached.
    public var hasFullAccess = false {
        didSet { if hasFullAccess != oldValue { update() } }
    }

    private let store: YapSharedStore?
    private let clipboard: (any YapIncomingClipboard)?
    private let work: YapKeyboardDrawerModel.Worker
    private let clock: @Sendable () -> Date
    private let save: (YapIncomingClipboardRecord) -> Void
    private var engine: YapIncomingChipEngine
    private var field: YapTextFieldTraits?
    private var contentType: String?
    /// Until it is said to be off, it is taken to be on.
    private var isPrivacyLocked = true
    /// It was said to be on, and not only that nobody knows yet.
    private var isKnownToBeLocked = false
    /// Asked right before anything is typed: has the host say again what the field is, by
    /// `setField` and `fieldDidChange`, where that may have changed without a word.
    public var lookAgain: (() -> Void)?
    /// Goes up when what was asked for is no longer wanted by anyone.
    private var generation = 0
    /// Goes up with that, and with every change of the field or of what it says it is: a chip is
    /// typed where it was tapped, or not at all.
    private var place = 0
    private var isDetecting = false
    private var expiry: Task<Void, Never>?

    /// - Parameters:
    ///   - record: what `save` was handed last, by this keyboard or an earlier one.
    ///   - worker: runs what touches the disk, off the main thread.
    public init(
        store: YapSharedStore?, clipboard: (any YapIncomingClipboard)? = nil, record: YapIncomingClipboardRecord? = nil,
        save: @escaping (YapIncomingClipboardRecord) -> Void = { _ in }, worker: YapKeyboardDrawerModel.Worker? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.clipboard = clipboard
        self.save = save
        self.clock = clock
        engine = YapIncomingChipEngine(clipboard: record)
        work = worker ?? { DispatchQueue.global(qos: .utility).async(execute: $0) }
    }

    deinit { expiry?.cancel() }

    private var context: YapIncomingChipContext {
        YapIncomingChipContext(isPrivacyLocked: isPrivacyLocked, field: field, contentType: contentType)
    }

    // MARK: Looking

    /// Looks for something new. When the keyboard appears, and when Yap changed its store.
    public func refresh() {
        refreshClipboard()
        guard hasFullAccess, !isPrivacyLocked, let store else { return }
        let asked = generation
        work { [weak self] in
            let payload = store.loadIncomingChipPayload()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == asked, let payload else { return }
                    self.engine.receive(payload, isPrivacyLocked: self.isPrivacyLocked, now: self.clock())
                    self.update()
                }
            }
        }
    }

    /// Whether something was copied since. Every couple of seconds while the keyboard is up. In
    /// a field where nothing is offered the clipboard is not even counted.
    public func refreshClipboard() {
        guard hasFullAccess, let clipboard, context.isOpen else { return }
        let count = clipboard.changeCount, before = engine.clipboard
        let asks = engine.clipboardIsAt(count, now: clock())
        if engine.clipboard != before { saveRecord() }
        update()
        guard asks, !isDetecting else { return }
        isDetecting = true
        let asked = generation
        clipboard.detect { [weak self] patterns in
            guard let self else { return }
            self.isDetecting = false
            guard self.generation == asked else { return self.refreshClipboard() }
            // Something else may have been copied while iOS looked.
            guard clipboard.changeCount == count else { return self.refreshClipboard() }
            self.engine.clipboardHolds(patterns, changeCount: count)
            self.update()
        }
    }

    /// The keyboard copied something itself.
    public func noteOwnCopy() {
        guard hasFullAccess, let clipboard else { return }
        engine.noteOwnCopy(changeCount: clipboard.changeCount, now: clock())
        saveRecord()
        update()
    }

    // MARK: Where the cursor is

    /// - Parameter traits: `nil` for a field that did not say what it is.
    public func setField(_ traits: YapTextFieldTraits?, contentType: String?) {
        guard field != traits || self.contentType != contentType else { return }
        place += 1
        field = traits
        self.contentType = contentType
        update()
        refreshClipboard()
    }

    /// Turning it on takes the chip away at once, and what Yap left for the keyboard with it.
    /// Turning it off has everything looked at again.
    ///
    /// - Parameter isKnown: `false` while nobody has read yet whether it is on. Nothing is asked
    ///   of the clipboard or offered then either, but what Yap left stays where it is.
    public func setPrivacyLocked(_ isLocked: Bool, isKnown: Bool = true) {
        let wasKnownToBeLocked = isKnownToBeLocked, changes = isPrivacyLocked != isLocked
        isKnownToBeLocked = isLocked && isKnown
        if changes {
            isPrivacyLocked = isLocked
            generation += 1
            place += 1
            update()
            if !isLocked { return refresh() }
        }
        guard isKnownToBeLocked, !wasKnownToBeLocked, hasFullAccess, let store else { return }
        work { store.clearIncomingChipPayload() }
    }

    // MARK: The chip is answered

    /// The chip was tapped: hands over what it types, once, or `nil` when that is no longer to
    /// be had. What is on the clipboard is read now, and iOS may ask the user first.
    public func take(_ shown: YapIncomingChip, _ answer: @escaping @MainActor (String?) -> Void) {
        guard engine.chip(in: context, now: clock()) == shown else {
            update()
            return answer(nil)
        }
        switch shown.source {
        case .mac:
            answer(nil)
        case .yap(let id, _):
            engine.finish(shown)
            update()
            guard let store else { return answer(nil) }
            // Of all the keyboards that show it one types it: the file is locked for that, and
            // another process may hold the lock for a while. Never waited for on the main thread.
            let asked = place, now = clock()
            work { [weak self] in
                let payload = store.claimIncomingChipPayload(id: id, now: now)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // It may have taken a while: another field, the lock, or no keyboard.
                        guard let self, let payload, self.isStill(at: asked), self.context.takes(payload),
                              payload.isFresh(at: self.clock()) else { return answer(nil) }
                        answer(payload.text)
                    }
                }
            }
        case .clipboard(let count, let offer):
            guard let clipboard, store?.allowsIncomingChips != false else { return answer(nil) }
            engine.finish(shown)
            saveRecord()
            update()
            let asked = place
            clipboard.read { [weak self] copied in
                // Another field, the lock, or another copy: not what was tapped.
                guard let self, self.isStill(at: asked), self.context.isOpen, clipboard.changeCount == count
                else { return answer(nil) }
                answer(copied.flatMap(offer.text(in:)))
            }
        }
    }

    /// The cursor is where it was when the chip was tapped, as far as the field says right now.
    private func isStill(at asked: Int) -> Bool {
        guard place == asked else { return false }
        lookAgain?()
        return place == asked
    }

    /// The chip's own ✕, or another chip was answered in its place.
    public func dismiss() {
        if case .yap(let id, _) = chip?.source, let store { work { store.clearIncomingChipPayload(id: id) } }
        engine.finishAll()
        saveRecord()
        update()
    }

    /// The user types. What was offered may still be wanted in the middle of a sentence.
    public func stepBack() {
        if chip != nil, !isTucked { isTucked = true }
    }

    /// Another field: whatever is still being read was for the last one.
    public func fieldDidChange() {
        place += 1
        if isTucked { isTucked = false }
    }

    /// The keyboard goes away. It holds no text from elsewhere while it is.
    public func end() {
        generation += 1
        place += 1
        engine.dropWaiting()
        field = nil
        contentType = nil
        update()
    }

    private func saveRecord() {
        if let record = engine.clipboard { save(record) }
    }

    private func update() {
        let now = clock()
        let next = hasFullAccess ? engine.chip(in: context, now: now) : nil
        if chip?.id != next?.id, isTucked { isTucked = false }
        if chip != next { chip = next }
        expiry?.cancel()
        expiry = nil
        guard next != nil, let end = engine.nextExpiry(after: now) else { return }
        let wait = end.timeIntervalSince(now) + 0.05
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }
}
