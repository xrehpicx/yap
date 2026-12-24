import SwiftUI
import YapCore
import YapMesh

/// Who it is, what is shared, and which devices are theirs.
struct YapChatInfoView: View {
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var chats: YapChatsModel
    @ObservedObject var yapper: YapperModel
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Shared: String, CaseIterable, Identifiable {
        case media = "Media", voice = "Voice", moments = "Moments"
        var id: String { rawValue }
        func holds(_ kind: YapMeshAttachment.Kind) -> Bool {
            switch self {
            case .media: return kind == .photo
            case .voice: return kind == .voice
            case .moments: return kind == .moment || kind == .clip
            }
        }
    }

    @State private var shown = Shared.media
    @State private var media: [YapMeshMessage] = []
    @State private var viewing: YapMeshMessage?
    @State private var isDeleting = false

    private var id: String { thread.contact.yapperID }
    private var contact: YapperContact? { yapper.snapshot.book.contact(id) }
    private var name: String { contact?.name ?? thread.contact.name }
    private var chat: YapMeshConversation? { chats.conversation(id) }

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group { if isLocked { YapChatsLockedView() } else { page } }
            .navigationTitle(isLocked ? "" : "Chat Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .task(id: chats.revision) {
                guard let read = try? await chats.engine.media(with: thread.contact), !isLocked else { return }
                media = read.reversed()
            }
            .onChange(of: isLocked) { _, isLocked in if isLocked { (media, viewing, isDeleting) = ([], nil, false) } }
            .onAppear { thread.reload() }
            .fullScreenCover(item: $viewing) { YapChatPhotoViewer(message: $0, name: name, thread: thread, chats: chats) }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 22) {
                head
                actions
                devices
                sharing
            }
            .padding(YapEditorialPalette.margin)
        }
        .yapEditorialCanvas()
        .accessibilityIdentifier("chat_info")
    }

    private var head: some View {
        VStack(spacing: 8) {
            YapChatAvatar(card: contact?.card ?? thread.contact, size: 96, isNearby: chats.status.linked.contains(id))
                .overlay(alignment: .topTrailing) {
                    YapYapperBadgeView(badge: thread.contact.badge, size: 26).padding(4)
                        .background(YapEditorialPalette.canvas, in: RoundedRectangle(cornerRadius: 7)).offset(x: 6, y: -4)
                }
            Text(name).font(.yap(24, .bold, relativeTo: .title2, limit: 2)).multilineTextAlignment(.center)
            if let contact {
                HStack(spacing: 5) {
                    Text(contact.trust.label)
                    if contact.trust == .verifiedInPerson { Image(systemName: "checkmark.seal") }
                }
                .font(.yap(14, relativeTo: .subheadline, limit: 2.2)).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Three actions, a list when the letters are large

    @ViewBuilder private var actions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if contact != nil {
                Button { model.chatsNavigation.path.append(.codes(id)) } label: { face("Codes", "checkmark.seal") }
                    .accessibilityLabel("Compare Codes").accessibilityIdentifier("chat_info_codes")
            }
            if let chat {
                Button { chats.attempt { try await $0.setMuted(chat.id, !chat.isMuted) } } label: {
                    face(chat.isMuted ? "Unmute" : "Mute", chat.isMuted ? "bell" : "bell.slash")
                }
                .accessibilityIdentifier("chat_info_mute")
            }
            Menu {
                if chat != nil { Button("Delete Chat…", systemImage: "trash", role: .destructive) { isDeleting = true } }
                if contact != nil { Button("Remove Contact…", systemImage: "person.badge.minus") { model.openSettings(.yapperID) } }
            } label: { face("More", "ellipsis") }
            .accessibilityIdentifier("chat_info_more")
        }
        .buttonStyle(.plain)
        .confirmationDialog("Delete the chat with \(name)?", isPresented: $isDeleting, titleVisibility: .visible) {
            Button("Delete for Me", role: .destructive) {
                if let chat { chats.attempt { try await $0.clear(chat.id) } }
                model.chatsNavigation.path = []
            }
        } message: { Text("It is deleted from your devices. They keep theirs.") }
    }

    private func face(_ title: String, _ symbol: String) -> some View {
        Group {
            if typeSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                    Text(title)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
            } else {
                VStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                    Text(title).lineLimit(1)
                }
            }
        }
        .font(.yap(13, .medium, relativeTo: .footnote, limit: 2.4))
        .foregroundStyle(YapEditorialPalette.ink)
        .frame(maxWidth: .infinity, minHeight: 64)
        .contentShape(Rectangle())
        .yapEditorialCard()
    }

    // MARK: What is on loan

    private var sharing: some View {
        let all = media.filter { if case .media(let one) = $0.body { return shown.holds(one.attachment.kind) } else { return false } }
        return VStack(alignment: .leading, spacing: 10) {
            YapEditorialSectionHeader(title: "Shared")
            Picker("Shared", selection: $shown) { ForEach(Shared.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
            if all.isEmpty {
                Text("Nothing here. What is taken back or expired is gone from here too.")
                    .font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary).padding(.vertical, 12)
                    .fixedSize(horizontal: false, vertical: true)
            } else if shown == .media {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) { ForEach(all) { tile($0) } }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(all) { message in
                        YapChatBubble(
                            message: message, name: name, isFirst: true, isLast: true, maxWidth: 320, thread: thread, chats: chats,
                            player: chats.player, onOpen: { _ in }, onQuote: { _ in })
                            .modifier(YapChatSpoken(message: message, name: name, thread: thread, player: chats.player, onOpen: { _ in }))
                    }
                }
            }
        }
    }

    @ViewBuilder private func tile(_ message: YapMeshMessage) -> some View {
        if case .media(let media) = message.body {
            Button { viewing = message } label: {
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let image = UIImage(data: media.attachment.thumbnail) { Image(uiImage: image).resizable().scaledToFill() } else {
                            YapEditorialPalette.stage
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(YapMeshWords.spoken(message, name: name))
        }
    }

    // MARK: Their devices

    private var devices: some View {
        VStack(alignment: .leading, spacing: 6) {
            YapEditorialSectionHeader(title: "Their Devices")
            VStack(alignment: .leading, spacing: 0) {
                if thread.devices.isEmpty {
                    Text("Known once you’ve been near each other.").foregroundStyle(.secondary).frame(minHeight: 44)
                }
                ForEach(thread.devices) { device in
                    let isHere = chats.status.linkedDevices.contains(device.id)
                    HStack(spacing: 10) {
                        Image(systemName: device.kind == .mac ? "laptopcomputer" : device.kind == .iPad ? "ipad" : "iphone").frame(width: 24)
                        Text(YapMeshWords.device(device.kind))
                        Spacer(minLength: 8)
                        Text(isHere ? "here now" : device.lastLink.map { "last here \(YapMeshWords.day($0))" } ?? "not here yet")
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                }
                if thread.devices.contains(where: { $0.kind == .mac }) {
                    Text("A message can rest on their Mac, sealed, until it meets their iPhone.")
                        .font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
                }
            }
            .font(.yap(15, relativeTo: .subheadline, limit: 2.4))
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard()
        }
    }
}
