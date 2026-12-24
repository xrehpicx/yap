import ActivityKit
import Foundation
import UIKit
import YapCore

/// The Live Activity of a session a paired Mac is running, kept apart from this iPhone's own.
///
/// `YapLiveActivityManager` owns the activity of what this iPhone is doing. This owns the
/// other one, and only ever looks at activities whose attributes say `isRemoteMac`
/// (`YapLiveActivityCoexistence`): starting, updating or ending a Mac's activity never
/// touches a dictation, a meeting or Ambient Listening running here, and none of those
/// touches this.
///
/// It keeps no activity of its own between calls. What exists is asked of ActivityKit each
/// time, so an activity that an earlier launch of Yap started is picked up and updated
/// instead of being left behind or started twice.
@MainActor
final class YapRemoteMacLiveActivityManager {
    private typealias State = YapLiveActivityAttributes.ContentState

    /// How long a state is taken to be current. Yap can only bring it up to date while it
    /// is running, so one that has not been refreshed for this long says so.
    static let freshFor: TimeInterval = 90

    private let launchId = UUID().uuidString
    /// The Mac's activity this manager started, or found left by an earlier launch.
    private var current: Activity<YapLiveActivityAttributes>?
    /// What was last sent and when, so the same state is not sent again every few seconds.
    private var shown: (sessionID: String, state: State, at: Date)?
    /// iOS refused to start an activity (Yap is in the background, outside an App Intent):
    /// it is not asked again before this, or before Yap comes forward or a button is pressed.
    private var startRefusedUntil: Date?
    /// One change at a time.
    private var work: Task<Void, Never>?

    /// How long a refused start is left alone.
    private static let startRetryPause: TimeInterval = 60

    var isAvailable: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    /// Every activity of a paired Mac's session that exists.
    private var activities: [Activity<YapLiveActivityAttributes>] {
        Activity<YapLiveActivityAttributes>.activities.filter(\.attributes.isRemoteMac)
    }

    private func live(_ activity: Activity<YapLiveActivityAttributes>) -> Bool {
        switch activity.activityState {
        case .active, .stale: return true
        default: return false
        }
    }

    /// `remoteSessionId` of the activity that is up; `nil` when there is none. An activity
    /// an earlier launch of Yap started is picked up here instead of being started twice.
    var shownSessionID: String? {
        if current == nil {
            current = activities.first(where: live)
        }
        guard let current, live(current) else { return nil }
        return current.attributes.remoteSessionId
    }

    /// The session whose activity the user swiped away since the last look. Reported once.
    /// An activity this manager ended itself, or one the system ended, is not one of those.
    func takeUserDismissal() -> YapLiveActivityIdentity? {
        guard let dismissed = current, dismissed.activityState == .dismissed else { return nil }
        current = nil
        shown = nil
        return dismissed.attributes.identity
    }

    /// Yap came forward, or one of the activity's buttons is running: a start that iOS
    /// refused a moment ago is allowed now.
    func allowStartNow() {
        startRefusedUntil = nil
    }

