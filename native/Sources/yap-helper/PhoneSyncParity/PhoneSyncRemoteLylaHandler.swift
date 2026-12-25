import CryptoKit
import Foundation

// `POST /v1/remote/lyla`: a command spoken to an iPhone, carried out on this Mac by LYLA's computer
// control. `LylaSafetyGate` decides, as it does for a command spoken here. What it wants
// confirmed is not done: the iPhone gets a token instead, and the action is done only when the
// same iPhone sends the same command back with it, once, within ten seconds, while the window
// it was meant for is still in front.

// MARK: - Wire types

struct PhoneSyncLylaRequest: Decodable, Equatable, Sendable {
    var requestId: String?
    var command: String
    /// From the reply that asked for confirmation. `command` has to be the same as it was then.
    var confirmationToken: String?
}

enum PhoneSyncLylaStatus: String, Codable, CaseIterable, Sendable {
    case done
    case needsConfirmation = "needs_confirmation"
    /// The safety gate said no.
    case refused
    /// It was allowed and did not work.
    case failed
    /// Not a command LYLA knows.
    case notUnderstood = "not_understood"
}

struct PhoneSyncLylaResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var status: PhoneSyncLylaStatus
    var summary: String
    var requiresConfirmation: Bool
    var confirmationToken: String?
    var expiresInSeconds: Double?
    var riskLevel: LylaRiskLevel?
    var macName: String
}

// MARK: - The app's side

enum PhoneSyncLylaStep: Equatable, Sendable {
    case done(String)
    case failed(String)
    /// The gate, asked again at the last moment, no longer allows it. Nothing was done.
    case refused(String)
}

enum PhoneSyncLylaArming: Equatable, Sendable {
    /// The gate's name for what is waiting to be confirmed.
    case armed(UUID)
    /// It is not clear which control is meant.
    case ambiguous
    /// Somebody at this Mac is being asked about something else. There is one question at a time,
    /// and theirs must not turn into another under their "allow once".
    case taken
}

struct PhoneSyncLylaHost: Sendable {
    var state: PhoneSyncParityState.Provider = { PhoneSyncParityState() }
    /// What a command asks for, nil when it is not one.
    var route: @Sendable (String) async -> [LylaControlAction]? = { _ in nil }
    /// What `LylaSafetyGate` makes of an action, with the screen as it is now. Changes nothing.
    var gate: @Sendable (LylaControlAction) async -> LylaSafetyDecision = { _ in .deny(reason: "LYLA is off.") }
    /// Does an action the gate allows.
    var execute: @Sendable (LylaControlAction) async -> PhoneSyncLylaStep = { _ in .refused("LYLA is off.") }
    /// Ties an action to the window and the control it is meant for.
    var arm: @Sendable (LylaControlAction, String, LylaRiskLevel) async -> PhoneSyncLylaArming = { _, _, _ in .taken }
    /// Does the action a ticket is for, if all of that is still as it was.
    var confirm: @Sendable (UUID) async -> PhoneSyncLylaStep = { _ in .refused("LYLA is off.") }
    /// The emergency stop.
    var stop: @Sendable () async -> Void = {}
    /// The lines this Mac has for a question, the best first. Nil when it cannot look now.
    var search: @Sendable (YapLylaQuestion) async -> [YapLylaSource]? = { _ in nil }

