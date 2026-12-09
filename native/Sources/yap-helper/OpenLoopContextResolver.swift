import Foundation

/// Rewrites vague open loops ("Send this to my manager") into self-contained actions ("Send Q4
/// benchmark deck to manager") with the on-device model, using the turns around the commitment.
///
/// Opportunistic only: it runs after loops are ingested, never on a hot path, and only while the
/// model is already warm (`SpeechRewriter.isRunning`). It never cold-starts the engine. The
/// extractor's wording is kept as `originalText` so re-extraction and dismissals still match.
actor OpenLoopContextResolver {
    static let shared = OpenLoopContextResolver()

    /// Words that lean on something said earlier.
    static let vagueWords: Set<String> = [
        "this", "that", "it", "link", "one", "them", "stuff", "thing", "things", "these", "those",
    ]

    typealias Resolve = @Sendable (_ clause: String, _ contextTurns: [String], _ sessionTitle: String) async -> String?

    private let url: URL
    private let isEngineRunning: @Sendable () async -> Bool
    private let resolveClause: Resolve
    private var inFlight: Set<String> = []

    init(
        url: URL = AmbientOpenLoopStore.defaultURL,
        isEngineRunning: @escaping @Sendable () async -> Bool = OpenLoopContextResolver.isModelWarm,
        resolve: @escaping Resolve = OpenLoopContextResolver.resolveWithModel
    ) {
        self.url = url
        self.isEngineRunning = isEngineRunning
        self.resolveClause = resolve
    }

    @Sendable static func isModelWarm() async -> Bool {
        await SpeechRewriter.shared.isRunning
    }

    @Sendable static func resolveWithModel(_ clause: String, _ turns: [String], _ title: String) async -> String? {
        await SpeechRewriter.shared.resolveOpenLoop(
            rawClause: clause, contextTurns: turns, sessionTitle: title, allowStartingEngine: false)
    }

    /// True when `text` has a vague reference the context could fill in.
    static func needsResolution(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return words.contains(where: vagueWords.contains)
    }

    /// A loop worth sending to the model: open, never resolved, vague, with something to resolve from.
    static func isCandidate(_ loop: AmbientOpenLoop) -> Bool {
        guard !loop.completed, loop.originalText == nil, needsResolution(loop.text) else { return false }
        return !(loop.contextLines ?? []).isEmpty || loop.meaningfulSessionTitle != nil
    }

    static func contextTurns(for loop: AmbientOpenLoop) -> [String] {
        (loop.contextLines ?? []).map { line in
            let speaker = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            return speaker.isEmpty ? line.text : "\(speaker): \(line.text)"
        }
    }

    /// Fire-and-forget: resolves `loops` in the background and hands the updated list to
    /// `onUpdate` on the main actor when anything changed.
    nonisolated func enqueue(
        _ loops: [AmbientOpenLoop], onUpdate: @escaping @MainActor @Sendable ([AmbientOpenLoop]) -> Void
    ) {
        let candidates = loops.filter(Self.isCandidate)
        guard !candidates.isEmpty else { return }
        Task.detached(priority: .utility) { [self] in
            if let updated = await self.resolve(candidates) {
                await MainActor.run { onUpdate(updated) }
            }
        }
    }

    /// Resolves each candidate in turn. Returns the latest stored list when at least one loop was
    /// rewritten, nil otherwise (engine cold, nothing vague, or every answer rejected).
    func resolve(_ loops: [AmbientOpenLoop]) async -> [AmbientOpenLoop]? {
        var latest: [AmbientOpenLoop]?
        for loop in loops where Self.isCandidate(loop) && !inFlight.contains(loop.id) {
            // Re-checked per loop: the model may have idled out meanwhile. Never start it here.
            guard await isEngineRunning() else { break }
            inFlight.insert(loop.id)
            defer { inFlight.remove(loop.id) }
            let title = loop.meaningfulSessionTitle ?? ""
            guard let answer = await resolveClause(loop.text, Self.contextTurns(for: loop), title),
                  let resolved = Self.accept(answer, original: loop.text)
            else { continue }
            if let updated = AmbientOpenLoopStore.applyResolvedText(
                id: loop.id, expectedText: loop.text, resolved: resolved, in: url)
            {
                Log.info("open loops: resolved a vague loop with the on-device model")
                latest = updated
            }
        }
        return latest
    }

    /// Pronouns that mean the answer still leans on context (`link` / `thing` are fine once
    /// qualified, as in "Send Priya the Figma link").
    static let barePronouns: Set<String> = ["this", "it", "them", "these", "those", "stuff"]

    static func hasBarePronoun(_ text: String) -> Bool {
        text.lowercased().split(whereSeparator: { !$0.isLetter }).contains { barePronouns.contains(String($0)) }
    }

    /// The model's answer when it is a real improvement: different, and no longer vague.
    static func accept(_ answer: String, original: String) -> String? {
        let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 140,
              clean.caseInsensitiveCompare(original.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame,
              !hasBarePronoun(clean)
        else { return nil }
        return clean
    }
}
