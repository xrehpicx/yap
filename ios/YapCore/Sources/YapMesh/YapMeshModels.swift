import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What a link goes over.
public enum YapMeshTransportKind: Int, Codable, Sendable {
    case lan = 1
    /// Wi-Fi between two devices, without a network.
    case peerToPeer = 2
    case bluetooth = 3
    case relay = 4
    /// Inside one process, for tests.
    case loopback = 9

    public var label: String {
        switch self {
        case .lan: return "Wi-Fi"
        case .peerToPeer: return "Nearby"
        case .bluetooth: return "Bluetooth"
        case .relay: return "Your relay"
        case .loopback: return "This device"
        }
    }
}

public enum YapMeshDeliveryState: Equatable, Sendable {
    public enum Holder: Equatable, Sendable {
        /// Only this device has it.
        case here
        /// Another device of one's own has it too, and may meet them first.
        case ownDevice
    }

    public enum Reason: Equatable, Sendable {
        /// Their device could not open it, however often it was sealed anew.
        case refused
    }

    case waiting(on: Holder)
    case delivered(over: YapMeshTransportKind, at: Date)
    case notSent(Reason)
}

public struct YapMeshMessage: Identifiable, Equatable, Sendable, YapperSecret {
    public enum Body: Equatable, Sendable {
        case text(String)
        /// Something this Yap does not know, from a newer one.
        case unsupported
    }

    /// The op's.
    public let id: Data
    public let conversation: Data
    /// A Yapper ID.
    public let author: String
    public let authorDevice: Data
    public let isMine: Bool
    /// `t`: see `YapMeshClock`.
    public let time: UInt64
    public var body: Body
    public var replyTo: Data?
    /// Only of one's own.
    public var state: YapMeshDeliveryState?

    public var date: Date { YapMeshClock.date(time) }
}

public struct YapMeshMessagePreview: Equatable, Sendable, YapperSecret {
    public let isMine: Bool
    public let text: String
}

public struct YapMeshConversation: Identifiable, Equatable, Sendable, YapperSecret {
    public let id: Data
    /// The Yapper ID of the other person.
    public let peer: String
    public var title: String
    public var lastMessage: YapMeshMessagePreview?
    public var unreadCount: Int
    public var sortTime: UInt64
}

/// What the engine is doing. Holds no name and no key.
public struct YapMeshStatus: Equatable, Sendable {
    public enum Trouble: Equatable, Sendable {
        /// The file or its key cannot be used.
        case unreadable
        case notYours
        /// This device was taken off the list of its owner's devices.
        case removed
    }

    public var presence = YapMeshPresence.silent
    /// Whether the store is open.
    public var isOpen = false
    /// The Yapper IDs of those who have a device linked now, and one's own if it is another device.
    public var linked: Set<String> = []
    /// Contacts whose Yap has no version in common with this one.
    public var needsUpdate: Set<String> = []
    /// Contacts a device claimed to be of and is not.
    public var wrongIdentity: Set<String> = []
    public var trouble: YapMeshStatus.Trouble?
    /// The system does not let Yap use the local network, or it is not there.
    public var isNetworkUnavailable = false

    public init() {}
}

/// Chats are not shown to anybody yet. Yap has to be started with `-YapMeshRehearsal YES`: nothing that is
/// saved turns them on.
public enum YapMeshRehearsal {
    static let flag = "YapMeshRehearsal"

    public static var isAsked: Bool { isAsked(in: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)) }

    static func isAsked(in arguments: [String: Any]) -> Bool {
        (arguments[flag] as? NSString)?.boolValue ?? (arguments[flag] as? Bool) ?? false
    }
}
