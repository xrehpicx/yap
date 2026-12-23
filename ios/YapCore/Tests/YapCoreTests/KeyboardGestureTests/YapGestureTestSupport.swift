import CoreGraphics
import Foundation
import XCTest
@testable import YapCore

/// A text field that writes down everything the keyboard asks of it and does to it, in
/// order. In a keyboard extension every one of the reads is a call to the app in front,
/// made on the main thread: this is how the tests count them.
final class RecordingTextBridge: YapTextInputBridge {
    enum Call: Hashable {
        case contextBefore
        case contextAfter
        case selectedText
        case hasText
        case documentIdentifier
        case insert(String)
        case delete
        case adjust(Int)

        var isRead: Bool {
            switch self {
            case .contextBefore, .contextAfter, .selectedText, .hasText, .documentIdentifier: return true
            case .insert, .delete, .adjust: return false
            }
        }
    }

    let real: YapInMemoryTextBridge
    private(set) var calls: [Call] = []

    init(text: String = "") {
        real = YapInMemoryTextBridge(text: text)
    }

    var text: String { real.text }
    var reads: [Call] { calls.filter(\.isRead) }

    /// Forgets what was recorded so far.
    func reset() {
        calls = []
    }

    /// What was read before the first edit, and what after the last.
    var readsBeforeFirstEdit: [Call] {
        Array(calls.prefix { $0.isRead })
    }

    var readsAfterLastEdit: [Call] {
        guard let last = calls.lastIndex(where: { !$0.isRead }) else { return [] }
        return Array(calls[(last + 1)...])
    }

    var documentContextBeforeInput: String? {
        calls.append(.contextBefore)
        return real.documentContextBeforeInput
    }

    var documentContextAfterInput: String? {
        calls.append(.contextAfter)
        return real.documentContextAfterInput
    }

    var selectedText: String? {
        calls.append(.selectedText)
        return real.selectedText
    }

    var hasText: Bool {
        calls.append(.hasText)
        return real.hasText
    }

    var documentIdentifier: String? {
        calls.append(.documentIdentifier)
        return real.documentIdentifier
    }

    func insertText(_ text: String) {
        calls.append(.insert(text))
        real.insertText(text)
    }

    func deleteBackward() {
        calls.append(.delete)
        real.deleteBackward()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        calls.append(.adjust(offset))
        real.adjustTextPosition(byCharacterOffset: offset)
    }
}

/// The touch arbiter and the typing coordinator wired together the way the key deck wires
/// them, without a view: fingers go in by position, and what comes out is text.
///
/// Every effect the arbiter returns is carried out in order, as `YapKeyDeckSurfaceView`
/// does: characters, Space, Delete and its repeat, the trackpad, a Delete swipe, a glide.
/// The host calls back after every event, as a real text field does.
final class YapGestureRig {
    var arbiter: YapTouchArbiter
    let coordinator: YapTypingSessionCoordinator
    let bridge: YapInMemoryTextBridge
    let checker: MockSpellChecker
    var decoder = YapGlideDecoder()
    /// Every effect so far, in order.
    private(set) var effects: [YapTouchEffect] = []
    /// What each key press did, in order.
    private(set) var results: [YapTypingResult] = []
    /// Haptics the deck would have played for a swipe on Delete.
    private(set) var sweepTicks = 0
    private(set) var restoreTaps = 0
    private var lastPoint: [UInt64: CGPoint] = [:]
    private var backspaceDeadline: TimeInterval?
    private var trackpadIsLive = false

