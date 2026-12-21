import SwiftUI
import UIKit
import YapCore

// The parts of a page that change while the page does not: a level meter, the words coming
// in, a clock, a dot that breathes.
//
// Every tab observes the app model, and SwiftUI draws all of a view again when anything it
// observes changes. So what changes many times a second is kept out of the app model, in
// small objects of its own, and only the few points of screen that show it observe them
// (`YapObserving`). A clock ticks and a dot breathes only while they can be seen.

// MARK: - Live Values

/// A microphone's level, for the bars that draw it. Published only when they would move.
@MainActor
final class YapLevelMeter: ObservableObject {
    @Published private(set) var level: Double = 0
    private var gate = YapLevelGate()

    func set(_ reading: Double) {
        if gate.take(reading) {
            level = gate.level
        }
    }
}

/// Words as they are being heard. Published only when they are other words.
@MainActor
final class YapLiveText: ObservableObject {
    @Published private(set) var text = ""

    func set(_ next: String) {
        if next != text {
            text = next
        }
    }
}

/// Draws its content again when `object` changes, and nothing around it.
struct YapObserving<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: (Object) -> Content

    init(_ object: Object, @ViewBuilder content: @escaping (Object) -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View {
        content(object)
    }
}

/// A row that is drawn again only when `key` is another one. The closures in a row are new
/// each time its list is drawn, and SwiftUI cannot tell that they do the same as before:
/// without this every row on screen is drawn again with the list.
///
/// `key` has to hold everything the row shows that it does not observe itself.
struct YapStable<Key: Equatable, Content: View>: View {
    private let key: Key
    private let content: () -> Content
    /// `Font.yap` is worked out from the text size, and is not told when it changes.
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ key: Key, @ViewBuilder content: @escaping () -> Content) {
        self.key = key
        self.content = content
    }

    var body: some View {
        Gate(key: key, typeSize: typeSize, content: content)
            .equatable()
    }

    private struct Gate: View, Equatable {
        let key: Key
        let typeSize: DynamicTypeSize
        let content: () -> Content

        nonisolated static func == (before: Self, after: Self) -> Bool {
            before.typeSize == after.typeSize && before.key == after.key
        }

        var body: some View {
            content()
        }
    }
}

// MARK: - Clocks

/// `YapClockTicks` as a schedule SwiftUI can follow.
private struct YapTickSchedule: TimelineSchedule {
    let anchor: Date
    let interval: TimeInterval
    let isRunning: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> YapClockTicks {
        YapClockTicks(from: startDate, anchor: anchor, interval: interval, isRunning: isRunning)
    }
}

/// A clock on the page: its content is drawn for now, and again on every `interval`. It
/// stands still while `isRunning` is off, on a tab nobody is looking at, and while Yap is
/// in the background, and is right again in the moment it goes on.
struct YapTicker<Content: View>: View {
    /// What is being timed began then, so the ticks fall where its seconds turn over.
    var anchor: Date?
    var interval: TimeInterval = 1
    var isRunning = true
    @ViewBuilder let content: (Date) -> Content

    @Environment(\.yapMotionSuspended) private var isSuspended

    var body: some View {
        TimelineView(YapTickSchedule(
            anchor: anchor ?? Date(timeIntervalSinceReferenceDate: 0),
            interval: interval,
            isRunning: YapMotionPolicy.ticks(isRunning: isRunning, isSuspended: isSuspended)
        )) { context in
            // Drawn again between two ticks, because something else on the page changed: it
            // is told the time it is, not the time of the last tick.
            content(max(context.date, Date()))
        }
    }
}

// MARK: - Breathing

/// A small mark that fades between `resting` and `low` and back for as long as `isActive`
/// holds and it can be seen, and stays at `resting` the rest of the time.
///
/// The fade is Core Animation's, not SwiftUI's. SwiftUI works an animation that repeats for
/// ever out again for every frame, on the main thread, and draws what is around it with it:
/// the caret on the Ambient tab, two points wide, kept a sixth of a core busy for as long as
/// Yap was listening. Core Animation is told once, and the render server does the rest.
struct YapBreathingMark: View {
    let color: Color
    let size: CGSize
    let cornerRadius: CGFloat
    let isActive: Bool
    let low: Double
    var resting: Double = 1
    let duration: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.yapMotionSuspended) private var isSuspended

    var body: some View {
        YapBreathingLayer(
            color: color, cornerRadius: cornerRadius, low: low, resting: resting, duration: duration,
            animates: YapMotionPolicy.animates(
                isActive: isActive, reduceMotion: reduceMotion, isSuspended: isSuspended
            )
        )
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct YapBreathingLayer: UIViewRepresentable {
    let color: Color
    let cornerRadius: CGFloat
    let low: Double
    let resting: Double
    let duration: Double
    let animates: Bool

    func makeUIView(context: Context) -> YapBreathingUIView {
        YapBreathingUIView()
    }

    func updateUIView(_ view: YapBreathingUIView, context: Context) {
        view.backgroundColor = UIColor(color)
        view.layer.cornerRadius = cornerRadius
        view.layer.cornerCurve = .continuous
        view.breathe(animates ? .init(low: low, resting: resting, duration: duration) : nil, resting: resting)
    }
}

private final class YapBreathingUIView: UIView {
    struct Breath: Equatable {
        var low: Double
        var resting: Double
        var duration: Double
    }

    private static let key = "yap.breathing"
    private var breath: Breath?

    func breathe(_ next: Breath?, resting: Double) {
        layer.opacity = Float(resting)
        guard next != breath else { return }
        breath = next
        layer.removeAnimation(forKey: Self.key)
        sync()
    }

    /// Nothing is left running for a view that is not in a window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        sync()
    }

    private func sync() {
        guard let breath, window != nil else {
            layer.removeAnimation(forKey: Self.key)
            return
        }
        guard layer.animation(forKey: Self.key) == nil else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = breath.resting
        fade.toValue = breath.low
        fade.duration = breath.duration
        fade.autoreverses = true
        fade.repeatCount = .infinity
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // iOS takes an animation off when the app goes to the background, unless told.
        fade.isRemovedOnCompletion = false
        // A fade this slow looks the same at 30 frames a second as at 120.
        fade.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
        layer.add(fade, forKey: Self.key)
    }
}

extension View {
    /// Stops the clocks and the animations inside while `isHidden` holds: they are on a
    /// tab that is not showing, or under something that covers the screen. One that is
    /// stopped from further out stays stopped.
    func yapSuspendsMotion(_ isHidden: Bool) -> some View {
        transformEnvironment(\.yapMotionSuspended) { isSuspended in
            isSuspended = isSuspended || isHidden
        }
    }
}
