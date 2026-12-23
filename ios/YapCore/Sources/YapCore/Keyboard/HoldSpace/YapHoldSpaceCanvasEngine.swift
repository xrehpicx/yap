import CoreGraphics
import Foundation

// Space, held or slid along: the text round the cursor under a lens, and what a finger does to
// it. No views, no timers and no text field: the keyboard feeds in where the finger is and
// carries out the effects it gets back.

// MARK: - Which it is

/// Whether a finger on Space has turned it into the canvas. Whatever it does first settles it:
/// straight up is a Leader chord's or a flick's, sideways or held still is the canvas's.
public enum YapHoldSpaceLatch {
    /// How long Space is held still before it is the canvas.
    public static let holdDelay: TimeInterval = 0.300

    public enum Outcome: Equatable, Sendable {
        case undecided
        case slid
        case held
        /// Up first. It is never the canvas after that, until the finger lifts.
        case upward
        /// Down, or off at an angle: neither held still nor slid along.
        case drifted
    }

    /// - Parameters:
    ///   - dx: how far the finger is from where it landed. `dy` grows downward.
    ///   - allowsSlide: sliding along Space is switched on, and no other finger is down.
    public static func outcome(
        dx: CGFloat, dy: CGFloat, heldFor held: TimeInterval, holdDelay: TimeInterval = holdDelay, allowsSlide: Bool = true
    ) -> Outcome {
        if allowsSlide, abs(dx) >= YapTouchArbiter.spaceSlideThreshold, abs(dx) >= abs(dy) { return .slid }
        if (dx * dx + dy * dy).squareRoot() > YapTouchArbiter.trackpadSlop {
            return dy < 0 && abs(dy) > abs(dx) ? .upward : .drifted
        }
        return held >= holdDelay ? .held : .undecided
    }
}

// MARK: - What it is given and shows

/// The text round the cursor.
public struct YapHoldSpaceSnapshot: Equatable, Sendable, YapRedactedDebugOutput {
    /// `nil` where the app does not say.
    public private(set) var before: String?
    public private(set) var after: String?
    /// `before` begins somewhere in the text, perhaps in the middle of a word.
    public private(set) var beforeIsWindow: Bool

    /// - Parameter isSensitive: a password, a code or a number of someone's. Its text is let go
    ///   of here and goes no further.
    public init(before: String?, after: String?, beforeIsWindow: Bool = false, isSensitive: Bool = false) {
        self.before = isSensitive ? nil : before
        self.after = isSensitive ? nil : after
        self.beforeIsWindow = beforeIsWindow
    }

    public static let hidden = YapHoldSpaceSnapshot(before: nil, after: nil, isSensitive: true)

    /// There is nothing to show.
    public var isEmpty: Bool { (before ?? "").isEmpty && (after ?? "").isEmpty }

    public var redactedSummary: String {
        "YapHoldSpaceSnapshot(before: \(before?.count ?? -1), after: \(after?.count ?? -1) graphemes)"
    }
}

/// What the Lens shows. Offsets are grapheme clusters into `text`.
public struct YapHoldSpaceLens: Equatable, Sendable, YapRedactedDebugOutput {
    public struct Mark: Equatable, Sendable {
        public var range: Range<Int>
        public var reason: YapFaultLineCandidate.Reason
        public var isSnapped: Bool
    }

    public struct Tile: Equatable, Sendable {
        public var text: String
        /// It is over the top, and goes when the finger lifts.
        public var isDiscarding: Bool
    }

    /// No text is drawn: a plain trackpad.
    public var isTextHidden = true
    public var gear = YapHoldSpaceGear.character
    /// With a tile lifted, the text without it.
    public var text = ""
    /// The cursor, or the gap the tile would go into.
    public var caretOffset = 0
    public var unit: Range<Int>?
    public var marks: [Mark] = []
    /// What the word snapped to could have been.
    public var alternates: [String] = []
    public var selectedAlternate: Int?
    public var tile: Tile?

    public init() {}

