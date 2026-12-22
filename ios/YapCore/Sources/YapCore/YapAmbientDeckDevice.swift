import Foundation

// Which device the Ambient deck is showing, and how every paired Mac stands.
//
//   Device      this iPhone, or one of the paired Macs (`YapAmbientDeckDevice`)
//   Board       what each paired Mac last said of itself (`YapPairedMacBoard`), so that all
//               of them have a state and not only the one with a session
//   Controls    what the deck's Listen key and its Record key do for a Mac in that state
//   Outcome     what became of a control, in the few words a toast has room for
//   Edges       whether the deck still fills the top and the foot of the page
//
// Nothing here draws or sends anything, so all of it can be unit tested.

// MARK: - Which Device

/// The device the Ambient deck shows and controls.
///
/// It is not stored: Yap opens on this iPhone. A Listen key left pointing at a Mac from
/// days ago would open a microphone in another room.
public enum YapAmbientDeckDevice: Hashable, Sendable {
    case thisDevice
    /// `YapPairedMac.id`.
    case pairedMac(UUID)

    public var macID: UUID? {
        if case .pairedMac(let id) = self { return id }
        return nil
    }

    /// The same device, or this iPhone when the Mac it names is not paired any more.
    public func resolved(among pairedMacIDs: [UUID]) -> YapAmbientDeckDevice {
        guard let macID else { return .thisDevice }
        return pairedMacIDs.contains(macID) ? self : .thisDevice
    }
}

// MARK: - How a Mac Stands

/// What a paired Mac is doing, as far as this iPhone knows.
public enum YapPairedMacState: String, CaseIterable, Sendable {
    /// Paired, and not asked yet since Yap opened.
    case checking
    /// In reach, with nothing running.
    case standby
    case listening
    /// Ambient Listening is on there, and paused.
    case paused
    case meeting
    case meetingPaused
    /// It does not answer, or answers that it cannot be controlled from here.
    case offline

    public init(session status: YapRemoteMacStatus) {
        switch status.mode {
        case .idle: self = .standby
        case .ambient: self = status.isPaused ? .paused : .listening
        case .meeting: self = status.isPaused ? .meetingPaused : .meeting
        }
    }

    public var label: String {
        switch self {
        case .checking: return "Connecting"
        case .standby: return "Standby"
        case .listening: return "Listening"
        case .paused, .meetingPaused: return "Paused"
        case .meeting: return "Recording"
        case .offline: return "Offline"
        }
    }

    /// Its microphone is on right now.
    public var isLive: Bool {
        self == .listening || self == .meeting
    }

    /// Something is running there, paused or not.
    public var hasSession: Bool {
        isLive || self == .paused || self == .meetingPaused
    }

    public var isMeeting: Bool {
        self == .meeting || self == .meetingPaused
    }

    /// It answered just now, so a control can be sent.
    public var isReachable: Bool {
        self == .standby || hasSession
    }
}

/// One paired Mac as the device switcher lists it and as the deck draws it.
public struct YapPairedMacLiveStatus: Equatable, Identifiable, Sendable {
    /// `YapPairedMac.id`.
    public var macID: UUID
    public var name: String
    /// The symbol the user chose for it, or the one its name suggests.
    public var iconSymbolName: String
    public var state: YapPairedMacState
    /// What it is running. `nil` in standby and offline. Without its words under Privacy Lock.
    public var session: YapRemoteMacSession?
    /// How it was last reached. `nil` until it has answered.
    public var transport: YapComputeTransport?
    /// Why it is offline.
    public var failure: YapComputeFailure?
    /// This iPhone's Privacy Lock was on when this was worked out.
    public var isPrivacyLocked: Bool

    public var id: UUID { macID }

