import CryptoKit
import Foundation

// MARK: - Watchdog

/// Fires `action` once after `seconds` unless cancelled first. Used to bound socket waits: the
/// action closes the transport, which fails whatever receive is pending.
final class CollabWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var cancelled = false

    init(after seconds: TimeInterval, action: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.markFired() else { return }
            action()
        }
    }

    private func markFired() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        fired = true
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var didFire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

// MARK: - Secure Channel

/// A Noise-encrypted, framed channel over any `CollabTransport`. One reader at a time; sends are
/// serialized so nonces always leave in order.
actor CollabSecureChannel {
    nonisolated let role: NoiseXXSession.Role
    nonisolated let handshakeHash: Data
    nonisolated let remoteStaticPublicKey: Data
    nonisolated let transport: CollabTransport
    private let session: NoiseXXSession
    private var reader: CollabFrameReader
    private var sendTail: Task<Void, Error>?
    private var isClosed = false

    private init(role: NoiseXXSession.Role, transport: CollabTransport, session: NoiseXXSession, reader: CollabFrameReader) {
        self.role = role
        self.transport = transport
        self.session = session
        self.reader = reader
        self.handshakeHash = session.handshakeHash
        self.remoteStaticPublicKey = session.remoteStaticPublicKey ?? Data()
    }

    /// Runs the Noise XX handshake. Drops the transport on any failure or after `timeout`.
    static func establish(
        role: NoiseXXSession.Role,
        transport: CollabTransport,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        timeout: TimeInterval = CollabProtocolConstants.handshakeTimeout
    ) async throws -> CollabSecureChannel {
        let watchdog = CollabWatchdog(after: timeout) { transport.close() }
        defer { watchdog.cancel() }
        let session = NoiseXXSession(role: role, staticKey: staticKey)
        var reader = CollabFrameReader(maxPayload: CollabProtocolConstants.maxHandshakeMessage)
        do {
            while !session.isHandshakeComplete {
                if session.isWriteTurn {
                    let message = try session.writeHandshakeMessage()
                    let frame = CollabFrame(type: CollabFrameType.handshake.rawValue, flags: 0, payload: message)
                    try await transport.send(frame.encoded())
                } else {
                    var frame = try reader.nextFrame()
                    while frame == nil {
                        reader.append(try await transport.receive())
                        frame = try reader.nextFrame()
                    }
                    guard let frame, frame.type == CollabFrameType.handshake.rawValue else {
                        throw CollabError.handshakeFailed("expected a handshake frame")
                    }
                    _ = try session.readHandshakeMessage(frame.payload)
                }
            }
        } catch {
            transport.close()
            if watchdog.didFire { throw CollabError.timeout }
            throw error
        }
        reader.maxPayload = CollabProtocolConstants.maxFramePayload
        return CollabSecureChannel(role: role, transport: transport, session: session, reader: reader)
    }

    func send(_ message: CollabMessage) async throws {
        try await sendFrame(type: .control, payload: try message.encoded())
    }

    func sendFrame(type: CollabFrameType, flags: UInt8 = 0, payload: Data) async throws {
        guard !isClosed else { throw CollabError.closed }
        // Encrypt synchronously so nonce order matches call order, then chain the socket writes.
        let bytes = try session.encryptFrame(type: type.rawValue, flags: flags, payload: payload)
        let previous = sendTail
        let transport = transport
        let task = Task {
            _ = await previous?.result
            try await transport.send(bytes)
        }
        sendTail = task
        try await task.value
    }

    /// Next decrypted frame. Authentication failures and oversized frames close the channel.
    func receiveFrame(timeout: TimeInterval? = nil) async throws -> (type: UInt8, flags: UInt8, payload: Data) {
        guard !isClosed else { throw CollabError.closed }
        let transport = transport
        let watchdog = timeout.map { CollabWatchdog(after: $0) { transport.close() } }
        defer { watchdog?.cancel() }
        do {
            while true {
                if let frame = try reader.nextFrame() {
                    let plaintext = try session.decryptFrame(frame)
                    return (frame.type, frame.flags, plaintext)
                }
                reader.append(try await transport.receive())
            }
        } catch {
            close()
            if watchdog?.didFire == true { throw CollabError.timeout }
            throw error
        }
    }

    func receiveMessage(timeout: TimeInterval? = nil) async throws -> CollabMessage {
        let frame = try await receiveFrame(timeout: timeout)
        guard frame.type == CollabFrameType.control.rawValue else {
            throw CollabError.unexpectedMessage("binary frame \(frame.type)")
        }
        return try CollabMessage.decode(frame.payload)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        transport.close()
    }
}