    /// Decides and carries out the next step, after whatever was asked before it.
    ///
    /// `decide` runs when its turn comes, not when it is handed over, so it sees what the
    /// step before it left: two looks in quick succession cannot both find "nothing
    /// shown" and start the same activity twice.
    func enqueue(
        _ decide: @escaping @MainActor (YapRemoteMacLiveActivityManager) -> (YapRemoteMacActivityStep, YapLiveActivityContent?)
    ) {
        let previous = work
        work = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            let (step, state) = decide(self)
            await self.perform(step, state: state)
        }
    }

    /// Returns once every change asked for so far has reached ActivityKit.
    func settle() async {
        await work?.value
    }

    private func perform(_ step: YapRemoteMacActivityStep, state: YapLiveActivityContent?) async {
        switch step {
        case .none:
            return
        case .end:
            // Forgotten first: ended from here, it is not one the user swiped away.
            current = nil
            shown = nil
            await endAll(keeping: nil)
        case .start(let session):
            guard let state, isAvailable else { return }
            if let startRefusedUntil, Date() < startRefusedUntil { return }
            do {
                let started = try Activity.request(
                    attributes: YapLiveActivityAttributes(
                        YapLiveActivityIdentity(launchId: launchId, session: session)
                    ),
                    content: Self.content(state),
                    pushType: nil
                )
                current = started
                shown = (session.id, state, Date())
                startRefusedUntil = nil
                yapLog(.island, "remote_activity.start", ["mode": state.mode.rawValue])
                // The activity of the session before this one, on this Mac or another.
                await endAll(keeping: started.id)
            } catch {
                // Not allowed right now: too many activities, or Yap is in the background
                // outside an App Intent. The card in the Ambient tab still shows it, and
                // the activity is started when Yap next comes forward.
                startRefusedUntil = Date().addingTimeInterval(Self.startRetryPause)
                yapLog(.island, "remote_activity.start_failed", ["code": YapDiagnosticLog.code(for: error)])
            }
        case .update(let session):
            guard let state, let current, live(current),
                  YapLiveActivityCoexistence.shows(current.attributes.identity, session: session) else { return }
            // The same state is sent again only to keep it from going stale: an activity
            // that says nothing new for a while is still being looked after.
            if let shown, shown.sessionID == session.id, shown.state == state, current.activityState == .active,
               Date().timeIntervalSince(shown.at) < Self.freshFor / 2 {
                return
            }
            await current.update(Self.content(state))
            if shown?.state.isPrivacyLocked != state.isPrivacyLocked || shown?.state.mode != state.mode
                || shown?.state.isPaused != state.isPaused {
                yapLog(.island, "remote_activity.update", [
                    "mode": state.mode.rawValue,
                    "paused": state.isPaused,
                    "locked": state.isPrivacyLocked
                ])
            }
            shown = (session.id, state, Date())
        }
    }

    private static func content(_ state: YapLiveActivityContent) -> ActivityContent<YapLiveActivityContent> {
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(freshFor))
    }

    /// Ends the Mac activities that are not `kept`. This iPhone's own is never among them.
    private func endAll(keeping kept: String?) async {
        let all = Activity<YapLiveActivityAttributes>.activities
        let ids = YapLiveActivityCoexistence.activitiesToEnd(
            by: .pairedComputer,
            keeping: kept,
            among: all.map { (id: $0.id, identity: $0.attributes.identity) }
        )
        for activity in all where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        if !ids.isEmpty {
            yapLog(.island, "remote_activity.stop", ["count": ids.count])
        }
    }
}

/// Follows what the paired Macs are doing, and carries their controls to them.
///
/// Asks every paired Mac for its session (`YapRemoteMacSessionPoller`) when Yap opens, when
/// it comes forward, every few seconds while it runs, and after each button. What it finds
/// goes three ways: to the card in the Ambient tab (`onChange`), to the Mac's own Live
/// Activity (`YapRemoteMacLiveActivityManager`), and to Quick Catch-Up when this iPhone has
/// nothing of its own to catch up on.
///
/// Privacy Lock is read from the store each time anything is asked or shown: with it on,
/// nothing a Mac heard is decoded, kept, or handed to ActivityKit.
@MainActor
final class YapRemoteMacSessionService {
    /// Every session the paired Macs are running, as the last look found them.
    private(set) var sessions: [YapRemoteMacSession] = []
    /// How every paired Mac stands, in the order they were paired: what the Ambient deck's
    /// device switcher lists. `sessions` has only the ones with something running.
    private(set) var macStatuses: [YapPairedMacLiveStatus] = []
    /// Called when `sessions`, `macStatuses`, or how the featured one stands with its Live Activity, changed
    /// in a way that shows. Not for every answer: a Mac answers every few seconds.
    var onChange: (() -> Void)?
    /// Called after a round in which at least one Mac answered: it is in reach right now.
    var onRoundAnswered: (() -> Void)?
    /// Called with what the Macs of a round said of the Yapper ID on them.
    var onYapperStamps: (([UUID: Int]) -> Void)?

    /// The paired Macs with their tokens, and the order they are asked in.
    var pairedMacs: () -> [YapPairedMac] = { [] }
    var priority: () -> [UUID] = { [] }
    /// The window Quick Catch-Up is set to.
    var catchUpWindow: () -> YapCatchUpWindow = { .fiveMinutes }

