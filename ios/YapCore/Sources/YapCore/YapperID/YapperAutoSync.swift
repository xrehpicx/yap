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
        /// The Mac is somebody else. Its card, which Mac, and what it is called.
        case differs(YapperCard, id: UUID, mac: String)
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
    // By token, all three: one that is paired again starts afresh.
    /// Something was due with that Mac and could not be done, as it did not work or because of a recording.
    private var owed: Set<String> = []
    /// Not asked again before then.
    private struct Pause {
        var until: Date
        /// It was out of reach, so anything it says ends this. A Mac that is there and failed would be asked
        /// again every few seconds.
        var endsWhenHeard: Bool
    }
    private var pauses: [String: Pause] = [:]
    /// A pause ended because the Mac was heard, and it has not worked since. When it cannot be reached with
    /// this all the same, being heard says nothing.
    private var heard: Set<String> = []
    static let pause: TimeInterval = 30
    static let rounds = 3
    private var watches: Set<AnyCancellable> = []

    public init(model: YapperModel, client: YapperHandoffClient, delay: TimeInterval = 0.6) {
        self.model = model
        self.client = client
        self.delay = delay
        // The value comes with the call, in the same turn as the lock. The model itself has it a moment
        // later, so what follows an unlock waits for the next turn.
        model.$isLocked.removeDuplicates().sink { [weak self] locked in
            guard let self else { return }
            if locked { self.stop() } else { Task { [weak self] in self?.request() } }
        }.store(in: &watches)
        // The ID here was deleted, or is that of the Mac now, whichever way that came about.
        model.$snapshot.sink { [weak self] snapshot in
            guard let self, self.model.hasLoaded, case .differs(let theirs, _, _) = self.status,
                  !Self.isConflict(snapshot.card, theirs) else { return }
            self.status = .idle
        }.store(in: &watches)
        model.onEdited = { [weak self] in self?.request() }
    }

    private func stop() {
        waiting?.cancel()
        waiting = nil
        running?.cancel()
        runsAgain = false
        if status != .idle { status = .idle }
    }

    /// The lock as it is saved, and not only as this was told. When it is on and the page does not know, the page
    /// lets go of everything too, which stops this.
    private func isShut() -> Bool {
        if model.isLocked { return true }
        guard client.isPrivacyLocked else { return false }
        shut()
        return true
    }

    private func shut() {
        model.setLocked(true)
        stop()
    }

    private static func isConflict(_ mine: YapperCard?, _ theirs: YapperCard) -> Bool {
        mine.map { $0.identityKey != theirs.identityKey } ?? false
    }

    /// What is known of `mac` being somebody else, while it is not asked or does not answer.
    private func known(of mac: YapPairedMac) -> Status? {
        if case .differs(_, mac.id, _) = status { return status }
        return nil
    }

    /// Somebody chose, by hand, and `mac` is who this iPhone is. Also with automatic sync off.
    public func settled(with mac: YapPairedMac) {
        if known(of: mac) != nil { status = .idle }
        pauses[mac.token] = nil
        request(always: true)
    }

    /// Those Macs are not paired any more.
    public func forget(_ ids: Set<UUID>) {
        if case .differs(_, let id, _) = status, ids.contains(id) { status = .idle }
        prune(macs().filter { !ids.contains($0.id) })
    }

    /// Lets go of what is over, and of what is known of Macs that are gone.
    private func prune(_ macs: [YapPairedMac]) {
        let tokens = Set(macs.map(\.token)), ids = Set(macs.map(\.id)), now = Date()
        pauses = pauses.filter { tokens.contains($0.key) && $0.value.until > now }
        owed.formIntersection(tokens)
        heard.formIntersection(tokens)
        stamps = stamps.filter { ids.contains($0.key) }
    }

    /// Makes one of many: an edit, a sync and a page that opens come close together.
    ///
    /// - Parameter always: also with automatic sync off, after a sync that somebody asked for.
    public func request(always: Bool = false) {
        guard always || isEnabled(), !isShut() else { return }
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
    /// stands. A Mac that says anything is in reach again. Each Mac counts for itself: one that is away does not
    /// keep the others waiting.
    public func note(stamps new: [UUID: Int]) {
        let macs = macs()
        prune(macs)
        var isDue = false
        for mac in macs {
            guard let stamp = new[mac.id] else { continue }
            let last = stamps.updateValue(stamp, forKey: mac.id)
            let isNews = last != nil && last != stamp
            if let pause = pauses[mac.token], isNews || pause.endsWhenHeard {
                pauses[mac.token] = nil
                heard.insert(mac.token)
            }
            if isNews || owed.contains(mac.token) && pauses[mac.token] == nil && !isBusy() { isDue = true }
        }
        if isDue { request() }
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
        guard !Task.isCancelled, !isShut() else { return }
        let all = macs()
        prune(all)
        guard !isBusy() else { return owed.formUnion(all.map(\.token)) }
        owed = []
        var differing = Status.idle
        for round in 0..<Self.rounds {
            differing = .idle
            var isNews = false
            for mac in macs() where YapperHandoffClient.canHandOff(to: mac) {
                // Away a moment ago: every dictation asks for this, and each time would wait for it.
                if let pause = pauses[mac.token], pause.until > Date() {
                    owed.insert(mac.token)
                    if differing == .idle, let known = known(of: mac) { differing = known }
                    continue
                }
                if case .idle = status { status = .asking }
                let result = await step(with: mac)
                guard !Task.isCancelled, !isShut() else {
                    if status != .idle { status = .idle }
                    return
                }
                switch result {
                case .success(let step):
                    pauses[mac.token] = nil
                    heard.remove(mac.token)
                    switch step {
                    case .differs(let card): if differing == .idle { differing = .differs(card, id: mac.id, mac: mac.macName) }
                    case .merged, .macJoined, .phoneJoined:
                        // Not `attempt`: this is no edit, and nobody is waiting to hear of a problem.
                        model.reload()
                        model.onChanged()
                        // Joined, this iPhone may have contacts from before that the Mac has not.
                        if step == .phoneJoined || step == .merged { isNews = true }
                    case .nobody, .inStep, .declined: break
                    }
                case .failure(let error):
                    // The lock went on meanwhile, and nobody has told the page.
                    if error as? YapperVault.Failure == .locked { return shut() }
                    switch error as? YapperHandoffClient.Failure {
                    case .unreachable:
                        pause(mac, endsWhenHeard: !heard.contains(mac.token))
                    case .macFailed:
                        pause(mac, endsWhenHeard: false)
                    default:
                        if error is CancellationError { owed.insert(mac.token) }
                    }
                    // Who it was when it last answered still stands.
                    if differing == .idle, let known = known(of: mac) { differing = known }
                }
            }
            guard isNews, round + 1 < Self.rounds else { break }
        }
        guard !isShut() else { return }
        // Unpaired, deleted or settled by hand while the others were asked.
        if case .differs(let theirs, let id, _) = differing,
           !macs().contains(where: { $0.id == id }) || model.hasLoaded && !Self.isConflict(model.snapshot.card, theirs) {
            differing = .idle
        }
        if status != differing { status = differing }
    }

    private func pause(_ mac: YapPairedMac, endsWhenHeard: Bool) {
        pauses[mac.token] = Pause(until: Date().addingTimeInterval(Self.pause), endsWhenHeard: endsWhenHeard)
        owed.insert(mac.token)
    }

    private func step(with mac: YapPairedMac) async -> Result<YapperHandoffClient.Step, Error> {
        let client = client
        let mayGo: @Sendable () async -> Bool = { [weak self] in await self?.mayGo(on: mac) ?? false }
        let work = Task.detached(priority: .utility) { try await client.keepInStep(with: mac, mayGo: mayGo) }
        return await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
    }

    /// Still that pairing, and nothing in the way.
    private func mayGo(on mac: YapPairedMac) -> Bool {
        guard !isShut(), !isBusy() else { return false }
        return macs().contains { $0.id == mac.id && $0.token == mac.token }
    }
}
