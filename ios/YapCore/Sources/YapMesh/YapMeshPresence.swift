import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Whether this device may be noticed at all. One function decides, and nothing else starts a transport.
///
/// `silent` is no record, no listener, no dialling, and no looking either: the question whether there is
/// a Yap near tells the network that somebody with a Yap is asking.
public enum YapMeshPresence: Equatable, Sendable {
    case silent
    /// A token and the tags that contacts know.
    case contacts
    /// A name as well.
    case everyone

    public static func presence(
        isPrivacyLocked: Bool?, visibility: YapperVisibility, isGhostModeOn: Bool?, isNearbyOn: Bool?, hasIdentity: Bool,
        now: Date
    ) -> YapMeshPresence {
        // What cannot be told counts as a reason to be silent.
        guard hasIdentity, isPrivacyLocked == false, isNearbyOn == true, isGhostModeOn == false else { return .silent }
        switch visibility.mode(at: now) {
        case .ghost: return .silent
        case .contactsOnly: return .contacts
        case .everyone: return .everyone
        }
    }
}

/// What `presence` is told, read afresh each time.
public struct YapMeshConditions: Sendable {
    /// Nil when it cannot be told, which counts as locked.
    public var isPrivacyLocked: Bool?
    public var visibility: YapperVisibility
    /// Nil when it cannot be told, which counts as on.
    public var isGhostModeOn: Bool?
    /// The person's own switch. Nil counts as off.
    public var isNearbyOn: Bool?

    public init(isPrivacyLocked: Bool?, visibility: YapperVisibility, isGhostModeOn: Bool?, isNearbyOn: Bool?) {
        self.isPrivacyLocked = isPrivacyLocked
        self.visibility = visibility
        self.isGhostModeOn = isGhostModeOn
        self.isNearbyOn = isNearbyOn
    }
}
