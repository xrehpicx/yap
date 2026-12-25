import Foundation

// Makima on a paired Mac, spoken to from this iPhone or its Action Button.
//
//   POST /v1/remote/makima    YapMakimaRequest → YapMakimaResponse
//
// A command acts on one Mac, the one that was chosen, and is sent once. It is never tried
// again, or on another Mac, by itself: a "send" that timed out may well have been sent. To
// still get past an address that does not work, one that does is looked for first, with a
// request that does nothing; only then does the command go out, there and nowhere else.
//
// Something sensitive takes two steps. The Mac says what it is about to do and gives a
// token; the user agrees; the same command goes back with the token. The token is good for
// one use, on that Mac, for thirty seconds, or for less when the Mac says so.

struct YapMakimaRequest: Codable, Equatable, Sendable {
    var requestId: UUID
    var command: String
    var confirmationToken: String?
}

struct YapMakimaResponse: Decodable, Sendable {
    var status: String
    var summary: String
    var requiresConfirmation: Bool
    var confirmationToken: String?
    var expiresInSeconds: Double?

    private enum CodingKeys: String, CodingKey {
        case status, summary, requiresConfirmation, confirmationToken, expiresInSeconds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        confirmationToken = try? c.decodeIfPresent(String.self, forKey: .confirmationToken)
        requiresConfirmation = (try? c.decodeIfPresent(Bool.self, forKey: .requiresConfirmation)) ?? false
        expiresInSeconds = try? c.decodeIfPresent(Double.self, forKey: .expiresInSeconds)
    }
}

/// What the Mac wants the user to agree to.
public struct YapMakimaConfirmation: Equatable, Sendable {
    /// The longest a token is held.
    public static let maxLifetime: TimeInterval = 30

    public let macID: UUID
    public let macName: String
    /// What the Mac is about to do, in its words.
    public let summary: String
    public let askedAt: Date
    public let expiresAt: Date
    let command: String
    let token: String

    /// Also when the clock was set back: how long it has been is not known then.
    public func isExpired(now: Date) -> Bool {
        now >= expiresAt || now < askedAt.addingTimeInterval(-1)
    }
}

public enum YapMakimaState: Equatable, Sendable {
    case idle
    case sending
    case needsConfirmation(YapMakimaConfirmation)
    case confirming
    case done(summary: String)
    /// Makima heard it and did not do it: it is not allowed, not understood, or did not work.
    /// `summary` says which.
    case refused(summary: String)
    /// Nobody agreed in time. Nothing was done.
    case expired
    /// It did not get as far as Makima. Nothing was done.
    case failed(YapMacParityFailure)
    /// It reached the Mac and no clear answer came back. It may have been done.
    case unknown

    /// Something is on its way to the Mac.
    public var isBusy: Bool { self == .sending || self == .confirming }

    /// What the screen says. `nil` when there is nothing to say.
    public func message(macName: String, privacy: YapMacParityPrivacy) -> String? {
        switch self {
        case .idle, .sending, .confirming: return nil
        case .needsConfirmation(let pending): return privacy.shown(pending.summary)
        case .done(let summary): return privacy.shown(summary.isEmpty ? "Done on \(macName)." : summary)
        case .refused(let summary): return privacy.shown(summary.isEmpty ? "Makima didn’t do that." : summary)
        case .expired: return "That took too long to confirm. Ask Makima again."
        case .unknown: return "\(macName) didn’t answer. Check there before asking again."
        case .failed(let reason):
            switch reason {
            case .screenLocked: return "Unlock \(macName) to use Makima."
            case .vaultLocked: return "Unlock the Vault on \(macName) first."
            case .macMuted: return "Turn off Privacy Mute on \(macName) first."
            case .paused: return "Yap is paused on \(macName)."
            case .privacyLocked: return "Privacy Lock is on. Turn it off to talk to Makima on your Mac."
            case .noMac: return "Pair a Mac to talk to Makima."
            case .notChecked, .offline: return "Can’t reach \(macName)."
            case .updateMac, .updateRequired(.mac): return "Update Yap on \(macName) to use Makima from here."
            case .updateRequired(.iPhone): return "Update Yap on this iPhone to use Makima on \(macName)."
            case .featureMissing, .disabled: return "Makima isn’t available on \(macName)."
            case .busy: return "Makima is busy on \(macName). Try again in a moment."
            case .unauthorized: return "Pair \(macName) again."
            case .confirmationExpired: return "That took too long to confirm. Ask Makima again."
            case .invalidRequest: return "Makima can’t take that. Try something shorter."
            case .cancelled: return nil
            case .timeout, .ambiguousDelivery, .badResponse, .server: return "\(macName) didn’t answer. Check there before asking again."
            }
        }
    }
}