    public var redactedSummary: String {
        "YapHoldSpaceLens(\(text.count) graphemes, \(gear.title), \(marks.count) marks)"
    }
}

public enum YapHoldSpaceEffect: Equatable, Sendable {
    /// Move the cursor by this many grapheme clusters.
    case moveCaret(Int)
    /// The cursor crossed the end of a unit this heavy. Felt.
    case crossed(YapHoldSpaceGear)
    case gearChanged(YapHoldSpaceGear)
    /// The cursor is at the end of the text it was given, and there may be more: `load` it.
    case needsText
    case snappedToFault
    case alternateChanged
    case gripped
    case slotChanged
    case discardChanged(Bool)
}

// MARK: - The engine

public struct YapHoldSpaceCanvasEngine: Equatable, Sendable, YapRedactedDebugOutput {
    /// Drifting less than this, the finger is still.
    public static let stillness: CGFloat = 6
    public static let gripDelay: TimeInterval = 0.350
    /// Points a second, along Space, that make a flick, and how far it goes at least.
    public static let flickVelocity: CGFloat = 900
    public static let flickTravel: CGFloat = 40
    /// Grapheme clusters shown on either side of the cursor, and searched for a doubtful word.
    public static let reach = 48
    /// The most text kept on either side.
    static let window = 600
    static let sampleSpan: TimeInterval = 0.09
    /// A finger on the move is heard of at least this often, and as a rule every `frame`.
    static let pause: TimeInterval = 0.04
    static let frame: TimeInterval = 1.0 / 60
    static let pointsPerSlot: CGFloat = 30
    /// The alternates open when the finger goes up this far from where the flick ended.
    static let fanRise: CGFloat = 20
    static let pointsPerAlternate: CGFloat = 64
    static let fanLeave: CGFloat = 30
    /// Nothing longer than this is picked up: it is deleted a character at a time.
    static let longestGrip = 400

    private struct Sample: Equatable, Sendable {
        var time: TimeInterval
        var point: CGPoint
        var caret: Int
    }

    private struct Fault: Equatable, Sendable {
        var range: Range<Int>
        var candidate: YapFaultLineCandidate
    }

    private struct Snap: Equatable, Sendable {
        var fault: Fault
        var origin: CGPoint
        /// The flick has run out, and the finger means what it does from here.
        var isSettled = false
        var selection: Int?
    }

    private struct Grip: Equatable, Sendable {
        var unit: Range<Int>
        /// The unit, with the space that goes with it.
        var cut: Range<Int>
        /// The others of its kind. It goes in before one of them, or after the last.
        var others: [Range<Int>]
        var home: Int
        var slot: Int
        var isDiscarding = false
    }

    private enum Mode: Equatable, Sendable {
        case scrub
        case fault(Snap)
        case grip(Grip)
    }

    public private(set) var isLive = false
    public private(set) var gear = YapHoldSpaceGear.character
    /// Where the cursor is in the text it was given.
    public private(set) var caret = 0
    private var hasText = false
    private var units = YapHoldSpaceUnits()
    private var beforeIsWindow = false
    private var candidates: [YapFaultLineCandidate] = []
    private var faults: [Fault] = []
    private var bands = YapHoldSpaceBands(deckTop: 0, spaceTop: 3)
    private var mode = Mode.scrub
    private var last = CGPoint.zero
    private var residual: CGFloat = 0
    private var samples: [Sample] = []
    private var stillAt = CGPoint.zero
    private var stillSince: TimeInterval = 0
    /// The finger has gone somewhere. Until then it is resting where Space was held, and to
    /// lift a word then would take the cursor from everyone who waits before they slide.
    private var hasTravelled = false

    public init() {}

    public var isTextHidden: Bool { !hasText }

    /// The unit that is lifted out of the text.
    public var grippedUnit: String? {
        if case .grip(let grip) = mode { return units.text(in: grip.unit) }
        return nil
    }

    public var redactedSummary: String {
        "YapHoldSpaceCanvasEngine(live: \(isLive), \(units.characters.count) graphemes, \(gear.title))"
    }

    // MARK: Beginning and text