    /// `engine` is the app's own, so what is asked for shows on this Mac's screen as any LYLA
    /// command does, and Esc Esc there stops it. A ticket is only ever confirmed by its own
    /// name, so an iPhone cannot confirm what somebody at this Mac was asked about. `mode` and
    /// `snapshot` are the ones the engine was given; `snapshot` is also the place to tell the gate
    /// where Yap's own windows are (`updateOverlayFrames`), as for a command spoken here.
    static func live(
        state: @escaping PhoneSyncParityState.Provider, engine: @escaping @MainActor () -> LylaControlEngine?,
        mode: @escaping @MainActor () -> LylaControlMode, snapshot: @escaping @MainActor () -> LylaControlSnapshot?,
        sessionUnlocked: @escaping @MainActor () -> Bool = { LylaFocus.unlocked }
    ) -> PhoneSyncLylaHost {
        let off = "LYLA is off."
        // Its own, so "again" repeats what was last asked from an iPhone.
        let router = LylaControlRouter()
        let armedHere = LockedValue<UUID?>(nil)
        @Sendable func step(_ result: LylaControlStepResult?) -> PhoneSyncLylaStep {
            guard let result else { return .failed("Nothing was done.") }
            if result.ok { return .done(result.message) }
            return result.confirmationReason == nil
                ? .failed(result.message) : .refused(PhoneSyncRemoteLylaHandler.refusedByGate)
        }
        return PhoneSyncLylaHost(
            state: state,
            route: { router.route($0) },
            gate: { action in
                await MainActor.run {
                    guard let engine = engine() else { return .deny(reason: off) }
                    return engine.safetyGate.evaluate(
                        action: action, mode: mode(), snapshot: snapshot(), sessionUnlocked: sessionUnlocked())
                }
            },
            execute: { action in
                await MainActor.run {
                    guard let engine = engine() else { return .refused(off) }
                    let before = engine.safetyGate.pendingConfirmation?.id
                    let result = engine.executeRouted([action]).last
                    // The screen changed and it wants confirming after all. Nobody was asked, so
                    // the ticket it wrote for that is torn up.
                    if result?.requiresConfirmation == true, engine.safetyGate.pendingConfirmation?.id != before {
                        engine.safetyGate.recordDenial()
                    }
                    return step(result)
                }
            },
            arm: { action, reason, risk in
                await MainActor.run {
                    guard let engine = engine() else { return .taken }
                    if let pending = engine.safetyGate.pendingConfirmation, pending.id != armedHere.get() {
                        return .taken
                    }
                    let screen = snapshot()
                    var (bound, target) = (action, LylaControlElement?.none)
                    if case .clickIndex(let index, _) = action {
                        target = screen?.element(atIndex: index)
                    } else if case .clickLabel(let label) = action, let screen {
                        let (match, isUnique) = LylaAXReader.match(query: label, in: screen.elements)
                        if let match {
                            guard isUnique else { return .ambiguous }
                            (bound, target) = (.clickIndex(match.index, clicks: 1), match)
                        }
                    }
                    let ticket = engine.safetyGate.armConfirmation(
                        action: bound, reason: reason, riskLevel: risk, snapshot: screen, target: target)
                    armedHere.set(ticket.id)
                    return .armed(ticket.id)
                }
            },
            confirm: { ticket in
                await MainActor.run {
                    guard let engine = engine() else { return .refused(off) }
                    guard engine.safetyGate.pendingConfirmation?.id == ticket else {
                        return .refused(LylaStaleTargetError.expired.message)
                    }
                    return step(engine.executeRouted([.confirmPending]).last)
                }
            },
            stop: { await MainActor.run { engine()?.emergencyStop(reason: "LYLA stopped from iPhone") } })
    }
}

/// The one confirmation being waited for. A later one takes its place.
final class PhoneSyncLylaTickets: @unchecked Sendable {
    struct Ticket: Sendable {
        var action: LylaControlAction
        /// The gate's own name for it.
        var armed: UUID
    }

    private struct Entry {
        var ticket: Ticket
        var tokenHash: SHA256Digest
        var deviceId: String
        var command: String
        var expiresAt: TimeInterval
    }

    private let lock = NSLock()
    private var entry: Entry?
    private let clock: @Sendable () -> TimeInterval

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    func issue(_ ticket: Ticket, device: PhoneSyncDevice, command: String) -> String {
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            .map { String(format: "%02x", $0) }.joined()
        lock.lock()
        defer { lock.unlock() }
        entry = Entry(
            ticket: ticket, tokenHash: SHA256.hash(data: Data(token.utf8)), deviceId: device.deviceId.lowercased(),
            command: command, expiresAt: clock() + LylaSafetyGate.confirmationTTLSeconds)
        return token
    }

    /// The ticket `token` is for, once. A token used for anything else is spent all the same.
    func redeem(_ token: String, device: PhoneSyncDevice, command: String) -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = entry, SHA256.hash(data: Data(token.utf8)) == found.tokenHash else { return nil }
        entry = nil
        guard clock() < found.expiresAt, found.deviceId == device.deviceId.lowercased(), found.command == command
        else { return nil }
        return found.ticket
    }

    func clear() {
        lock.lock()
        entry = nil
        lock.unlock()
    }
}

// MARK: - The endpoint

struct PhoneSyncRemoteLylaHandler: Sendable {
    static let maxCommandCharacters = 500
    static let timeout: TimeInterval = 20

    var host: PhoneSyncLylaHost
    var macName: String
    /// Not the engine's `computeJobs`: this takes no model. One command at a time.
    var jobs = PhoneSyncComputeJobs()
    var tickets = PhoneSyncLylaTickets()
    var timeout = Self.timeout

    private struct Outcome: Sendable {
        var status: PhoneSyncLylaStatus
        var summary: String
        var token: String?
        var risk: LylaRiskLevel?

        init(_ status: PhoneSyncLylaStatus, _ summary: String, token: String? = nil, risk: LylaRiskLevel? = nil) {
            (self.status, self.summary, self.token, self.risk) = (status, summary, token, risk)
        }