    private let store: YapSharedStore
    private let api: YapRemoteMacAPI
    private let poller: YapRemoteMacSessionPoller
    private let activity = YapRemoteMacLiveActivityManager()
    /// Every few seconds on screen; in the background only while a Mac's session is shown.
    private lazy var loop = YapRemoteMacPollLoop(
        isInBackground: { UIApplication.shared.applicationState == .background },
        showsSession: { [weak self] in
            guard let self else { return false }
            return !self.sessions.isEmpty || self.activity.shownSessionID != nil
        },
        unansweredRounds: { [weak self] in self?.unansweredRounds ?? 0 },
        round: { [weak self] in await self?.refresh() }
    )
    private var isRefreshing = false
    private var refreshAgain = false
    /// The session whose activity shows Quick Catch-Up instead of the latest line.
    private var catchUpSessionID: String?
    /// What a Mac wrote for Catch-Up, kept with the session it was for: the status that
    /// comes with the next look has no bullets in it.
    private(set) var catchUpBullets: [String: (bullets: [String], windowMinutes: Int?)] = [:]
    /// Macs that answered `404`: from before the remote session API. Not asked again until then.
    private var unsupportedUntil: [UUID: Date] = [:]
    /// Keeps a paused session's clock where it stood when the pause was first seen.
    private var pauseClock = YapRemoteMacPauseClock()
    /// The newest control of which each Mac's answer is in `sessions`.
    private var lastControl: [UUID: Int] = [:]
    /// Which Macs answered last, and which did not and why.
    private var board = YapPairedMacBoard()
    /// Rounds in a row in which no Mac answered at all. Out of the house, with every Mac
    /// out of reach, there is no point in asking every few seconds.
    private var unansweredRounds = 0

    /// A Mac from before all this is asked again this much later, in case it was updated.
    private static let unsupportedPause: TimeInterval = 10 * 60

    /// - Parameter api: the one `YapSyncManager` streams over, so where a Mac last
    ///   answered is known to both.
    init(store: YapSharedStore, api: YapRemoteMacAPI) {
        self.store = store
        self.api = api
        self.poller = YapRemoteMacSessionPoller(api: api, privacyLocked: { store.loadPrivacyLockEnabled() })
    }

    // MARK: - What Is Shown

    /// The session the card in the Ambient tab is for.
    var featured: YapRemoteMacSession? {
        YapRemoteMacActivityPolicy.featured(in: sessions)
    }

    /// How that session stands with its Live Activity.
    var mirrorState: YapRemoteMacMirrorState? {
        featured.map {
            YapRemoteMacMirrorState.resolve(
                session: $0,
                preference: store.loadRemoteLiveMirrorPreference(),
                activitiesAllowed: activity.isAvailable
            )
        }
    }

    /// Works out how every paired Mac stands, and says so when that shows.
    private func updateMacStatuses() {
        let next = board.statuses(
            of: pairedMacs(),
            sessions: sessions,
            privacyLocked: store.loadPrivacyLockEnabled(),
            transport: { api.lastTransport(for: $0) }
        )
        let looksTheSame = next.count == macStatuses.count
            && zip(next, macStatuses).allSatisfy { $0.showsSame(as: $1) }
        guard !looksTheSame else { return }
        macStatuses = next
        onChange?()
    }

    /// Over Wi-Fi or over Tailscale, as that Mac last answered.
    func transport(for macID: UUID) -> YapComputeTransport? {
        pairedMacs().first { $0.id == macID }.flatMap { api.lastTransport(for: $0) }
    }

    // MARK: - Following the Macs

    /// Yap was opened or came forward: look now, and keep looking.
    func start() {
        // Coming forward is a reason to look now, however quiet the Macs have been, and
        // the moment iOS lets a Live Activity be started.
        unansweredRounds = 0
        activity.allowStartNow()
        // The Macs are listed before the first of them has answered.
        updateMacStatuses()
        if loop.isRunning {
            refreshSoon()
        } else {
            loop.start()
        }
    }

    /// No Mac is paired any more.
    func stop() {
        loop.stop()
    }

    private func refreshSoon() {
        Task { @MainActor [weak self] in
            await self?.refresh()
        }
    }