// MARK: - Hello

/// A peer as proven by this connection: the Noise static key it holds and the signing key that
/// signed this channel's handshake hash.
struct CollabPeerInfo: Equatable, Sendable {
    var deviceId: String
    var displayName: String
    var appVersion: String
    var intent: CollabIntent
    var staticPublicKey: Data
    var signingPublicKey: Data

    var fingerprint: String { CollabStorage.fingerprint(staticPublicKey) }
    /// Key for attempt limiting: the proven static key, not a claimed id.
    var limiterKey: String { staticPublicKey.map { String(format: "%02x", $0) }.joined() }
}

extension CollabSecureChannel {
    static let helloTimeout: TimeInterval = 10

    /// Both sides send their hello, then validate the other's.
    func exchangeHello(
        identity: CollabIdentity,
        displayName: String,
        intent: CollabIntent,
        appVersion: String
    ) async throws -> CollabPeerInfo {
        let signature = try identity.signingKey.signature(for: CollabHello.signedPayload(handshakeHash: handshakeHash))
        let hello = CollabHello(
            protocolVersion: CollabProtocolConstants.version,
            deviceId: identity.deviceId,
            displayName: CollabNames.sanitize(displayName),
            appVersion: appVersion,
            intent: intent,
            signingPublicKey: identity.signingPublicKey,
            channelSignature: signature)
        try await send(.hello(hello))
        let message = try await receiveMessage(timeout: Self.helloTimeout)
        guard case .hello(let remote) = message else {
            close()
            throw CollabError.unexpectedMessage(message.kind)
        }
        do {
            return try Self.validate(remote, handshakeHash: handshakeHash, remoteStatic: remoteStaticPublicKey, localDeviceId: identity.deviceId)
        } catch {
            close()
            throw error
        }
    }

    nonisolated static func validate(
        _ hello: CollabHello, handshakeHash: Data, remoteStatic: Data, localDeviceId: String
    ) throws -> CollabPeerInfo {
        guard hello.protocolVersion == CollabProtocolConstants.version else {
            throw CollabError.unsupportedVersion(hello.protocolVersion)
        }
        let deviceId = hello.deviceId.lowercased()
        guard CollabStorage.isUUID(deviceId) else { throw CollabError.invalidHello("device id") }
        guard deviceId != localDeviceId.lowercased() else { throw CollabError.invalidHello("this Mac") }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: hello.signingPublicKey),
              key.isValidSignature(hello.channelSignature, for: CollabHello.signedPayload(handshakeHash: handshakeHash))
        else { throw CollabError.signatureInvalid }
        let name = CollabNames.sanitize(hello.displayName)
        return CollabPeerInfo(
            deviceId: deviceId,
            displayName: name.isEmpty ? "Nearby Mac" : name,
            appVersion: String(hello.appVersion.prefix(24)),
            intent: hello.intent,
            staticPublicKey: remoteStatic,
            signingPublicKey: hello.signingPublicKey)
    }
}

enum CollabNames {
    /// Strips control characters and newlines from a peer-supplied name and caps its length.
    static func sanitize(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces).prefixString(48)
    }

    /// The macOS user's first name, the default name other Macs see.
    static var defaultDisplayName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let first = full.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? "Yap user" : first
    }
}

private extension String {
    func prefixString(_ n: Int) -> String { String(prefix(n)) }
}

// MARK: - Pairing

enum CollabApproval: Equatable, Sendable {
    case allow(trust: Bool)
    case deny
}

/// What the joiner's UI needs to ask for the code shown on the host.
struct CollabCodePrompt: Equatable, Sendable {
    var peerName: String
    var attemptsRemaining: Int
    var lastAttemptWrong: Bool
}

struct CollabPairingOutcome: Equatable, Sendable {
    var peer: CollabPeerInfo
    /// True when the peer is (now) a Trusted Mac on this side.
    var trusted: Bool
    /// False when pinned keys let the peer skip the code.
    var usedCode: Bool
}

