import Combine
import Foundation

/// Keeps My Yapper ID the same on this iPhone and its paired Macs, without anybody going looking for a
/// button (`YapperHandoffClient.keepInStep`). Main thread; the work itself is done off it.
///
/// It says nothing when the Mac is away: the next sync tries again. With the lock on it does nothing, stops
/// what it was doing, and holds no name.
@MainActor
public final class YapperAutoSync: ObservableObject {
    public enum Status: Equatable, Sendable {
        case idle
        case asking
        /// The Mac is somebody else. Its card, and what the Mac is called.
        case differs(YapperCard, mac: String)
    }

    @Published public private(set) var status = Status.idle

    /// The Macs to keep in step with, each with its token, the Primary Sync Mac first: this iPhone becomes who
    /// the first of them is that is anybody.
    public var macs: () -> [YapPairedMac] = { [] }
    /// Something is being dictated or recorded.
    public var isBusy: () -> Bool = { true }
    /// Automatic sync is on. Asked for everything but a sync that somebody started.
    public var isEnabled: () -> Bool = { true }

    private let model: YapperModel
    private let client: YapperHandoffClient
    private let delay: TimeInterval
    private var waiting: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var runsAgain = false
    private var stamps: [UUID: Int] = [:]
    /// Something was due and could not be done, for want of a Mac or because of a recording.
    private var isOwed = false
    /// By token: one that is paired again is asked at once.
    private var awayUntil: [String: Date] = [:]
    static let awayPause: TimeInterval = 30
    static let rounds = 3
    private var lockWatch: AnyCancellable?

    public init(model: YapperModel, client: YapperHandoffClient, delay: TimeInterval = 0.6) {
        self.model = model
        self.client = client
        self.delay = delay
        // The value comes with the call, in the same turn as the lock. The model itself has it a moment
        // later, so what follows an unlock waits for the next turn.
        lockWatch = model.$isLocked.removeDuplicates().sink { [weak self] locked in
            guard let self else { return }
            if locked { self.stop() } else { Task { [weak self] in self?.request() } }
        }
        model.onEdited = { [weak self] in self?.request() }
    }

    private func stop() {
        waiting?.cancel()
        waiting = nil
        running?.cancel()
        runsAgain = false
        if status != .idle { status = .idle }
    }

    /// Makes one of many: an edit, a sync and a page that opens come close together.
    ///
    /// - Parameter always: also with automatic sync off, after a sync that somebody asked for.
    public func request(always: Bool = false) {
        guard always || isEnabled(), !model.isLocked else { return }
        waiting?.cancel()
        waiting = Task { [weak self, delay] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.waiting = nil
            await self?.run()
        }
    }

    /// What the Macs said with their remote status, every few seconds while Yap is in front. A stamp that is
    /// not the last one means that there is something new there; the first one of a Mac only says where it
    /// stands. A Mac that says anything is in reach again.
    public func note(stamps new: [UUID: Int]) {
        var isNews = false
        for mac in macs() {
            guard let stamp = new[mac.id] else { continue }
            if let last = stamps.updateValue(stamp, forKey: mac.id), last != stamp { isNews = true }
            if awayUntil.removeValue(forKey: mac.token) != nil { isNews = true }
        }
        if isNews || isOwed && !new.isEmpty && !isBusy() && awayUntil.isEmpty { request() }
    }

    /// Now, and back when it is done.
    public func run() async {
        // One that the lock called off does nothing more, not even again.
        while let running, running.isCancelled { await running.value }
        if let running {
            runsAgain = true
            return await running.value
        }
        let task = Task { [weak self] in
            repeat {
                self?.runsAgain = false
                await self?.once()
            } while self?.runsAgain == true
            self?.running = nil
        }
        running = task
        await task.value
    }

    /// Every Mac in turn. What one of them brought may be news to the others, so they are gone through again,
    /// but not for ever: two that never agree are left for the next sync.
    private func once() async {
        guard !Task.isCancelled, !model.isLocked else { return }
        guard !isBusy() else { return isOwed = true }
        isOwed = false
        var differing = Status.idle
        for round in 0..<Self.rounds {
            differing = .idle
            var isNews = false
            for mac in macs() where YapperHandoffClient.canHandOff(to: mac) {
                // Away a moment ago: every dictation asks for this, and each time would wait for it.
                if let away = awayUntil[mac.token], away > Date() {
                    isOwed = true
                    continue
                }
                if case .idle = status { status = .asking }
                let result = await step(with: mac)
                guard !Task.isCancelled, !model.isLocked else {
                    if status != .idle { status = .idle }
                    return
                }
                switch result {
                case .success(let step):
                    awayUntil[mac.token] = nil
                    switch step {
                    case .differs(let card): if differing == .idle { differing = .differs(card, mac: mac.macName) }
                    case .merged, .macJoined, .phoneJoined:
                        // Not `attempt`: this is no edit, and nobody is waiting to hear of a problem.
                        model.reload()
                        model.onChanged()
                        // Joined, this iPhone may have contacts from before that the Mac has not.
                        if step == .phoneJoined || step == .merged { isNews = true }
                    case .nobody, .inStep, .declined: break
                    }
                case .failure(let error):
                    if error as? YapperHandoffClient.Failure == .unreachable {
                        awayUntil[mac.token] = Date().addingTimeInterval(Self.awayPause)
                        isOwed = true
                    } else if error is CancellationError { isOwed = true }
                    // Who it was when it last answered still stands.
                    if case .differs(_, mac.macName) = status, differing == .idle { differing = status }
                }
            }
            guard isNews, round + 1 < Self.rounds else { break }
        }
        if status != differing { status = differing }
    }

    private func step(with mac: YapPairedMac) async -> Result<YapperHandoffClient.Step, Error> {
        let client = client
        let mayGo: @Sendable () async -> Bool = { [weak self] in await self?.mayGo(on: mac) ?? false }
        let work = Task.detached(priority: .utility) { try await client.keepInStep(with: mac, mayGo: mayGo) }
        return await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
    }

    /// Still that pairing, and nothing in the way.
    private func mayGo(on mac: YapPairedMac) -> Bool {
        guard !model.isLocked, !isBusy() else { return false }
        return macs().contains { $0.id == mac.id && $0.token == mac.token }
    }
}
