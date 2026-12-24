import Foundation

// Remote: a paired iPhone watches the meeting or Ambient session on this Mac and steers it. It
// can start a meeting or turn Always-On Ambient on, stop the session, pause it, mark a moment,
// and ask what was just said.
// What was said is the one thing here worth keeping to this Mac: while the Ambient Vault is on,
// no line and no catch-up leaves it, and nothing that would read one is even asked.
// Reach, which hands over the text selected on this Mac, is in `PhoneSyncSelection.swift`.

// MARK: - Wire types (shared with the iPhone's `YapPeerSyncClient`)

enum PhoneSyncRemoteRoute {
    static let status = "/v1/remote/status"
    static let action = "/v1/remote/action"
    static let selection = "/v1/remote/selection"

    static func isRemote(_ path: String) -> Bool {
        path == status || path == action || path == selection
    }
}

/// What this Mac is recording.
enum PhoneSyncRemoteMode: String, Codable, CaseIterable, Sendable {
    case idle
    /// Always-On Ambient is on, listening or paused.
    case ambient
    case meeting
}

/// `GET /v1/remote/status`, and `status` in a `/v1/remote/action` reply.
struct PhoneSyncRemoteStatus: Codable, Equatable, Sendable {
    /// The same as `macId` in `/v1/pair` and `/v1/sync`.
    var macId: String
    var macName: String
    /// `idle`, `ambient` or `meeting`.
    var mode: String
    var isPaused: Bool
    /// When the meeting or the open Ambient episode started, in seconds since 1970.
    var startedAt: Double?
    var markCount: Int
    /// The Ambient Vault is on. `recentLine` is then nil and `catchUpBullets` empty, always.
    var vaultLocked: Bool
    /// The last thing said. Nil while idle, while locked, and before anyone has spoken.
    var recentLine: String?
    /// 5, 10 or 15.
    var catchUpWindowMinutes: Int
    var catchUpBullets: [String]
    /// The Catch-Up as a card, with who said what, who wrote it and what it was made of. Left out,
    /// not null, when there is none: always while the vault is on. An iPhone from before it reads
    /// `catchUpBullets` and passes over this.
    var catchUp: YapCatchUpDigest?
    var updatedAt: Double
    /// Another number than last time: the iPhone is to look at the Yapper ID here
    /// (`YapperHandoffHost.stamp`). It says nothing else. Left out when there is nothing to say.
    var yapperStamp: Int?

    /// Writes `startedAt` and `recentLine` as `null` rather than leaving them out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(macId, forKey: .macId)
        try c.encode(macName, forKey: .macName)
        try c.encode(mode, forKey: .mode)
        try c.encode(isPaused, forKey: .isPaused)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(markCount, forKey: .markCount)
        try c.encode(vaultLocked, forKey: .vaultLocked)
        try c.encode(recentLine, forKey: .recentLine)
        try c.encode(catchUpWindowMinutes, forKey: .catchUpWindowMinutes)
        try c.encode(catchUpBullets, forKey: .catchUpBullets)
        try c.encodeIfPresent(vaultLocked ? nil : catchUp, forKey: .catchUp)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(yapperStamp, forKey: .yapperStamp)
    }
}

/// What an iPhone may ask of the session on this Mac.
enum PhoneSyncRemoteAction: String, CaseIterable, Sendable {
    /// Starts a meeting, pausing Ambient for it as starting one on this Mac does. Asked again
    /// during a meeting it changes nothing.
    case startMeeting
    /// Turns Always-On Ambient on, or resumes it when it is paused. Already listening, it changes
    /// nothing. Declined during a meeting, which it never interrupts.
    case startAmbient
    /// Stops the meeting, or turns Always-On Ambient off.
    case stopSession
    /// Pauses or resumes the meeting, or mutes and unmutes Ambient.
    case togglePause
    /// Bookmarks this moment of the meeting, or pins what Ambient just heard.
    case markMoment
    /// A fresh Quick Catch-Up of the last 5, 10 or 15 minutes.
    case catchUp
}

/// `POST /v1/remote/action` body.
struct PhoneSyncRemoteActionRequest: Decodable, Equatable, Sendable {
    var action: String
    /// 5, 10 or 15. Only `catchUp` reads it; left out, it is 5.
    var windowMinutes: Int?
}

