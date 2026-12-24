import CryptoKit
import Foundation

// Who may see that somebody is near. Nothing here has a radio: it is what one would be told.

/// What the user chose. Contacts Only until they choose otherwise.
public struct YapperVisibility: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case contactsOnly
        /// For ten minutes, then Contacts Only again.
        case everyone = "public"
        case ghost
    }

    public static let publicDuration: TimeInterval = 10 * 60

    private var chosen: Mode
    /// Only for Public, which is the one that ends.
    private var openedAt: Date?

    public init(_ mode: Mode = .contactsOnly, at now: Date = Date()) {
        chosen = mode
        openedAt = mode == .everyone ? now : nil
    }

    /// What it is now. A clock that was set back does not make Public last longer.
    public func mode(at now: Date = Date()) -> Mode {
        guard chosen == .everyone else { return chosen }
        guard let openedAt, (0..<Self.publicDuration).contains(now.timeIntervalSince(openedAt)) else { return .contactsOnly }
        return .everyone
    }

    /// When Public ends. Nil when it is not on.
    public func publicUntil(now: Date = Date()) -> Date? {
        mode(at: now) == .everyone ? openedAt?.addingTimeInterval(Self.publicDuration) : nil
    }

    /// - Parameters:
    ///   - isPrivacyLocked: nil when it cannot be told, which counts as locked.
    ///   - isAmbientRecording: people nearby have to be able to know that they are listened to, so
    ///     that much is said even by a ghost, and nothing about whose device it is.
    public func broadcast(isPrivacyLocked: Bool?, isAmbientRecording: Bool, now: Date = Date()) -> YapperBroadcast {
        guard isPrivacyLocked == false, mode(at: now) != .ghost else { return isAmbientRecording ? .listeningOnly : .nothing }
        return mode(at: now) == .everyone ? .everyone : .contacts
    }
}

/// Who Can Find You: the one setting the user sees. Behind it are two things that are kept, what was picked
/// (`YapperVisibility`) and the say-so to use the radio at all, which is given by a tap and by nothing else.
public enum YapperReach: String, CaseIterable, Sendable {
    case contactsOnly
    case everyone
    case nobody

    public var label: String {
        switch self {
        case .contactsOnly: return "Contacts Only"
        case .everyone: return "Everyone (10 min)"
        case .nobody: return "Nobody (Ghost)"
        }
    }

    public var mode: YapperVisibility.Mode {
        switch self {
        case .contactsOnly: return .contactsOnly
        case .everyone: return .everyone
        case .nobody: return .ghost
        }
    }

    /// What picking it makes of the say-so: given by the two that can be found, and left as it was by the
    /// one that hides. Nothing ever takes it for given.
    public var givesConsent: Bool { self != .nobody }

    /// Everybody who is near, by name: "Maya is nearby", "Maya, Dev and Sana are nearby". Nobody is left out
    /// or counted: whoever reads it wants to know who.
    public static func nearbyLine(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return "\(names[0]) is nearby"
        default: return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1]) are nearby"
        }
    }

    /// What is shown as picked. Without the say-so nobody can find this device, whatever was picked before.
    public static func shown(_ visibility: YapperVisibility, hasConsent: Bool, now: Date = Date()) -> YapperReach {
        guard hasConsent else { return .nobody }
        switch visibility.mode(at: now) {
        case .contactsOnly: return .contactsOnly
        case .everyone: return .everyone
        case .ghost: return .nobody
        }
    }
}

public enum YapperBroadcast: Equatable, Sendable {
    case nothing
    /// `amb=1` and a token that changes. No name, and no key or tag that is this person's or this device's.
    case listeningOnly
    /// A token and the tags contacts know.
    case contacts
    /// A name as well.
    case everyone
}

/// How contacts know each other in what anybody can hear: a tag of four bytes for each of them, which
/// is another one every ten minutes and for every token. Whoever only has somebody's card, and is not
/// in their contacts, can make nothing of them.
public enum YapperTag {
    public static let bytes = 4
    public static let bucketSeconds: TimeInterval = 600
    /// How many tags are sent, whatever the number of contacts.
    public static let paddedCounts = [16, 64, 128]

    static func bucket(_ date: Date) -> UInt64 { YapperID.seconds(date) / UInt64(bucketSeconds) }

    /// `K_ab`: the same for both, from one's own seed and the other's card.
    static func pairKey(_ root: YapperRoot, _ theirDiscoveryKey: Data) throws -> SymmetricKey {
        let mine = try root.discoveryKey()
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirDiscoveryKey),
              let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs)
        else { throw YapperID.Failure.malformed }
        let keys = [mine.publicKey.rawRepresentation, theirDiscoveryKey].sorted { $0.lexicographicallyPrecedes($1) }
        return YapperID.derive(SymmetricKey(data: shared.withUnsafeBytes { Data($0) }), "contact-pair", context: keys[0] + keys[1])
    }

    /// `sender` is the identity key of whoever sends it: the two of them send different tags.
    static func tag(_ key: SymmetricKey, sender: Data, token: Data, bucket: UInt64) -> Data {
        var writer = YapperWriter()
        writer.raw(YapperID.label("tag"))
        writer.raw(sender)
        writer.number(UInt32(token.count))
        writer.raw(token)
        writer.number(bucket)
        return Data(HMAC<SHA256>.authenticationCode(for: writer.data, using: key)).prefix(bytes)
    }

    /// One for each contact, filled up with random ones and in no order. With more than 128 contacts
    /// another 128 of them are chosen each time.
    static func tags(root: YapperRoot, contacts: [YapperCard], token: Data, now: Date = Date()) throws -> [Data] {
        let me = try root.identityPublicKey(), bucket = bucket(now), most = paddedCounts[paddedCounts.count - 1]
        var tags = contacts.shuffled().prefix(most).compactMap { card in
            (try? pairKey(root, card.discoveryKey)).map { tag($0, sender: me, token: token, bucket: bucket) }
        }
        let count = paddedCounts.first { tags.count <= $0 } ?? most
        while tags.count < count { tags.append(YapperID.randomBytes(bytes)) }
        return tags.shuffled()
    }

    /// Whose tags may be among these. A hint and no more: a tag can be there by chance, or repeated by
    /// somebody else. Only a handshake says who it is.
    static func matches(
        _ tags: [Data], root: YapperRoot, contacts: [YapperCard], token: Data, now: Date = Date()
    ) -> [YapperCard] {
        let heard = Set(tags.map { Data($0) }), current = bucket(now)
        return contacts.filter { card in
            guard let key = try? pairKey(root, card.discoveryKey) else { return false }
            return [current, current &- 1, current + 1].contains {
                heard.contains(tag(key, sender: card.identityKey, token: token, bucket: $0))
            }
        }
    }

    /// How the devices of one person know each other. Looks random to everybody else.
    static func ownDeviceTag(root: YapperRoot, token: Data, now: Date = Date()) -> Data {
        tag(root.ownDevicesKey(), sender: Data(), token: token, bucket: bucket(now))
    }
}
