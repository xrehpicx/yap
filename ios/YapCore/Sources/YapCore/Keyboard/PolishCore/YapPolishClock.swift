import Foundation

/// Which clock readings the polish engines believe.
///
/// Every reading is seconds since startup, so it is never negative and never goes back. One bad
/// reading that was kept would spoil every comparison after it: nothing is before or after NaN.
enum YapPolishClock {
    static func isValid(_ time: TimeInterval) -> Bool {
        time.isFinite && time >= 0
    }

    /// Whether `time` can follow `last`. Two events may share a reading.
    static func isValid(_ time: TimeInterval, after last: TimeInterval?) -> Bool {
        isValid(time) && time >= (last ?? 0)
    }
}
