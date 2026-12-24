import SwiftUI
import YapCore
import YapMesh

/// The Chats tab: Lyla, and the people of somebody with a Yapper ID. Nothing but the locked page under Privacy Lock.
struct YapChatsTabView: View {
    @ObservedObject var chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }
    private var path: Binding<[YapChatsRoute]> { $model.chatsNavigation.path }

    private var open: String? {
        if case .thread(let id)? = model.chatsNavigation.path.first { return id } else { return nil }
    }

    var body: some View {
        Group {
            if isLocked {
                NavigationStack {
                    YapChatsLockedView().navigationTitle("Chats").navigationBarTitleDisplayMode(.inline)
                }
            } else if sizeClass == .regular {
                HStack(spacing: 0) {
                    NavigationStack { YapChatListView(chats: chats, selected: open) }.frame(width: 320)
                    Rectangle().fill(YapEditorialPalette.hairline).frame(width: 0.5).ignoresSafeArea()
                    NavigationStack(path: Binding(
                        get: { Array(model.chatsNavigation.path.dropFirst()) },
                        set: { model.chatsNavigation.path = Array(model.chatsNavigation.path.prefix(1)) + $0 }
                    )) {
                        Group {
                            if let first = model.chatsNavigation.path.first {
                                page(first).id(first)
                            } else {
                                ContentUnavailableView("No Chat Open", systemImage: "bubble.left.and.bubble.right").yapEditorialCanvas()
                            }
                        }
                        .navigationDestination(for: YapChatsRoute.self, destination: page)
                    }
                }
            } else {
                NavigationStack(path: path) {
                    YapChatListView(chats: chats, selected: nil).navigationDestination(for: YapChatsRoute.self, destination: page)
                }
            }
        }
        .onAppear { chats.tabOpened() }
    }

    @ViewBuilder private func page(_ route: YapChatsRoute) -> some View {
        switch route {
        case .thread(let id):
            if let thread = chats.thread(id) { YapChatThreadView(thread: thread, chats: chats, player: chats.player) } else { gone }
        case .info(let id):
            if let thread = chats.thread(id) { YapChatInfoView(thread: thread, chats: chats, yapper: model.yapper) } else { gone }
        case .codes(let id):
            if let contact = chats.contact(id) { YapChatCodesView(yapper: model.yapper, contact: contact) } else { gone }
        case .spaces: YapSpacesView(spaces: model.spaces)
        case .space(let id): YapSpaceView(spaces: model.spaces, id: id).id(id)
        case .table: YapTableView(spaces: model.spaces, table: model.spaces.table, session: model.spaces.table.session, chats: chats)
        }
    }

    private var gone: some View {
        ContentUnavailableView("Not a Contact Any More", systemImage: "person.slash").yapEditorialCanvas()
    }
}

/// Over whichever tab it was asked for in.
struct YapChatShareHost: ViewModifier {
    @ObservedObject var chats: YapChatsModel

    func body(content: Content) -> some View {
        content.sheet(item: $chats.sharing) { YapChatShareSheet(chats: chats, draft: $0) }
            .sheet(item: $chats.sharingMeeting) { entry in
                YapChatSendToSheet(chats: chats, title: "Send Meeting") { await $0.draft(meeting: entry) }
            }
    }
}

/// "Send in a Chat", from Ambient or a meeting: to whom, and then the same preview as everywhere.
struct YapChatShareSheet: View {
    @ObservedObject var chats: YapChatsModel
    let draft: YapChatDraft
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: String?
    @State private var isSent = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(chats.conversations.compactMap(\.group).filter { !$0.isOver }) { group in
                    Button { chosen = group.key } label: { YapChatGroupRow(group: group, chats: chats) }
                        .accessibilityIdentifier("chat_share_group")
                }
                ForEach(chats.sortedContacts(model.yapper.snapshot.book)) { contact in
                    Button { chosen = contact.id } label: { YapChatContactRow(contact: contact, isNearby: chats.status.linked.contains(contact.id)) }
                        .accessibilityIdentifier("chat_share_contact")
                }
            }
            .buttonStyle(.plain)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .overlay {
                if model.yapper.snapshot.book.contacts.isEmpty {
                    ContentUnavailableView("Add Somebody First", systemImage: "person.badge.plus", description: Text("Scan their code in Chats."))
                }
            }
            .yapEditorialCanvas()
            .navigationTitle("Send in a Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .navigationDestination(item: $chosen) { id in
                if let thread = chats.thread(id) {
                    YapChatSendPreview(draft: draft, name: chats.group(id)?.name ?? chats.contact(id)?.name ?? "", media: chats.media) { finished in
                        dismiss()
                        guard !model.yapperLock.isLocked else { return }
                        isSent = true
                        chats.show(id)
                        thread.confirm(finished)
                    }
                }
            }
        }
        .onAppear { if !model.yapper.hasLoaded { model.yapper.reload() } }
        .onDisappear { if !isSent { draft.discard() } }
    }
}

extension YapChatsModel {
    /// Those nearby first.
    func sortedContacts(_ book: YapperBook) -> [YapperContact] {
        book.sorted.filter { status.linked.contains($0.id) } + book.sorted.filter { !status.linked.contains($0.id) }
    }
}
