import Foundation

// Replays recordings through two versions of a step, side by side, and says in numbers which one
// did better. Everything stays in this process: nothing is logged, sent or kept but the report,
// and the report has no field that could hold what was said.

// MARK: - Privacy

/// The three locks, as far as this process can tell. Each has to be known to be off: whoever
/// starts a replay has to say how they stand, and `unknown` counts as locked.
struct ShadowReplayPrivacyState: Equatable, Sendable {
    enum Lock: Equatable, Sendable { case off, on, unknown }

    var privacyMute: Lock
    var vault: Lock
    /// Privacy Lock, which says nothing about the other two, nor they about it.
    var privacyLock: Lock = .unknown

    static let unlocked = ShadowReplayPrivacyState(privacyMute: .off, vault: .off, privacyLock: .off)
    static let unknown = ShadowReplayPrivacyState(privacyMute: .unknown, vault: .unknown)

    var blockReason: ShadowReplayBlockReason? {
        if privacyMute == .on { return .privacyMuted }
        if privacyLock == .on { return .privacyLocked }
        if vault == .on { return .vaultLocked }
        return self == .unlocked ? nil : .privacyUnknown
    }
}

enum ShadowReplayBlockReason: String, Encodable, Equatable, Sendable {
    case privacyMuted = "privacy_muted"
    case privacyLocked = "privacy_locked"
    case vaultLocked = "vault_locked"
    case privacyUnknown = "privacy_state_unknown"
}

struct ShadowReplayBlocked: Error, Equatable {
    var reason: ShadowReplayBlockReason
}

// MARK: - What is compared

