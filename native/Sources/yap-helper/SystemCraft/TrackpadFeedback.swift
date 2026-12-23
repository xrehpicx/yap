import AppKit
import SwiftUI

// MARK: - Detents

/// Places on a time line that can be felt while scrubbing over them: marks, and where somebody else
/// starts to talk.
struct TrackpadDetents: Equatable {
    let positions: [Double]

    init(_ positions: some Sequence<Double>) {
        self.positions = Set(positions.filter(\.isFinite)).sorted()
    }

    /// The detents passed on the way from `old` to `new`, in the order they were passed. One that
    /// is landed on counts then, and not again when it is left.
    func detents(crossedBetween old: Double, and new: Double) -> [Double] {
        guard old.isFinite, new.isFinite, old != new else { return [] }
        if new > old { return Array(positions[index(after: old)..<index(after: new)]) }
        return positions[index(from: new)..<index(from: old)].reversed()
    }

    /// The first position beyond `value`.
    private func index(after value: Double) -> Int { firstIndex { $0 > value } }
    /// The first position at or beyond `value`.
    private func index(from value: Double) -> Int { firstIndex { $0 >= value } }

    private func firstIndex(_ isPast: (Double) -> Bool) -> Int {
        var low = 0, high = positions.count
        while low < high {
            let middle = (low + high) / 2
            if isPast(positions[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

/// Taps the trackpad, and never faster than it can be told apart. Main thread.
final class TrackpadHaptics {
    static let shared = TrackpadHaptics()

    static let shortestGap: TimeInterval = 0.05

    /// Off until the app has read its settings.
    var isEnabled = false
    private let now: () -> TimeInterval
    private let tap: () -> Void
    private var lastTap = -TimeInterval.infinity

    init(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        tap: @escaping () -> Void = { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    ) {
        self.now = now
        self.tap = tap
    }

    /// One tap however many detents a quick movement went over.
    @discardableResult
    func scrubbed(from old: Double, to new: Double, over detents: @autoclosure () -> TrackpadDetents) -> Bool {
        guard isEnabled else { return false }
        let time = now()
        guard time - lastTap >= Self.shortestGap, !detents().detents(crossedBetween: old, and: new).isEmpty else { return false }
        lastTap = time
        tap()
        return true
    }
}

extension PlaybackDeckContent {
    var detents: TrackpadDetents { TrackpadDetents(pins.map(\.time) + arcs.map(\.start)) }
}

extension TrackpadDetents {
    /// Where the speaker changes, and where each run of a sound begins.
    init(segments: [MeetingSegment], runs: [MeetingSoundRun]) {
        var speaker: String?
        var places = runs.map(\.start)
        for segment in segments where segment.speakerId != speaker {
            places.append(segment.start)
            speaker = segment.speakerId
        }
        self.init(places)
    }
}

// MARK: - Force Click

/// One press, one Force Click: the second stage counts when it is reached, and not again until the
/// finger has eased off.
struct ForceClickTracker {
    private var isDeep = false

    mutating func reached(stage: Int) -> Bool {
        defer { isDeep = stage >= 2 }
        return stage >= 2 && !isDeep
    }
}

/// Force Click on the part of a row that nothing in front of it takes: the words keep macOS's own
/// Look Up, and the buttons keep their clicks.
struct ForceClickArea: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> ForceClickView { ForceClickView() }
    func updateNSView(_ view: ForceClickView, context: Context) { view.action = action }
}

class ForceClickView: NSView {
    var action: () -> Void = {}
    private var tracker = ForceClickTracker()

    override init(frame: NSRect) {
        super.init(frame: frame)
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    /// Kept, so that the pressure of this press comes here as well.
    override func mouseDown(with event: NSEvent) { tracker = ForceClickTracker() }

    override func pressureChange(with event: NSEvent) { pressed(stage: event.stage) }

    func pressed(stage: Int) {
        guard tracker.reached(stage: stage), TrackpadHaptics.shared.isEnabled else { return }
        action()
    }
}
