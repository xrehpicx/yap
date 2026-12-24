import Foundation
import YapMesh

/// Notifications of Chats, on their way to iOS. What is told and when nothing is told is decided in
/// `YapMeshNotices`, and `YapLocalNotifier` asks Privacy Lock once more before one leaves Yap.
final class YapChatNotifier: YapMeshNoticePosting {
    func post(id: String, chat: String, title: String, body: String) {
        MainActor.assumeIsolated { YapLocalNotifier.shared.postChat(id: id, thread: chat, title: title, body: body) }
    }

    func withdraw(chat: String?) { MainActor.assumeIsolated { YapLocalNotifier.shared.withdrawChats(thread: chat) } }
}
