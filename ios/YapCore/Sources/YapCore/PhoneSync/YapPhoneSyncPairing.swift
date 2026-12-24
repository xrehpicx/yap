import Foundation

// The iPhone's end of pairing, v2 first (`YapPhoneSyncPairV2.swift`).

/// This iPhone's lasting key, in the Keychain next to the pairing tokens. The Mac files the
/// public half with the pairing.
public enum YapSyncIdentity {
    /// The place among the tokens that belongs to no Mac.
    private static let slot = UUID(uuidString: "5E0F1F6B-3B1C-4C53-9D0B-7B0A2C9F4E11")!

    /// Made the first time it is asked for. One that cannot be kept still pairs, this once.
    static func key(in tokens: YapSyncTokenStoring) -> YapPhoneSyncPairV2.PrivateKey {
        if let kept = tokens.loadToken(for: slot).flatMap({ Data(base64Encoded: $0) }),
           let key = try? YapPhoneSyncPairV2.PrivateKey(rawRepresentation: kept) {
            return key
        }
        let key = YapPhoneSyncPairV2.PrivateKey()
        tokens.saveToken(key.rawRepresentation.base64EncodedString(), for: slot)
        return key
    }
}

/// A transport that can be told, for good, to send nothing for a pairing but sealed.
public protocol YapSealingTransport: YapSyncTransport {
    /// Throws when that could not be written down: the pairing must not be used then.
    func requireSealing(token: String) throws
}

public extension YapPeerSyncClient {
    /// Holds the pairing that `token` belongs to to encryption, for good.
    func requireSealing(token: String) throws {
        try (transport as? YapSealingTransport)?.requireSealing(token: token)
    }

    /// How long the last step waits: someone has to say yes at the Mac.
    static let approvalTimeout: TimeInterval = 75

    internal static let needsNewerMac = YapPeerSyncError.server(
        status: 426, message: "Update Yap on your Mac to pair with it nearby, or pair using its Tailscale name or address.")
    internal static let declinedOnMac = YapPeerSyncError.server(
        status: 403, message: "The pairing wasn't approved on your Mac. Choose Pair iPhone there to try again.")
    internal static let declinedHere = YapPeerSyncError.server(
        status: 0, message: "Not paired. The number has to be the same on your iPhone and your Mac.")