/// `POST /v1/remote/action` reply, always 200 for an action this Mac knows: declining is an
/// answer, with `ok` false and why in `message`.
struct PhoneSyncRemoteActionResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var message: String?
    var status: PhoneSyncRemoteStatus

    /// Writes `message` as `null` rather than leaving it out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(message, forKey: .message)
        try c.encode(status, forKey: .status)
    }
}

// MARK: - The app's side

/// The session on this Mac, without a word of what was said in it.
struct PhoneSyncRemoteSession: Equatable, Sendable {
    var mode = PhoneSyncRemoteMode.idle
    var isPaused = false
    var startedAt: Date?
    var markCount = 0
    /// The Ambient Vault is on. Until the app says otherwise it is, and nothing said is sent.
    var vaultLocked = true
}

/// What became of an action.
struct PhoneSyncRemoteOutcome: Equatable, Sendable {
    var ok: Bool
    var message: String?
}

/// What was just said: the last line and a Catch-Up, or neither while the vault is on.
struct PhoneSyncRemoteRecap: Equatable, Sendable {
    var recentLine: String?
    var bullets: [String] = []
    /// The same with who said what. Nil when nothing was said.
    var catchUp: YapCatchUpDigest?
    /// The vault was on when this was gathered, so it holds nothing.
    var vaultLocked = false

    static let locked = PhoneSyncRemoteRecap(vaultLocked: true)
}

/// How much work a recap may take.
enum PhoneSyncRemoteDepth: Equatable, Sendable {
    /// What the live session already holds in memory. No disk, no recognizer, no LLM: cheap
    /// enough to ask for every few seconds.
    case live
    /// This Mac's whole Quick Catch-Up: audio Ambient has not transcribed yet is recognized,
    /// and a model on this Mac writes the card. Runs in the one compute slot.
    case full
}

/// The app's side of Remote, as closures, so a test drives the engine with a session of its
/// own. Until the app supplies the real thing there is no session, the vault counts as on,
/// and no action does anything.
struct PhoneSyncRemoteHost {
    var session: () async -> PhoneSyncRemoteSession = { PhoneSyncRemoteSession() }
    /// Carries out every action but `catchUp` on the real meeting and Ambient controllers.
    /// `catchUp` never reaches it: the engine answers that.
    var perform: @MainActor (PhoneSyncRemoteAction) async -> PhoneSyncRemoteOutcome = { _ in
        PhoneSyncRemoteOutcome(ok: false, message: "Remote control is not available on this Mac.")
    }
    /// What was said in the last `window`. Never asked while `session` says the vault is on.
    var recap: (QuickRecapWindow, PhoneSyncRemoteDepth) async -> PhoneSyncRemoteRecap = { _, _ in .locked }
}

// MARK: - Turning Ambient on

/// Decides what `startAmbient` does, with the app's side as closures, so a test drives the very
/// decisions the app makes. It says ok only once Ambient has the microphone (or is on and waiting
/// for it, as it does on this Mac). When it says no, Ambient is left as it was found: an iPhone
/// told that nothing started must not have a Mac that starts listening later.
struct PhoneSyncRemoteAmbientStart {
    static let meetingIsRecording = "A meeting is already recording."
    static let yapIsOff = "Yap is switched off on this Mac."
    static let needsMicrophoneAccess = "Yap needs microphone access on this Mac."
    static let noMicrophone = "No microphone is available on this Mac."
    static let changedOnThisMac = "Ambient was paused or turned off on this Mac."

    var isMeetingRecording: @MainActor () -> Bool
    /// Yap itself is switched off, and Ambient with it, whatever its own switch says.
    var isYapOff: @MainActor () -> Bool
    var hasMicrophoneAccess: @MainActor () -> Bool
    /// What Ambient is doing, once everything asked of it so far has taken effect.
    var listening: () async -> AmbientRecordingController.Listening
    /// The Always-On Ambient switch.
    var setEnabled: @MainActor (Bool) -> Void
    /// Takes Privacy Mute off, remembering it.
    var liftMute: @MainActor () -> Void
    /// Puts that mute back, unless Ambient was muted or unmuted on this Mac since. That is looked
    /// at as it is put back, never here: what `listening` said may be out of date by then.
    var restoreMute: @MainActor () -> Void