struct ShadowReplayOutput: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var text: String
    /// Turns dropped because another device had already heard them.
    var overlapsSuppressed = 0

    var description: String { "ShadowReplayOutput(\(text.utf8.count) bytes)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// One side of a comparison. It has no name, because a name would have to go in the report.
///
/// It is trusted code: it is handed the text, and what it does with it is its own affair. The ones
/// in `ShadowReplayAdapters` neither log it nor send it off this Mac.
struct ShadowReplayTransform: Sendable {
    let apply: @Sendable (ShadowReplayInput) async throws -> ShadowReplayOutput

    init(apply: @escaping @Sendable (ShadowReplayInput) async throws -> ShadowReplayOutput) {
        self.apply = apply
    }

    static func text(_ transform: @escaping @Sendable (String) -> String) -> ShadowReplayTransform {
        ShadowReplayTransform { ShadowReplayOutput(text: transform($0.text)) }
    }

    static func asyncText(_ transform: @escaping @Sendable (String) async throws -> String) -> ShadowReplayTransform {
        ShadowReplayTransform { ShadowReplayOutput(text: try await transform($0.text)) }
    }
}

// MARK: - Options

/// How much worse the candidate may be. A threshold that is not a number fails the gate.
struct ShadowReplayThresholds: Sendable {
    /// Slower has to be both this many times the baseline and this many milliseconds.
    var maxLatencyRatio = 1.25
    var latencyNoiseMs = 2.0
    var maxWordErrorRateIncrease = 0.005
    var maxCharacterErrorRateIncrease = 0.005
    var maxOverEditRateIncrease = 0.01
    /// Share of a case's words a step may change, beyond what its reference changes, before it
    /// counts as over-edited.
    var overEditedShare = 0.35
}

struct ShadowReplayOptions: Sendable {
    var limits = ShadowReplayLimits()
    var thresholds = ShadowReplayThresholds()
    var includesAudio = false
    /// How often each case is timed on each side: 1 to 100.
    var runsPerCase = 3
    /// Replays the first case once untimed, so that loading a model is not taken for latency.
    var warmsUp = true
    var maxOutputBytes = 256 * 1024
    var budget = ShadowReplayCellBudget()
}

enum ShadowReplayOutcome: Equatable, Sendable {
    case completed(ShadowReplayReport)
    /// Nothing was replayed, or what was replayed has been thrown away.
    case blocked(ShadowReplayBlockReason)
    case failed(ShadowReplayError)
    case cancelled
}

// MARK: - The bench

struct ShadowReplayBench: Sendable {
    var options = ShadowReplayOptions()
    /// Asked before anything is read, before every file and case, and before a report is given out.
    var privacy: @Sendable () async -> ShadowReplayPrivacyState
    /// Nanoseconds that only go up. Tests bring their own.
    var clock: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var footprint: @Sendable () -> UInt64? = { ShadowReplayMemory.footprintBytes() }

    init(
        options: ShadowReplayOptions = ShadowReplayOptions(),
        privacy: @escaping @Sendable () async -> ShadowReplayPrivacyState
    ) {
        self.options = options
        self.privacy = privacy
    }

    func run(
        folder: URL, baseline: ShadowReplayTransform, candidate: ShadowReplayTransform
    ) async -> ShadowReplayOutcome {
        await outcome {
            let path = try ShadowReplayPath(folder)
            return try await replay(try await load(path), baseline, candidate)
        }
    }

    func run(
        folder path: ShadowReplayPath, baseline: ShadowReplayTransform, candidate: ShadowReplayTransform
    ) async -> ShadowReplayOutcome {
        await outcome { try await replay(try await load(path), baseline, candidate) }
    }

    func run(
        cases: [ShadowReplayCase], baseline: ShadowReplayTransform, candidate: ShadowReplayTransform
    ) async -> ShadowReplayOutcome {
        await outcome {
            guard cases.count <= options.limits.maxCases else { throw ShadowReplayError.tooManyFixtures }
            return try await replay(ShadowReplayCorpus(cases: cases), baseline, candidate)
        }
    }

    /// Every way a run can end. An error from anywhere else is not passed on: it could quote what
    /// it failed on.
    private func outcome(_ work: () async throws -> ShadowReplayReport) async -> ShadowReplayOutcome {
        do {
            try await permit()
            let report = try await work()
            try await permit()
            return .completed(report)
        } catch let blocked as ShadowReplayBlocked {
            return .blocked(blocked.reason)
        } catch let error as ShadowReplayError {
            return .failed(error)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(.unreadable)
        }
    }

    private func permit() async throws {
        if let reason = await privacy().blockReason { throw ShadowReplayBlocked(reason: reason) }
    }

    private func load(_ path: ShadowReplayPath) async throws -> ShadowReplayCorpus {
        try await ShadowReplayFixtureLoader(
            limits: options.limits, includesAudio: options.includesAudio, permit: permit
        ).load(from: path)
    }

    // MARK: Replaying

    /// What one side did with one case.
    private struct Take {
        var output: ShadowReplayOutput?
        var milliseconds: [Double] = []
        var failed = false
        var tooLong = false
        var unstable = false
        var leaked = false
        var shapes = Set<String>()
    }

    /// One side's sums over the cases so far.
    private struct Tally {
        var report = ShadowReplaySideReport()
        var milliseconds: [Double] = []
        var wordEdits = 0, characterEdits = 0, wordDiffs = 0
        var peakBytes: UInt64 = 0

        mutating func add(_ take: Take) {
            milliseconds += take.milliseconds
            if take.failed { report.failures += 1 }
            if take.unstable { report.unstableCases += 1 }
            if take.leaked { report.secretLeaks += 1 }
            if !take.shapes.isEmpty { report.secretShapedOutputs += 1 }
            report.overlapsSuppressed += take.output?.overlapsSuppressed ?? 0
        }
    }

    private func replay(
        _ corpus: ShadowReplayCorpus, _ baseline: ShadowReplayTransform, _ candidate: ShadowReplayTransform
    ) async throws -> ShadowReplayReport {
        let runs = min(max(options.runsPerCase, 1), 100)
        var budget = options.budget
        var sides = [Tally(), Tally()]
        var report = ShadowReplayReport()
        report.cases = corpus.cases.count
        report.runsPerCase = runs
        report.input = corpus.counts
        var referenceWords = 0, referenceCharacters = 0, inputWords = 0, baselineWords = 0, betweenSides = 0

        if options.warmsUp, let first = corpus.cases.first {
            for side in [baseline, candidate] {
                try await permit()
                _ = try? await side.apply(first.input)
            }
        }

        for (index, item) in corpus.cases.enumerated() {
            var takes = [Take(), Take()]
            for run in 0..<runs {
                // Whoever goes second finds warm caches, so they take turns.
                let order = (index + run).isMultiple(of: 2) ? [0, 1] : [1, 0]
                for side in order {
                    try Task.checkCancellation()
                    try await permit()
                    try await perform(side == 0 ? baseline : candidate, item, into: &takes[side])
                    sides[side].peakBytes = max(sides[side].peakBytes, footprint() ?? 0)
                }
            }
            sides[0].add(takes[0])
            sides[1].add(takes[1])

            var flags = Set<ShadowReplayFlag>()
            if takes[1].failed { flags.insert(.candidateFailure) }
            if takes[1].leaked {
                flags.insert(.secretLeak)
                if !takes[0].leaked { flags.insert(.secretRedaction) }
            }
            // A password in the recording comes out of both sides. One only the candidate lets out,
            // or puts together, is its own doing.
            if !takes[0].failed, !takes[1].shapes.isSubset(of: takes[0].shapes) { flags.insert(.secretRedaction) }

            if let first = takes[0].output, let second = takes[1].output,
               !takes.contains(where: { $0.failed || $0.tooLong }),
               let score = score(item, [first.text, second.text], &budget)
            {
                report.scoredCases += 1
                if item.reference != nil { report.referencedCases += 1 }
                if first.text != second.text { report.comparison.changedCases += 1 }
                referenceWords += score.referenceWords
                referenceCharacters += score.referenceCharacters
                inputWords += score.inputWords
                baselineWords += score.baselineWords
                betweenSides += score.betweenSides
                for side in 0...1 {
                    sides[side].wordEdits += score.wordEdits[side]
                    sides[side].characterEdits += score.characterEdits[side]
                    sides[side].wordDiffs += score.wordDiffs[side]
                    if score.overEdited[side] { sides[side].report.overEditedCases += 1 }
                    if score.flipped[side] { sides[side].report.polarityFlips += 1 }
                }
                if score.flipped[1], !score.flipped[0] { flags.insert(.polarityFlip) }
                if score.overEdited[1], !score.overEdited[0] { flags.insert(.overEdit) }
            } else {
                report.unscoredCases += 1
                flags.insert(.unscored)
            }
            if !flags.isEmpty {
                if report.flaggedCases.count < ShadowReplayReport.maxFlaggedCases {
                    report.flaggedCases.append(ShadowReplayFlaggedCase(
                        id: ShadowReplayCaseID(ordinal: index + 1), flags: Self.ordered(flags)))
                } else {
                    report.flaggedCasesOmitted += 1
                }
                // These fail the gate however rare they are. The rest are judged as rates.
                let fatal: Set<ShadowReplayFlag> = [.polarityFlip, .secretLeak, .secretRedaction, .candidateFailure]
                report.regressions = Self.ordered(flags.intersection(fatal).union(report.regressions))
            }
        }

        for side in 0...1 {
            sides[side].report.latency = ShadowReplayLatency(milliseconds: sides[side].milliseconds)
            if sides[side].peakBytes > 0 {
                sides[side].report.peakMemoryMB = ShadowReplayMath.finite(
                    Double(sides[side].peakBytes) / 1_048_576, places: 1)
            }
            guard report.scoredCases > 0 else { continue }
            if report.referencedCases > 0 {
                sides[side].report.wordErrorRate = ShadowReplayMath.rate(sides[side].wordEdits, of: referenceWords)
                sides[side].report.characterErrorRate = ShadowReplayMath.rate(
                    sides[side].characterEdits, of: referenceCharacters)
            }
            sides[side].report.wordDiffRate = ShadowReplayMath.rate(sides[side].wordDiffs, of: inputWords)
            sides[side].report.overEditRate = ShadowReplayMath.rate(
                sides[side].report.overEditedCases, of: report.scoredCases)
        }
        report.baseline = sides[0].report
        report.candidate = sides[1].report
        if report.scoredCases > 0 {
            report.comparison.wordDiffRate = ShadowReplayMath.rate(betweenSides, of: baselineWords)
        }
        Self.judge(&report, options.thresholds)
        return report
    }

    /// Runs one side once. An error from it is counted and dropped, message and all.
    private func perform(_ transform: ShadowReplayTransform, _ item: ShadowReplayCase, into take: inout Take) async throws {
        let output: ShadowReplayOutput
        let started = clock()
        do {
            output = try await transform.apply(item.input)
        } catch {
            try Task.checkCancellation()
            take.failed = true
            return
        }
        let ended = clock()
        take.milliseconds.append(ended >= started ? Double(ended - started) / 1_000_000 : .nan)

        if let first = take.output {
            guard first.text != output.text else { return }
            take.unstable = true
        } else {
            take.output = output
        }
        guard output.text.utf8.count <= options.maxOutputBytes else {
            take.tooLong = true
            return
        }
        // Every different output is looked at: a leak one time in three is a leak.
        if ShadowReplaySecrets.leaks(item.secrets, in: output.text) { take.leaked = true }
        take.shapes.formUnion(ShadowReplaySecrets.shapes(in: output.text))
    }

    private static func ordered(_ flags: Set<ShadowReplayFlag>) -> [ShadowReplayFlag] {
        ShadowReplayFlag.allCases.filter(flags.contains)
    }

    // MARK: Scoring

    private struct Score {
        var referenceWords = 0, referenceCharacters = 0, inputWords = 0, baselineWords = 0, betweenSides = 0
        var wordEdits = [0, 0], characterEdits = [0, 0], wordDiffs = [0, 0]
        var overEdited = [false, false], flipped = [false, false]
    }

    /// Nil when any part of the comparison would cost too much: half a score would put the two
    /// sides on different cases.
    private func score(
        _ item: ShadowReplayCase, _ outputs: [String], _ budget: inout ShadowReplayCellBudget
    ) -> Score? {
        var score = Score()
        let input = ShadowReplayText.words(item.input.text)
        let words = outputs.map(ShadowReplayText.words)
        score.inputWords = input.count
        score.baselineWords = words[0].count
        guard let between = ShadowReplayDistance.edits(words[0], words[1], budget: &budget) else { return nil }
        score.betweenSides = between

        var expectedShare = 0.0
        if let reference = item.reference {
            let right = ShadowReplayText.words(reference), rightCharacters = ShadowReplayText.characters(reference)
            score.referenceWords = right.count
            score.referenceCharacters = rightCharacters.count
            guard let expected = ShadowReplayDistance.edits(input, right, budget: &budget) else { return nil }
            expectedShare = ShadowReplayMath.rate(expected, of: max(input.count, right.count))
            for side in 0...1 {
                let characters = ShadowReplayText.characters(outputs[side])
                guard let wordEdits = ShadowReplayDistance.edits(right, words[side], budget: &budget),
                      let characterEdits = ShadowReplayDistance.edits(rightCharacters, characters, budget: &budget)
                else { return nil }
                score.wordEdits[side] = wordEdits
                score.characterEdits[side] = characterEdits
            }
        }

        let said = ShadowReplayPolarity(item.input.text)
        let polarity = outputs.map(ShadowReplayPolarity.init)
        let right = item.reference.map(ShadowReplayPolarity.init)
        for side in 0...1 {
            guard let diff = ShadowReplayDistance.edits(input, words[side], budget: &budget) else { return nil }
            score.wordDiffs[side] = diff
            let share = ShadowReplayMath.rate(diff, of: max(input.count, words[side].count))
            score.overEdited[side] = !(share <= options.thresholds.overEditedShare + expectedShare)
            score.flipped[side] = ShadowReplayPolarity.isFlipped(
                polarity[side], against: right.map { [$0] } ?? [said, polarity[1 - side]])
        }
        return score
    }

    // MARK: The gate

    /// Compares the two sides and settles the verdict. Written as "not within the limit", so that
    /// a NaN on either side of a comparison is a regression and never a pass.
    static func judge(_ report: inout ShadowReplayReport, _ thresholds: ShadowReplayThresholds) {
        var regressions = Set(report.regressions)
        let before = report.baseline, after = report.candidate

        func slower(_ old: Double?, _ new: Double?) -> Bool {
            guard let old, let new else { return false }
            if thresholds.latencyNoiseMs.isNaN || thresholds.maxLatencyRatio.isNaN { return true }
            return !(new - old <= thresholds.latencyNoiseMs) && !(new <= old * thresholds.maxLatencyRatio)
        }
        if slower(before.latency.p50Ms, after.latency.p50Ms) { regressions.insert(.latencyP50) }
        if slower(before.latency.p95Ms, after.latency.p95Ms) { regressions.insert(.latencyP95) }

        func worse(_ old: Double?, _ new: Double?, _ limit: Double) -> Bool {
            guard let old, let new else { return false }
            return !(new - old <= limit)
        }
        if worse(before.wordErrorRate, after.wordErrorRate, thresholds.maxWordErrorRateIncrease) {
            regressions.insert(.wordErrorRate)
        }
        if worse(before.characterErrorRate, after.characterErrorRate, thresholds.maxCharacterErrorRateIncrease) {
            regressions.insert(.characterErrorRate)
        }
        if worse(before.overEditRate, after.overEditRate, thresholds.maxOverEditRateIncrease) {
            regressions.insert(.overEdit)
        }
        report.regressions = ordered(regressions)

        func delta(_ old: Double?, _ new: Double?) -> Double? {
            guard let old, let new else { return nil }
            return ShadowReplayMath.finite(new - old)
        }
        report.comparison.p50DeltaMs = delta(before.latency.p50Ms, after.latency.p50Ms)
        report.comparison.p95DeltaMs = delta(before.latency.p95Ms, after.latency.p95Ms)
        report.comparison.p99DeltaMs = delta(before.latency.p99Ms, after.latency.p99Ms)
        report.comparison.wordErrorRateDelta = delta(before.wordErrorRate, after.wordErrorRate)
        report.comparison.characterErrorRateDelta = delta(before.characterErrorRate, after.characterErrorRate)
        report.comparison.overEditRateDelta = delta(before.overEditRate, after.overEditRate)
        report.comparison.wordDiffRate = ShadowReplayMath.finite(report.comparison.wordDiffRate)
        // Judged on the full numbers above and rounded only now.
        for side in [\ShadowReplayReport.baseline, \.candidate] {
            for rate in [
                \ShadowReplaySideReport.wordErrorRate, \.characterErrorRate, \.wordDiffRate, \.overEditRate,
            ] {
                report[keyPath: side][keyPath: rate] = ShadowReplayMath.finite(report[keyPath: side][keyPath: rate])
            }
        }

        let isMeasured = report.scoredCases > 0 && report.unscoredCases == 0
            && before.latency.samples > 0 && after.latency.samples > 0
        report.verdict = regressions.isEmpty ? (isMeasured ? .pass : .inconclusive) : .fail
    }
}