    public init(
        macID: UUID,
        name: String,
        iconSymbolName: String,
        state: YapPairedMacState,
        session: YapRemoteMacSession? = nil,
        transport: YapComputeTransport? = nil,
        failure: YapComputeFailure? = nil,
        isPrivacyLocked: Bool = false
    ) {
        self.macID = macID
        self.name = name
        self.iconSymbolName = iconSymbolName
        self.state = state
        self.session = session
        self.transport = transport
        self.failure = failure
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// Its name without whose it is: "MacBook Pro" for "Raj’s MacBook Pro". The deck has
    /// room for a word or two, and the owner's name is the word that says least.
    public var shortName: String {
        for mark in ["’s ", "'s "] {
            guard let owner = name.range(of: mark) else { continue }
            let rest = name[owner.upperBound...].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return rest }
        }
        return name
    }

    /// Nothing that was said on that Mac is shown here, or asked of it: this iPhone's
    /// Privacy Lock is on, or the Mac's own vault is locked.
    public var hidesWords: Bool {
        isPrivacyLocked || (session?.status.hidesWords(privacyLocked: isPrivacyLocked) ?? false)
    }

    public var isVaultLocked: Bool {
        session?.status.vaultLocked ?? false
    }

    /// The latest line heard there. `nil` when it is hidden, and before the first one.
    public var latestLine: String? {
        hidesWords ? nil : session?.previewLine(privacyLocked: isPrivacyLocked)
    }

    /// Seconds what is running there has been running. Stands still while it is paused.
    public func elapsed(at now: Date) -> TimeInterval {
        session?.elapsed(at: now) ?? 0
    }

    /// What the switcher's menu says beside its name.
    public var stateLabel: String {
        guard state == .offline else { return state.label }
        switch failure {
        case .unsupported: return "Needs Update"
        case .unauthorized: return "Not Paired"
        default: return state.label
        }
    }

    /// What the deck's strip says when there is no line to show.
    public var placeholder: String {
        switch state {
        case .checking: return "Connecting to \(shortName)"
        case .offline:
            switch failure {
            case .unsupported: return "Update Yap on \(shortName) first"
            case .unauthorized: return "Pair \(shortName) again"
            default: return "\(shortName) is out of reach"
            }
        case .standby: return "Tap Listen to start \(shortName)"
        case .listening, .paused, .meeting, .meetingPaused:
            if isPrivacyLocked { return "Hidden by Privacy Lock" }
            if isVaultLocked { return "Locked on \(shortName)" }
            switch state {
            case .paused: return "Listening paused"
            case .meetingPaused: return "Meeting paused"
            default: return "Listening for the first words"
            }
        }
    }

    /// Whether `other` is drawn exactly as this one is. A Mac stamps every answer with its
    /// clock, and that alone is not a change (`YapRemoteMacSession.showsSame`).
    public func showsSame(as other: YapPairedMacLiveStatus) -> Bool {
        switch (session, other.session) {
        case (nil, nil): break
        case (let mine?, let theirs?): guard mine.showsSame(as: theirs) else { return false }
        default: return false
        }
        var mine = self
        var theirs = other
        mine.session = nil
        theirs.session = nil
        return mine == theirs
    }
}

// MARK: - The Board

/// How every paired Mac stood when it was last asked.
///
/// The sessions themselves are the poller's and the service's. This keeps what those leave
/// out: which Macs answered that nothing is running, and which did not answer and why.
public struct YapPairedMacBoard: Equatable, Sendable {
    private enum Reach: Equatable, Sendable {
        case answered(at: Date)
        case failed(YapComputeFailure)
    }

    private var reach: [UUID: Reach] = [:]
    private let grace: TimeInterval

    /// - Parameter grace: how long a Mac in standby that misses an answer still counts as in
    ///   reach, as a session is kept for `YapRemoteMacTiming.sessionGrace`.
    public init(grace: TimeInterval = YapRemoteMacTiming.sessionGrace) {
        self.grace = grace
    }