    /// The Macs worth asking: paired, with a token, and not known to be from before this.
    private func targets(now: Date) -> [YapPairedMac] {
        unsupportedUntil = unsupportedUntil.filter { $0.value > now }
        return pairedMacs().filter { mac in
            !mac.token.isEmpty
                && mac.capabilities?.supportsRemoteSession != false
                && unsupportedUntil[mac.id] == nil
        }
    }

    /// One round of asking, then everything that follows from it.
    func refresh() async {
        guard !isRefreshing else {
            refreshAgain = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if refreshAgain {
                refreshAgain = false
                refreshSoon()
            }
        }
        let now = Date()
        let macs = targets(now: now)
        guard !macs.isEmpty else {
            adopt([])
            updateMacStatuses()
            reconcile()
            return
        }
        // The switch may have been flipped in Settings, in this process or another.
        let preference = store.loadRemoteLiveMirrorPreference()
        let result = await poller.poll(macs: macs, priority: priority(), preference: preference, now: now)
        for (macID, failure) in result.failures where failure == .unsupported {
            unsupportedUntil[macID] = now.addingTimeInterval(Self.unsupportedPause)
        }
        let answered = !result.sessions.isEmpty || !result.idleMacIDs.isEmpty
        unansweredRounds = answered ? 0 : unansweredRounds + 1
        if answered {
            onRoundAnswered?()
        }
        if !result.yapperStamps.isEmpty { onYapperStamps?(result.yapperStamps) }
        if result.preferenceChanged {
            store.saveRemoteLiveMirrorPreference(mergingDismissals(from: result.preference))
        }
        board.note(result, now: now)
        adopt(result.sessions)
        updateMacStatuses()
        reconcile()
        // A button pressed in the background may just have started one: it is followed too.
        if !sessions.isEmpty { loop.start() }
    }

    /// The dismissals the poll just dropped, taken out of what is stored now. The switch
    /// itself is left as the store has it: it may have been flipped while the Macs answered.
    private func mergingDismissals(from polled: YapRemoteLiveMirrorPreference) -> YapRemoteLiveMirrorPreference {
        var stored = store.loadRemoteLiveMirrorPreference()
        stored.dismissedSessionStartedAtByMac = stored.dismissedSessionStartedAtByMac.filter {
            polled.dismissedSessionStartedAtByMac[$0.key] != nil
        }
        return stored
    }

    private func adopt(_ answered: [YapRemoteMacSession]) {
        let found = pauseClock.settle(withoutHiddenWords(answered))
        let ids = Set(found.map(\.id))
        catchUpBullets = catchUpBullets.filter { ids.contains($0.key) }
        if let shown = catchUpSessionID, !ids.contains(shown) {
            catchUpSessionID = nil
        }
        replaceSessions(with: found)
    }

    /// What may be kept of `answered`. Privacy Lock is read now, not when the Macs were
    /// asked: it may have come on while they answered.
    private func withoutHiddenWords(_ answered: [YapRemoteMacSession]) -> [YapRemoteMacSession] {
        let locked = store.loadPrivacyLockEnabled()
        return answered.map { session in
            var kept = session
            kept.status = session.status.presented(privacyLocked: locked)
            return kept
        }
    }

    /// Keeps the newest answers, and says so only when something that is shown changed.
    /// Each is given the symbol its Mac goes by now: the Mac does not know it, this iPhone does.
    private func replaceSessions(with answered: [YapRemoteMacSession]) {
        let macs = pairedMacs()
        let next = answered.map { $0.withIcon(of: macs) }
        let looksTheSame = next.count == sessions.count
            && zip(next, sessions).allSatisfy { $0.showsSame(as: $1) }
        sessions = next
        if !looksTheSame {
            onChange?()
        }
    }

    /// Privacy Lock, the switch in Settings, or a dismissal changed: show it now.
    func settingsChanged() {
        if store.loadPrivacyLockEnabled() {
            // Nothing that was said stays in memory under the lock.
            sessions = withoutHiddenWords(sessions)
            catchUpBullets = [:]
            // Nor in what the poller would bring back if a Mac misses its next answer.
            Task { [poller] in await poller.forgetWords() }
        }
        updateMacStatuses()
        reconcile()
        onChange?()
    }

