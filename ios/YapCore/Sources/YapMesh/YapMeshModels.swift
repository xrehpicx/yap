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
    case read(at: Date)
    case notSent(Reason)
}

/// Why there is only the place of a message left.
public enum YapMeshRemoval: Int, Equatable, Sendable {
    case deleted = 1
    case takenBack = 2
    case expired = 3
    /// Whoever sent this place along did not have the words any more.
    case missing = 4
    /// Deleted by this person, for themselves.
    case hidden = 5

    /// Of two reasons the one that is told, whichever came first.
    var weight: Int {
        switch self {
        case .hidden: return 5
        case .takenBack: return 4
        case .deleted: return 3
        case .expired: return 2
        case .missing: return 1
        }
    }
}

/// What somebody is doing in a chat at this moment.
public enum YapMeshLive: UInt8, Equatable, Sendable {
    case nothing = 0
    case typing = 1
    case recording = 2
}

/// An attachment as the screen has it.
public struct YapMeshMedia: Equatable, Sendable, YapperSecret {
    public enum Standing: Equatable, Sendable {
        /// All of it can be opened here.
        case here
        /// On its way, or stopped on it: how much of it is here.
        case coming(Double)
        /// It is fetched once a device that has it is near.
        case waiting
        /// Somebody stopped it on its way: how much of it is here.
        case paused(Double)
        /// There is no room for it here. How much is needed, in bytes.
        case noRoom(Int64)
        /// It is large, or was let go of to make room: only fetched when it is asked for.
        case asks
    }

    public var attachment: YapMeshAttachment
    public var caption: String
    public var standing: Standing
    /// That of the sender, or else the one that was made here.
    public var transcript: YapMeshAttachment.Transcript?
    /// Whether it was listened to on this device.
    public var isPlayed: Bool
}

/// What a chat tells in a line of its own.
public enum YapMeshEvent: Equatable, Sendable {
    case screenshotsAllowed
    case screenshotsOff
    case screenshotTaken
    case left
    case groupMade(String)
    /// Whoever sees it was put into it by the author.
    case groupJoined(String)
    case groupRenamed(String)
    /// By name.
    case groupAdded([String], sharesHistory: Bool)
    case groupRemoved([String])
    case groupEnded
}

public struct YapMeshReaction: Equatable, Sendable, YapperSecret {
    /// A Yapper ID.
    public let author: String
    public let isMine: Bool
    public let emoji: String
}

/// The message that is answered, in a line.
public struct YapMeshQuote: Equatable, Sendable, YapperSecret {
    public let id: Data
    public let isMine: Bool
    public var authorName = ""
    /// Nil when it is not there any more.
    public let body: YapMeshMessage.Body?
}

public struct YapMeshMessage: Identifiable, Equatable, Sendable, YapperSecret {
    public enum Body: Equatable, Sendable {
        case text(String)
        case media(YapMeshMedia)
        /// What it was, if it was not text.
        case removed(YapMeshRemoval, YapMeshAttachment.Kind?)
        /// Something that happened in the chat, told in a line of its own.
        case event(YapMeshEvent)
        /// Something this Yap does not know, from a newer one.
        case unsupported
    }

    /// The op's.
    public let id: Data
    public let conversation: Data
    /// A Yapper ID.
    public let author: String
    /// As the group knows them. Empty between two people, where the chat says it.
    public var authorName = ""
    public let authorDevice: Data
    public let isMine: Bool
    /// `t`: see `YapMeshClock`.
    public let time: UInt64
    public var body: Body
    public var quote: YapMeshQuote?
    /// Only of one's own.
    public var state: YapMeshDeliveryState?
    public var editedAt: Date?
    public var reactions: [YapMeshReaction] = []
    public var isUnread = false

    public var date: Date { YapMeshClock.date(time) }

    /// Whether to offer to get it once its sender is near. Also when no copy may be kept: it is looked at in Yap then.
    public func canWaitForSender(isNear: Bool) -> Bool {
        guard !isMine, !isNear, case .media(let media) = body else { return false }
        return media.standing != .here
    }
}

/// A message that has just come, for a notification.
public struct YapMeshArrival: Equatable, Sendable, YapperSecret {
    public let message: YapMeshMessage
    /// The Yapper ID of the other person, or `YapMeshGroup.key`.
    public let peer: String
    public let title: String
    /// Who in the group. Nil between two people.
    public var author: String?
    public let isMuted: Bool
}

/// A device on the signed list of somebody.
public struct YapMeshDevice: Identifiable, Equatable, Sendable, YapperSecret {
    public let id: Data
    public let kind: YapperDeviceKind
    /// When this device last had a link to it.
    public let lastLink: Date?
}

public struct YapMeshConversation: Identifiable, Equatable, Sendable, YapperSecret {
    public let id: Data
    /// The Yapper ID of the other person, or `YapMeshGroup.key`.
    public let peer: String
    public var title: String
    public var address: YapMeshAddress
    /// Nil between two people.
    public var group: YapMeshGroup?
    /// Off for every chat. Between two people both have to allow them, in a group its admin does, and it is told
    /// in the chat.
    public var allowsScreenshots = false
    /// What this person said of it.
    public var iAllowScreenshots = false
    public var lastMessage: YapMeshMessage?
    public var unreadCount: Int
    public var sortTime: UInt64
    public var isPinned = false
    public var isMuted = false
    public var draft = ""

    /// Of the other person. Nil for a group.
    public var card: YapperCard? { if case .person(let card) = address { return card } else { return nil } }
}

/// Something else than chats, over a link that is up: who said it is as sure as in a chat.
public struct YapMeshAside: Sendable, YapperSecret {
    /// The most of one. What is larger goes in pieces.
    public static let maxBytes = 200_000
    /// Whom it is for. 1 is the Table Session.
    public let topic: UInt8
    public let data: Data
    public let from: YapMeshNear
}

/// A device that is linked now.
public struct YapMeshNear: Equatable, Hashable, Sendable, YapperSecret {
    public let identity: Data
    public let device: Data
    public let kind: YapperDeviceKind
    /// Another device of one's own.
    public let isOwn: Bool
    /// At the same table and not a contact. There are no chats with them.
    public let isGuest: Bool
    public var yapperID: String { YapperID.id(of: identity) }

    public init(identity: Data, device: Data, kind: YapperDeviceKind, isOwn: Bool, isGuest: Bool = false) {
        self.identity = identity
        self.device = device
        self.kind = kind
        self.isOwn = isOwn
        self.isGuest = isGuest
    }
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
    public var linkedDevices: Set<Data> = []
    /// Those devices, and at a table those of its guests, in one order.
    public var near: [YapMeshNear] = []
    /// What contacts are doing in their chat with this person now, by their Yapper ID.
    public var live: [String: YapMeshLive] = [:]
    /// Contacts whose Yap has no version in common with this one.
    public var needsUpdate: Set<String> = []
    /// Contacts a device claimed to be of and is not.
    public var wrongIdentity: Set<String> = []
    public var trouble: YapMeshStatus.Trouble?
    /// The system does not let Yap use the local network, or it is not there.
    public var isNetworkUnavailable = false

    public init() {}
}