    /// Space is the canvas from here on.
    public mutating func latch(
        at point: CGPoint, time: TimeInterval, snapshot: YapHoldSpaceSnapshot, bands: YapHoldSpaceBands,
        faultLines: [YapFaultLineCandidate] = []
    ) {
        self = YapHoldSpaceCanvasEngine()
        isLive = true
        self.bands = bands
        candidates = faultLines
        load(snapshot)
        if hasText { gear = bands.gear(atY: point.y) }
        last = point
        stillAt = point
        stillSince = time
        samples = [Sample(time: time, point: point, caret: caret)]
    }

    /// The text again, as it is round the cursor now.
    public mutating func load(_ snapshot: YapHoldSpaceSnapshot) {
        guard isLive else { return }
        hasText = !snapshot.isEmpty
        guard hasText else {
            units = YapHoldSpaceUnits()
            faults = []
            candidates = []
            caret = 0
            gear = .character
            mode = .scrub
            return
        }
        let before = snapshot.before ?? "", kept = before.suffix(Self.window)
        beforeIsWindow = snapshot.beforeIsWindow || kept.count < before.count
        units = YapHoldSpaceUnits(before: kept, after: String((snapshot.after ?? "").prefix(Self.window)))
        caret = kept.count
        faults = findFaults()
        // What was measured in the old text says nothing in this one.
        samples = []
        mode = .scrub
    }

    /// Whether this is the text it has already, with the cursor where it has it.
    public func holds(_ snapshot: YapHoldSpaceSnapshot) -> Bool {
        caret == (snapshot.before ?? "").count && units.characters.count - caret == (snapshot.after ?? "").count
    }