/// The pairing conversation that runs inside the encrypted channel, after hello:
///
///     host   → pairingCommit(H(nonceHost))          (untrusted joiners only)
///     joiner → pairingNonce(nonceJoiner)
///     host   → pairingReveal(nonceHost)             host shows the 4-digit code
///     joiner                                        user types it; checked locally first
///     joiner → pinVerify(HMAC(code, handshakeHash)) host enforces PinAttemptLimiter
///     host   → awaitingApproval                     host user: Allow / Deny (+ Trust this Mac)
///     host   → hostDecision
///
/// A Trusted Mac (pinned static + signing keys match) skips straight to approval, and skips that
/// too when the host enabled auto-accept.
enum CollabPairing {
    static let nonceTimeout: TimeInterval = 30
    static let codeEntryTimeout: TimeInterval = 120
    static let decisionTimeout: TimeInterval = 180

    static func host(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        trustedPeers: TrustedPeerStore,
        limiter: PinAttemptLimiter,
        autoAcceptTrusted: Bool,
        showCode: @escaping @Sendable (String) async -> Void,
        approve: @escaping @Sendable (_ isTrusted: Bool) async -> CollabApproval
    ) async throws -> CollabPairingOutcome {
        let isTrusted = trustedPeers.isTrusted(
            deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
        if !isTrusted {
            try await verifyCode(channel: channel, peer: peer, limiter: limiter, showCode: showCode)
        }

        let approval: CollabApproval
        if isTrusted && autoAcceptTrusted {
            approval = .allow(trust: true)
        } else {
            try await channel.send(.awaitingApproval)
            approval = await approve(isTrusted)
        }

        switch approval {
        case .allow(let trust):
            let trustedNow = isTrusted || trust
            try await channel.send(.hostDecision(CollabHostDecision(allowed: true, trusted: trustedNow, reason: nil)))
            if trustedNow {
                trustedPeers.trust(
                    deviceId: peer.deviceId, displayName: peer.displayName,
                    staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
            }
            return CollabPairingOutcome(peer: peer, trusted: trustedNow, usedCode: !isTrusted)
        case .deny:
            try? await channel.send(.hostDecision(CollabHostDecision(allowed: false, trusted: false, reason: "The other Mac declined.")))
            await channel.close()
            throw CollabError.denied(nil)
        }
    }

    private static func verifyCode(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        limiter: PinAttemptLimiter,
        showCode: @escaping @Sendable (String) async -> Void
    ) async throws {
        if case .lockedOut(let after) = limiter.check(peer: peer.limiterKey) {
            try? await channel.send(.pinResult(.lockedOut(retryAfter: after)))
            await channel.close()
            throw CollabError.pinLockedOut(retryAfter: after)
        }
        let hostNonce = CollabPairingCode.randomNonce()
        try await channel.send(.pairingCommit(commitment: CollabPairingCode.commitment(for: hostNonce)))
        let nonceMessage = try await channel.receiveMessage(timeout: nonceTimeout)
        guard case .pairingNonce(let joinerNonce) = nonceMessage, joinerNonce.count == CollabPairingCode.nonceLength else {
            await channel.close()
            throw CollabError.unexpectedMessage(nonceMessage.kind)
        }
        try await channel.send(.pairingReveal(nonce: hostNonce))
        let code = CollabPairingCode.derive(
            handshakeHash: channel.handshakeHash, hostNonce: hostNonce, joinerNonce: joinerNonce)
        await showCode(code)
        let expected = CollabPairingCode.proof(code: code, handshakeHash: channel.handshakeHash)

        while true {
            let message = try await channel.receiveMessage(timeout: codeEntryTimeout)
            switch message {
            case .pinVerify(let proof):
                switch limiter.check(peer: peer.limiterKey) {
                case .lockedOut(let after):
                    try? await channel.send(.pinResult(.lockedOut(retryAfter: after)))
                    await channel.close()
                    throw CollabError.pinLockedOut(retryAfter: after)
                case .tooSoon(let after):
                    try await channel.send(.pinResult(.tooSoon(retryAfter: after)))
                    continue
                case .allowed:
                    break
                }
                if CollabPairingCode.constantTimeEquals(proof, expected) {
                    limiter.recordSuccess(peer: peer.limiterKey)
                    return
                }
                switch limiter.recordFailure(peer: peer.limiterKey) {
                case .lockedOut(let after):
                    try? await channel.send(.pinResult(.lockedOut(retryAfter: after)))
                    await channel.close()
                    throw CollabError.pinLockedOut(retryAfter: after)
                case .tooSoon(let after):
                    let remaining = limiter.attemptsRemaining(peer: peer.limiterKey)
                    try await channel.send(.pinResult(.wrong(attemptsRemaining: remaining, retryAfter: after)))
                case .allowed(let remaining):
                    try await channel.send(.pinResult(.wrong(attemptsRemaining: remaining, retryAfter: 0)))
                }
            case .bye:
                await channel.close()
                throw CollabError.cancelled
            default:
                await channel.close()
                throw CollabError.unexpectedMessage(message.kind)
            }
        }
    }

    static func join(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        trustedPeers: TrustedPeerStore,
        enterCode: @escaping @Sendable (CollabCodePrompt) async -> String?,
        awaitingApproval: @escaping @Sendable () async -> Void
    ) async throws -> CollabPairingOutcome {
        let hostWasTrusted = trustedPeers.isTrusted(
            deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
        var commitment: Data?
        var joinerNonce: Data?
        var usedCode = false

        while true {
            let message = try await channel.receiveMessage(timeout: decisionTimeout)
            switch message {
            case .pairingCommit(let c):
                guard c.count == 32, commitment == nil else {
                    await channel.close()
                    throw CollabError.unexpectedMessage("pairingCommit")
                }
                commitment = c
                let nonce = CollabPairingCode.randomNonce()
                joinerNonce = nonce
                try await channel.send(.pairingNonce(nonce: nonce))

            case .pairingReveal(let hostNonce):
                guard let commitment, let joinerNonce,
                      CollabPairingCode.constantTimeEquals(CollabPairingCode.commitment(for: hostNonce), commitment)
                else {
                    await channel.close()
                    throw CollabError.commitmentMismatch
                }
                usedCode = true
                let expected = CollabPairingCode.derive(
                    handshakeHash: channel.handshakeHash, hostNonce: hostNonce, joinerNonce: joinerNonce)
                var wrongTries = 0
                while true {
                    let prompt = CollabCodePrompt(
                        peerName: peer.displayName,
                        attemptsRemaining: PinAttemptLimiter.maxAttempts - wrongTries,
                        lastAttemptWrong: wrongTries > 0)
                    guard let typed = await enterCode(prompt) else {
                        try? await channel.send(.bye(reason: "cancelled"))
                        await channel.close()
                        throw CollabError.cancelled
                    }
                    // Checked here first: on a mismatch nothing derived from the code ever leaves this Mac.
                    if CollabPairingCode.constantTimeEquals(
                        Data(CollabPairingCode.normalize(typed).utf8), Data(expected.utf8))
                    {
                        try await channel.send(.pinVerify(proof: CollabPairingCode.proof(code: expected, handshakeHash: channel.handshakeHash)))
                        break
                    }
                    wrongTries += 1
                    if wrongTries >= PinAttemptLimiter.maxAttempts {
                        try? await channel.send(.bye(reason: "code mismatch"))
                        await channel.close()
                        throw CollabError.pinMismatch
                    }
                }

            case .pinResult(let result):
                await channel.close()
                if case .lockedOut(let after) = result { throw CollabError.pinLockedOut(retryAfter: after) }
                throw CollabError.pinMismatch

            case .awaitingApproval:
                await awaitingApproval()

            case .hostDecision(let decision):
                guard decision.allowed else {
                    await channel.close()
                    throw CollabError.denied(decision.reason)
                }
                let trustedNow = decision.trusted || hostWasTrusted
                if trustedNow {
                    trustedPeers.trust(
                        deviceId: peer.deviceId, displayName: peer.displayName,
                        staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
                }
                return CollabPairingOutcome(peer: peer, trusted: trustedNow, usedCode: usedCode)

            case .bye(let reason):
                await channel.close()
                throw CollabError.denied(reason)

            default:
                await channel.close()
                throw CollabError.unexpectedMessage(message.kind)
            }
        }
    }
}