    @MainActor
    func run() async -> PhoneSyncRemoteOutcome {
        func done(_ message: String) -> PhoneSyncRemoteOutcome { PhoneSyncRemoteOutcome(ok: true, message: message) }
        func declined(_ message: String) -> PhoneSyncRemoteOutcome { PhoneSyncRemoteOutcome(ok: false, message: message) }

        let before = await listening()
        // Asked after the wait, and nothing is waited for between these and the change below: a
        // meeting that began meanwhile keeps the microphone.
        if isMeetingRecording() { return declined(Self.meetingIsRecording) }
        if isYapOff() { return declined(Self.yapIsOff) }
        guard hasMicrophoneAccess() else { return declined(Self.needsMicrophoneAccess) }

        if before.isEnabled, !before.isMuted {
            return done(before.microphone == .open ? "Ambient is already listening." : "Ambient is already on.")
        }
        // Unmuted first: a mute left from before Ambient was switched off would otherwise have it
        // come on deaf, and the microphone is opened once, not twice.
        if before.isMuted { liftMute() }
        if !before.isEnabled { setEnabled(true) }

        /// Ambient as it was found: its switch, its mute, and a snooze that still ends when it was to.
        func putBack() {
            if !before.isEnabled { setEnabled(false) }
            if before.isMuted { restoreMute() }
        }

        let after = await listening()
        // Asked again, before anything is read into `after`: a meeting may have begun during that
        // wait too. It keeps the microphone, and Ambient must not come on once it ends.
        if isMeetingRecording() {
            putBack()
            return declined(Self.meetingIsRecording)
        }
        guard after.isEnabled, !after.isMuted else { return declined(Self.changedOnThisMac) }
        switch after.microphone {
        case .open:
            return done(before.isEnabled ? "Ambient resumed." : "Ambient started.")
        case .waiting:
            return done("Ambient is on and waiting for the microphone.")
        case .unavailable:
            putBack()
            return declined(Self.noMicrophone)
        }
    }
}

// MARK: - What may leave this Mac

enum PhoneSyncRemote {
    static let maxBullets = 6
    static let maxBulletCharacters = 400
    static let maxLineCharacters = 500
    static let maxMessageCharacters = 200

