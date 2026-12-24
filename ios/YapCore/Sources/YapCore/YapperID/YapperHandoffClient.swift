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
        /// The Mac is there, and could not do it or gave no sensible answer.
        case macFailed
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
            case .macFailed: return "Your Mac couldn’t do this. Nothing was changed. Try again in a moment."
            case .notAuthentic: return "The answer wasn’t from your Mac. Nothing was changed."
            }
        }
    }

    /// How long somebody has to get to the Mac.
    static let timeout: TimeInterval = 75
    /// And the Mac by itself, when nobody is asked.
    static let automaticTimeout: TimeInterval = 15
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

    /// Privacy Lock as it is saved, read again every time.
    var isPrivacyLocked: Bool { client.privacyLocked }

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

    private func ask(
        _ operation: YapperHandoff.Operation, _ exchange: Exchange, envelope: YapperHandoff.Envelope? = nil,
        phone: YapperHandoff.Phone? = nil, timeout: TimeInterval? = nil
    ) async throws -> YapperHandoff.Answer {
        do {
            return try await client.post(
                .yapperID, YapperHandoff.Request(operation: operation, nonce: exchange.nonce, envelope: envelope, phone: phone),
                to: exchange.mac, timeout: timeout)
        } catch let failure as YapMacParityExtraFailure {
            switch failure {
            case .privacyLocked: throw YapperVault.Failure.locked
            case .macLocked: throw Failure.macLocked
            case .notAllowed: throw Failure.declined
            case .unsupported, .updateRequired: throw Failure.macTooOld
            case .busy: throw Failure.macBusy
            case .unavailable: throw Failure.macHasNone
            case .unauthorized, .disabled: throw Failure.needsNewPairing
            case .unreachable, .timeout: throw Failure.unreachable
            case .server, .badResponse, .invalid, .tooLarge, .tooLong, .paused: throw Failure.macFailed
            }
        } catch let error as YapPeerSyncError {
            switch error {
            case .unauthenticatedRefusal: throw Failure.needsNewPairing
            case .badResponse, .notYap, .server: throw Failure.macFailed
            default: throw Failure.unreachable
            }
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
    public struct PhotoStep: Equatable, Sendable {
        fileprivate let mine: Data
        fileprivate let theirs: Data
    }

    /// The same as `merge` without the user having asked, using a seed proof. Nobody at the Mac is asked either.
    ///
    /// What a merge sends has the seed in it, so the Mac first shows that it has that already: a card is
    /// no proof, since everybody may have one. Nil for a Mac that is somebody else, or has an older Yap.
    /// - Parameter last: what came of it the last time. When nothing is different since, nothing is sent.
    public func keepPhotosInStep(with mac: YapPairedMac, last: PhotoStep? = nil) async throws -> PhotoStep? {
        guard Self.canHandOff(to: mac), let mine = try vault.snapshot().card else { return nil }
        let exchange = try begin(with: mac)
        let theirs = try await ask(.status, exchange)
        let question = YapperHandoff.question(
            nonce: exchange.nonce, phone: exchange.phoneKey.publicKey.rawRepresentation, mac: exchange.macKey)
        guard theirs.card?.identityKey == mine.identityKey, let stamp = theirs.stamp, let proof = theirs.proof,
              try vault.isProof(proof, of: stamp, for: question) else { return nil }
        let step = PhotoStep(mine: try vault.stamp(), theirs: stamp)
        guard step.mine != step.theirs, step != last else { return step }
        try await merge(with: mac)
        return PhotoStep(mine: try vault.stamp(), theirs: stamp)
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

    // MARK: With nobody asked

    /// What came of `keepInStep`.
    public enum Step: Equatable, Sendable {
        /// Neither of the two is anybody.
        case nobody
        /// There was nothing to bring over.
        case inStep
        /// The same person on both, and what one of them did not know yet went over.
        case merged
        /// The Mac was nobody, and is who this iPhone is.
        case macJoined
        /// This iPhone was nobody, and is who the Mac is.
        case phoneJoined
        /// Two different people. Nothing was changed: somebody has to choose, by hand.
        case differs(YapperCard)
        /// The ID was deleted on one of the two, or that one still has the seed of another. Nothing was
        /// changed: it comes back only when somebody says so.
        case declined
    }

    /// Makes this iPhone and the Mac the same person when one of them is nobody, and brings them in step when
    /// they already are. It never replaces anybody and never brings back an ID that was deleted.
    ///
    /// Nothing is asked of a person. That they own both was settled when they paired them, which is why it
    /// goes over no other pairing than one that `begin` takes.
    ///
    /// - Parameter mayGo: asked before each step, besides the lock: whether this is still that Mac, and
    ///   nothing is being recorded.
    public func keepInStep(with mac: YapPairedMac, mayGo: @escaping @Sendable () async -> Bool = { true }) async throws -> Step {
        func check() async throws { if await !mayGo() { throw CancellationError() } }
        func exchange(_ operation: YapperHandoff.Operation, _ bundle: YapperBundle?) async throws -> YapperBundle {
            let next = try begin(with: mac)
            let sealed = try bundle.map {
                try YapperHandoff.seal($0, .toMac, from: next.phoneKey, to: next.macKey, nonce: next.nonce)
            }
            try await check()
            let answer = try await ask(operation, next, envelope: sealed, timeout: Self.automaticTimeout)
            guard let back = answer.envelope else { throw Failure.notAuthentic }
            let opened = try open(back, next)
            try await check()
            return opened
        }
        func finishPhotos(after first: YapperBundle, pullFirst: Bool = false) async throws {
            var back = first
            var needsPull = pullFirst
            for _ in 0..<Self.maxPhotoRounds {
                let next = try vault.bundle(for: back)
                let wantsMore = next.wants?.isEmpty == false && (needsPull || back.photos?.isEmpty == false)
                guard next.photos?.isEmpty == false || wantsMore else { return }
                needsPull = false
                back = try await exchange(.merge, next)
                try vault.merge(back)
            }
        }

        let first = try begin(with: mac)
        try await check()
        let mine = try vault.standing()
        let answer = try await ask(.status, first, phone: .init(card: mine.card), timeout: Self.automaticTimeout)
        try await check()

        switch (mine.card, answer.card) {
        case (nil, nil):
            return .nobody
        case (let mine?, let theirs?) where mine.identityKey != theirs.identityKey:
            return .differs(theirs)
        case (_?, _?):
            if let digest = mine.digest, digest == answer.standing?.digest { return .inStep }
            // A Mac from before this knows `merge`, and asks nobody about it either.
            let back = try await exchange(answer.standing == nil ? .merge : .automatic, try vault.bundle())
            try vault.merge(back)
            try await finishPhotos(after: back)
            return .merged
        case (let mine?, nil):
            guard let standing = answer.standing else { throw Failure.macTooOld }
            guard !standing.wasErased, standing.forgottenID == nil || standing.forgottenID == mine.yapperID else { return .declined }
            let back = try await exchange(.automatic, try vault.bundle())
            try vault.merge(back)
            try await finishPhotos(after: back)
            return .macJoined
        case (nil, let theirs?):
            guard answer.standing != nil else { throw Failure.macTooOld }
            // Asked before the seed is sent for, and once more by the vault when it is here.
            guard !mine.wasErased, mine.forgottenID == nil || mine.forgottenID == theirs.yapperID else { return .declined }
            let bundle = try await exchange(.automatic, nil)
            guard bundle.card.identityKey == theirs.identityKey else { throw Failure.notAuthentic }
            try vault.adoptIfNobody(bundle)
            try await finishPhotos(after: bundle, pullFirst: true)
            return .phoneJoined
        }
    }
}