    /// The marked words, each once: the newest is the last of its kind in the text.
    private func findFaults() -> [Fault] {
        var found: [Fault] = []
        for candidate in candidates.reversed() {
            let place: Range<Int>?
            if let range = candidate.range, range.lowerBound >= 0, range.upperBound <= units.characters.count,
               units.text(in: range) == candidate.word {
                place = range
            } else {
                place = units.words.last { word in
                    word.count == candidate.word.count && units.text(in: word) == candidate.word
                        && !found.contains { $0.range == word }
                }
            }
            guard let place, !found.contains(where: { $0.range.overlaps(place) }) else { continue }
            found.append(Fault(range: place, candidate: candidate))
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    // MARK: Moving

    /// When `tick(now:)` next has something to do.
    public var nextDeadline: TimeInterval? {
        canGrip ? stillSince + Self.gripDelay : nil
    }

    private var canGrip: Bool {
        isLive && hasText && hasTravelled && mode == .scrub
    }

    public mutating func tick(now: TimeInterval) -> [YapHoldSpaceEffect] {
        // A hair early is on time: the clock that woke us is not the one the finger is on.
        guard canGrip, now - stillSince >= Self.gripDelay - 0.001 else { return [] }
        return lift(now: now)
    }

    public mutating func moved(to point: CGPoint, time: TimeInterval) -> [YapHoldSpaceEffect] {
        guard isLive, hasText else {
            last = point
            return []
        }
        var effects = tick(now: time)
        let step = CGPoint(x: point.x - last.x, y: point.y - last.y)
        last = point
        if distance(point, stillAt) >= Self.stillness {
            stillAt = point
            stillSince = time
            hasTravelled = true
        }
        let speed = note(point, at: time)
        switch mode {
        case .scrub: effects += scrub(by: step.x, to: point, time: time)
        case .fault(let snap): effects += browse(snap, to: point, speed: speed, time: time)
        case .grip(let grip): effects += carry(grip, by: step.x, to: point)
        }
        return effects
    }

    private func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
        ((first.x - second.x) * (first.x - second.x) + (first.y - second.y) * (first.y - second.y)).squareRoot()
    }

    /// Keeps the last moments of the finger. Returns how fast it was over the newest of them.
    private mutating func note(_ point: CGPoint, at time: TimeInterval) -> CGFloat {
        let previous = samples.last
        if var rest = previous, time - rest.time > Self.pause {
            // A finger that rests says nothing until it goes: it left a frame ago.
            rest.time = time - Self.frame
            samples = [rest]
        }
        samples.append(Sample(time: time, point: point, caret: caret))
        samples.removeAll { time - $0.time > Self.sampleSpan }
        guard let previous, time > previous.time else { return previous == nil ? 0 : .greatestFiniteMagnitude }
        return distance(point, previous.point) / CGFloat(time - previous.time)
    }

    /// Which way the finger was flicked, if it was, and where the cursor was before it.
    private func flick(now: TimeInterval) -> (direction: Int, caret: Int)? {
        guard let first = samples.first, let end = samples.last, now - end.time < Self.sampleSpan / 2 else { return nil }
        let dx = end.point.x - first.point.x, dy = end.point.y - first.point.y
        let elapsed = CGFloat(max(now - first.time, 0.008))
        guard abs(dx) >= Self.flickTravel, abs(dx) > 2 * abs(dy), abs(dx) / elapsed >= Self.flickVelocity else { return nil }
        return (dx > 0 ? 1 : -1, first.caret)
    }

    private mutating func scrub(by dx: CGFloat, to point: CGPoint, time: TimeInterval) -> [YapHoldSpaceEffect] {
        var effects: [YapHoldSpaceEffect] = []
        let gear = bands.gear(atY: point.y, from: self.gear)
        if gear != self.gear {
            self.gear = gear
            residual = 0
            effects.append(.gearChanged(gear))
        }
        if let flick = flick(now: time), let fault = nearestFault(to: flick.caret, toward: flick.direction) {
            effects += place(at: fault.range.upperBound)
            mode = .fault(Snap(fault: fault, origin: point))
            residual = 0
            return effects + [.snappedToFault]
        }

        residual += dx / gear.pointsPerStep
        var steps = Int(residual.rounded(.towardZero))
        guard steps != 0 else { return effects }
        residual -= CGFloat(steps)
        let direction = steps.signum()
        var target = caret
        while steps != 0, let next = units.stop(from: target, toward: direction, gear: gear) {
            target = next
            steps -= direction
        }
        effects += place(at: target)
        if steps != 0 {
            // Travel past the end is not saved up for the way back.
            residual = 0
            effects.append(.needsText)
        }
        return effects
    }

    /// Puts the cursor somewhere else, and says what it went over.
    private mutating func place(at target: Int) -> [YapHoldSpaceEffect] {
        guard target != caret else { return [] }
        defer { caret = target }
        return [.moveCaret(target - caret), .crossed(units.seam(from: caret, to: target))]
    }

    private func nearestFault(to caret: Int, toward direction: Int) -> Fault? {
        direction > 0
            ? faults.first { $0.range.upperBound > caret && $0.range.upperBound - caret <= Self.reach }
            : faults.last { $0.range.upperBound < caret && caret - $0.range.upperBound <= Self.reach }
    }

    // MARK: Fault lines

    private mutating func browse(_ snap: Snap, to point: CGPoint, speed: CGFloat, time: TimeInterval) -> [YapHoldSpaceEffect] {
        var snap = snap
        if !snap.isSettled {
            // The rest of the flick is not a move of its own.
            guard speed < Self.flickVelocity / 3 else {
                snap.origin = point
                mode = .fault(snap)
                return []
            }
            snap.isSettled = true
        }
        let dx = point.x - snap.origin.x, rise = snap.origin.y - point.y
        let count = snap.fault.candidate.alternates.count
        let isOpen = count > 0 && rise >= (snap.selection == nil ? Self.fanRise : Self.fanRise / 2)
        if !isOpen, abs(dx) >= Self.fanLeave {
            // On along the text.
            mode = .scrub
            residual = 0
            samples = [Sample(time: time, point: point, caret: caret)]
            return snap.selection == nil ? [] : [.alternateChanged]
        }
        let selection = isOpen ? Self.alternate(at: dx, of: count) : nil
        defer { mode = .fault(snap) }
        guard selection != snap.selection else { return [] }
        snap.selection = selection
        return [.alternateChanged]
    }

    /// The chips are side by side, their middle where the flick ended.
    static func alternate(at dx: CGFloat, of count: Int) -> Int {
        let place = dx / pointsPerAlternate + CGFloat(count - 1) / 2
        return min(max(Int(place.rounded()), 0), count - 1)
    }

    // MARK: Grip

    private mutating func lift(now: TimeInterval) -> [YapHoldSpaceEffect] {
        // One letter is not worth carrying: on Space's row it is the word.
        let kind = max(gear, .word)
        let all = units.units(for: kind)
        guard let unit = units.unit(at: caret, gear: kind), unit.count <= Self.longestGrip,
              !(beforeIsWindow && unit.lowerBound == 0) else {
            // Nothing here to lift. It is not asked again until the finger moves.
            hasTravelled = false
            return []
        }
        let others = all.filter { $0 != unit && !(beforeIsWindow && $0.lowerBound == 0) }
        let home = others.filter { $0.lowerBound < unit.lowerBound }.count
        mode = .grip(Grip(unit: unit, cut: cut(of: unit), others: others, home: home, slot: home))
        residual = 0
        return [.gripped]
    }

    /// A unit goes with the space after it, or at the end of a line with the one before.
    private func cut(of unit: Range<Int>) -> Range<Int> {
        let characters = units.characters
        if unit.upperBound < characters.count, YapTextClass.isInlineSpace(characters[unit.upperBound]) {
            return unit.lowerBound..<unit.upperBound + 1
        }
        if unit.lowerBound > 0, YapTextClass.isInlineSpace(characters[unit.lowerBound - 1]) {
            return unit.lowerBound - 1..<unit.upperBound
        }
        return unit
    }

    private mutating func carry(_ grip: Grip, by dx: CGFloat, to point: CGPoint) -> [YapHoldSpaceEffect] {
        var grip = grip
        var effects: [YapHoldSpaceEffect] = []
        defer { mode = .grip(grip) }
        let isDiscarding = point.y < bands.deckTop + (grip.isDiscarding ? YapHoldSpaceBands.hysteresis : 0)
        if isDiscarding != grip.isDiscarding {
            grip.isDiscarding = isDiscarding
            effects.append(.discardChanged(isDiscarding))
        }
        residual += dx / Self.pointsPerSlot
        let steps = Int(residual.rounded(.towardZero))
        guard steps != 0 else { return effects }
        residual -= CGFloat(steps)
        let slot = min(max(grip.slot + steps, 0), grip.others.count)
        if slot != grip.slot + steps { residual = 0 }
        guard slot != grip.slot else { return effects }
        grip.slot = slot
        effects.append(.slotChanged)
        return effects
    }

    /// Where a carried unit would go in, and the text that goes in with it. In the text as it
    /// is with the unit cut out.
    private func landing(of grip: Grip) -> (place: Int, text: String) {
        let unit = units.text(in: grip.unit)
        guard grip.slot != grip.home, let last = grip.others.last else { return (grip.cut.lowerBound, unit) }
        func afterCut(_ place: Int) -> Int {
            place >= grip.cut.upperBound ? place - grip.cut.count : min(place, grip.cut.lowerBound)
        }
        return grip.slot < grip.others.count
            ? (afterCut(grip.others[grip.slot].lowerBound), unit + " ")
            : (afterCut(last.upperBound), " " + unit)
    }

    // MARK: Lifting

    public struct Release: Equatable, Sendable {
        public var effects: [YapHoldSpaceEffect] = []
        public var plan: YapHoldSpaceEditPlan?
    }

    /// The finger lifted, and what it had in hand is done. Nothing is kept.
    public mutating func ended(at time: TimeInterval) -> Release {
        var release = Release()
        defer { self = YapHoldSpaceCanvasEngine() }
        guard isLive, hasText else { return release }
        // A finger that was still for long enough holds the word, even if no clock said so yet.
        release.effects = tick(now: time)
        switch mode {
        case .scrub:
            guard let flick = flick(now: time) else { break }
            // Thrown: on to the end of the next larger unit, or of a doubtful word on the way.
            let larger = YapHoldSpaceGear(rawValue: gear.rawValue + 1) ?? .sentence
            let target = nearestFault(to: flick.caret, toward: flick.direction)?.range.upperBound
                ?? units.stop(from: caret, toward: flick.direction, gear: larger)
            if let target { release.effects += place(at: target) }
        case .fault(let snap):
            guard let selection = snap.selection else { break }
            let range = snap.fault.range
            release.plan = plan(
                .swap, cutting: range, insertingAt: range.lowerBound, snap.fault.candidate.alternates[selection]
            )
        case .grip(let grip):
            if grip.isDiscarding {
                release.plan = plan(.discard, cutting: grip.cut, insertingAt: grip.cut.lowerBound, "")
            } else if grip.slot != grip.home {
                let landing = landing(of: grip)
                release.plan = plan(.move, cutting: grip.cut, insertingAt: landing.place, landing.text)
            }
        }
        return release
    }

    /// The finger was taken away. Nothing is done.
    public mutating func cancel() { self = YapHoldSpaceCanvasEngine() }

    /// - Parameter place: in the text with `range` already gone.
    private func plan(
        _ kind: YapHoldSpaceEditPlan.Kind, cutting range: Range<Int>, insertingAt place: Int, _ text: String
    ) -> YapHoldSpaceEditPlan {
        var steps: [YapHoldSpaceEditPlan.Step] = []
        func move(_ count: Int) { if count != 0 { steps.append(.move(count)) } }
        move(range.upperBound - caret)
        steps.append(.delete(range.count))
        move(place - range.lowerBound)
        if !text.isEmpty { steps.append(.insert(text)) }
        // The cursor is left after what was put down, not after the space behind it.
        if text.last == " " { move(-1) }
        return YapHoldSpaceEditPlan(
            kind: kind, steps: steps, before: units.text(in: 0..<caret),
            after: units.text(in: caret..<units.characters.count),
            removed: units.text(in: range), inserted: text
        )
    }

    // MARK: Showing

    public var lens: YapHoldSpaceLens {
        var lens = YapHoldSpaceLens()
        guard isLive, hasText else { return lens }
        lens.isTextHidden = false
        lens.gear = gear
        if case .grip(let grip) = mode {
            var rest = units.characters
            rest.removeSubrange(grip.cut)
            let gap = landing(of: grip).place
            let shown = max(0, gap - Self.reach)..<min(rest.count, gap + Self.reach)
            lens.gear = max(gear, .word)
            lens.text = Self.oneLine(rest[shown])
            lens.caretOffset = gap - shown.lowerBound
            lens.tile = YapHoldSpaceLens.Tile(text: Self.oneLine(units.characters[grip.unit]), isDiscarding: grip.isDiscarding)
            return lens
        }
        let shown = max(0, caret - Self.reach)..<min(units.characters.count, caret + Self.reach)
        func inside(_ range: Range<Int>) -> Range<Int>? {
            let part = range.clamped(to: shown)
            return part.isEmpty ? nil : part.lowerBound - shown.lowerBound..<part.upperBound - shown.lowerBound
        }
        lens.text = Self.oneLine(units.characters[shown])
        lens.caretOffset = caret - shown.lowerBound
        lens.unit = units.unit(at: caret, gear: gear).flatMap(inside)
        var snapped: Fault?
        if case .fault(let snap) = mode {
            snapped = snap.fault
            lens.unit = inside(snap.fault.range)
            lens.alternates = snap.fault.candidate.alternates
            lens.selectedAlternate = snap.selection
        }
        lens.marks = faults.compactMap { fault in
            inside(fault.range).map {
                YapHoldSpaceLens.Mark(range: $0, reason: fault.candidate.reason, isSnapped: fault == snapped)
            }
        }
        return lens
    }

    /// One character for one, so that every offset stands.
    private static func oneLine(_ characters: ArraySlice<Character>) -> String {
        String(characters.map { $0.isNewline ? "↵" : $0.isWhitespace ? " " : $0 })
    }
}
