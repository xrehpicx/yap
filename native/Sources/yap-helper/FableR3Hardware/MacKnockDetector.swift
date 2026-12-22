import Foundation

// This Mac's side of `YapKnockDetector.swift` in YapCore, which yap-helper does not link. A change to one
// belongs in the other, and the tests of both packages ask the same of them.

// Knock to Keep: two knocks on the desk, or two taps on the back of the phone, keep the
// moment. A gesture is
//
//   quiet → one short, sharp knock → quiet → another like it → quiet
//
// The quiet on both sides is what tells it from typing, talking and handling, which do not
// stop after two. It costs a short wait after the second knock, and that is the price of not
// keeping a moment every time somebody types a word.
//
// What is remembered is two knocks and a few numbers, however long it listens.

/// Two knocks were heard. It says when, and nothing about what was being said.
struct MacKnockKeepTrigger: Equatable, Sendable {
    /// When the first knock began: the moment to keep.
    let firstKnockAt: TimeInterval
    let secondKnockAt: TimeInterval
    /// When the quiet after the second knock had lasted long enough to be sure.
    let confirmedAt: TimeInterval
}

struct MacKnockDetector: Equatable, Sendable {
    /// What counts as a knock. Strengths are in the unit of the samples. With a value that is
    /// not a number in here, or no strength needed at all, nothing is ever a knock.
    struct Tuning: Equatable, Sendable {
        /// A knock reaches at least this.
        var knockStrength: Double
        /// Weaker than this is quiet.
        var quietStrength: Double
        /// A sample is taken to be no stronger than this.
        var strongest: Double
        /// From quiet to a full knock in at most this. Slower is a push or a pickup.
        var riseSeconds: Double
        /// From its beginning to the last of its ringing. Longer is a voice or a shake.
        var knockSeconds: Double
        /// Quiet for this long, a knock is over. Until then it is the same one ringing.
        var releaseSeconds: Double
        /// From the beginning of one knock to the beginning of the next.
        var minimumGapSeconds: Double
        var maximumGapSeconds: Double
        /// How long it is quiet before the first knock, and after the second.
        var settleSeconds: Double
        /// The weaker knock is at least this much of the stronger one.
        var evenness: Double
        /// After a trigger, nothing is read for this long.
        var cooldownSeconds: Double
        /// Samples missing for longer than this could have hidden anything: start again.
        var longestSampleGap: Double

        fileprivate var isUsable: Bool {
            let isFinite = knockStrength.isFinite && quietStrength.isFinite && strongest.isFinite
                && riseSeconds.isFinite && knockSeconds.isFinite && releaseSeconds.isFinite
                && minimumGapSeconds.isFinite && maximumGapSeconds.isFinite && settleSeconds.isFinite
                && evenness.isFinite && cooldownSeconds.isFinite && longestSampleGap.isFinite
            return isFinite && quietStrength > 0 && knockStrength >= quietStrength
        }

        /// Taps on the phone itself: acceleration in g with gravity taken out, 50 to 200
        /// samples a second (`MacKnockDetector.magnitude`).
        static let deviceTap = Tuning(
            knockStrength: 0.45, quietStrength: 0.15, strongest: 16,
            riseSeconds: 0.025, knockSeconds: 0.08, releaseSeconds: 0.03,
            minimumGapSeconds: 0.13, maximumGapSeconds: 0.5, settleSeconds: 0.3,
            evenness: 0.35, cooldownSeconds: 1, longestSampleGap: 0.1
        )

        /// Knocks on a desk, heard by the microphone: the loudest sample of every few
        /// milliseconds, 0 to 1.
        static let deskKnock = Tuning(
            knockStrength: 0.12, quietStrength: 0.03, strongest: 1,
            riseSeconds: 0.015, knockSeconds: 0.09, releaseSeconds: 0.03,
            minimumGapSeconds: 0.13, maximumGapSeconds: 0.5, settleSeconds: 0.35,
            evenness: 0.3, cooldownSeconds: 1, longestSampleGap: 0.05
        )
    }

    private struct Knock: Equatable, Sendable {
        var began: Double
        var lastLoud: Double
        var peak: Double
        var isSharp: Bool
    }

    /// How far above the background of the room a sound is before it is not quiet, and before
    /// it is a knock.
    private static let quietOverBackground = 3.0
    private static let knockOverBackground = 8.0
    private static let backgroundRiseSeconds = 2.0
    private static let backgroundFallSeconds = 0.3
    /// Samples out of order by less than this are late. By more, the clock started over.
    private static let clockRestartSeconds = 1.0
    private static let latestTimestamp = 1e12
    private static let frameSeconds = 0.005

    let tuning: Tuning
    private let isUsable: Bool

    private var lastTimestamp: Double?
    private var background = 0.0
    private var quietSince: Double?
    /// The knock being heard now. It is not known to be one until it is over.
    private var current: Knock?
    private var first: Knock?
    private var second: Knock?
    private var cooldownUntil: Double?

    init(tuning: Tuning) {
        self.tuning = tuning
        isUsable = tuning.isUsable
    }

    /// Forgets everything heard so far.
    mutating func reset() {
        self = MacKnockDetector(tuning: tuning)
    }

    /// How hard the phone was moved, whichever way it lies, from acceleration with gravity
    /// taken out.
    static func magnitude(x: Double, y: Double, z: Double) -> Double {
        (x * x + y * y + z * z).squareRoot()
    }

