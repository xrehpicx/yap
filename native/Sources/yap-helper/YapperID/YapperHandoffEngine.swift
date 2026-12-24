import Foundation

// The Mac's end of the handoff (`YapperHandoff`): an iPhone and this Mac become the same person. The
// iPhone's is `YapperHandoffClient.swift`.
//
// The iPhone always asks: this Mac cannot reach it. What this Mac can do is say, in the `stamp` that goes
// with every remote status, that there is something to ask about (`YapperDesk.ask`).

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

/// A paired iPhone that keeps its ID in step with this Mac's, as it last described itself.
struct YapperPhone: Equatable, Sendable {
    var deviceID: String
    var name: String
    /// Nil when it is nobody.
    var card: YapperCard?
}

extension PhoneSyncDevice {
    /// Whether an identity may go over this pairing at all. An `e2eeVersion` alone is not enough: an old
    /// pairing gets one as soon as its iPhone seals something, and neither has the other's proven key.
    var canCarryYapperID: Bool { e2eeVersion != nil && publicKey != nil }
}

struct YapperHandoffHost: Sendable {
    var vault: YapperVault
    /// Asks the person at this Mac. False when nobody answers in time.
    var approve: @Sendable (YapperHandoffQuestion) async -> Bool
    /// Something is being dictated or recorded: no question gets in the way of that.
    var isBusy: @Sendable () async -> Bool = { false }
    /// What was asked for is done, and kept: whatever shows this Mac's ID reads it again. Any thread.
    var onCompleted: @Sendable () -> Void = {}
    /// The lock as it is saved, besides what the vault asks.
    var isLockedOnDisk: @Sendable () -> Bool = { false }
    /// An iPhone that keeps in step said who it is. Any thread.
    var onPhone: @Sendable (YapperPhone) -> Void = { _ in }
    /// Changes when a paired iPhone has a reason to ask. Any thread.
    var stamp: @Sendable () -> Int? = { nil }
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

        // The saved lock counts for everything, whether somebody is asked or not. Asked again after each wait,
        // and right before anything is written or said.
        func requireOpen() throws { if handoff.isLockedOnDisk() { throw YapperVault.Failure.locked } }
        func heard(_ card: YapperCard?) {
            handoff.onPhone(YapperPhone(deviceID: device.deviceId, name: device.deviceName, card: card))
        }

        do {
            try requireOpen()
            // Somebody who only looks whose ID this is, by hand, is told that also while this Mac records.
            if asked.operation != .status || asked.phone != nil, await handoff.isBusy() {
                return Self.refusal(503, "This Mac is busy", "busy")
            }
            try requireOpen()
            if asked.operation == .status, let phone = asked.phone {
                let standing = try handoff.vault.standing()
                try requireOpen()
                heard(phone.card)
                return .json(200, YapperHandoff.Answer(
                    card: standing.card, standing: .init(
                        digest: standing.digest, wasErased: standing.wasErased, forgottenID: standing.forgottenID)))
            }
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
                try requireOpen()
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
            func isStillPaired() -> Bool { devices.devices.contains { $0.tokenHash == device.tokenHash } }
            /// Still paired, and still there: a yes that comes after either is over is a yes to nobody.
            func isApproved(_ kind: YapperHandoffQuestion.Kind) async -> Bool {
                guard await handoff.approve(question(kind)), !Task.isCancelled else { return false }
                return isStillPaired()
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
                    try requireOpen()
                    try handoff.vault.merge(bundle)
                } else {
                    guard await isApproved(.adopt(bundle.card)) else { return declined }
                    try requireOpen()
                    try handoff.vault.adopt(bundle)
                }
                heard(bundle.card)
            case .fetch:
                guard let mine else { return Self.refusal(503, "No Yapper ID on this Mac", "unavailable") }
                guard await isApproved(.give(mine)) else { return declined }
                expected = mine.identityKey
            case .merge:
                let bundle = try given()
                theirs = bundle
                try requireOpen()
                try handoff.vault.merge(bundle)
                heard(bundle.card)
            case .automatic:
                guard isStillPaired() else { return declined }
                if asked.envelope != nil {
                    let bundle = try given()
                    theirs = bundle
                    try requireOpen()
                    // Throws rather than replace anybody.
                    try handoff.vault.adoptIfNobody(bundle)
                    heard(bundle.card)
                    expected = bundle.card.identityKey
                } else {
                    guard let mine else { return Self.refusal(503, "No Yapper ID on this Mac", "unavailable") }
                    expected = mine.identityKey
                }
            }
            // Giving it away changed nothing here.
            if asked.operation != .automatic || asked.envelope != nil { handoff.onCompleted() }
            try requireOpen()
            // With the photos that the iPhone has not got. For a fetch those follow once it has accepted.
            let bundle = try handoff.vault.bundle(for: theirs)
            // The yes was to that ID. This Mac may have become somebody else while it was asked for.
            guard expected == nil || expected == bundle.card.identityKey else { throw YapperID.Failure.notAuthentic }
            let envelope = try YapperHandoff.seal(bundle, .toPhone, from: macKey, to: phoneKey, nonce: asked.nonce)
            try requireOpen()
            Log.info("yapper id: \(asked.operation.rawValue) done with a paired iPhone")
            return .json(200, YapperHandoff.Answer(envelope: envelope))
        } catch YapperVault.Failure.locked {
            return Self.refusal(403, "People & Voices is locked on this Mac", "privacy_locked")
        } catch YapperVault.Failure.alreadyThere {
            return Self.refusal(409, "This Mac has another Yapper ID", "not_allowed")
        } catch YapperVault.Failure.erased {
            return Self.refusal(410, "The Yapper ID was deleted on this Mac", "not_allowed")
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
