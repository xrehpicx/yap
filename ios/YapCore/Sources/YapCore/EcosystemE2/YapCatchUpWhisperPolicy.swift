import Foundation

/// Where sound comes out.
public enum YapAudioOutputRoute: String, Codable, CaseIterable, Sendable {
    case airPods
    case bluetoothHeadphones
    case wiredHeadphones
    case builtInSpeaker
    case builtInReceiver
    case carAudio
    case unknown

    /// Only the person wearing them hears it.
    public var isPrivateHeadphones: Bool {
        switch self {
        case .airPods, .bluetoothHeadphones, .wiredHeadphones: return true
        case .builtInSpeaker, .builtInReceiver, .carAudio, .unknown: return false
        }
    }
}

public enum YapCatchUpWhisperRefusalReason: String, Codable, CaseIterable, Error, Sendable {
    case requiresPrivateHeadphones
    case privacyLocked
    case activePhoneCall
    case nothingRecent
}

public enum YapCatchUpWhisperDecision: Equatable, Sendable {
    /// - maxDurationSeconds: stop there, however far it has got.
    case speak(text: String, maxDurationSeconds: Double, duckOthers: Bool)
    case refuse(YapCatchUpWhisperRefusalReason)
}

/// "Catch me up", said quietly into the user's headphones: one calm sentence about the last few
/// minutes. Quoted from what was said, with no language model.
public enum YapCatchUpWhisperPolicy {
    public static let maxWords = 28
    /// How far back it may look. What is asked for is brought into this.
    public static let windowRange: ClosedRange<TimeInterval> = 120...300

    private static let lead = "Just now, "
    private static let wordsPerSecond = 2.3

    /// - Parameter allowsCarHandsFree: the user has turned this on for the car. It counts only
    ///   while they drive: everybody in the car hears it.
    public static func decide(
        route: YapAudioOutputRoute,
        turns: [YapTranscriptTurn],
        now: Date,
        window: TimeInterval = 300,
        isPrivacyLocked: Bool,
        isPhoneCallActive: Bool,
        isDrivingActive: Bool = false,
        allowsCarHandsFree: Bool = false
    ) -> YapCatchUpWhisperDecision {
        guard !isPrivacyLocked else { return .refuse(.privacyLocked) }
        guard !isPhoneCallActive else { return .refuse(.activePhoneCall) }
        guard route.isPrivateHeadphones || (route == .carAudio && isDrivingActive && allowsCarHandsFree) else {
            return .refuse(.requiresPrivateHeadphones)
        }
        let seconds = window.isFinite ? min(max(window, windowRange.lowerBound), windowRange.upperBound) : windowRange.upperBound
        let recent = turns.filter { (-2...seconds).contains(now.timeIntervalSince($0.timestamp)) }
        guard let text = sentence(from: recent) else { return .refuse(.nothingRecent) }
        let duration = (Double(YapSpokenText.wordCount(text)) / wordsPerSecond).rounded(.up) + 2
        // Without spaces between the words they cannot be counted: about six characters a second.
        let byLength = (Double(text.count) / 6).rounded(.up) + 2
        return .speak(text: text, maxDurationSeconds: min(15, max(duration, byLength)), duckOthers: true)
    }

    /// One sentence of at most `maxWords` words from the turns. `nil` when there is nothing in
    /// them but noise.
    static func sentence(from turns: [YapTranscriptTurn]) -> String? {
        struct Clause {
            let order: Int
            let text: String
            let words: Int
            let score: Double
        }
        var clauses: [Clause] = []
        var seen = Set<String>()
        for (index, turn) in turns.sorted(by: { $0.timestamp < $1.timestamp }).enumerated() {
            for sentence in YapSpokenText.sentences(in: YapSpokenText.cleaned(turn.text)) {
                let words = YapSpokenText.wordCount(sentence.text)
                // "Okay." and "Yeah, sure." are not news.
                guard words >= 3 || sentence.text.count >= 14 else { continue }
                guard seen.insert(sentence.text.lowercased()).inserted else { continue }
                let intents = YapTurnIntentReader.intents(text: sentence.text)
                var score = Double(index + 1) / Double(turns.count) * 1.5
                if intents.contains(.decision) { score += 4 }
                if intents.contains(.action) { score += 3 }
                if sentence.isQuestion { score += 2 }
                if (5...20).contains(words) { score += 1 }
                let text = (sentence.isQuestion ? "someone asked, " : "") + lowercasingOpener(oneSentence(sentence.text))
                clauses.append(Clause(order: clauses.count, text: text, words: YapSpokenText.wordCount(text), score: score))
            }
        }
        let ranked = clauses.sorted { ($0.score, $0.order) > ($1.score, $1.order) }
        guard let best = ranked.first else { return nil }
        let room = maxWords - YapSpokenText.wordCount(lead)
        // A second one only when it fits whole, with the "and" between them.
        let second = ranked.dropFirst().first { best.words + 1 + $0.words <= room }
        let said = [best, second].compactMap { $0 }.sorted { $0.order < $1.order }.map(\.text).joined(separator: ", and ")
        return lead + YapSpokenText.cut(said, toWords: room) + "."
    }

    /// Without marks inside that a voice would stop at.
    private static func oneSentence(_ text: String) -> String {
        text.replacingOccurrences(of: #"[.!?。！？।]+(?=\s|$)"#, with: "", options: .regularExpression)
    }

    private static let openers: Set<String> = [
        "a", "an", "and", "are", "but", "can", "could", "did", "do", "does", "he", "how", "if", "is", "it", "it's",
        "it’s", "let's", "let’s", "my", "next", "our", "please", "she", "should", "so", "that", "the", "their", "there",
        "they", "this", "we", "we'll", "we’ll", "we're", "we’re", "what", "when", "where", "who", "why", "will", "would",
        "you", "your",
    ]

    /// The capital off a word that only has one for being first. A name keeps its own.
    private static func lowercasingOpener(_ text: String) -> String {
        guard let first = text.split(separator: " ").first, openers.contains(first.lowercased()) else { return text }
        return text.prefix(1).lowercased() + text.dropFirst()
    }
}

extension YapCatchUpWhisperDecision: YapPrivateDescription {
    public var description: String {
        switch self {
        case .speak: return "speak(private)"
        case .refuse(let reason): return "refuse(\(reason.rawValue))"
        }
    }
}