    /// One sample, in the order they were taken. The trigger comes with the sample that
    /// completes the quiet after the second knock.
    ///
    /// - Parameter locks: how the locks stand right now, `nil` when that is not known. With
    ///   either on, or not known, the sample is thrown away and so is all that came before.
    mutating func ingest(
        strength: Double,
        at timestamp: TimeInterval,
        locks: MacSeamlessPrivacyState?
    ) -> MacKnockKeepTrigger? {
        guard mayListen(locks) else { return nil }
        guard strength.isFinite, timestamp.isFinite, abs(timestamp) <= Self.latestTimestamp else {
            abandon()
            return nil
        }
        guard let last = lastTimestamp else {
            lastTimestamp = timestamp
            return nil
        }
        let elapsed = timestamp - last
        if elapsed <= 0 {
            if elapsed < -Self.clockRestartSeconds {
                reset()
                lastTimestamp = timestamp
            }
            return nil
        }
        lastTimestamp = timestamp
        if elapsed > tuning.longestSampleGap { abandon() }

        let strength = min(abs(strength), tuning.strongest)
        let quiet = max(tuning.quietStrength, background * Self.quietOverBackground)
        let knock = max(tuning.knockStrength, background * Self.knockOverBackground)
        follow(strength, elapsed: elapsed)

        if let until = cooldownUntil {
            guard timestamp >= until else { return nil }
            cooldownUntil = nil
        }
        if strength >= quiet {
            hear(strength, at: timestamp, isKnock: strength >= knock)
            return nil
        }
        return settle(at: timestamp)
    }

    /// A buffer from the microphone, read a few milliseconds at a time. Nothing is copied.
    ///
    /// - Parameter startingAt: when the first sample was taken, on the same clock as every
    ///   other buffer.
    mutating func ingest(
        samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        startingAt start: TimeInterval,
        locks: MacSeamlessPrivacyState?,
        onTrigger: (MacKnockKeepTrigger) -> Void
    ) {
        // Before anything else: a buffer with nothing in it still says how the locks stand.
        guard mayListen(locks) else { return }
        guard sampleRate.isFinite, (1_000...1_000_000).contains(sampleRate) else {
            abandon()
            return
        }
        let frame = max(1, Int(sampleRate * Self.frameSeconds))
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + frame)
            var peak: Float = 0
            for sample in samples[index..<end] {
                guard sample.isFinite else {
                    peak = .nan
                    break
                }
                peak = max(peak, abs(sample))
            }
            let trigger = ingest(strength: Double(peak), at: start + Double(index) / sampleRate, locks: locks)
            if let trigger { onTrigger(trigger) }
            index = end
        }
    }

    /// Forgets everything when a lock is on, or when that is not known.
    private mutating func mayListen(_ locks: MacSeamlessPrivacyState?) -> Bool {
        if isUsable, let locks, !locks.isLocked { return true }
        reset()
        return false
    }

    /// Learns how loud it is anyway. Slowly up, so that a knock hardly moves it, and quickly
    /// down again.
    private mutating func follow(_ strength: Double, elapsed: Double) {
        let time = strength > background ? Self.backgroundRiseSeconds : Self.backgroundFallSeconds
        background += (strength - background) * (1 - exp(-elapsed / time))
    }

    private mutating func hear(_ strength: Double, at timestamp: Double, isKnock: Bool) {
        if var knock = current {
            knock.lastLoud = timestamp
            knock.peak = max(knock.peak, strength)
            if isKnock, !knock.isSharp {
                guard timestamp - knock.began <= tuning.riseSeconds else { return abandon() }
                knock.isSharp = true
            }
            guard timestamp - knock.began <= tuning.knockSeconds else { return abandon() }
            current = knock
            return
        }
        // A third knock is no double knock: somebody is typing, or hammering.
        guard second == nil else { return abandon() }
        if let first {
            let gap = timestamp - first.began
            guard gap >= tuning.minimumGapSeconds, gap <= tuning.maximumGapSeconds else { return abandon() }
        } else {
            guard let quietSince, timestamp - quietSince >= tuning.settleSeconds else { return abandon() }
        }
        quietSince = nil
        current = Knock(began: timestamp, lastLoud: timestamp, peak: strength, isSharp: isKnock)
    }

    private mutating func settle(at timestamp: Double) -> MacKnockKeepTrigger? {
        if let knock = current {
            guard timestamp - knock.lastLoud >= tuning.releaseSeconds else { return nil }
            current = nil
            if !knock.isSharp {
                abandon()
            } else if let first {
                let isEven = min(first.peak, knock.peak) >= max(first.peak, knock.peak) * tuning.evenness
                if isEven { second = knock } else { abandon() }
            } else {
                first = knock
            }
        }
        if quietSince == nil { quietSince = timestamp }
        guard let first else { return nil }
        guard let second else {
            // One knock and no other: a bump. The quiet since still counts for the next.
            if timestamp - first.began > tuning.maximumGapSeconds { self.first = nil }
            return nil
        }
        guard timestamp - second.lastLoud >= tuning.settleSeconds else { return nil }
        abandon()
        cooldownUntil = timestamp + tuning.cooldownSeconds
        return MacKnockKeepTrigger(
            firstKnockAt: first.began, secondKnockAt: second.began, confirmedAt: timestamp
        )
    }

    /// Whatever was being heard was no double knock. It has to be quiet again first.
    private mutating func abandon() {
        current = nil
        first = nil
        second = nil
        quietSince = nil
    }
}