    /// Takes in one round of asking.
    public mutating func note(_ result: YapRemoteMacPollResult, now: Date) {
        for id in result.idleMacIDs { reach[id] = .answered(at: now) }
        for session in result.sessions where !session.isStale { reach[session.macID] = .answered(at: now) }
        for (id, failure) in result.failures {
            // One answer lost on the way is not a Mac gone offline.
            if YapRemoteMacSessionSelector.isPassing(failure),
               case .answered(let at)? = reach[id], now.timeIntervalSince(at) <= grace {
                continue
            }
            reach[id] = .failed(failure)
        }
    }

    /// `macID` answered between two rounds, to a control.
    public mutating func noteAnswer(from macID: UUID, now: Date) {
        reach[macID] = .answered(at: now)
    }

    /// Every paired Mac, in the order of `macs`.
    ///
    /// - Parameters:
    ///   - sessions: what is running, as the service holds it.
    ///   - privacyLocked: this iPhone's Privacy Lock, as the store has it right now. With
    ///     it on, no session handed on has a word in it.
    public func statuses(
        of macs: [YapPairedMac],
        sessions: [YapRemoteMacSession],
        privacyLocked: Bool,
        transport: (YapPairedMac) -> YapComputeTransport? = { _ in nil }
    ) -> [YapPairedMacLiveStatus] {
        macs.map { mac in
            var status = YapPairedMacLiveStatus(
                macID: mac.id,
                name: mac.macName,
                iconSymbolName: mac.resolvedIconSymbolName,
                state: .checking,
                transport: transport(mac),
                isPrivacyLocked: privacyLocked
            )
            if mac.token.isEmpty {
                status.state = .offline
                status.failure = .unauthorized
            } else if var session = sessions.first(where: { $0.macID == mac.id && $0.status.hasActiveSession }) {
                session.status = session.status.presented(privacyLocked: privacyLocked)
                status.session = session
                status.state = YapPairedMacState(session: session.status)
            } else if mac.capabilities?.supportsRemoteSession == false {
                status.state = .offline
                status.failure = .unsupported
            } else {
                switch reach[mac.id] {
                case .answered: status.state = .standby
                case .failed(let failure):
                    status.state = .offline
                    status.failure = failure
                case nil: break
                }
            }
            return status
        }
    }
}

// MARK: - The Deck's Controls

public extension YapPairedMacState {
    /// What the deck's round Listen key does for a Mac in this state, or `nil` where there is
    /// nothing it could do.
    ///
    /// Paused Ambient Listening is resumed by it. A paused meeting is resumed by the Record
    /// key, which is the meeting's own, and stopped by this one.
    var listenAction: YapRemoteMacActionKind? {
        switch self {
        case .standby: return .startAmbient
        case .paused: return .togglePause
        case .listening, .meeting, .meetingPaused: return .stopSession
        case .checking, .offline: return nil
        }
    }

    var listenTitle: String {
        switch self {
        case .paused: return "Resume"
        case .listening, .meeting, .meetingPaused: return "Stop"
        case .standby, .checking, .offline: return "Listen"
        }
    }

    /// What the deck's Record key does: starts a meeting, or pauses and resumes the one
    /// that is running.
    var recordAction: YapRemoteMacActionKind? {
        switch self {
        case .standby, .listening, .paused: return .startMeeting
        case .meeting, .meetingPaused: return .togglePause
        case .checking, .offline: return nil
        }
    }

    var recordTitle: String {
        switch self {
        case .meeting: return "Pause"
        case .meetingPaused: return "Resume"
        default: return "Record"
        }
    }

    var canMark: Bool {
        isLive
    }

    /// Quick Catch-Up needs something to catch up on.
    var canCatchUp: Bool {
        hasSession
    }

