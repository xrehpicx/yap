import Foundation

// The Mac's end of the handoff (`YapperHandoff`): an iPhone and this Mac become the same person. The
// iPhone's is `YapperHandoffClient.swift`.

/// What somebody at this Mac is asked.
struct YapperHandoffQuestion: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        /// This Mac becomes who the iPhone is.
        case adopt(YapperCard)
        /// The iPhone becomes who this Mac is.
        case give(YapperCard)
    }

    var id = UUID()
    var kind: Kind
    var deviceName: String
    /// The four digits the iPhone shows too.
    var matchCode: String
}

struct YapperHandoffHost: Sendable {
    var vault: YapperVault
    /// Asks the person at this Mac. False when nobody answers in time.
    var approve: @Sendable (YapperHandoffQuestion) async -> Bool
    /// Something is being dictated or recorded: no question gets in the way of that.
    var isBusy: @Sendable () async -> Bool = { false }
    /// What was asked for is done, and kept: whatever shows this Mac's ID reads it again. Any thread.
    var onCompleted: @Sendable () -> Void = {}
}

extension PhoneSyncEngine {
    private static func refusal(_ status: Int, _ message: String, _ code: String) -> PhoneSyncHTTPResponse {
        .computeError(status, message, code: code)
    }

    /// Nothing but a request that came sealed, from an iPhone whose lasting key was proven when it was
    /// paired, gets past the first lines.
    func respondToHandoff(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
        guard authenticate(request) != nil else {
            return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
        }
        guard let handoff = host.yapperID else { return .error(404, "Not found") }
        // Set by `respondSealed` alone, and to the pairing as it was before this request: one that was
        // not held to encryption by then is not one to hand an identity to.
        guard let device = request.openedFor, device.e2eeVersion != nil, let phoneKey = device.publicKey,
              let macKey = try? identity.key()
        else { return Self.refusal(403, "Pair this iPhone again first", "disabled") }
        guard request.body.count <= YapperHandoff.maxBodyBytes,
              let asked = try? JSONDecoder().decode(YapperHandoff.Request.self, from: request.body),
              asked.nonce.count == YapperHandoff.nonceBytes
        else { return Self.refusal(400, "Invalid request", "invalid") }

        do {
            let mine = try handoff.vault.snapshot().card
            let own = macKey.publicKey.rawRepresentation
            if asked.operation == .status {
                var answer = YapperHandoff.Answer(card: mine)
                // A Mac that has lost its seed can still say whose card it has, and proves nothing.
                if mine != nil, let stamp = try? handoff.vault.stamp() {
                    answer.stamp = stamp
                    answer.proof = try? handoff.vault.proof(
                        of: stamp, for: YapperHandoff.question(nonce: asked.nonce, phone: phoneKey, mac: own))
                }
                return .json(200, answer)
            }

            let code = YapperHandoff.matchCode(nonce: asked.nonce, phone: phoneKey, mac: own)
            func question(_ kind: YapperHandoffQuestion.Kind) -> YapperHandoffQuestion {
                YapperHandoffQuestion(kind: kind, deviceName: device.deviceName, matchCode: code)
            }
            func given() throws -> YapperBundle {
                guard let envelope = asked.envelope else { throw YapperID.Failure.malformed }
                return try YapperHandoff.open(envelope, .toMac, with: macKey, from: phoneKey, nonce: asked.nonce)
            }
            /// Still paired, and still there: a yes that comes after either is over is a yes to nobody.
            func isApproved(_ kind: YapperHandoffQuestion.Kind) async -> Bool {
                guard await handoff.approve(question(kind)), !Task.isCancelled else { return false }
                return devices.devices.contains { $0.tokenHash == device.tokenHash }
            }

            if [.send, .fetch].contains(asked.operation), await handoff.isBusy() {
                return Self.refusal(503, "This Mac is busy", "busy")
            }
            let declined = Self.refusal(403, "Declined on this Mac", "not_allowed")
            var expected: Data?, theirs: YapperBundle?
            switch asked.operation {
            case .status: break
            case .send:
                let bundle = try given()
                theirs = bundle
                // The same person already: there is nothing to ask.
                if mine?.identityKey == bundle.card.identityKey {
                    try handoff.vault.merge(bundle)
                } else {
                    guard await isApproved(.adopt(bundle.card)) else { return declined }
                    try handoff.vault.adopt(bundle)
                }
            case .fetch:
                guard let mine else { return Self.refusal(503, "No Yapper ID on this Mac", "unavailable") }
                guard await isApproved(.give(mine)) else { return declined }
                expected = mine.identityKey
            case .merge:
                let bundle = try given()
                theirs = bundle
                try handoff.vault.merge(bundle)
            }
            handoff.onCompleted()
            // With the photos that the iPhone has not got. For a fetch those follow once it has accepted.
            let bundle = try handoff.vault.bundle(for: theirs)
            // The yes was to that ID. This Mac may have become somebody else while it was asked for.
            guard expected == nil || expected == bundle.card.identityKey else { throw YapperID.Failure.notAuthentic }
            let envelope = try YapperHandoff.seal(bundle, .toPhone, from: macKey, to: phoneKey, nonce: asked.nonce)
            Log.info("yapper id: \(asked.operation.rawValue) done with a paired iPhone")
            return .json(200, YapperHandoff.Answer(envelope: envelope))
        } catch YapperVault.Failure.locked {
            return Self.refusal(403, "People & Voices is locked on this Mac", "privacy_locked")
        } catch YapperID.Failure.notAuthentic, YapperVault.Failure.noIdentity {
            return Self.refusal(403, "Not the same Yapper ID", "not_allowed")
        } catch is YapperID.Failure {
            return Self.refusal(400, "Invalid request", "invalid")
        } catch {
            Log.info("yapper id: a handoff could not be done")
            return Self.refusal(500, "Could not be saved on this Mac", "failed")
        }
    }
}
