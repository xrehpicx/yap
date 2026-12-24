import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// Where notifications of Chats are shown. Each platform has its own.
public protocol YapMeshNoticePosting: AnyObject {
    /// `chat` groups them. Neither says who it is from.
    func post(id: String, chat: String, title: String, body: String)
    /// Those of a chat, or of all of them, whether they were shown already or not.
    func withdraw(chat: String?)
}

/// What a message that has just come is told of, and when nothing is. On the main thread.
public final class YapMeshNotices: @unchecked Sendable {
    /// More than this at once is somebody catching up.
    static let most = 3
    static let prefix = "yap.chat."
    private let poster: YapMeshNoticePosting
    private let isLocked: () -> Bool
    /// The Yapper ID of whoever's chat is on the screen, with the app in front.
    public var open: String?

    /// - Parameter isLocked: Privacy Lock, read afresh.
    public init(poster: YapMeshNoticePosting, isLocked: @escaping () -> Bool) {
        self.poster = poster
        self.isLocked = isLocked
    }

    /// Random to whoever reads it: the chat's id is made from the keys of both.
    public static func thread(_ conversation: Data) -> String { prefix + conversation.hex }

    public func take(_ arrivals: [YapMeshArrival]) {
        for arrival in arrivals.suffix(Self.most) where !arrival.isMuted && arrival.peer != open {
            let line = YapMeshWords.line(arrival.message.body, isMine: false, name: arrival.author ?? arrival.title)
            var text = line.text
            // What happened says by itself who it was.
            if case .event = arrival.message.body {} else if let author = arrival.author { text = "\(author): \(text)" }
            // Asked last, before each one.
            guard !isLocked() else { return lock() }
            poster.post(
                id: Self.prefix + arrival.message.id.hex, chat: Self.thread(arrival.message.conversation), title: arrival.title,
                body: String(text.prefix(240)))
        }
    }

    /// The chat was opened.
    public func seen(_ conversation: Data) { poster.withdraw(chat: Self.thread(conversation)) }
    /// Privacy Lock is on: none is left, wherever it is shown.
    public func lock() { poster.withdraw(chat: nil) }
}