    /// Pairs with the Mac at `endpoint`. The PIN is not sent: the Mac shows that it knows it,
    /// then this iPhone does, and the token comes back encrypted. When this returns, the pairing
    /// is already held to encryption (`YapSealingTransport`) if it was made this way.
    ///
    /// - Parameters:
    ///   - tokens: where this iPhone's own key is kept.
    ///   - allowsLegacy: a Mac from before this may be paired with the way it knows, with the PIN
    ///     and the token in the clear. Only ever at an address that was typed in, never at a
    ///     Mac that was found nearby: anyone close by can say that they are an old Mac.
    ///   - serverKey: the lasting key the other end has to hold, when a QR code said which.
    ///   - confirm: shown the match code, says whether the Mac shows the same one. Nothing the
    ///     Mac sent is used before that. Without anyone to ask, the answer is no.
    func pair(
        _ endpoint: YapSyncEndpoint,
        pin: String,
        deviceName: String,
        deviceId: String,
        tokens: YapSyncTokenStoring = YapInMemoryTokenStore(),
        allowsLegacy: Bool = true,
        serverKey: Data? = nil,
        confirm: @escaping @Sendable (_ matchCode: String) async -> Bool = { _ in false }
    ) async throws -> YapSyncPairResponse {
        let phone = YapPhoneSyncPairV2.Phone(lasting: YapSyncIdentity.key(in: tokens))
        let challenged = try await transport.send(
            YapHTTPRequest(
                method: "POST", path: YapPhoneSyncPairV2.challengePath,
                // A server that only computes pairs with nobody who would take it for a Mac.
                headers: ["X-Yap-Accepts": YapComputeNodeKind.linuxServer.rawValue],
                body: try JSONEncoder().encode(phone.request)),
            to: endpoint, timeout: timeout)
        if challenged.status == 404 || challenged.status == 405 {
            guard allowsLegacy, !endpoint.isNearby else { throw Self.needsNewerMac }
            return try await pairInTheClear(endpoint, pin: pin, deviceName: deviceName, deviceId: deviceId)
        }
        try Self.check(challenged)
        guard let answer = try? JSONDecoder().decode(YapPhoneSyncPairV2.ChallengeResponse.self, from: challenged.body)
        else { throw YapPeerSyncError.badResponse }

        // Off the caller's thread: it takes a moment, on purpose.
        let checked = await Task.detached(priority: .userInitiated) { Result { try phone.verify(answer, pin: pin) } }.value
        let mac: YapPhoneSyncPairV2.VerifiedMac
        do { mac = try checked.get() } catch YapPhoneSyncPairV2.Failure.notAuthentic {
            // A mistyped PIN, or something that is not the Mac. It learned neither PIN nor name.
            throw YapPeerSyncError.unauthorized
        } catch {
            throw YapPeerSyncError.badResponse
        }
        guard serverKey == nil || serverKey == mac.macE2EEPubKey else { throw YapPeerSyncError.unauthenticatedRefusal }
        guard let sealing = transport as? YapSealingTransport else { throw YapPeerSyncError.badResponse }

        let finish = YapHTTPRequest(
            method: "POST", path: YapPhoneSyncPairV2.finishPath,
            body: try JSONEncoder().encode(mac.finish(deviceId: deviceId, deviceName: deviceName)))
        let transport = transport
        let code = mac.matchCode
        // Asked here while the Mac asks there. A no on either side ends it on both: the
        // connection closes, and the Mac takes its question back.
        let finished = try await withThrowingTaskGroup(of: YapHTTPResponse?.self) { group in
            group.addTask {
                guard await confirm(code) else {
                    try Task.checkCancellation()
                    throw Self.declinedHere
                }
                return nil
            }
            group.addTask {
                let response = try await transport.send(finish, to: endpoint, timeout: Self.approvalTimeout)
                guard response.status != 403 else { throw Self.declinedOnMac }
                try Self.check(response)
                return response
            }
            defer { group.cancelAll() }
            var response: YapHTTPResponse?
            for try await part in group { response = part ?? response }
            return response
        }
        guard let finished,
              let sealed = try? JSONDecoder().decode(YapPhoneSyncPairV2.FinishResponse.self, from: finished.body),
              let plain = try? mac.open(sealed),
              let paired = try? JSONDecoder().decode(YapSyncPairResponse.self, from: plain), !paired.token.isEmpty,
              paired.macId ?? "" == mac.macId, paired.macE2EEPubKey == mac.macE2EEPubKey
        else { throw YapPeerSyncError.badResponse }
        // Before anyone has the token: from here on there is no other way to use it.
        try sealing.requireSealing(token: paired.token)
        return paired
    }

    /// As a Mac from before v2 knows it: the PIN goes out and the token comes back in the clear.
    private func pairInTheClear(
        _ endpoint: YapSyncEndpoint, pin: String, deviceName: String, deviceId: String
    ) async throws -> YapSyncPairResponse {
        let body = try JSONEncoder().encode(
            YapSyncPairRequest(pin: pin, deviceName: deviceName, deviceId: deviceId))
        let response = try await transport.send(
            YapHTTPRequest(method: "POST", path: "/v1/pair", body: body), to: endpoint, timeout: timeout)
        try Self.check(response)
        guard var paired = try? JSONDecoder().decode(YapSyncPairResponse.self, from: response.body),
              !paired.token.isEmpty else { throw YapPeerSyncError.badResponse }
        // Nobody has shown that they hold one.
        paired.macE2EEPubKey = nil
        return paired
    }
}
