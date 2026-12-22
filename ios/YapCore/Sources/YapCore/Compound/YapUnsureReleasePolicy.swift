import Foundation

// Unsure Release: when Yap was close to writing something else, lifting the finger feels
// different, and the word it nearly wrote waits in the middle of the QuickType bar. It only
// means something if it is rare, so it is capped below one take in ten.

/// Another way the recognizer could have written a word.
public struct YapTakeAlternative: Equatable, Sendable, YapRedactedDescription {
    public var text: String
    public var confidence: Double

    public init(text: String, confidence: Double) {
        self.text = text
        self.confidence = confidence
    }

    var redactedSummary: String { "confidence: \(confidence)" }
}

/// One word of a take, how sure the recognizer was of it, and what else it considered.
public struct YapTakeConfidenceToken: Equatable, Sendable, YapRedactedDescription {
    public var text: String
    /// 0 to 1.
    public var confidence: Double
    public var alternatives: [YapTakeAlternative]

    public init(text: String, confidence: Double, alternatives: [YapTakeAlternative] = []) {
        self.text = text
        self.confidence = confidence
        self.alternatives = alternatives
    }

    var redactedSummary: String { "confidence: \(confidence), alternatives: \(alternatives.count)" }
}

/// Which of the last takes ended in the Tell. Yes or no for each, and nothing about them.
public struct YapUnsureReleaseHistory: Codable, Equatable, Sendable {
    /// How many takes are looked at, the one just finished included.
    public static let window = 20

    /// Oldest first. One fewer than the window: the take being judged is the last of it.
    public private(set) var tells: [Bool]

    public init(tells: [Bool] = []) {
        self.tells = Array(tells.suffix(Self.window - 1))
    }

    public init(from decoder: Decoder) throws {
        self.init(tells: try decoder.singleValueContainer().decode([Bool].self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(tells)
    }

    public mutating func record(tell: Bool) {
        tells = Array((tells + [tell]).suffix(Self.window - 1))
    }

    /// Whether one more Tell now keeps them under 10% of the window. That is none in the
    /// first ten takes, and never two within twenty.
    public var allowsTell: Bool {
        (tells.filter { $0 }.count + 1) * 10 < tells.count + 1
    }
}

/// What lifting the finger does.
public enum YapUnsureReleaseDecision: Equatable, Sendable, YapRedactedDescription {
    /// The usual release tick.
    case releaseTick
    /// The near-miss Tell, with `runnerUp` in QuickType's center slot in place of the word
    /// at `tokenIndex`.
    case nearMissTell(tokenIndex: Int, runnerUp: String)

    public var isTell: Bool {
        if case .nearMissTell = self { return true }
        return false
    }

    public var centerCandidate: String? {
        if case .nearMissTell(_, let runnerUp) = self { return runnerUp }
        return nil
    }

    var redactedSummary: String { isTell ? "nearMissTell" : "releaseTick" }
}

public enum YapUnsureReleasePolicy {
    /// A word at or above this is one Yap was sure enough of.
    public static let lowConfidence = 0.45
    /// A runner-up below this was never close.
    public static let minimumRunnerUpConfidence = 0.15
    /// The furthest a runner-up may be behind the word that was written.
    public static let maximumGap = 0.2

    /// Decides for one take. The Tell and the runner-up come together or not at all: a
    /// different haptic with nothing to pick would only be a worry.
    ///
    /// - Parameter isSuppressed: Privacy Lock is on, or the field is a sensitive one.
    public static func evaluate(
        tokens: [YapTakeConfidenceToken],
        history: YapUnsureReleaseHistory,
        isSuppressed: Bool = false
    ) -> YapUnsureReleaseDecision {
        guard !isSuppressed, history.allowsTell else { return .releaseTick }
        var best: (index: Int, confidence: Double, runnerUp: String)?
        for (index, token) in tokens.enumerated() {
            guard isValid(token.confidence), token.confidence < lowConfidence,
                  token.confidence < (best?.confidence ?? .infinity),
                  let runnerUp = runnerUp(for: token) else { continue }
            best = (index, token.confidence, runnerUp)
        }
        guard let best else { return .releaseTick }
        return .nearMissTell(tokenIndex: best.index, runnerUp: best.runnerUp)
    }

    /// Decides, and counts the take. Call once for every take, sure or not.
    public static func finishTake(
        tokens: [YapTakeConfidenceToken],
        history: inout YapUnsureReleaseHistory,
        isSuppressed: Bool = false
    ) -> YapUnsureReleaseDecision {
        let decision = evaluate(tokens: tokens, history: history, isSuppressed: isSuppressed)
        history.record(tell: decision.isTell)
        return decision
    }

    private static func runnerUp(for token: YapTakeConfidenceToken) -> String? {
        let written = key(token.text)
        guard !written.isEmpty else { return nil }
        var best: (text: String, confidence: Double)?
        for alternative in token.alternatives {
            let text = alternative.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // The same word with a comma or a capital is not another word.
            guard !key(text).isEmpty, key(text) != written, isValid(alternative.confidence),
                  alternative.confidence >= minimumRunnerUpConfidence,
                  token.confidence - alternative.confidence <= maximumGap,
                  alternative.confidence > (best?.confidence ?? -1) else { continue }
            best = (text, alternative.confidence)
        }
        return best?.text
    }

    private static func isValid(_ confidence: Double) -> Bool {
        confidence >= 0 && confidence <= 1
    }

    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }
}