        init(_ step: PhoneSyncLylaStep) {
            switch step {
            case .done(let message): self.init(.done, message)
            case .failed(let message): self.init(.failed, message)
            case .refused(let message): self.init(.refused, message)
            }
        }
    }

    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        await PhoneSyncParityWorker.answer {
            let body = try PhoneSyncParityRequest.decode(
                PhoneSyncLylaRequest.self, from: request, path: PhoneSyncParityRoute.lyla).get()
            let command = try PhoneSyncParityRequest.text(
                body.command, field: "command", limit: Self.maxCommandCharacters)

            let outcome: Outcome
            if let token = body.confirmationToken {
                outcome = try await confirm(token, command: command, device: device)
            } else {
                // Whatever was waiting to be confirmed no longer is: something else was said.
                tickets.clear()
                let actions = await host.route(command) ?? []
                if actions.contains(.stop) || actions.contains(.denyPending) {
                    // Stopping is never refused, and waits for nothing.
                    jobs.cancelAll()
                    await host.stop()
                    outcome = Outcome(.done, "Stopped.")
                } else {
                    outcome = try await perform(actions, command: command, device: device)
                }
            }
            // What became of it. Never the command, nor what it was about.
            Log.info("phone sync: remote lyla (\(outcome.status.rawValue))")
            return .json(200, PhoneSyncLylaResponse(
                requestId: PhoneSyncParityRequest.requestID(body.requestId), status: outcome.status,
                summary: PhoneSyncRemote.line(outcome.summary, limit: PhoneSyncRemote.maxMessageCharacters) ?? "",
                requiresConfirmation: outcome.token != nil, confirmationToken: outcome.token,
                expiresInSeconds: outcome.token == nil ? nil : LylaSafetyGate.confirmationTTLSeconds,
                riskLevel: outcome.risk, macName: macName))
        }
    }

    /// The gate's own reason can name the app or the field in front, which is not an iPhone's to know.
    static let refusedByGate = "LYLA’s safety rules on this Mac do not allow that."

    /// The gate's decision, held a little tighter for somebody who may not see this Mac's screen:
    /// a Shortcut or a Raycast link can run anything, so either is always confirmed.
    static func decision(_ gate: LylaSafetyDecision, on action: LylaControlAction) -> LylaSafetyDecision {
        guard gate == .allow else { return gate }
        switch action {
        case .shortcut: return .confirm(reason: "Run this Shortcut on your Mac?", riskLevel: .medium)
        case .raycast: return .confirm(reason: "Open this Raycast link on your Mac?", riskLevel: .medium)
        default: return .allow
        }
    }

    private var worker: PhoneSyncParityWorker {
        PhoneSyncParityWorker(jobs: jobs, state: host.state, policy: .control, timeout: timeout)
    }

    private func perform(
        _ actions: [LylaControlAction], command: String, device: PhoneSyncDevice
    ) async throws -> Outcome {
        let (host, tickets) = (host, tickets)
        return try await worker.run("remote lyla") {
            guard !actions.isEmpty else { return Outcome(.notUnderstood, "LYLA does not know that command.") }
            // "Go ahead" is not a confirmation. Only a token is.
            guard !actions.contains(where: \.isControlMeta) else {
                return Outcome(.refused, "Confirm with the button on your iPhone.")
            }
            // Every step is asked about before the first is done, so a chain that cannot finish
            // does not start.
            for action in actions {
                switch Self.decision(await host.gate(action), on: action) {
                case .allow:
                    continue
                case .deny:
                    return Outcome(.refused, Self.refusedByGate)
                case .confirm(let reason, let risk):
                    guard actions.count == 1 else {
                        return Outcome(.refused, "One step of that needs confirming. Ask for it on its own.", risk: risk)
                    }
                    let armed: UUID
                    switch await host.arm(action, reason, risk) {
                    case .armed(let id): armed = id
                    case .ambiguous:
                        return Outcome(.refused, "More than one control matches. Say a more specific name.")
                    case .taken:
                        return Outcome(.refused, "This Mac is waiting for an answer to something else.")
                    }
                    try Task.checkCancellation()
                    let token = tickets.issue(.init(action: action, armed: armed), device: device, command: command)
                    return Outcome(.needsConfirmation, reason, token: token, risk: risk)
                }
            }
            var last = PhoneSyncLylaStep.failed("Nothing was done.")
            for (index, action) in actions.enumerated() {
                try Task.checkCancellation()
                // The step before may have changed what this one would do.
                if index > 0 {
                    if let refusal = PhoneSyncParityPolicy.control.refusal(await host.state()) {
                        return Outcome(.refused, refusal.message)
                    }
                    guard Self.decision(await host.gate(action), on: action) == .allow else {
                        return Outcome(.refused, "Stopped after step \(index): the next one is not allowed as it is.")
                    }
                }
                last = await host.execute(action)
                guard case .done = last else { break }
            }
            return Outcome(last)
        }
    }

    private func confirm(_ token: String, command: String, device: PhoneSyncDevice) async throws -> Outcome {
        guard let ticket = tickets.redeem(token, device: device, command: command) else {
            throw PhoneSyncParityError(
                status: 409, message: "That confirmation is no longer valid. Say the command again.",
                code: "confirmation_invalid")
        }
        let host = host
        return try await worker.run("remote lyla") {
            // Confirming answers the gate's question. It does not overrule a no.
            if case .deny = await host.gate(ticket.action) { return Outcome(.refused, Self.refusedByGate) }
            try Task.checkCancellation()
            return Outcome(await host.confirm(ticket.armed))
        }
    }
}