    /// Another symbol was chosen for a paired Mac, or it was renamed: its card and its
    /// Live Activity show it now, without waiting for the Mac's next answer. The activity
    /// is updated in place; nothing is ended and started again.
    func pairedMacsChanged() {
        defer { updateMacStatuses() }
        guard !sessions.isEmpty else { return }
        replaceSessions(with: sessions)
        reconcile()
    }

    // MARK: - The Live Activity

    /// Brings the Mac's Live Activity in line with what is known: started, updated or ended.
    ///
    /// What to do is worked out when the manager gets to it, from what exists at that
    /// moment. This iPhone's own Live Activity plays no part in it and is never touched.
    private func reconcile() {
        activity.enqueue { [weak self] manager in
            guard let self else { return (.none, nil) }
            // Swiped away on the Lock Screen: that session stays away.
            if let identity = manager.takeUserDismissal(),
               let macID = identity.remoteMacUUID, let sessionID = identity.remoteSessionId {
                self.store.dismissRemoteMacLiveActivity(
                    macID: macID,
                    sessionStartedAt: YapLiveActivityActionCenter.sessionStart(in: sessionID)
                )
                yapLog(.island, "remote_activity.dismissed", ["by": "swipe"])
                self.onChange?()
            }
            let step = YapRemoteMacActivityPolicy.step(
                sessions: self.sessions,
                preference: self.store.loadRemoteLiveMirrorPreference(),
                shownSessionID: manager.shownSessionID,
                activitiesAllowed: manager.isAvailable
            )
            switch step {
            case .start(let session), .update(let session):
                return (step, self.state(for: session))
            case .end, .none:
                return (step, nil)
            }
        }
    }

    /// The activity's state for `session`, with Privacy Lock as it is right now.
    private func state(for session: YapRemoteMacSession) -> YapLiveActivityContent? {
        let locked = store.loadPrivacyLockEnabled()
        var status = session.status.presented(privacyLocked: locked)
        let showsCatchUp = catchUpSessionID == session.id
        if showsCatchUp, !locked, let kept = catchUpBullets[session.id] {
            status.catchUpBullets = kept.bullets
            status.catchUpWindowMinutes = kept.windowMinutes
        }
        return YapLiveActivityContent.remoteMac(
            status,
            privacyLocked: locked,
            showsCatchUp: showsCatchUp,
            catchUpWindow: catchUpWindow(),
            iconSymbolName: session.resolvedIconSymbolName
        )
    }

    /// "Show Live Activity" on the card: the session that was sent away is shown again.
    func showLiveActivity(for session: YapRemoteMacSession) {
        store.restoreRemoteMacLiveActivity(macID: session.macID)
        yapLog(.island, "remote_activity.restored")
        reconcile()
        onChange?()
    }

    /// Sends this session's Live Activity away until that Mac starts another.
    func dismissLiveActivity(macID: UUID, sessionID: String) {
        let startedAt = sessions.first { $0.id == sessionID }?.status.startedAt
            ?? YapLiveActivityActionCenter.sessionStart(in: sessionID)
        store.dismissRemoteMacLiveActivity(macID: macID, sessionStartedAt: startedAt)
        yapLog(.island, "remote_activity.dismissed", ["by": "button"])
        reconcile()
        onChange?()
    }

    // MARK: - Buttons

    /// A button on the Mac's Live Activity or on its card. Returns once the activity
    /// shows what came of it.
    ///
    /// - Parameter sessionID: the session the button was drawn for. A control for a
    ///   session that is over is not sent to whatever that Mac is doing now.
    func perform(_ button: YapRemoteMacActivityButton, macID: UUID, sessionID: String) async {
        // Inside a button's intent iOS allows an activity to be started.
        activity.allowStartNow()
        switch button {
        case .dismiss:
            dismissLiveActivity(macID: macID, sessionID: sessionID)
        case .liveLine:
            if catchUpSessionID == sessionID {
                catchUpSessionID = nil
                reconcile()
            }
        case .catchUp:
            catchUpSessionID = sessionID
            // Bullets nobody may read are not asked for: the activity shows the lock.
            if !hidesWords(of: macID), await sendAction(.catchUp, macID: macID, sessionID: sessionID) == nil {
                // The Mac could not be asked: the line stays, instead of an empty Catch-Up.
                catchUpSessionID = nil
            }
            reconcile()
        case .pause, .resume:
            // The Mac has one action for both, which flips whatever it is doing. A button
            // drawn before the Mac was paused from somewhere else must not undo that.
            let wantsPaused = button == .pause
            if let known = sessions.first(where: { $0.id == sessionID }), known.status.isPaused == wantsPaused {
                yapLog(.sync, "remote.action_already", ["action": button.rawValue])
            } else {
                _ = await sendAction(.togglePause, macID: macID, sessionID: sessionID)
            }
            await refresh()
        case .startMeeting, .markMoment, .stop:
            guard let action = button.action else { return }
            _ = await sendAction(action, macID: macID, sessionID: sessionID)
            // What the Mac is doing now, from the Mac: a meeting it started has a new clock.
            await refresh()
        }
        await activity.settle()
    }

