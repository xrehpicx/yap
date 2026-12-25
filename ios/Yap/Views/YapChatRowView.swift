import SwiftUI
import YapCore
import YapMesh

/// A person, with a dot while one of their devices is linked. The dot is spoken as "nearby" by whoever shows it.
struct YapChatAvatar: View {
    let card: YapperCard
    var size: CGFloat = 52
    var isNearby = false

    var body: some View {
        YapYapperMonogram(text: card.monogram, color: card.color, size: size)
            .overlay(alignment: .bottomTrailing) {
                if isNearby {
                    Circle().fill(YapEditorialPalette.accent)
                        .frame(width: size * 0.23, height: size * 0.23)
                        .padding(2)
                        .background(YapEditorialPalette.canvas, in: Circle())
                }
            }
            .accessibilityHidden(true)
    }
}

/// One chat in the list.
struct YapChatRowView: View {
    let chat: YapMeshConversation
    let contact: YapperContact?
    let isNearby: Bool
    var isSelected = false
    /// Where nothing has been said yet.
    var invitation = ""
    @ObservedObject var chats: YapChatsModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private var name: String { contact?.name ?? chat.title }
    private var isVerified: Bool { contact?.trust == .verifiedInPerson }

    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            if let group = chat.group { YapChatGroupAvatar(group: group, chats: chats) } else if let card = contact?.card ?? chat.card {
                YapChatAvatar(card: card, isNearby: isNearby)
            }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    title.lineLimit(2)
                    preview.lineLimit(2)
                    HStack(spacing: 10) {
                        time
                        standing
                        Spacer(minLength: 0)
                    }
                }
            } else {
                // As in Messages: the name and the time on a line, and two lines of what was last said under them.
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        title.lineLimit(1)
                        Spacer(minLength: 8)
                        time
                    }
                    HStack(alignment: .top) {
                        preview.lineLimit(2).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        standing.padding(.top, 2)
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 76)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var title: some View {
        HStack(spacing: 5) {
            Text(name).font(.yap(17, .semibold, relativeTo: .headline, limit: 3)).foregroundStyle(YapEditorialPalette.ink)
            if isVerified {
                Image(systemName: "checkmark.seal").font(.yap(13, relativeTo: .footnote, limit: 1.4)).foregroundStyle(.secondary)
            }
            if chat.isMuted {
                Image(systemName: "bell.slash.fill").font(.yap(11, relativeTo: .caption2, limit: 1.4)).foregroundStyle(.secondary)
            }
        }
    }

    private var time: some View {
        Text(chat.sortTime == 0 ? "" : YapMeshWords.row(YapMeshClock.date(chat.sortTime))).font(YapChatType.figures(13, relativeTo: .footnote, limit: 1.3))
            .foregroundStyle(.secondary)
    }

    private var preview: some View {
        Group {
            if !chat.draft.isEmpty {
                Text("Draft: \(chat.draft)").foregroundStyle(YapEditorialPalette.ochre)
            } else if let last = chat.lastMessage {
                let line = YapMeshWords.line(last.body, isMine: last.isMine, name: author(last))
                HStack(spacing: 4) {
                    if let symbol = line.symbol { Image(systemName: symbol).imageScale(.small) }
                    Text(prefix(last) + line.text)
                }
                .foregroundStyle(.secondary)
            } else if !invitation.isEmpty { Text(invitation).foregroundStyle(.secondary) }
        }
        .font(.yap(15, relativeTo: .subheadline, limit: 3))
    }

    /// "You took this back." says it already.
    private func isNamed(_ message: YapMeshMessage) -> Bool {
        switch message.body {
        case .removed, .event: return false
        default: return message.isMine || chat.group != nil
        }
    }

    private func author(_ message: YapMeshMessage) -> String { chat.group == nil ? name : chats.contact(message.author)?.name ?? message.authorName }
    private func prefix(_ message: YapMeshMessage) -> String { !isNamed(message) ? "" : message.isMine ? "You: " : "\(author(message)): " }

    @ViewBuilder private var standing: some View {
        if chat.unreadCount > 0 {
            Text("\(chat.unreadCount)")
                .font(YapChatType.figures(13, .semibold, relativeTo: .footnote, limit: 1.3))
                .foregroundStyle(chat.isMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(YapEditorialPalette.canvas))
                .padding(.horizontal, 7)
                .frame(minWidth: 24, minHeight: 24)
                .background(chat.isMuted ? YapEditorialPalette.control : YapEditorialPalette.ink, in: Capsule())
        } else if let state = chat.lastMessage?.state, chat.peer != YapMakima.id {
            // Nothing that is said to Makima goes anywhere: there is nothing to tick off.
            YapChatStateGlyph(state: state, size: 13, style: .footnote, isOnPaper: true).foregroundStyle(.secondary)
        } else if chat.isPinned {
            Image(systemName: "pin.fill").font(.yap(12, relativeTo: .caption1, limit: 1.4)).foregroundStyle(.secondary)
        }
    }

    private var spoken: String {
        var parts = [isNearby ? "\(name), nearby" : name]
        if isVerified { parts.append("Verified in person") }
        if chat.unreadCount > 0 { parts.append("\(chat.unreadCount) unread") }
        if chat.isPinned { parts.append("Pinned") }
        if chat.isMuted { parts.append("Muted") }
        if !chat.draft.isEmpty {
            parts.append("Draft: \(chat.draft)")
        } else if let last = chat.lastMessage {
            parts.append(prefix(last) + YapMeshWords.line(last.body, isMine: last.isMine, name: author(last)).text)
            if let state = last.state { parts.append(YapMeshWords.state(state).word) }
        } else if !invitation.isEmpty { parts.append(invitation) }
        if chat.sortTime > 0 { parts.append(YapMeshWords.row(YapMeshClock.date(chat.sortTime))) }
        return parts.joined(separator: ". ")
    }
}

struct YapChatGroupRow: View {
    let group: YapMeshGroup
    @ObservedObject var chats: YapChatsModel

    var body: some View {
        HStack(spacing: 12) {
            YapChatGroupAvatar(group: group, chats: chats, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name).font(.yap(16, .medium, relativeTo: .body, limit: 3)).foregroundStyle(YapEditorialPalette.ink)
                Text("\(group.members.count) people").font(.yap(13, relativeTo: .footnote, limit: 3)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .combine)
    }
}

struct YapChatContactRow: View {
    let contact: YapperContact
    let isNearby: Bool

    var body: some View {
        HStack(spacing: 12) {
            YapChatAvatar(card: contact.card, size: 44, isNearby: isNearby)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name).font(.yap(16, .medium, relativeTo: .body, limit: 3)).foregroundStyle(YapEditorialPalette.ink)
                Text(isNearby ? "nearby" : contact.trust.label).font(.yap(13, relativeTo: .footnote, limit: 3)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
