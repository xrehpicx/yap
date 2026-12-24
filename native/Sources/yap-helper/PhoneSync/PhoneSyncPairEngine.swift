import CryptoKit
import Foundation

// The Mac's end of pairing v2 (`PhoneSyncPairV2.swift`): which code an iPhone is trying, this
// Mac's own key, and asking the person in front of it whether the two match codes are the same.

/// An iPhone that knows the PIN, waiting for someone at this Mac to say that it is theirs.
struct PhoneSyncPairingRequest: Equatable, Identifiable, Sendable {
    var id = UUID()
    var deviceName: String
    /// The four digits the iPhone shows too.
    var matchCode: String
}

/// Holds the one question there may be, until it is answered here or in time. Any thread.
final class PhoneSyncApprovals<Request: Identifiable & Sendable>: @unchecked Sendable where Request.ID == UUID {
    /// Less than the iPhone waits for an answer.
    static var timeout: TimeInterval { 60 }

    private let lock = NSLock()
    private let timeout: TimeInterval
    private var pending: (request: Request, continuation: CheckedContinuation<Bool, Never>)?
    var onChange: (() -> Void)?

    init(timeout: TimeInterval = PhoneSyncApprovals.timeout) {
        self.timeout = timeout
    }

    var current: Request? {
        lock.withLock { pending?.request }
    }

    /// False when nobody answers, when the iPhone goes away, and when another one is being asked
    /// about already.
    func ask(_ request: Request) async -> Bool {
        let timer = Task { [weak self, timeout] in
            try await Task.sleep(for: .seconds(timeout))
            self?.answer(false, to: request.id)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Looked at under the lock: a cancellation from before now found nothing to end.
                let asked = lock.withLock {
                    guard pending == nil, !Task.isCancelled else { return false }
                    pending = (request, continuation)
                    return true
                }
                if asked { onChange?() } else { continuation.resume(returning: false) }
            }
        } onCancel: {
            answer(false, to: request.id)
        }
    }

    /// `id` nil answers whatever is being asked.
    func answer(_ approved: Bool, to id: UUID? = nil) {
        let answered = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let pending, id == nil || pending.request.id == id else { return nil }
            self.pending = nil
            return pending.continuation
        }
        guard let answered else { return }
        answered.resume(returning: approved)
        onChange?()
    }
}

typealias PhoneSyncPairingApprovals = PhoneSyncApprovals<PhoneSyncPairingRequest>

/// This Mac's lasting key, in a private file next to the paired devices. Made the first time an
/// iPhone pairs. One that cannot be read is an error: another in its place would be another Mac.
final class PhoneSyncIdentity: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var loaded: PhoneSyncPairV2.PrivateKey?

    init(url: URL) {
        self.url = url
    }

    func key() throws -> PhoneSyncPairV2.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        let key: PhoneSyncPairV2.PrivateKey
        if let kept = try PhoneSyncFiles.readPrivate(url, maxBytes: 256) {
            key = try PhoneSyncPairV2.PrivateKey(rawRepresentation: kept)
        } else {
            key = PhoneSyncPairV2.PrivateKey()
            guard PhoneSyncFiles.writePrivate(key.rawRepresentation, to: url) else {
                throw PhoneSyncDeviceStore.Failure.notSaved
            }
        }
        loaded = key
        return key
    }
}

extension PhoneSyncEngine {
    private static let refusedCode = PhoneSyncHTTPResponse.error(403, "Invalid or expired pairing code")
    /// The iPhone shows this itself, in every build of it.
    static let needsPairingV2 = PhoneSyncHTTPResponse.error(
        426, "Update Yap on your iPhone to pair with a Mac nearby, or pair with this Mac’s address.")
    /// The code on show has been tried over v2, where whoever tried it may have worked it out.
    static let codeSpentOnV2 = PhoneSyncHTTPResponse.error(
        426, "Choose Pair iPhone on your Mac for a new code, then try again.")
    static let needsEncryption = PhoneSyncHTTPResponse.error(
        426, "Update Yap on your iPhone to sync with a Mac nearby.")

    /// Step 1. Sends nothing back that depends on what the caller is allowed to do, since nobody
    /// has shown anything yet: only that this Mac knows the PIN.
    func pairChallenge(_ request: PhoneSyncHTTPRequest) -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncPairV2.ChallengeRequest.self, from: request.body)
        else { return .error(400, "Invalid JSON body") }
        guard let attempt = pairing.beginChallenge() else {
            onChange?()
            return Self.refusedCode
        }
        guard let lasting = try? identity.key() else {
            Log.info("phone sync: could not read this Mac's pairing key")
            return .error(500, "Could not read this Mac's pairing key")
        }
        guard let session = try? PhoneSyncPairV2.MacSession(
            answering: body, pin: attempt.pin, macId: macId, lasting: lasting)
        else { return .error(400, "Invalid pairing request") }
        guard pairing.keep(session, for: attempt.id) else { return Self.refusedCode }
        return .json(200, session.response)
    }

    /// Step 3. The code is used up by the first iPhone that knows it, before anyone is asked, so
    /// it is worth nothing to a second one whatever the answer is.
    func pairFinish(_ request: PhoneSyncHTTPRequest, connection: PhoneSyncConnectionInfo) async -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncPairV2.FinishRequest.self, from: request.body)
        else { return .error(400, "Invalid JSON body") }
        guard let (id, session) = pairing.takeSession(body.macNonce) else { return Self.refusedCode }
        guard let phone = try? session.verify(body) else {
            pairing.noteFailure(of: id)
            Log.info("phone sync: refused an iPhone that does not know the pairing code")
            onChange?()
            return Self.refusedCode
        }
        guard let deviceId = PhoneSyncLimits.identifier(phone.introduction.deviceId) else {
            return .error(400, "Invalid device id")
        }
        guard pairing.redeem(id) else { return Self.refusedCode }
        onChange?()

        let cleaned = PhoneSyncText.clean(phone.introduction.deviceName, limit: PhoneSyncLimits.deviceName)
        let name = cleaned.isEmpty ? "iPhone" : cleaned
        let question = PhoneSyncPairingRequest(deviceName: name, matchCode: phone.matchCode)
        let approved = if let approve = host.approvePairing {
            await approve(question)
        } else {
            await approvals.ask(question)
        }
        // The iPhone hung up, perhaps because the codes differed there.
        guard approved, !Task.isCancelled else {
            Log.info("phone sync: pairing was not approved on this Mac")
            return .error(403, "Pairing was declined on this Mac")
        }
        guard let token = try? devices.pair(
            deviceId: deviceId, deviceName: name, sealedOnly: true,
            publicKey: phone.introduction.phoneE2EEPubKey, now: host.now())
        else { return .error(500, "Could not save the pairing") }
        var grant = pairResponse(token: token, connection: connection)
        grant.macE2EEPubKey = session.response.macE2EEPubKey
        guard let plain = try? JSONEncoder().encode(grant), let sealed = try? phone.seal(plain) else {
            devices.unpair(deviceId: deviceId)
            return .error(500, "Could not seal the answer")
        }
        Log.info("phone sync: paired a new device, encrypted")
        onChange?()
        return .json(200, sealed)
    }
}
