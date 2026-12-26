import Foundation

/// One tap of the pattern felt with a cue.
public struct YapSoundHapticBeat: Equatable, Sendable {
    /// After the cue starts.
    public let delayMs: Int
    public let tick: YapShareHapticTick

    public init(_ delayMs: Int, _ weight: YapShareHapticTick.Weight, _ intensity: Double) {
        self.delayMs = delayMs
        tick = YapShareHapticTick(weight: weight, intensity: intensity)
    }
}

public extension YapSoundPack {
    /// What is felt as `cue` is previewed: a tap wherever the sound has a beat of its own, and none
    /// closer together than `YapHapticChoreographyEngine.minimumSpacing`, where two become one.
    func hapticBeats(for cue: YapSoundCue) -> [YapSoundHapticBeat] {
        switch (self, cue) {
        // Where the pencil presses hardest.
        case (.pencil, .press): return [.init(0, .soft, 0.35), .init(46, .soft, 0.6)]
        case (.pencil, .release): return [.init(24, .soft, 0.45)]
        case (.pencil, .latch): return [.init(28, .soft, 0.45), .init(173, .light, 0.8)]
        // Each drop.
        case (.droplet, .press): return [.init(0, .light, 0.7), .init(70, .light, 0.4)]
        case (.droplet, .release): return [.init(0, .soft, 0.6), .init(82, .soft, 0.35)]
        case (.droplet, .latch): return [.init(0, .light, 0.5), .init(88, .light, 0.6), .init(176, .light, 0.75)]
        // The swell, and the hum after it.
        case (.singingBowl, .press): return [.init(12, .soft, 0.8), .init(90, .soft, 0.4)]
        case (.singingBowl, .release): return [.init(16, .soft, 0.5)]
        case (.singingBowl, .latch): return [.init(12, .soft, 0.6), .init(126, .soft, 1)]
        // As many of the cards as can be told apart, and the one that lands.
        case (.splitFlap, .press): return [.init(0, .rigid, 0.4), .init(45, .rigid, 0.45), .init(95, .rigid, 0.95)]
        case (.splitFlap, .release): return [.init(0, .rigid, 0.6), .init(66, .rigid, 0.35)]
        case (.splitFlap, .latch):
            return [.init(0, .rigid, 0.35), .init(48, .rigid, 0.35), .init(110, .rigid, 0.45), .init(206, .rigid, 1)]
        // The first note and the last.
        case (.pixel, .press): return [.init(0, .rigid, 0.6)]
        case (.pixel, .release): return [.init(0, .rigid, 0.4)]
        case (.pixel, .latch): return [.init(0, .rigid, 0.45), .init(102, .rigid, 0.75)]
        // One tap, and for Latch the second stage 48 ms on.
        case (_, .press): return [.init(0, tick.weight, min(1, tick.intensity))]
        case (_, .release): return [.init(0, tick.weight, max(0.35, tick.intensity * 0.65))]
        case (_, .latch):
            return [
                .init(0, tick.weight, min(1, tick.intensity * 0.85)), .init(48, .rigid, min(1, tick.intensity * 1.05)),
            ]
        }
    }

    private var tick: YapShareHapticTick { .tick(for: self) }
}
