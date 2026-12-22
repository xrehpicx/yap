import Foundation

/// Turns a time or a rate into an array position. `Int(_:)` stops the program on NaN, infinity or
/// anything too large, and times come from recognizers, saved files and audio hardware.
enum SafeSampleIndex {
    /// Well above any real microphone.
    static let sampleRateRange: ClosedRange<Double> = 4_000...768_000

    /// `value` rounded down, within `0...limit`. NaN is 0.
    static func clamp(_ value: Double, limit: Int) -> Int {
        guard value > 0, limit > 0 else { return 0 }
        return value < Double(limit) ? Int(value) : limit
    }

    /// The sample at `seconds`, within `0...limit`.
    static func at(_ seconds: Double, sampleRate: Double = 16_000, limit: Int) -> Int {
        clamp(seconds * sampleRate, limit: limit)
    }

    static func isUsable(sampleRate: Double) -> Bool { sampleRateRange.contains(sampleRate) }
}
