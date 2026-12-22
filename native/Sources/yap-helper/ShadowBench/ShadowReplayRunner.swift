import Darwin
import Foundation

// MARK: - Yap's own steps

/// The steps Yap runs on a dictation, ready to be compared.
enum ShadowReplayAdapters {
    /// Changes nothing.
    static let raw = ShadowReplayTransform.text { $0 }

    /// The text rules alone.
    static func formatter(_ options: Formatter.Options = .all) -> ShadowReplayTransform {
        .text { Formatter.format($0, options: options) }
    }

    /// Everything a dictation goes through short of the language model, without the user's own
    /// vocabulary and learned corrections. `neural` adds the taggers, where they are installed.
    static func dictation(neural: Bool = true, itn: Bool = false) -> ShadowReplayTransform {
        .text { Dictation.text(from: $0, format: true, useFDT: neural, screen: nil, itn: itn) }
    }

    /// The text rules, then the local language model behind `DictationRewriter`'s guardrails.
    /// Fails unless the engine is already running: polish would otherwise hand the text back
    /// untouched, and that would be measured as a very fast and very careful model.
    static func polish(_ options: Formatter.Options = .all) -> ShadowReplayTransform {
        .asyncText { text in
            guard await SpeechRewriter.shared.isRunning else { throw ShadowReplayError.engineUnavailable }
            // By default a rejected edit is logged with the words it tripped on.
            return await DictationRewriter.polish(Formatter.format(text, options: options), logsRejectedWords: false)
        }
    }

    /// The model's side of polish without the model: `response` stands in for it, and the
    /// guardrails decide what is kept.
    static func guardedRewrite(_ response: @escaping @Sendable (String) async throws -> String) -> ShadowReplayTransform {
        .asyncText { DictationRewriter.guarded(response: try await response($0), for: $0).text }
    }

    /// Folds turns that two devices heard at once, by the rule that stitches a session handed
    /// from one device to another.
    static let overlapSuppression = ShadowReplayTransform { input in
        guard !input.turns.isEmpty else { return ShadowReplayOutput(text: input.text) }
        var kept: [ShadowReplayTurn] = []
        var suppressed = 0
        // A time that is no time would trap in the arithmetic of the merge.
        guard input.turns.allSatisfy({
            MacSeamlessWire.isValidOffset($0.start) && MacSeamlessWire.isValidOffset($0.end) && $0.end >= $0.start
        }) else { throw ShadowReplayError.malformedFixture }
        for turn in input.turns.sorted(by: { $0.start < $1.start }) {
            // Only what was just said can still be going on, so a long session stays cheap.
            let recent = kept.indices.suffix(8).reversed()
            let match = recent.lazy.compactMap { index -> (index: Int, text: String)? in
                guard kept[index].source != turn.source,
                      let text = MacTurnOverlap.merge(
                          origin: MacMigratedTurn(id: "a", start: kept[index].start, end: kept[index].end, text: kept[index].text),
                          originSpan: kept[index].start...kept[index].end,
                          other: MacMigratedTurn(id: "b", start: turn.start, end: turn.end, text: turn.text),
                          otherSpan: turn.start...turn.end)
                else { return nil }
                return (index, text)
            }.first
            if let match {
                kept[match.index].text = match.text
                kept[match.index].end = max(kept[match.index].end, turn.end)
                suppressed += 1
            } else {
                kept.append(turn)
            }
        }
        return ShadowReplayOutput(text: kept.map(\.text).joined(separator: "\n"), overlapsSuppressed: suppressed)
    }

    /// A recognizer, with whatever it does to the sound first, on the case's audio. The caller
    /// brings one that is loaded, because loading one here could start a download. A case without
    /// audio fails.
    static func recognizer(_ transcribe: @escaping @Sendable ([Float]) async throws -> String) -> ShadowReplayTransform {
        ShadowReplayTransform { input in
            guard let samples = input.samples16k, !samples.isEmpty else { throw ShadowReplayError.noAudio }
            return ShadowReplayOutput(text: try await transcribe(samples))
        }
    }
}

// MARK: - The locks on this Mac

/// How the locks stand, for a process that is not the app. It goes by the files the running app
/// keeps, and answers `unknown` wherever they do not say.
enum ShadowReplayLivePrivacy {
    private struct Settings: Decodable { var ambientEncryptWithSecureEnclave: Bool? }

    private struct Status: Decodable {
        var pid: Int32
        var ambientEnabled: Bool?
        var ambientPhase: String?
    }

    static func current() -> ShadowReplayPrivacyState {
        state(
            config: try? Data(contentsOf: Paths.config), status: try? Data(contentsOf: Paths.state),
            isYap: isYap)
    }

    static func state(config: Data?, status: Data?, isYap: (Int32) -> Bool) -> ShadowReplayPrivacyState {
        ShadowReplayPrivacyState(privacyMute: mute(status, isYap: isYap), vault: vault(config))
    }

    /// `Config.load` falls back to its defaults when it cannot read the file, and by default the
    /// vault is off. Here that has to be "unknown".
    private static func vault(_ config: Data?) -> ShadowReplayPrivacyState.Lock {
        guard let config, let settings = try? JSONDecoder().decode(Settings.self, from: config) else { return .unknown }
        return settings.ambientEncryptWithSecureEnclave == true ? .on : .off
    }

