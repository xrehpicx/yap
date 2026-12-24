import Foundation

// The iPhone's end of the handoff (`YapperHandoff`). The Mac's is `YapperHandoffEngine.swift`.

public struct YapperHandoffClient: Sendable {
    public enum Failure: Error, Equatable, Sendable, LocalizedError {
        /// Paired before pairings were encrypted from the start, so neither has the other's key.
        case needsNewPairing
        /// Nobody said yes at the Mac.
        case declined
        case macHasNone
        /// People & Voices is locked on the Mac.
        case macLocked
        case macTooOld
        case macBusy
        case unreachable
        /// It is not from this Mac, or not for this iPhone.
        case notAuthentic

        public var errorDescription: String? {
            switch self {
            case .needsNewPairing: return "Pair this Mac again first. This pairing is from before Yap could do this safely."
            case .declined: return "It wasn’t approved on your Mac. Nothing was changed."
            case .macHasNone: return "There’s no Yapper ID on this Mac yet."
            case .macLocked: return "People is locked on your Mac. Unlock it there and try again."
            case .macTooOld: return "Update Yap on your Mac first."
            case .macBusy: return "Your Mac is busy. Try again in a moment."
            case .unreachable: return "Your Mac didn’t answer. Open Yap on it and try again."
            case .notAuthentic: return "The answer wasn’t from your Mac. Nothing was changed."
            }
        }
    }

    /// How long somebody has to get to the Mac.
    static let timeout: TimeInterval = 75
    private static let maxPhotoRounds = 40

    private let client: YapMacParityClient
    private let vault: YapperVault
    private let tokens: YapSyncTokenStoring

    /// - Parameter transport: one that sends nothing but sealed. `YapPhoneSyncE2EETransport` has it
    ///   as `requiringEncryption`.
    init(
        transport: YapSyncTransport, versions: YapMacVersionCheck, vault: YapperVault, tokens: YapSyncTokenStoring,
        isPrivacyLocked: @escaping @Sendable () -> Bool
    ) {
        client = YapMacParityClient(transport: transport, versions: versions, isPrivacyLocked: isPrivacyLocked)
        self.vault = vault
        self.tokens = tokens
    }

    #if canImport(Network) && canImport(Security)
    /// The app's own: whatever is known of a Mac, this sends nothing in the clear.
    public init(vault: YapperVault, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(
            transport: YapPhoneSyncE2EETransport.standard.requiringEncryption, versions: .standard, vault: vault,
            tokens: YapKeychainTokenStore(), isPrivacyLocked: isPrivacyLocked)
    }
    #endif

    /// Whether this pairing can carry an identity at all.
    public static func canHandOff(to mac: YapPairedMac) -> Bool { mac.e2eeRequired && mac.macE2EEPubKey != nil }

    /// What is about to be asked, with the digits both sides show.
    public struct Exchange: Sendable {
        public let matchCode: String
        fileprivate let nonce: Data
        fileprivate let phoneKey: YapperHandoff.PrivateKey
        fileprivate let macKey: Data
        fileprivate let mac: YapPairedMac
    }

    public func begin(with mac: YapPairedMac) throws -> Exchange {
        guard Self.canHandOff(to: mac), let macKey = mac.macE2EEPubKey else { throw Failure.needsNewPairing }
        let phoneKey = YapSyncIdentity.key(in: tokens), nonce = YapperID.randomBytes(YapperHandoff.nonceBytes)
        return Exchange(
            matchCode: YapperHandoff.matchCode(nonce: nonce, phone: phoneKey.publicKey.rawRepresentation, mac: macKey),
            nonce: nonce, phoneKey: phoneKey, macKey: macKey, mac: mac)
    }

    private func ask(_ operation: YapperHandoff.Operation, _ exchange: Exchange, envelope: YapperHandoff.Envelope? = nil)
        async throws -> YapperHandoff.Answer
    {
        do {
            return try await client.post(
                .yapperID, YapperHandoff.Request(operation: operation, nonce: exchange.nonce, envelope: envelope), to: exchange.mac)
        } catch let failure as YapMacParityExtraFailure {
            switch failure {
            case .privacyLocked: throw YapperVault.Failure.locked
            case .macLocked: throw Failure.macLocked
            case .notAllowed: throw Failure.declined
            case .unsupported, .updateRequired: throw Failure.macTooOld
            case .busy: throw Failure.macBusy
            case .unavailable: throw Failure.macHasNone
            case .unauthorized, .disabled: throw Failure.needsNewPairing
            default: throw Failure.unreachable
            }
        } catch let error as YapPeerSyncError {
            throw error == .unauthenticatedRefusal ? Failure.needsNewPairing : Failure.unreachable
        }
    }