    /// `action`, sent for a deck that showed `drawn`, still means what the user pressed now
    /// that the Mac is in this state. Its pause is one action for both ways: sent to a Mac
    /// that was paused from its own menu a moment ago, "Pause" would resume it.
    func stillMeans(_ action: YapRemoteMacActionKind, drawnFor drawn: YapPairedMacState) -> Bool {
        switch action {
        case .togglePause: return self == drawn
        case .stopSession: return isMeeting == drawn.isMeeting && hasSession
        case .startAmbient: return !hasSession
        case .startMeeting: return !isMeeting
        case .markMoment, .catchUp: return hasSession
        }
    }
}

/// What became of a control sent to a paired Mac.
public enum YapRemoteMacActionOutcome: Equatable, Sendable {
    case done
    /// It was so already: nothing was sent.
    case alreadySo
    /// The Mac heard it and did not do it. Its own reason, when it gave one.
    case declined(String?)
    /// The Mac runs a Yap from before this control.
    case unsupported
    case failed(YapComputeFailure)

    /// Reads a failure of `action`. A Mac refuses an action it has never heard of with a
    /// plain `400` ("Unknown action"), and one from before all remote control with `404`.
    public init(failure: YapComputeFailure, of action: YapRemoteMacActionKind) {
        switch failure {
        case .unsupported: self = .unsupported
        case .server(400) where action == .startAmbient: self = .unsupported
        default: self = .failed(failure)
        }
    }

    public init(answer: YapRemoteMacActionResponse) {
        self = answer.ok ? .done : .declined(answer.message)
    }

    /// The longest reason of a Mac's own that a toast shows.
    public static let longestReason = 48

    /// What a toast says of it. `nil` where the deck itself shows what happened.
    public func toast(for action: YapRemoteMacActionKind, macName: String) -> String? {
        switch self {
        case .done:
            return action == .markMoment ? "Moment Marked" : nil
        case .alreadySo:
            return nil
        case .declined(let reason):
            let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return reason.isEmpty || reason.count > Self.longestReason ? "\(macName) couldn’t do that" : reason
        case .unsupported:
            return "Update Yap on \(macName) first"
        case .failed(.unauthorized):
            return "Pair \(macName) again"
        case .failed(.busy):
            return "\(macName) is busy"
        case .failed(.unreachable), .failed(.timeout):
            return "\(macName) didn’t answer"
        case .failed:
            return "\(macName) couldn’t do that"
        }
    }
}

// MARK: - The Edges of the Page

/// Whether the deck still fills the top and the foot of the page it opens. The bars there
/// are the housing's while it does, and the system's once it has scrolled away.
///
/// Two booleans and nothing finer: a view that watches these is drawn again twice in a
/// whole scroll, not once a frame.
public struct YapDeckEdges: Equatable, Sendable {
    /// The housing is under the navigation bar.
    public var coversTop: Bool
    /// The housing reaches down to the tab bar.
    public var coversBottom: Bool

    public init(coversTop: Bool = true, coversBottom: Bool = true) {
        self.coversTop = coversTop
        self.coversBottom = coversBottom
    }

    /// How much of the housing may be left under the navigation bar when the bar lets go.
    public static let topSlack = 12.0
    /// How far the deck may have come up off the tab bar before the bar lets go.
    public static let bottomSlack = 12.0

    /// - Parameters:
    ///   - offset: how far the page is scrolled. Negative while it is pulled down.
    ///   - viewport: the height of the page between the bars.
    ///   - deckHeight: the height of the deck without its lip. Zero until it has been
    ///     measured, which reads as a deck that fills the page: that is how a page opens.
    ///   - lip: the rounded foot of the housing under the deck, behind the tab bar at rest.
    public init(offset: Double, viewport: Double, deckHeight: Double, lip: Double = 0) {
        guard deckHeight > 0, viewport > 0, offset.isFinite else {
            self.init()
            return
        }
        self.init(
            coversTop: deckHeight + lip - offset > Self.topSlack,
            coversBottom: deckHeight - offset > viewport - Self.bottomSlack
        )
    }
}