    /// The app does not publish the mute itself, only what Ambient is doing. So the mute is known
    /// to be off only while Ambient does something it would not do muted. With Ambient off or the
    /// Mac asleep, or once the app that wrote the file has quit, nobody can say.
    private static func mute(_ status: Data?, isYap: (Int32) -> Bool) -> ShadowReplayPrivacyState.Lock {
        typealias Phase = AmbientRecordingController.Phase
        guard let status, let now = try? JSONDecoder().decode(Status.self, from: status), let phase = now.ambientPhase
        else { return .unknown }
        if phase.hasPrefix(Phase.privacyMuted(until: nil).label) { return .on }
        let unmuted = [
            Phase.idleListening, .capturingEpisode(sessionId: ""), .pausedForManualMeeting, .pausedClamshell,
        ].map(\.label)
        return now.ambientEnabled == true && unmuted.contains(phase) && isYap(now.pid) ? .off : .unknown
    }

    /// Whether `pid` is a running Yap of this user's, and not some process that got its number.
    private static func isYap(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return ["yap", "yap-helper"].contains((String(cString: buffer) as NSString).lastPathComponent.lowercased())
    }
}

// MARK: - The command

/// `shadow-replay <folder> [--baseline step] [--candidate step] [--runs n] [--limit n]
/// [--format json|markdown] [--out folder]`
///
/// Ready to be called from `main.swift`, which does not do so yet. It returns what to print and
/// never repeats an argument, since a path can have a name in it.
struct ShadowReplayRunner: Sendable {
    struct Result: Equatable, Sendable {
        var exitCode: Int32
        /// For standard output. Empty unless there is a report.
        var output = ""
        /// For standard error.
        var message = ""
    }

    static let usage =
        "usage: shadow-replay <absolute folder> [--baseline step] [--candidate step] [--runs 1-100] [--limit n] "
        + "[--format json|markdown] [--out <absolute folder>]; steps: "
        + Step.allCases.map(\.rawValue).joined(separator: ", ")

    enum Step: String, CaseIterable, Sendable {
        case raw, formatter, dictation, dictationITN = "dictation-itn", polish, overlap

        var transform: ShadowReplayTransform {
            switch self {
            case .raw: return ShadowReplayAdapters.raw
            case .formatter: return ShadowReplayAdapters.formatter()
            case .dictation: return ShadowReplayAdapters.dictation()
            case .dictationITN: return ShadowReplayAdapters.dictation(itn: true)
            case .polish: return ShadowReplayAdapters.polish()
            case .overlap: return ShadowReplayAdapters.overlapSuppression
            }
        }
    }

    var privacy: @Sendable () async -> ShadowReplayPrivacyState = { ShadowReplayLivePrivacy.current() }

    func run(_ arguments: [String]) async -> Result {
        guard let request = Request(arguments) else { return Result(exitCode: 64, message: Self.usage) }
        let folder: ShadowReplayPath, output: ShadowReplayPath?
        do {
            folder = try ShadowReplayPath(absolutePath: request.folder)
            output = try request.output.map(ShadowReplayPath.init(absolutePath:))
        } catch {
            return Result(exitCode: 64, message: ShadowReplayError.unsafePath.rawValue)
        }

        var bench = ShadowReplayBench(privacy: privacy)
        bench.options.runsPerCase = request.runs
        if let limit = request.limit {
            bench.options.limits.maxCases = limit
            bench.options.limits.excess = .omit
        }
        let outcome = await bench.run(
            folder: folder, baseline: request.baseline.transform, candidate: request.candidate.transform)
        switch outcome {
        case .blocked(let reason): return Result(exitCode: 3, message: "blocked: \(reason.rawValue)")
        case .failed(let error): return Result(exitCode: 5, message: "failed: \(error.rawValue)")
        case .cancelled: return Result(exitCode: 5, message: "cancelled")
        case .completed(let report):
            do {
                if let output { try ShadowReplayReportWriter.write(report, to: output) }
                let text = request.isJSON ? String(decoding: try report.json(), as: UTF8.self) + "\n" : report.markdown()
                return Result(exitCode: Self.exitCode(report.verdict), output: text)
            } catch {
                let code = (error as? ShadowReplayError) ?? .writeFailed
                return Result(exitCode: 5, message: "failed: \(code.rawValue)")
            }
        }
    }

    private static func exitCode(_ verdict: ShadowReplayVerdict) -> Int32 {
        switch verdict {
        case .pass: return 0
        case .fail: return 1
        case .inconclusive: return 2
        }
    }

    private struct Request {
        var folder = ""
        var output: String?
        var baseline = Step.formatter
        var candidate = Step.dictation
        var runs = 3
        var limit: Int?
        var isJSON = false

        /// Nil for anything not understood. A misspelt option must not run something else.
        init?(_ arguments: [String]) {
            guard let first = arguments.first, first.hasPrefix("/"), !arguments.count.isMultiple(of: 2) else { return nil }
            folder = first
            for index in stride(from: 1, to: arguments.count, by: 2) {
                let value = arguments[index + 1]
                switch arguments[index] {
                case "--baseline":
                    guard let step = Step(rawValue: value) else { return nil }
                    baseline = step
                case "--candidate":
                    guard let step = Step(rawValue: value) else { return nil }
                    candidate = step
                case "--runs":
                    guard let number = Int(value), (1...100).contains(number) else { return nil }
                    runs = number
                case "--limit":
                    guard let number = Int(value), (1...ShadowReplayLimits().maxCases).contains(number) else { return nil }
                    limit = number
                case "--format":
                    guard value == "json" || value == "markdown" else { return nil }
                    isJSON = value == "json"
                case "--out":
                    guard value.hasPrefix("/") else { return nil }
                    output = value
                default: return nil
                }
            }
        }
    }
}
