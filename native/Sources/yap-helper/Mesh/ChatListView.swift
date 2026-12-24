import SwiftUI

/// All chats of this Mac's person: search and New Chat at the top, then Lyla, then the people, the pinned ones first.
struct ChatListView: View {
    @ObservedObject var model: ChatsModel
    @ObservedObject var desk: MeshDesk
    @Environment(\.colorScheme) private var scheme
    @State private var deleting: YapMeshConversation?
    @FocusState private var isSearching: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("Search names", text: $model.search).textFieldStyle(.plain).font(.system(size: 12.5)).focused($isSearching)
                }
                .padding(.horizontal, 8).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Surface.stage(scheme)))
                if desk.hasIdentity { reachMenu }
                if desk.hasIdentity { Button { model.isStarting = true } label: { Image(systemName: "square.and.pencil").font(.system(size: 13)).frame(width: 28, height: 26) }
                    .buttonStyle(.plain).keyboardShortcut("n", modifiers: .command).help("New Chat").accessibilityLabel("New Chat")
                    .popover(isPresented: $model.isStarting, arrowEdge: .bottom) { ChatNewList(model: model) }
                    .sheet(isPresented: $model.isMakingGroup) {
                        ChatGroupSheet(desk: desk, group: nil, made: { model.openWhenListed($0) }) { model.isMakingGroup = false }
                    } }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            if desk.hasIdentity { notices.padding(.horizontal, 10) }
            ScrollView {
                if model.search.isEmpty { ChatLylaRow(lyla: desk.lyla, model: model).padding(.horizontal, 6) }
                // Under Lyla, and never in her place.
                if desk.hasIdentity, model.search.isEmpty, !desk.isGhost, !desk.isNearbyOn, !desk.hasAnsweredNearby { welcome.padding(.horizontal, 10) }
                LazyVStack(spacing: 1) { ForEach(model.shown) { row($0) } }.padding(.horizontal, 6)
                if !desk.hasIdentity || (desk.hasLoaded && desk.conversations.isEmpty) { empty }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .confirmationDialog(
            "Delete the chat with \(deleting.map { model.name($0.peer) } ?? "")?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting
        ) { chat in
            Button("Delete for Me", role: .destructive) {
                if model.selected == chat.peer { model.open(nil) }
                desk.attempt { try await $0.clear(chat.id) }
            }
        } message: { _ in Text("It is deleted from your devices. They keep theirs.") }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Text(!desk.hasIdentity ? "Chat With People Too" : desk.yapper.snapshot.book.contacts.isEmpty ? "Add Somebody First" : "Nobody Here Yet").font(.system(size: 13, weight: .semibold))
            Text("Chats travel between devices that are near each other. No account, no server.").font(.system(size: 11.5))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !desk.hasIdentity {
                Button("Make My Yapper ID") { desk.onSetUpIdentity() }.buttonStyle(MatteButtonStyle(prominent: true)).padding(.top, 4)
            }
        }
        .padding(24)
    }

    /// Who can find this Mac, beside New Chat: the three choices, and the way to the card.
    private var reachMenu: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            let reach = desk.reach(at: context.date), isHidden = reach == .nobody || desk.isGhost
            Menu {
                Section("Who Can Find You") {
                    ForEach(YapperReach.allCases, id: \.self) { choice in
                        Button { desk.choose(choice) } label: {
                            if choice == reach { Label(choice.label, systemImage: "checkmark") } else { Text(choice.label) }
                        }
                    }
                }
                Divider()
                Button("My Yapper ID…") { desk.onOpenIdentity() }
            } label: {
                Image(systemName: isHidden ? "antenna.radiowaves.left.and.right.slash" : "antenna.radiowaves.left.and.right")
                    .font(.system(size: 12.5)).foregroundStyle(isHidden ? Color.secondary : Color.primary)
                    .frame(width: 28, height: 26)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(isHidden ? "Who Can Find You: nobody" : "Who Can Find You: \(reach.label)")
            .accessibilityLabel("Who Can Find You")
            .accessibilityValue(desk.isGhost ? YapperReach.nobody.label : reach.label)
        }
    }

    /// What chats with people are, and the one click that starts them.
    private var welcome: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 7) {
                Text("Chat with people near you").font(.system(size: 12.5, weight: .semibold))
                YapperHint("Yap has no server. Messages go straight between your devices and your contacts’ when you’re near each other. Only people whose card you have can tell it’s you.")
                HStack(spacing: 8) {
                    Button("Start Chatting") { desk.startChatting() }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Stay Hidden") { desk.answerNearby() }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ chat: YapMeshConversation) -> some View {
        Button { model.open(chat.peer) } label: {
            ChatRow(chat: chat, contact: desk.contact(chat.peer), isNearby: desk.status.linked.contains(chat.peer), isSelected: model.selected == chat.peer, desk: desk)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if chat.unreadCount > 0 { Button("Mark as Read") { desk.attempt { try await $0.markRead(chat.address) } } }
            Button(chat.isPinned ? "Unpin" : "Pin") { desk.attempt { try await $0.setPinned(chat.id, !chat.isPinned) } }
            Button(chat.isMuted ? "Unmute" : "Mute") { desk.attempt { try await $0.setMuted(chat.id, !chat.isMuted) } }
            Divider()
            Button("Delete…") { deleting = chat }
        }
    }

    @ViewBuilder private var notices: some View {
        let near = desk.yapper.snapshot.book.sorted.filter { desk.status.linked.contains($0.id) }
        VStack(alignment: .leading, spacing: 6) {
            if let problem = desk.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
            switch desk.status.trouble {
            case .notYours:
                PeopleNote(symbol: "exclamationmark.circle", text: "The chats on this Mac belong to an earlier Yapper ID.", tint: .orange)
                Button("Delete Old Chats") { desk.eraseAll() }.buttonStyle(MatteButtonStyle())
            case .unreadable: PeopleNote(symbol: "exclamationmark.circle", text: "Chats can’t be read right now. Nothing was changed.", tint: .orange)
            case .removed: PeopleNote(symbol: "exclamationmark.circle", text: "This Mac was removed from your devices.", tint: .orange)
            case nil: EmptyView()
            }
            if desk.isGhost || (!desk.isNearbyOn && desk.hasAnsweredNearby) {
                HStack(spacing: 6) {
                    YapperHint("You’re hidden. Messages wait until you’re visible.")
                    Spacer(minLength: 4)
                    Button("Be Visible") { MainActor.assumeIsolated { desk.beVisible() } }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
            } else if !desk.isNearbyOn {
                // Never asked: the card under Lyla does.
                EmptyView()
            } else if desk.status.isNetworkUnavailable {
                YapperHint("Yap can’t look for people nearby. Allow it in System Settings → Privacy & Security → Local Network.")
            } else if !near.isEmpty {
                NearbyLine(names: near.map(\.name)).padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Who is near, by name: the whole sentence where there is room, the names alone where there is less, and how
/// many where even those do not fit, with the names in the tooltip. A name is never cut short.
struct NearbyLine: View {
    let names: [String]

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Palette.accent).frame(width: 7, height: 7).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text(YapperReach.nearbyLine(names)).fixedSize()
                Text(names.joined(separator: ", ")).fixedSize()
                Text("\(names.count) nearby").fixedSize()
            }
            .font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .help(names.joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(YapperReach.nearbyLine(names))
    }
}

struct ChatAvatar: View {
    let card: YapperCard
    var size: CGFloat = 36
    var isNearby = false

    var body: some View {
        YapperMonogram(text: card.monogram, color: card.color, size: size).overlay(alignment: .bottomTrailing) {
            if isNearby {
                Circle().fill(Palette.accent).frame(width: size * 0.24, height: size * 0.24)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
            }
        }
    }
}

struct ChatRow: View {
    let chat: YapMeshConversation
    let contact: YapperContact?
    let isNearby: Bool
    let isSelected: Bool
    /// Where nothing has been said yet.
    var invitation = ""
    let desk: MeshDesk
    @Environment(\.colorScheme) private var scheme

    private var name: String { contact?.name ?? chat.title }

    var body: some View {
        HStack(spacing: 9) {
            if let group = chat.group { ChatGroupAvatar(group: group, desk: desk) } else if let card = contact?.card ?? chat.card {
                ChatAvatar(card: card, isNearby: isNearby)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if contact?.trust == .verifiedInPerson { Image(systemName: "checkmark.seal").font(.system(size: 10)).foregroundStyle(.secondary) }
                    if chat.isMuted { Image(systemName: "bell.slash.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                    Spacer(minLength: 4)
                    Text(chat.sortTime == 0 ? "" : YapMeshWords.row(YapMeshClock.date(chat.sortTime))).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    preview.font(.system(size: 12)).lineLimit(1)
                    Spacer(minLength: 4)
                    if chat.unreadCount > 0 {
                        Text("\(chat.unreadCount)").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(chat.isMuted ? Color.secondary : Palette.paper(scheme))
                            .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                            .background(Capsule().fill(chat.isMuted ? Surface.wash(scheme) : Palette.ink(scheme)))
                    } else if let state = chat.lastMessage?.state {
                        ChatStateGlyph(state: state).foregroundStyle(.secondary)
                    } else if chat.isPinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(isSelected ? Surface.wash(scheme) : Color.clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)\(isNearby ? ", nearby" : "")\(chat.unreadCount > 0 ? ", \(chat.unreadCount) unread" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var preview: Text {
        if !chat.draft.isEmpty { return Text("Draft: \(chat.draft)").foregroundColor(ChatInk.ochre) }
        guard let last = chat.lastMessage else { return Text(invitation).foregroundColor(.secondary) }
        let author = chat.group == nil ? name : desk.contact(last.author)?.name ?? last.authorName
        let line = YapMeshWords.line(last.body, isMine: last.isMine, name: author).text
        switch last.body {
        case .removed, .event: return Text(line).foregroundColor(.secondary)
        default: return Text(last.isMine ? "You: \(line)" : chat.group == nil ? line : "\(author): \(line)").foregroundColor(.secondary)
        }
    }
}

/// Whom to write to. Nothing is made until the first message.
private struct ChatNewList: View {
    @ObservedObject var model: ChatsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if model.contacts.isEmpty { YapperHint("Nobody yet. Add somebody in People → My Yapper ID.").padding(10) }
            if !model.contacts.isEmpty {
                Button {
                    model.isStarting = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if !model.desk.isLockedNow { model.isMakingGroup = true } }
                } label: {
                    Label("New Group…", systemImage: "person.3").font(.system(size: 13)).padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                ForEach(model.contacts) { contact in
                    Button {
                        model.isStarting = false
                        model.open(contact.id)
                    } label: {
                        HStack(spacing: 8) {
                            ChatAvatar(card: contact.card, size: 26, isNearby: model.desk.status.linked.contains(contact.id))
                            Text(contact.name).font(.system(size: 13)).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(6)
        .frame(width: 240, height: min(CGFloat(max(model.contacts.count, 1)) * 38 + 46, 340))
    }
}