public actor YapRemoteMakimaClient {
    public static let path = "/v1/remote/lyla"
    public static let maxCommandCharacters = 500
    public static let timeout: TimeInterval = 25
    static let maxResponseBytes = 64 * 1024

    private let api: YapMacParityAPI
    private let privacy: YapMacParityPrivacyCheck
    private let now: @Sendable () -> Date
    private var current: YapMakimaState = .idle
    /// Which command an answer has to belong to for it to count.
    private var ticket = 0

    public init(
        api: YapMacParityAPI,
        privacy: @escaping YapMacParityPrivacyCheck,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.privacy = privacy
        self.now = now
    }

    /// Where things stand. A confirmation nobody gave in time has expired by the time this
    /// is read, without a timer.
    public func state() -> YapMakimaState {
        if case .needsConfirmation(let pending) = current, pending.isExpired(now: now()) { current = .expired }
        return current
    }

    /// Sends a command to `mac`. Whatever was waiting to be confirmed no longer is.
    /// While another is on its way this does nothing.
    @discardableResult
    public func send(_ command: String, to mac: YapPairedMac, fleet: YapMacParityFleet) async -> YapMakimaState {
        guard !current.isBusy else { return current }
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, command.count <= Self.maxCommandCharacters else {
            return finish(.failed(.invalidRequest))
        }
        if privacy().blocksOffload { return finish(.failed(.privacyLocked)) }
        if let reason = fleet.unavailability(of: mac, for: .__KEEP_MAKIMA_REMOTE__, now: now()) { return finish(.failed(reason)) }
        current = .sending
        return await exchange(command, confirming: nil, with: mac, at: fleet.statuses[mac.id]?.endpoint)
    }

    /// The user agreed. Goes to the Mac that asked, once: a second call finds nothing waiting.
    ///
    /// - Parameter mac: the paired Mac, with its token. One other than the Mac that asked is
    ///   refused.
    @discardableResult
    public func confirm(on mac: YapPairedMac) async -> YapMakimaState {
        guard case .needsConfirmation(let pending) = state() else { return current }
        guard mac.id == pending.macID else { return finish(.failed(.invalidRequest)) }
        if privacy().blocksOffload { return finish(.failed(.privacyLocked)) }
        current = .confirming
        return await exchange(pending.command, confirming: pending, with: mac, at: nil)
    }

    /// The user said no, or left. The token is forgotten, a command that has not gone out yet
    /// does not, and an answer still on its way is not taken in.
    public func cancel() {
        ticket += 1
        current = .idle
    }

    private func finish(_ state: YapMakimaState) -> YapMakimaState {
        current = state
        return state
    }

    private func exchange(
        _ command: String, confirming pending: YapMakimaConfirmation?, with mac: YapPairedMac, at known: YapSyncEndpoint?
    ) async -> YapMakimaState {
        ticket += 1
        let mine = ticket
        let found = await api.reach(mac, preferring: known)
        // Looking for the Mac took a moment. Whatever changed in it still stops the command.
        guard mine == ticket else { return current }
        let endpoint: YapSyncEndpoint
        switch found {
        case .success(let reached): endpoint = reached
        case .failure(let reason): return finish(.failed(reason))
        }
        if privacy().blocksOffload { return finish(.failed(.privacyLocked)) }
        if let pending, pending.isExpired(now: now()) { return finish(.expired) }
        let answer = await api.postOnce(
            Self.path,
            body: YapMakimaRequest(requestId: UUID(), command: command, confirmationToken: pending?.token),
            to: mac,
            at: endpoint,
            privacy: privacy,
            timeout: Self.timeout,
            maxResponseBytes: Self.maxResponseBytes,
            as: YapMakimaResponse.self
        )
        guard mine == ticket else { return current }
        switch answer {
        case .success(let response):
            return finish(Self.state(after: response, command: command, mac: mac, now: now()))
        case .failure(.confirmationExpired):
            return finish(.expired)
        case .failure(.ambiguousDelivery), .failure(.timeout), .failure(.badResponse), .failure(.server):
            return finish(.unknown)
        case .failure(let reason):
            return finish(.failed(reason))
        }
    }

    /// A status that is not known here is not taken for a success.
    static func state(after response: YapMakimaResponse, command: String, mac: YapPairedMac, now: Date) -> YapMakimaState {
        let summary = YapMacParityText.line(response.summary, limit: 400)
        let status = YapMacParityText.code(response.status)
        if response.requiresConfirmation || status == "needsconfirmation" {
            // Without a token, or without saying what for, there is nothing to agree to.
            guard let token = response.confirmationToken, !token.isEmpty, token.utf8.count <= 512, !summary.isEmpty else {
                return .failed(.badResponse)
            }
            return .needsConfirmation(YapMakimaConfirmation(
                macID: mac.id, macName: mac.macName, summary: summary, askedAt: now,
                expiresAt: now.addingTimeInterval(min(YapMakimaConfirmation.maxLifetime, max(0, response.expiresInSeconds ?? .infinity))),
                command: command, token: token
            ))
        }
        switch status {
        case "done": return .done(summary: summary)
        case "refused", "failed", "notunderstood": return .refused(summary: summary)
        default:
            guard let reason = YapMacParityFailure.named(status) else { return .unknown }
            return reason == .confirmationExpired ? .expired : reason == .timeout ? .unknown : .failed(reason)
        }
    }
}
