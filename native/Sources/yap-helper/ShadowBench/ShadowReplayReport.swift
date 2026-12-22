import Foundation

// What a shadow replay may say about itself. Nothing here can hold text from a recording: every
// field is a number, a flag or one of a fixed set of words. That, and not a filter at the end, is
// what keeps transcripts, titles, names and paths out of a report.

/// `case-001`: where a case came in this run and nothing else. Not a hash of the text either,
/// because a short dictation can be guessed and its hash checked.
struct ShadowReplayCaseID: Encodable, Equatable, Hashable, Sendable {
    let ordinal: Int

    var label: String {
        let digits = String(max(0, ordinal))
        return "case-" + String(repeating: "0", count: max(0, 3 - digits.count)) + digits
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(label)
    }
}

enum ShadowReplayFlag: String, Encodable, CaseIterable, Sendable {
    case latencyP50 = "latency_p50_regression"
    case latencyP95 = "latency_p95_regression"
    case wordErrorRate = "word_error_rate_regression"
    case characterErrorRate = "character_error_rate_regression"
    case overEdit = "over_edit_regression"
    case polarityFlip = "polarity_flip"
    case secretLeak = "secret_leak"
    case secretRedaction = "secret_redaction_regression"
    case candidateFailure = "candidate_failure"
    /// Too costly to compare exactly, or an output too long to look at. Never counted as good.
    case unscored = "unscored"
}

enum ShadowReplayVerdict: String, Encodable, Sendable {
    case pass
    case fail
    /// Nothing was found wrong, but too little could be measured to call it a pass.
    case inconclusive
}

struct ShadowReplaySideReport: Encodable, Equatable, Sendable {
    var latency = ShadowReplayLatency()
    /// Against the references. Absent when no case has one.
    var wordErrorRate: Double?
    var characterErrorRate: Double?
    /// Words changed between what went in and what came out.
    var wordDiffRate: Double?
    var overEditRate: Double?
    var overEditedCases = 0
    var polarityFlips = 0
    /// Cases where a string the fixture says must not come out came out.
    var secretLeaks = 0
    /// Cases whose output holds something shaped like a key or password.
    var secretShapedOutputs = 0
    var overlapsSuppressed = 0
    /// Cases that gave another text when run again.
    var unstableCases = 0
    var failures = 0
    var peakMemoryMB: Double?
}

struct ShadowReplayComparison: Encodable, Equatable, Sendable {
    /// Cases where the two sides wrote something different, to the character.
    var changedCases = 0
    /// Words that differ between the two sides, as a share of the baseline's.
    var wordDiffRate: Double?
    /// Candidate minus baseline: above zero is worse.
    var p50DeltaMs: Double?
    var p95DeltaMs: Double?
    var p99DeltaMs: Double?
    var wordErrorRateDelta: Double?
    var characterErrorRateDelta: Double?
    var overEditRateDelta: Double?
}

struct ShadowReplayInputCounts: Encodable, Equatable, Sendable {
    var filesRead = 0
    var filesIgnored = 0
    /// Lines of a history that could not be read.
    var linesSkipped = 0
    /// Sessions in the Ambient Vault, which are never opened.
    var sealedSessionsSkipped = 0
    var casesOmitted = 0
    var audioMissing = 0
}

struct ShadowReplayFlaggedCase: Encodable, Equatable, Sendable {
    var id: ShadowReplayCaseID
    var flags: [ShadowReplayFlag]
}

struct ShadowReplayReport: Encodable, Equatable, Sendable {
    var schemaVersion = 1
    var verdict = ShadowReplayVerdict.inconclusive
    var regressions: [ShadowReplayFlag] = []
    var cases = 0
    /// Cases both sides finished and that could be compared exactly.
    var scoredCases = 0
    var unscoredCases = 0
    var referencedCases = 0
    var runsPerCase = 1
    var baseline = ShadowReplaySideReport()
    var candidate = ShadowReplaySideReport()
    var comparison = ShadowReplayComparison()
    var input = ShadowReplayInputCounts()
    var flaggedCases: [ShadowReplayFlaggedCase] = []
    var flaggedCasesOmitted = 0

    static let maxFlaggedCases = 200

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func markdown() -> String {
        func number(_ value: Double?, _ places: Int = 2) -> String {
            guard let value, value.isFinite else { return "n/a" }
            return String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        func percent(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "n/a" }
            return number(value * 100) + "%"
        }
        // Built line by line: as one literal it is more than the compiler can type-check in time.
        var lines: [String] = ["# Shadow replay", "", "Verdict: **\(verdict.rawValue)**", ""]
        lines.append(
            "- Cases: \(cases) (\(scoredCases) scored, \(unscoredCases) unscored, \(referencedCases) with a reference)")
        lines.append("- Runs per case: \(runsPerCase)")
        lines.append("- Files: \(input.filesRead) read, \(input.filesIgnored) ignored")
        lines.append("- Left out: \(input.casesOmitted) cases, \(input.linesSkipped) lines")
        lines.append("- Sealed sessions skipped: \(input.sealedSessionsSkipped)")
        lines.append("- Missing audio: \(input.audioMissing)")
        let names: String = regressions.map(\.rawValue).joined(separator: ", ")
        lines.append("- Regressions: \(names.isEmpty ? "none" : names)")

        lines += ["", "| Metric | Baseline | Candidate |", "| --- | ---: | ---: |"]
        func row(_ name: String, _ value: (ShadowReplaySideReport) -> String) {
            lines.append("| \(name) | \(value(baseline)) | \(value(candidate)) |")
        }
        row("Latency p50 (ms)") { number($0.latency.p50Ms) }
        row("Latency p90 (ms)") { number($0.latency.p90Ms) }
        row("Latency p95 (ms)") { number($0.latency.p95Ms) }
        row("Latency p99 (ms)") { number($0.latency.p99Ms) }
        row("Latency max (ms)") { number($0.latency.maxMs) }
        row("Latency samples") { String($0.latency.samples) }
        row("Word error rate") { percent($0.wordErrorRate) }
        row("Character error rate") { percent($0.characterErrorRate) }
        row("Word diff rate") { percent($0.wordDiffRate) }
        row("Over-edit rate") { percent($0.overEditRate) }
        row("Polarity flips") { String($0.polarityFlips) }
        row("Secret leaks") { String($0.secretLeaks) }
        row("Secret-shaped outputs") { String($0.secretShapedOutputs) }
        row("Overlaps suppressed") { String($0.overlapsSuppressed) }
        row("Unstable cases") { String($0.unstableCases) }
        row("Failures") { String($0.failures) }
        row("Peak memory estimate (MB)") { number($0.peakMemoryMB, 1) }

        lines += ["", "Candidate against baseline:", ""]
        lines.append("- Cases changed: \(comparison.changedCases)")
        lines.append("- Words that differ: \(percent(comparison.wordDiffRate))")
        lines.append("- Latency p50: \(number(comparison.p50DeltaMs)) ms")
        lines.append("- Latency p95: \(number(comparison.p95DeltaMs)) ms")
        lines.append("- Latency p99: \(number(comparison.p99DeltaMs)) ms")
        if !flaggedCases.isEmpty {
            lines += ["", "| Case | Flags |", "| --- | --- |"]
            for flagged in flaggedCases {
                let flags: String = flagged.flags.map(\.rawValue).joined(separator: ", ")
                lines.append("| \(flagged.id.label) | \(flags) |")
            }
            if flaggedCasesOmitted > 0 { lines += ["", "\(flaggedCasesOmitted) more flagged cases are not listed."] }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