    /// This iPhone's Privacy Lock is on, or that Mac's vault is locked.
    private func hidesWords(of macID: UUID) -> Bool {
        let locked = store.loadPrivacyLockEnabled()
        return sessions.first { $0.macID == macID }?.status.hidesWords(privacyLocked: locked) ?? locked
    }

    /// A control on the Ambient deck, for the Mac it is showing. The Mac need not have
    /// anything running: Listen and Record start something there.
    ///
    /// - Parameter drawn: how the Mac stood on the deck that was pressed.
    func control(
        _ action: YapRemoteMacActionKind, macID: UUID, drawnFor drawn: YapPairedMacState
    ) async -> YapRemoteMacActionOutcome {
        activity.allowStartNow()
        guard let mac = pairedMacs().first(where: { $0.id == macID }), !mac.token.isEmpty else {
            return .failed(.unauthorized)
        }
        if let known = macStatuses.first(where: { $0.macID == macID })?.state,
           !known.stillMeans(action, drawnFor: drawn) {
            yapLog(.sync, "remote.action_already", ["action": action.rawValue])
            return .alreadySo
        }
        let startedAt = Date()
        let outcome: YapRemoteMacActionOutcome
        let generation = poller.beginControl()
        do {
            let answer = try await api.sendRemoteAction(action, to: mac, privacyLocked: store.loadPrivacyLockEnabled())
            board.noteAnswer(from: macID, now: Date())
            if let status = answer.status {
                await note(status, from: mac, generation: generation, keepsCatchUp: false)
            }
            updateMacStatuses()
            outcome = YapRemoteMacActionOutcome(answer: answer)
        } catch {
            outcome = YapRemoteMacActionOutcome(failure: YapMacComputeAPI.failure(for: error), of: action)
        }
        // What was asked and whether it was done. Never anything that was said.
        yapLog(.sync, "remote.deck_action", [
            "action": action.rawValue,
            "ok": outcome == .done,
            "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        refreshSoon()
        return outcome
    }

    /// Sends one control. Returns the Mac's status afterwards, or `nil` when it was not
    /// sent or not answered.
    @discardableResult
    private func sendAction(
        _ action: YapRemoteMacActionKind,
        macID: UUID,
        sessionID: String
    ) async -> YapRemoteMacStatus? {
        guard let mac = pairedMacs().first(where: { $0.id == macID }), !mac.token.isEmpty else { return nil }
        // Pause on a meeting that is already paused would resume it: only what the button
        // said is sent, and only to the session it was drawn for.
        if let known = sessions.first(where: { $0.macID == macID }), known.id != sessionID {
            yapLog(.sync, "remote.action_stale", ["action": action.rawValue])
            return nil
        }
        let startedAt = Date()
        let generation = poller.beginControl()
        do {
            // Privacy Lock as the store has it at the moment of asking: with it on, nothing
            // that was said is decoded from the Mac's answer.
            let answer = try await api.sendRemoteAction(
                action,
                windowMinutes: action == .catchUp ? catchUpWindow().minutes : nil,
                to: mac,
                privacyLocked: store.loadPrivacyLockEnabled()
            )
            // What was asked and what came of it. Never anything that was said.
            yapLog(.sync, "remote.action", [
                "action": action.rawValue,
                "ok": answer.ok,
                "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
            ])
            guard let status = answer.status else { return nil }
            await note(status, from: mac, generation: generation, keepsCatchUp: action == .catchUp)
            return status
        } catch {
            yapLog(.sync, "remote.action_failed", [
                "action": action.rawValue,
                "why": YapMacComputeAPI.failure(for: error).logValue
            ])
            return nil
        }
    }

    /// Takes in a status that came with an answer, between two looks.
    ///
    /// The poller is told as well: were the next look to go unanswered, it would otherwise
    /// go by what the Mac was doing before the control. It also says when the answer is an
    /// old one, to a control sent before another that this Mac has answered already.
    ///
    /// - Parameter generation: the control's number, taken before it was sent.
    private func note(
        _ status: YapRemoteMacStatus, from mac: YapPairedMac, generation: Int, keepsCatchUp: Bool
    ) async {
        // Read before anything is waited for as well: the lock may be off again after.
        let status = status.presented(privacyLocked: store.loadPrivacyLockEnabled())
        // The words of Catch-Up are kept beside the session, not in it.
        var session = YapRemoteMacSession(
            macID: mac.id,
            macName: status.macName.isEmpty ? mac.macName : status.macName,
            status: status
        )
        session.status.catchUpBullets = []
        session.status.catchUp = nil
        let kept = await poller.note(session, generation: generation)
        // From here on nothing waits, so Privacy Lock is as it is when the words are kept.
        //
        // Catch-Up takes the Mac a while, and Mark or Pause may be answered before it. What
        // it wrote is still wanted then, as long as that session is running.
        let isRunning = kept != nil ? status.hasActiveSession : sessions.contains { $0.id == session.id }
        let hidesWords = (kept?.status ?? status).hidesWords(privacyLocked: store.loadPrivacyLockEnabled())
        if keepsCatchUp, isRunning, !hidesWords {
            catchUpBullets[session.id] = (status.catchUpBullets, status.catchUpWindowMinutes)
        }
        // The poller took them in order, but two that were waiting for it may get here in
        // the other one.
        guard let kept, generation >= lastControl[mac.id] ?? 0 else { return }
        lastControl[mac.id] = generation
        var next = sessions.filter { $0.macID != mac.id }
        if kept.status.hasActiveSession {
            next.append(kept)
        }
        replaceSessions(with: pauseClock.settle(withoutHiddenWords(next)))
    }

    // MARK: - Quick Catch-Up From a Mac

    /// Quick Catch-Up of what `macID` heard, for when this iPhone is not listening itself.
    /// `nil` when the Mac could not be asked. With Privacy Lock on nothing is asked for and
    /// the summary that comes back says nothing.
    ///
    /// - Parameter isQuick: what the Mac has in memory, quoted, without having it write anything.
    func catchUp(from macID: UUID, window: YapCatchUpWindow, isQuick: Bool = false) async -> YapCatchUpSummary? {
        guard let mac = pairedMacs().first(where: { $0.id == macID }), !mac.token.isEmpty else { return nil }
        // A Mac whose vault is locked has nothing to send, and is not asked for it.
        if let known = sessions.first(where: { $0.macID == macID }), known.status.vaultLocked {
            return .fromPairedComputer(known.status, computerName: known.macName, window: window, privacyLocked: true)
        }
        let startedAt = Date()
        do {
            let status = try await api.fetchRemoteStatus(
                from: mac,
                windowMinutes: window.minutes,
                includeCatchUp: !isQuick,
                privacyLocked: store.loadPrivacyLockEnabled()
            )
            // How much and by which engine. Never a word of it, and nobody's name.
            yapLog(.sync, "remote.catch_up", [
                "bullets": status.catchUpBullets.count,
                "quick": isQuick,
                "engine": status.catchUp?.engine.rawValue,
                "speakers": status.catchUp?.speakerCount,
                "turns": status.catchUp?.turnCount,
                "missing_s": status.catchUp.map { Int($0.missingSeconds) },
                "locked": status.isPrivacyRedacted,
                "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
            ])
            guard status.hasActiveSession else { return nil }
            return .fromPairedComputer(
                status,
                computerName: status.macName.isEmpty ? mac.macName : status.macName,
                window: window,
                // Read again: the lock may have come on while the Mac was writing.
                privacyLocked: store.loadPrivacyLockEnabled()
            )
        } catch {
            yapLog(.sync, "remote.catch_up_failed", ["why": YapMacComputeAPI.failure(for: error).logValue])
            return nil
        }
    }
}