    init(
        text: String = "",
        width: CGFloat = 390,
        gestures: YapTouchGestureOptions = .all,
        traits: YapTextFieldTraits = YapTextFieldTraits(),
        checker: MockSpellChecker = MockSpellChecker()
    ) {
        bridge = YapInMemoryTextBridge(text: text)
        self.checker = checker
        arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: width))
        arbiter.gestures = gestures
        coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: checker, traits: traits, now: 0)
        syncShift()
    }

    var text: String { bridge.text }
    var snapshot: YapKeyLayoutSnapshot { arbiter.snapshot }
    var geometry: YapGlideKeyboardGeometry { YapGlideKeyboardGeometry(snapshot: snapshot)! }
    /// The bar as it stands.
    var bar: YapQuickTypeBarState { coordinator.quickType }

    private func syncShift() {
        switch coordinator.shiftState {
        case .off, .manualSuppressed: arbiter.shiftMode = .off
        case .autoOnce, .manualOnce: arbiter.shiftMode = .once
        case .capsLock: arbiter.shiftMode = .locked
        }
    }

    @discardableResult
    private func apply(_ batch: [YapTouchEffect], now: TimeInterval) -> [YapTouchEffect] {
        effects += batch
        for effect in batch {
            switch effect {
            case .commitCharacter(let commit):
                results.append(coordinator.handleCharacter(commit.base, now: now, isShiftChord: commit.isShiftChord))
            case .commitSpace:
                results.append(coordinator.handleSpace(now: now))
            case .commitReturn:
                results.append(coordinator.handleReturn(now: now))
            case .shiftHoldBegan:
                coordinator.handleShiftHoldBegan(now: now)
            case .shiftHoldEnded:
                coordinator.handleShiftHoldEnded(now: now)
            case .shiftHoldCancelled:
                coordinator.handleShiftHoldCancelled(now: now)
            case .backspaceDown:
                let result = coordinator.handleBackspaceDown(now: now)
                backspaceDeadline = result.nextBackspaceDelay.map { now + $0 }
                results.append(result)
            case .backspaceUp:
                coordinator.handleBackspaceUp(now: now)
                backspaceDeadline = nil
            case .trackpadBegan:
                trackpadIsLive = true
                coordinator.handleTrackpadBegan(now: now)
            case .caretSlideBegan:
                trackpadIsLive = true
                coordinator.handleTrackpadBegan(now: now, slides: true)
            case .trackpadMoved(_, let deltaX):
                if trackpadIsLive { results.append(coordinator.handleTrackpadDelta(deltaX: Double(deltaX), now: now)) }
            case .trackpadEnded:
                if trackpadIsLive {
                    trackpadIsLive = false
                    coordinator.handleTrackpadEnded(now: now)
                }
            case .backspaceSweepBegan:
                coordinator.handleBackspaceSweepBegan(now: now, isRelative: true)
            case .backspaceSweepDelete(let touchID, let unit):
                let result = coordinator.handleBackspaceSweepDelete(now: now, unit: unit)
                if result.events.contains(where: { if case .sweepDeleted = $0 { return true } else { return false } }) {
                    sweepTicks += 1
                } else {
                    arbiter.sweepReachedEnd(touchID: touchID)
                }
                results.append(result)
            case .backspaceSweepRestore(let touchID, let unit):
                let result = coordinator.handleBackspaceSweepRestore(now: now, unit: unit)
                if result.events.contains(where: { if case .sweepRestored = $0 { return true } else { return false } }) {
                    restoreTaps += 1
                } else {
                    arbiter.sweepReachedEnd(touchID: touchID)
                }
                results.append(result)
            case .backspaceSweepEnded:
                results.append(coordinator.handleBackspaceSweepEnded(now: now))
            case .glideEnded(_, let points, let fallback):
                let candidates = decoder.decode(
                    path: points, geometry: geometry, previousWord: coordinator.previousWordHint
                )
                if candidates.isEmpty {
                    if let fallback {
                        results.append(coordinator.handleCharacter(fallback.base, now: now))
                    }
                } else {
                    results.append(coordinator.handleGlide(candidates: candidates.map(\.word), now: now))
                }
            default:
                break
            }
            syncShift()
        }
        // The app in front reports its text after every change, a moment later.
        coordinator.handleHostCallback(now: now)
        syncShift()
        return batch
    }

    @discardableResult
    func down(_ id: UInt64, at point: CGPoint, time: TimeInterval) -> [YapTouchEffect] {
        lastPoint[id] = point
        return apply(arbiter.touchBegan(YapTouchEvent(touchID: id, point: point, timestamp: time)), now: time)
    }

    @discardableResult
    func down(_ id: UInt64, _ output: String, time: TimeInterval) -> [YapTouchEffect] {
        down(id, at: snapshot.center(output), time: time)
    }

    @discardableResult
    func down(_ id: UInt64, key: YapKeyID, time: TimeInterval) -> [YapTouchEffect] {
        down(id, at: snapshot.center(of: key), time: time)
    }

    @discardableResult
    func move(_ id: UInt64, to point: CGPoint, time: TimeInterval) -> [YapTouchEffect] {
        lastPoint[id] = point
        return apply(arbiter.touchMoved(YapTouchEvent(touchID: id, point: point, timestamp: time)), now: time)
    }

    /// Moves a finger sideways from where it came down.
    @discardableResult
    func slide(_ id: UInt64, key: YapKeyID, byX dx: CGFloat, y dy: CGFloat = 0, time: TimeInterval) -> [YapTouchEffect] {
        let start = snapshot.center(of: key)
        return move(id, to: CGPoint(x: start.x + dx, y: start.y + dy), time: time)
    }

    /// Pulls a finger that is on Delete left over this many words, fast, or back right over as
    /// many for a negative number. Takes 20 ms for each.
    func sweep(_ id: UInt64, words: Int, time: TimeInterval) {
        for word in 0..<abs(words) {
            var point = lastPoint[id] ?? .zero
            // The first has to get away from the key.
            point.x += words < 0 ? 30 : arbiter.isSweepActive ? -30 : -60
            move(id, to: point, time: time + 0.02 * Double(word + 1))
        }
    }

    @discardableResult
    func up(_ id: UInt64, time: TimeInterval) -> [YapTouchEffect] {
        let point = lastPoint[id] ?? .zero
        lastPoint[id] = nil
        return apply(arbiter.touchEnded(YapTouchEvent(touchID: id, point: point, timestamp: time)), now: time)
    }

    /// The clock reaches `time`: the arbiter's timers and Delete's repeat fire as they fall due.
    @discardableResult
    func tick(_ time: TimeInterval) -> [YapTouchEffect] {
        var fired = apply(arbiter.tick(now: time), now: time)
        while let deadline = backspaceDeadline, deadline <= time {
            let result = coordinator.handleBackspaceRepeat(now: deadline)
            results.append(result)
            backspaceDeadline = result.nextBackspaceDelay.map { deadline + $0 }
            coordinator.handleHostCallback(now: deadline)
        }
        fired += apply([], now: time)
        return fired
    }

    @discardableResult
    func tap(_ id: UInt64, _ output: String, time: TimeInterval) -> [YapTouchEffect] {
        down(id, output, time: time) + up(id, time: time + 0.04)
    }

    @discardableResult
    func tap(_ id: UInt64, key: YapKeyID, time: TimeInterval) -> [YapTouchEffect] {
        down(id, key: key, time: time) + up(id, time: time + 0.04)
    }

    /// Types a word key by key, a tap every 150 ms from `time`. Returns the time after it.
    @discardableResult
    func type(_ word: String, from time: TimeInterval) -> TimeInterval {
        var now = time
        for character in word {
            if character == " " {
                tap(1, key: .space, time: now)
            } else {
                tap(1, String(character), time: now)
            }
            now += 0.15
        }
        return now
    }

    /// One finger down at the start of `path`, along it at a steady pace, and up at its end.
    @discardableResult
    func glide(along path: [CGPoint], from time: TimeInterval, duration: TimeInterval = 0.6) -> [YapTouchEffect] {
        guard let first = path.first, path.count > 1 else { return [] }
        var all = down(1, at: first, time: time)
        for (index, point) in path.enumerated().dropFirst() {
            all += move(1, to: point, time: time + duration * Double(index) / Double(path.count))
        }
        all += up(1, time: time + duration)
        return all
    }

    /// Glides `word` as a hand would. Returns everything the arbiter said.
    @discardableResult
    func glide(_ word: String, from time: TimeInterval, seed: UInt64 = 7) -> [YapTouchEffect] {
        glide(along: YapGlideSynthesizer.human(word, on: geometry, seed: seed), from: time)
    }

    /// Taps a slot of the bar, as the bar's button does.
    @discardableResult
    func tapBar(slot: Int, time: TimeInterval) -> YapTypingResult {
        let result = coordinator.handleSuggestionTap(slot: slot, now: time)
        results.append(result)
        coordinator.handleHostCallback(now: time)
        syncShift()
        return result
    }
}

extension Array where Element == YapTouchEffect {
    var hasGlideBegan: Bool {
        contains { if case .glideBegan = $0 { return true } else { return false } }
    }

    var hasGlideEnded: Bool {
        contains { if case .glideEnded = $0 { return true } else { return false } }
    }

    var hasGlide: Bool {
        contains {
            switch $0 {
            case .glideBegan, .glideMoved, .glideEnded, .glideCancelled: return true
            default: return false
            }
        }
    }

    var sweepDeletes: Int {
        filter { if case .backspaceSweepDelete = $0 { return true } else { return false } }.count
    }

    var sweepRestores: Int {
        filter { if case .backspaceSweepRestore = $0 { return true } else { return false } }.count
    }

    /// Total sideways travel reported to the trackpad.
    var trackpadTravel: CGFloat {
        reduce(0) { total, effect in
            if case .trackpadMoved(_, let deltaX) = effect { return total + deltaX }
            return total
        }
    }
}
