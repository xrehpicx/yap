import CoreGraphics
import Foundation

/// Blind Burst from the gesture that begins it to whatever ends it: the latch, the sentence under
/// way, and what reads it.
///
/// It runs only while Privacy Lock is known to be off. That is asked of the disk before it begins,
/// before a sentence is read, and once more before what was read goes in. A lock that is on, was on
/// in between, or that nobody can tell of ends it, and its taps are gone with it: what is in the
/// field stays as it was typed.
///
/// A class, for putting an edit in may come back here and end it.
public final class YapBurstRun {
    public enum Outcome: Equatable {
        /// There was nothing to put right, or it was not taken.
        case nothing
        /// It stays as it was typed, and this many words of it may be wrong.
        case asTyped(doubts: Int)
        case wrote(doubts: Int)
        /// Privacy Lock is on, or may be. It has ended.
        case locked
    }

    public private(set) var latch = YapBurstLatch()
    private(set) var sentence = YapBurstSentence()
    private(set) var reader: YapBurstReader?
    private let guarding = YapBurstTokenGuard()
    /// How often the lock was on so far, while it is off. See `YapEyesFreeLock.generation`.
    private let generation: () -> UInt64?
    private var begunAt: UInt64?

    /// Privacy Lock ended it with something typed that nobody has put right. The next Return is to be
    /// kept from the app, which may send on it: the user has not seen that Burst is over. One Return,
    /// and none once another key was pressed. It outlives `forget()`, and says nothing of the text.
    public private(set) var holdsReturn = false
    /// Privacy Lock ended it, and no key was pressed since. The gesture that would have ended it is still
    /// meant for it, and types nothing of what is under the fingers. Unlike the Return this does not go
    /// by what was typed: between two sentences there is nothing, and Burst was on all the same.
    public private(set) var holdsGesture = false

    /// - Parameter store: where Privacy Lock is saved. With none there is no telling, and it never begins.
    public convenience init(store: YapSharedStore?) {
        let lock = store.map(YapEyesFreeLock.init(store:))
        self.init { lock?.generation }
    }

    init(generation: @escaping () -> UInt64?) {
        self.generation = generation
    }

    public var isOn: Bool { latch.isOn }
    /// The user ended the sentence.
    public var isFinished: Bool { sentence.isFinished }

    /// Whether it could begin now. It reads the disk.
    public var mayBegin: Bool { generation() != nil }

    /// - Returns: whether it is on. Not under Privacy Lock, or where there is no telling.
    public func begin(at time: TimeInterval) -> Bool {
        forget()
        holdsNothing()
        guard let now = generation() else { return false }
        begunAt = now
        guarding.isOn = latch.toggle(at: time)
        return isOn
    }

    /// It is over, and nothing of it is kept.
    public func forget() {
        latch.end()
        guarding.isOn = false
        begunAt = nil
        sentence.reset()
        reader = nil
    }

    /// The field is another, the keyboard goes, or something may no longer be done in this one.
    ///
    /// - Parameters:
    ///   - isSameField: it is still the field that Burst was begun in.
    ///   - isPrivacyLocked: as the keyboard last heard. What is saved counts too.
    public func leave(isSameField: Bool, isPrivacyLocked: Bool) {
        if isOn, isSameField, isPrivacyLocked || generation() != begunAt { return endForLock() }
        holdsNothing()
        forget()
    }

    /// A key was pressed that Burst does not type. Whatever it is, nothing is kept after it.
    ///
    /// - Returns: whether to keep this one from the app.
    public func keeps(_ key: YapSilentKeystroke.Key) -> Bool {
        defer { holdsNothing() }
        return holdsReturn && key == .return
    }

    /// `work` has everything forgotten for the lock that has just ended it: what is to be kept for that
    /// still is.
    public func keepingHeld(_ work: () -> Void) {
        let held = (holdsReturn, holdsGesture)
        work()
        (holdsReturn, holdsGesture) = held
    }

    private func holdsNothing() {
        holdsReturn = false
        holdsGesture = false
    }

    private func endForLock() {
        if isOn {
            holdsGesture = true
            holdsReturn = sentence.raw.contains { !$0.isWhitespace }
        }
        forget()
    }

    /// The sentence is no longer to be put right. It goes on with the next.
    public func dropSentence() { sentence.reset() }

    /// What keeps autocorrect off its words. The keyboard asks each time that what may be done has
    /// changed, so with Privacy Lock on in `gate` it ends here, at once.
    public func tokenGuard(for gate: YapSilentGate) -> (any YapSilentTokenGuard)? {
        guard !gate.isPrivacyLocked else {
            endForLock()
            return nil
        }
        guard gate.allows(YapSilentFeature.burst) else {
            forget()
            return nil
        }
        return guarding
    }

    public func keyPressed(at time: TimeInterval) { latch.keyTyped(at: time) }

    /// See `YapBurstSentence.typed`. The key may itself have ended it: then it is nobody's.
    public func typed(_ text: String, at point: CGPoint?, before: String) {
        if isOn { sentence.typed(text, at: point, before: before) }
    }

    public func shortened(before: String) {
        if isOn { sentence.shortened(before: before) }
    }

    /// Puts what was meant in the place of what was hit, and begins the next sentence.
    ///
    /// - Parameters:
    ///   - before: the text before the cursor.
    ///   - gate: what the decoder is told may be done. One that has the lock on gets nothing out of
    ///     `YapShorthandDecoder`, and the sentence stays as it was typed.
    ///   - prepare: the reader for the deck as it is now, given the one so far.
    ///   - apply: puts the edit in, and says whether it was taken. Never called under Privacy Lock.
    public func write(
        before: String, gate: YapSilentGate, decoder: any YapSentenceDecoding,
        prepare: (YapBurstReader?) -> YapBurstReader, apply: (YapSilentEdit) -> Bool
    ) -> Outcome {
        guard isOn else { return .nothing }
        // Before the taps are looked at, and before the user's own words are asked for to read them.
        guard isStillOff() else { return .locked }
        defer { sentence.reset() }
        let raw = sentence.raw
        guard sentence.hasLetters, before.hasSuffix(raw) else { return .nothing }
        let earlier = before.dropLast(raw.count).split(whereSeparator: \.isWhitespace).last.map(String.init)
        var reading = prepare(reader)
        let lattice = reading.lattice(for: sentence, previousWord: earlier)
        reader = reading
        let decoding = decoder.decode(lattice, in: YapSilentContext(before: before, gate: gate))
        // Reading it took a while.
        guard isStillOff() else { return .locked }
        guard let decoding, decoding.text != raw else { return .asTyped(doubts: YapBurstReader.doubts(in: lattice)) }
        let doubts = YapBurstReader.doubts(in: decoding)
        let edit = YapSilentEdit(source: .burst, replacing: raw, with: decoding.text, words: decoding.words, doubts: doubts)
        if apply(edit) { return .wrote(doubts: doubts.count) }
        // Whoever puts it in asks for the lock once more, and may have ended it here.
        guard isOn else { return holdsGesture ? .locked : .nothing }
        return isStillOff() ? .nothing : .locked
    }

    /// Off, and never on since it began. Otherwise it ends here.
    private func isStillOff() -> Bool {
        if let begunAt, generation() == begunAt { return true }
        endForLock()
        return false
    }
}