    /// `a=1&b=2` as a dictionary. The first of a repeated name wins.
    static func query(_ raw: String?) -> [String: String] {
        guard let raw, !raw.isEmpty else { return [:] }
        var values: [String: String] = [:]
        for pair in raw.split(separator: "&", omittingEmptySubsequences: true).prefix(16) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = parts.first.map(String.init)?.removingPercentEncoding, !name.isEmpty else { continue }
            let value = parts.count > 1 ? String(parts[1]).removingPercentEncoding ?? "" : ""
            if values[name] == nil { values[name] = value }
        }
        return values
    }

    /// The window asked for: 5 when none was, nil for anything that is not 5, 10 or 15.
    static func window(_ raw: String?) -> QuickRecapWindow? {
        guard let raw else { return .five }
        guard raw.count <= 2, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let minutes = Int(raw) else {
            return nil
        }
        return QuickRecapWindow(rawValue: minutes)
    }

    /// The window a status request asks for. The iPhone writes `windowMinutes`, the name the
    /// body of an action uses; `window` is taken too. 5 when neither is there. Nil when either
    /// is not 5, 10 or 15, or when both are there and are not the same.
    static func window(in query: [String: String]) -> QuickRecapWindow? {
        guard let long = window(query["windowMinutes"]), let short = window(query["window"]) else { return nil }
        if query["windowMinutes"] != nil, query["window"] != nil, long != short { return nil }
        return query["windowMinutes"] != nil ? long : short
    }

    /// A switch in a query: `true`, `1` or `yes`, and `false`, `0` or `no`, in any case. Off when
    /// it is left out. Nil for anything else, which is not guessed at.
    static func flag(_ raw: String?) -> Bool? {
        guard let raw else { return false }
        switch raw.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    /// One line fit to send: no control characters, no blank edges, bounded. Nil when empty.
    static func line(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let flattened = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let cleaned = PhoneSyncText.clean(flattened, limit: limit)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func bullets(_ raw: [String]) -> [String] {
        Array(raw.compactMap { line($0, limit: maxBulletCharacters) }.prefix(maxBullets))
    }

    /// The status to send. This is the one place a line or a bullet is put into a reply, and it
    /// puts none in while the vault is on or nothing is being recorded, whatever it was handed.
    static func status(
        macId: String, macName: String, session: PhoneSyncRemoteSession, recap: PhoneSyncRemoteRecap?,
        window: QuickRecapWindow, now: Date
    ) -> PhoneSyncRemoteStatus {
        let locked = session.vaultLocked || recap?.vaultLocked == true
        let shows = !locked && session.mode != .idle
        var startedAt: Double?
        if session.mode != .idle, let started = session.startedAt?.timeIntervalSince1970, started.isFinite, started > 0 {
            startedAt = started
        }
        return PhoneSyncRemoteStatus(
            macId: macId, macName: macName, mode: session.mode.rawValue,
            isPaused: session.mode != .idle && session.isPaused, startedAt: startedAt,
            markCount: session.mode == .idle ? 0 : max(0, session.markCount), vaultLocked: locked,
            recentLine: shows ? line(recap?.recentLine, limit: maxLineCharacters) : nil,
            catchUpWindowMinutes: window.rawValue, catchUpBullets: shows ? bullets(recap?.bullets ?? []) : [],
            catchUp: shows ? recap?.catchUp?.bounded() : nil,
            updatedAt: now.timeIntervalSince1970)
    }
}

// MARK: - Recaps from this Mac's Quick Catch-Up

/// Builds what Remote says was just said out of the Quick Catch-Up engine this Mac already has.
enum PhoneSyncRemoteRecapEngine {
    static let llmRequestGroup = "phone-remote-recap"

    /// The last thing somebody said. A photo an iPhone sent is not somebody speaking.
    static func recentLine(in turns: [QuickRecapTurn]) -> String? {
        guard let turn = turns.last(where: { !$0.isSyncedMedia }) else { return nil }
        return QuickRecapSummarizer.clipText(turn.text, maxChars: 280)
    }

    /// What the live meeting and the open Ambient episode hold in memory right now: the last
    /// line, and bullets picked out of the turns as they are. Nothing is read from disk,
    /// recognized or sent to a model. With the vault on, nothing is read at all.
    static func live(
        window: QuickRecapWindow, now: Date = Date(), activeMeeting: LiveMeetingRecapInput?,
        liveAmbient: LiveAmbientRecapInput?, ambientVaultEnabled: Bool
    ) -> PhoneSyncRemoteRecap {
        guard !ambientVaultEnabled, liveAmbient?.isVaultLocked != true else { return .locked }
        let turns = QuickRecapCollector.collectTurns(
            windowSeconds: window.seconds, now: now, activeMeeting: activeMeeting, liveAmbient: liveAmbient,
            ambientVaultEnabled: false, scansSavedSessions: false
        ).turns
        let snapshot = QuickRecapCollector.makeSnapshot(
            window: window, now: now, turns: turns, lockedAmbientCount: 0, ambientIsEnabled: liveAmbient?.isEnabled ?? false,
            activeMeetingSessionId: activeMeeting?.sessionId, meetingIsRecording: activeMeeting != nil)
        guard case .ready(let summary) = QuickRecapSummarizer.quick(snapshot, now: now).state else { return PhoneSyncRemoteRecap() }
        return PhoneSyncRemoteRecap(recentLine: recentLine(in: turns), bullets: summary.bullets, catchUp: summary.digest)
    }

    /// How long an iPhone waits for its answer, less the way there and back. What is not written
    /// by then is quoted.
    static let answerSeconds: TimeInterval = 17
    /// How much of that may go into recognizing what Ambient has not transcribed yet.
    static let tailSeconds: TimeInterval = 6

    /// The whole Quick Catch-Up of `snapshot`: cached, written by a model on this Mac, or picked out
    /// of the turns when none has anything to say in time. `vaultLocked` is asked again after the
    /// work, which takes seconds: a vault switched on meanwhile is honored.
    static func full(
        _ snapshot: QuickRecapActivitySnapshot, summarizer: QuickRecapSummarizer, timeout: TimeInterval = answerSeconds,
        vaultLocked: () async -> Bool
    ) async -> PhoneSyncRemoteRecap {
        guard !(await vaultLocked()) else { return .locked }
        let result = await summarizer.summarize(snapshot, timeout: timeout)
        guard !Task.isCancelled, !(await vaultLocked()) else { return .locked }
        switch result.state {
        case .locked:
            return .locked
        case .empty:
            return PhoneSyncRemoteRecap()
        case .ready(let summary):
            return PhoneSyncRemoteRecap(
                recentLine: recentLine(in: snapshot.turns), bullets: summary.bullets, catchUp: summary.digest)
        }
    }

    /// Does `work` only while the vault is off, and keeps what it made only if the vault was
    /// still off when it was done. The vault is asked before anything is read, recognized or
    /// summarized, and again afterwards: switched on at any moment in between, what was gathered
    /// is dropped here and `locked` is all that is handed on.
    static func unlessLocked<Gathered>(
        _ vaultLocked: () async -> Bool, locked: @autoclosure () -> Gathered, _ work: () async -> Gathered
    ) async -> Gathered {
        guard !(await vaultLocked()) else { return locked() }
        let gathered = await work()
        guard !(await vaultLocked()) else { return locked() }
        return gathered
    }

    /// Leave to tell an iPhone what was said. None while Ambient is muted for privacy or something is
    /// still being erased, and the first mute, lock or Forget after it was given takes it back for good.
    static func pass(ambient: AmbientRecordingController, epoch: MacPrivacyEpoch) -> MacPrivacyPass? {
        MacPrivacyPass(
            privacy: {
                MacSystemPrivacy(
                    privacyLocked: ambient.isPrivacyMutedOrAboutToBe || ambient.isForgetting, vaultLocked: false, macLocked: false)
            }, epoch: { epoch.count })
    }

    /// Does `work` only with a pass, and keeps what it made only while the pass is good. Otherwise the
    /// iPhone is told nothing, and not that the vault is on, which it need not be.
    static func unlessWithdrawn(
        _ pass: MacPrivacyPass?, _ work: (MacPrivacyPass) async -> PhoneSyncRemoteRecap
    ) async -> PhoneSyncRemoteRecap {
        guard let pass else { return PhoneSyncRemoteRecap() }
        let recap = await work(pass)
        return pass.isValid ? recap : PhoneSyncRemoteRecap()
    }

    /// A snapshot with nothing in it: what a catch-up for an iPhone is made of once the vault
    /// is on.
    static func withheld(_ window: QuickRecapWindow, now: Date = Date()) -> QuickRecapActivitySnapshot {
        QuickRecapCollector.makeSnapshot(
            window: window, now: now, turns: [], lockedAmbientCount: 0, ambientIsEnabled: false,
            activeMeetingSessionId: nil, meetingIsRecording: false)
    }

    /// The local LLM for a catch-up an iPhone asked for: the same request Quick Catch-Up makes
    /// on this Mac, but behind everything this Mac asks for itself.
    static let localComplete: CatchUpLocalEngine.Completion = CatchUpLocalEngine.shared(
        priority: PhoneSyncComputePipeline.llmPriority, requestGroup: llmRequestGroup, maxStartSeconds: 6)
}

// MARK: - The endpoints

extension PhoneSyncEngine {
    private static let remoteBusy = "This Mac is busy right now. Try again in a moment."
    private static let remoteIdle = "Nothing is being recorded on this Mac."
    private static let remoteLocked = "The Ambient Vault is on, so this Mac keeps what was said to itself."

    private struct RemoteReading {
        var status: PhoneSyncRemoteStatus
        var session: PhoneSyncRemoteSession
        /// A full catch-up was asked for and this Mac was too busy for it.
        var declinedFull = false
    }

    /// The session as it is now, and what was said in it when that may be told. With the vault
    /// on or nothing recording, `recap` is not asked: nothing is read that would not be sent.
    /// A recap takes a moment, and a whole catch-up seconds, so the session is asked again once
    /// the recap is in hand: a vault switched on meanwhile means the recap is dropped here, and
    /// the reply is made from the session as it is afterwards, never as it was before.
    private func readRemote(window: QuickRecapWindow, depth: PhoneSyncRemoteDepth) async -> RemoteReading {
        let remote = host.remote
        var session = await remote.session()
        var recap: PhoneSyncRemoteRecap?
        var declinedFull = false
        if !session.vaultLocked, session.mode != .idle {
            if depth == .full {
                recap = await fullRemoteRecap(window: window)
                declinedFull = recap == nil
            }
            // Too busy for the whole catch-up, or not asked for it: what is already in memory.
            if recap == nil { recap = await remote.recap(window, .live) }
            // Asked every few seconds while an iPhone watches: the bullets do, without the card and
            // every turn it was made of.
            if depth == .live { recap?.catchUp = nil }
            session = await remote.session()
            // Locked while the recap was gathered: not a word of it goes any further.
            if session.vaultLocked || recap?.vaultLocked == true { recap = .locked }
        }
        let status = PhoneSyncRemote.status(
            macId: macId, macName: macName, session: session, recap: recap, window: window, now: host.now())
        return RemoteReading(status: status, session: session, declinedFull: declinedFull)
    }

    /// This Mac's whole Quick Catch-Up, in the one compute slot: it waits its turn behind a
    /// dictation on this Mac, never runs beside an iPhone's take, and is stopped the moment a
    /// dictation starts here. Nil when this Mac had no time for it.
    private func fullRemoteRecap(window: QuickRecapWindow) async -> PhoneSyncRemoteRecap? {
        guard let id = await admitCompute(.recap) else {
            Log.info("phone sync: remote catch-up declined (busy)")
            return nil
        }
        let remote = host.remote
        switch await runCompute(id, { _ in await remote.recap(window, .full) }) {
        case .finished(let recap):
            return recap
        case .interrupted:
            Log.info("phone sync: remote catch-up \(Self.interruption())")
            return nil
        case .failed(let error):
            Log.info("phone sync: remote catch-up failed (\(type(of: error)))")
            return nil
        }
    }

    /// `GET /v1/remote/status?windowMinutes=5|10|15&includeCatchUp=true|false` from a paired
    /// iPhone, which is how `YapRemoteMacAPI.statusRequest` writes it. `window` is taken for
    /// `windowMinutes`, and `1`, `yes`, `0` and `no` for the switch.
    func remoteStatus(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let query = PhoneSyncRemote.query(request.query)
        guard let window = PhoneSyncRemote.window(in: query) else {
            return .error(400, "windowMinutes must be 5, 10 or 15")
        }
        guard let includeCatchUp = PhoneSyncRemote.flag(query["includeCatchUp"]) else {
            return .error(400, "includeCatchUp must be true or false")
        }
        var status = await readRemote(window: window, depth: includeCatchUp ? .full : .live).status
        if authenticate(request)?.canCarryYapperID == true { status.yapperStamp = host.yapperID?.stamp() }
        return .json(200, status)
    }

    /// `POST /v1/remote/action` from a paired iPhone.
    func remoteAction(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncRemoteActionRequest.self, from: request.body) else {
            return .error(400, "Invalid JSON body")
        }
        guard let action = PhoneSyncRemoteAction(rawValue: body.action) else {
            return .error(400, "Unknown action")
        }
        var window = QuickRecapWindow.five
        if let minutes = body.windowMinutes {
            guard let asked = QuickRecapWindow(rawValue: minutes) else {
                return .error(400, "windowMinutes must be 5, 10 or 15")
            }
            window = asked
        }

        var outcome: PhoneSyncRemoteOutcome
        let reading: RemoteReading
        if action == .catchUp {
            reading = await readRemote(window: window, depth: .full)
            if reading.status.vaultLocked {
                outcome = PhoneSyncRemoteOutcome(ok: false, message: Self.remoteLocked)
            } else if reading.session.mode == .idle {
                outcome = PhoneSyncRemoteOutcome(ok: false, message: Self.remoteIdle)
            } else if reading.declinedFull {
                outcome = PhoneSyncRemoteOutcome(ok: false, message: Self.remoteBusy)
            } else if reading.status.catchUpBullets.isEmpty {
                outcome = PhoneSyncRemoteOutcome(ok: true, message: "Nothing was said in the last \(window.longLabel).")
            } else {
                outcome = PhoneSyncRemoteOutcome(ok: true, message: nil)
            }
        } else {
            outcome = await host.remote.perform(action)
            reading = await readRemote(window: window, depth: .live)
        }
        outcome.message = PhoneSyncRemote.line(outcome.message, limit: PhoneSyncRemote.maxMessageCharacters)
        // What was asked and whether it was done. Never a word of what anyone said.
        Log.info("phone sync: remote \(action.rawValue) (\(outcome.ok ? "done" : "declined"))")
        return .json(200, PhoneSyncRemoteActionResponse(ok: outcome.ok, message: outcome.message, status: reading.status))
    }
}
