import Foundation
import os

/// What waits for a translation session. iOS 18 only hands a session to a view, some time after
/// one was asked for, or never; this holds the translations until then and gives them to it.
///
/// Every translation is answered exactly once: by the session, by its time running out, by its
/// caller giving up, or by the view going away. One that is under way is no exception, and a
/// session that does not come back is left behind and another asked for.
@MainActor
public final class YapTranslationJobQueue {
    public struct Pair: Equatable, Sendable {
        public let source: YapTranslationLanguage
        public let target: YapTranslationLanguage
    }

    private struct Job {
        let id: UUID
        let request: YapTranslationRequest
        let isWanted: @Sendable () -> Bool
        let continuation: CheckedContinuation<String, any Error>
        let timer: Task<Void, Never>

        var pair: Pair { Pair(source: request.source, target: request.target) }
    }

    /// Called when a session for a pair is needed, also when it is the pair of the last one.
    public var onSessionNeeded: (Pair) -> Void = { _ in }

    private let limit: TimeInterval
    private let status: @Sendable (YapTranslationRequest) async -> YapTranslationPackStatus
    private var queued: [Job] = []
    private var active: Job?
    /// The session at work. Goes up when another takes over, or this one is left behind.
    private var run = 0
    /// What a session was asked for and has not come for yet.
    private var asked: Pair?

    public var isRunning: Bool { active != nil }
    public var count: Int { queued.count + (active == nil ? 0 : 1) }

    /// - Parameters:
    ///   - limit: how long one translation waits in all, for its session and for its words.
    ///   - status: asked right before each translation. Only `.installed` lets it go ahead.
    public init(limit: TimeInterval, status: @escaping @Sendable (YapTranslationRequest) async -> YapTranslationPackStatus) {
        self.limit = limit
        self.status = status
    }

    public func translate(_ request: YapTranslationRequest, while isWanted: @escaping @Sendable () -> Bool) async throws -> String {
        try Task.checkCancellation()
        let id = UUID()
        // Set the moment the caller gives up, before the main actor gets to answer it.
        let hasGivenUp = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [limit] in
                    try? await Task.sleep(for: .seconds(limit))
                    if !Task.isCancelled { giveUp(id, YapTranslationFailure.failed) }
                }
                queued.append(Job(id: id, request: request, isWanted: { !hasGivenUp.withLock { $0 } && isWanted() }, continuation: continuation, timer: timer))
                askForSession()
            }
        } onCancel: {
            hasGivenUp.withLock { $0 = true }
            Task { @MainActor in self.giveUp(id, CancellationError()) }
        }
    }

    /// A session came. It is given every translation for its pair, one after the other.
    public func run(
        from source: YapTranslationLanguage?, to target: YapTranslationLanguage?,
        translate: @MainActor (String) async throws -> String
    ) async {
        run += 1
        let mine = run
        // A session that does not say what it is for is the one that was asked for.
        let named = source.flatMap { source in target.map { Pair(source: source, target: $0) } }
        let pair = named ?? asked
        asked = nil
        // The one before is gone. What it was at is done again; its answer would come too late.
        if let interrupted = active {
            active = nil
            queued.insert(interrupted, at: 0)
        }
        await withTaskCancellationHandler {
            while mine == run, let index = queued.firstIndex(where: { $0.pair == pair }) {
                let job = queued.remove(at: index)
                active = job
                let answer: Result<String, any Error>
                do {
                    try check(job, run: mine)
                    switch await status(job.request) {
                    case .installed: break
                    case .downloadable: throw YapTranslationFailure.packsMissing([job.request.source.pack(for: job.request.target)])
                    case .unsupported, .unavailable: throw YapTranslationFailure.failed
                    }
                    // The system took a moment to say so. Nothing is waited for from here on.
                    try check(job, run: mine)
                    answer = .success(try await translate(job.request.text))
                } catch {
                    answer = .failure(error)
                }
                guard mine == run else { return }
                finish(job.id, answer)
            }
            if mine == run { askForSession() }
        } onCancel: {
            Task { @MainActor in self.sessionEnded(mine) }
        }
    }

    /// The view that gets the sessions is gone.
    public func hostDisappeared() {
        asked = nil
        sessionEnded(run)
    }

    private func check(_ job: Job, run mine: Int) throws {
        try Task.checkCancellation()
        guard mine == run, job.isWanted() else { throw YapTranslationFailure.superseded }
    }

    private func sessionEnded(_ ended: Int) {
        guard ended == run, let active else { return }
        giveUp(active.id, YapTranslationFailure.failed)
    }

    /// Answers a translation without its session. If it was under way, that session is stuck.
    private func giveUp(_ id: UUID, _ error: any Error) {
        if active?.id == id { run += 1 }
        guard let pair = finish(id, .failure(error)) else { return }
        // Nobody waits for the session that was asked for, or it never came.
        if active == nil, asked == pair { asked = nil }
        askForSession()
    }

    /// The only place a translation is answered. `nil` when it has been.
    @discardableResult
    private func finish(_ id: UUID, _ answer: Result<String, any Error>) -> Pair? {
        let job: Job
        if let active, active.id == id {
            job = active
            self.active = nil
        } else if let index = queued.firstIndex(where: { $0.id == id }) {
            job = queued.remove(at: index)
        } else {
            return nil
        }
        job.timer.cancel()
        job.continuation.resume(with: answer)
        return job.pair
    }

    private func askForSession() {
        guard active == nil, let next = queued.first?.pair, asked != next else { return }
        asked = next
        onSessionNeeded(next)
    }
}