    /// Whose ID the Mac has. Nil when it has none. Nobody is asked there.
    public func status(of mac: YapPairedMac) async throws -> YapperCard? {
        try await ask(.status, begin(with: mac)).card
    }

    /// Makes the Mac be who this iPhone is, once somebody there has said yes. What the Mac knew of
    /// contacts comes back, and joins what is here.
    public func send(_ exchange: Exchange) async throws { try await give(.send, exchange) }

    /// Brings the contacts and the photos of the two in step. The Mac refuses unless it is the same person.
    public func merge(with mac: YapPairedMac) async throws { try await give(.merge, begin(with: mac)) }

    /// What the two had when they were last looked at. For whoever asks again and again.
    public struct Step: Equatable, Sendable {
        fileprivate let mine: Data
        fileprivate let theirs: Data
    }

    /// The same as `merge` without the user having asked, after a sync. Nobody at the Mac is asked either.
    ///
    /// What a merge sends has the seed in it, so the Mac first shows that it has that already: a card is
    /// no proof, since everybody may have one. Nil for a Mac that is somebody else, or has an older Yap.
    /// - Parameter last: what came of it the last time. When nothing is different since, nothing is sent.
    public func keepInStep(with mac: YapPairedMac, last: Step? = nil) async throws -> Step? {
        guard Self.canHandOff(to: mac), let mine = try vault.snapshot().card else { return nil }
        let exchange = try begin(with: mac)
        let theirs = try await ask(.status, exchange)
        let question = YapperHandoff.question(
            nonce: exchange.nonce, phone: exchange.phoneKey.publicKey.rawRepresentation, mac: exchange.macKey)
        guard theirs.card?.identityKey == mine.identityKey, let stamp = theirs.stamp, let proof = theirs.proof,
              try vault.isProof(proof, of: stamp, for: question) else { return nil }
        let step = Step(mine: try vault.stamp(), theirs: stamp)
        guard step.mine != step.theirs, step != last else { return step }
        try await merge(with: mac)
        return Step(mine: try vault.stamp(), theirs: stamp)
    }

    /// The photos the other one has not got follow, a few at a time.
    private func give(_ operation: YapperHandoff.Operation, _ exchange: Exchange) async throws {
        var back = try await give(vault.bundle(), operation, exchange)
        for _ in 0..<Self.maxPhotoRounds {
            let next = try vault.bundle(for: back)
            // Nothing for the Mac, and nothing it has just sent some of and has more of.
            guard next.photos?.isEmpty == false || (next.wants?.isEmpty == false && back.photos?.isEmpty == false) else { return }
            back = try await give(next, .merge, begin(with: exchange.mac))
        }
    }

    private func give(_ bundle: YapperBundle, _ operation: YapperHandoff.Operation, _ exchange: Exchange) async throws -> YapperBundle {
        let envelope = try YapperHandoff.seal(bundle, .toMac, from: exchange.phoneKey, to: exchange.macKey, nonce: exchange.nonce)
        guard let answer = try await ask(operation, exchange, envelope: envelope).envelope else { throw Failure.notAuthentic }
        let back = try open(answer, exchange)
        try vault.merge(back)
        return back
    }

    /// Whoever the Mac is, once somebody there has said yes. Nothing is changed here until `accept`.
    public func fetch(_ exchange: Exchange) async throws -> Received {
        guard let envelope = try await ask(.fetch, exchange).envelope else { throw Failure.macHasNone }
        return Received(bundle: try open(envelope, exchange))
    }

    private func open(_ envelope: YapperHandoff.Envelope, _ exchange: Exchange) throws -> YapperBundle {
        do {
            return try YapperHandoff.open(
                envelope, .toPhone, with: exchange.phoneKey, from: exchange.macKey, nonce: exchange.nonce)
        } catch { throw Failure.notAuthentic }
    }

    /// Somebody this iPhone could be. In memory only.
    public struct Received: Sendable, YapperSecret {
        fileprivate let bundle: YapperBundle
        public var card: YapperCard { bundle.card }
    }

    /// The person with the iPhone said yes too.
    public func accept(_ received: Received) throws { try vault.adopt(received.bundle) }
}
