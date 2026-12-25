import SwiftUI
import YapCore
import YapMesh

/// All chats: Makima, then who is nearby, and then the people, the pinned ones first.
struct YapChatListView: View {
    @ObservedObject var chats: YapChatsModel
    /// The one that is open beside it, where there is room for both.
    let selected: String?
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var filter = ""
    @State private var isStarting = false
    @State private var isSwapping = false
    @State private var isResolving = false
    @State private var deleting: [YapMeshConversation] = []
    @State private var picked: Set<Data> = []
    @State private var editMode = EditMode.inactive

    private var book: YapperBook { model.yapper.snapshot.book }
    private var isPicking: Bool { editMode == .active }

    private var shown: [YapMeshConversation] {
        let words = filter.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? chats.conversations : chats.conversations.filter { name($0).localizedCaseInsensitiveContains(words) }
    }

    private func name(_ chat: YapMeshConversation) -> String { chats.contact(chat.peer)?.name ?? chat.title }

    var body: some View {
        // A row has a line of its chat.
        YapChatShield(isOn: chats.conversations.contains { !$0.allowsScreenshots }) { list.environment(\.editMode, $editMode) }
            .ignoresSafeArea(.container)
            .yapEditorialCanvas()
            .navigationTitle(isPicking ? "\(picked.count) Selected" : "Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { bar }
            .safeAreaInset(edge: .bottom) { if isPicking { actions } }
            .environment(\.editMode, $editMode)
            .sheet(isPresented: $isStarting) {
                YapChatNewView(chats: chats, yapper: model.yapper) { id in
                    isStarting = false
                    chats.show(id)
                }
            }
            .fullScreenCover(isPresented: $isSwapping) { YapYapperSwapView(yapper: model.yapper, isLocked: { model.yapperLock.isLocked }) }
            .sheet(isPresented: $isResolving, onDismiss: { model.yapperSync.request() }) {
                YapYapperHandoffView(
                    yapper: model.yapper, macs: handoffMacs, isLocked: model.yapperLock, onCreate: { model.isSettingUpYapperID = true }
                ) { model.yapperSync.settled(with: $0) }
            }
            .confirmationDialog(
                deleting.count == 1 ? deleting[0].group == nil ? "Delete the chat with \(name(deleting[0]))?" : "Delete what is in “\(name(deleting[0]))”?" : "Delete \(deleting.count) chats?",
                isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }), titleVisibility: .visible
            ) {
                Button("Delete for Me", role: .destructive) {
                    for chat in deleting { chats.attempt { try await $0.clear(chat.id) } }
                    stopPicking()
                }
            } message: { Text("It is deleted from your devices. They keep theirs.") }
            .onAppear { if !model.yapper.hasLoaded { model.yapper.reload() } }
            .onChange(of: chats.isLocked) { _, isLocked in
                guard isLocked else { return }
                (filter, isStarting, isSwapping, deleting) = ("", false, false, [])
                isResolving = false
                stopPicking()
            }
    }

    // MARK: The list

    private var list: some View {
        List(selection: $picked) {
            if !isPicking, filter.isEmpty {
                YapChatMakimaRow(makima: chats.makima.chat, chats: chats, isSelected: selected == YapMakima.id) { chats.show(YapMakima.id) }
                    .selectionDisabled()
                    .listRowInsets(EdgeInsets(top: 0, leading: YapEditorialPalette.margin, bottom: 0, trailing: YapEditorialPalette.margin))
                    .listRowBackground(selected == YapMakima.id ? YapEditorialPalette.control : Color.clear)
                    // The card under her is edge enough.
                    .listRowSeparator(.hidden)
            }
            Group {
                if let problem = chats.problem { YapPeopleProblem(text: problem) }
                trouble
                if !isPicking {
                    YapYapperConflictBanner(autoSync: model.yapperSync, yapper: model.yapper, macs: handoffMacs) { isResolving = true }
                    YapSpacesCard(spaces: model.spaces)
                    if chats.hasIdentity { nearby }
                    if chats.conversations.count > 12 {
                        TextField("Search names", text: $filter).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .accessibilityIdentifier("chats_filter")
                    }
                }
            }
            .selectionDisabled()
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(insets)
            let last = shown.last?.id
            ForEach(shown) { row($0, isLast: $0.id == last) }
            if !chats.hasIdentity || (chats.conversations.isEmpty && chats.hasLoaded && chats.status.trouble == nil) {
                empty.selectionDisabled().listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .yapFloatingBarClearance()
        .accessibilityIdentifier("chats_list")
    }

    /// The Macs an ID can be handed to.
    private var handoffMacs: [YapPairedMac] { model.sync.pairedMacs.filter(YapperHandoffClient.canHandOff) }

    private var insets: EdgeInsets {
        EdgeInsets(top: 4, leading: YapEditorialPalette.margin, bottom: 4, trailing: YapEditorialPalette.margin)
    }

    private func row(_ chat: YapMeshConversation, isLast: Bool) -> some View {
        Button { chats.show(chat.peer) } label: {
            YapChatRowView(
                chat: chat, contact: chats.contact(chat.peer), isNearby: chats.status.linked.contains(chat.peer), isSelected: selected == chat.peer,
                chats: chats)
        }
        .buttonStyle(.plain)
        .tag(chat.id)
        .listRowInsets(EdgeInsets(top: 0, leading: YapEditorialPalette.margin, bottom: 0, trailing: YapEditorialPalette.margin))
        .listRowBackground(selected == chat.peer ? YapEditorialPalette.control : Color.clear)
        .listRowSeparatorTint(YapEditorialPalette.hairline)
        // As in Messages: only between two chats, from under the words to the margin.
        .listRowSeparator(.hidden, edges: isLast ? .all : .top)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
        .accessibilityIdentifier("chat_row")
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if chat.unreadCount > 0 { readButton(chat) }
            pinButton(chat).tint(YapEditorialPalette.ochre)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = [chat] }
                .tint(.red)
            muteButton(chat).tint(.gray)
        }
        .contextMenu {
            if chat.unreadCount > 0 { readButton(chat) }
            pinButton(chat)
            muteButton(chat)
            Button("Select", systemImage: "checkmark.circle") {
                picked = [chat.id]
                withAnimation(reduceMotion ? nil : .default) { editMode = .active }
            }
            Button("Delete…", systemImage: "trash", role: .destructive) { deleting = [chat] }
        }
    }

    private func readButton(_ chat: YapMeshConversation) -> some View {
        Button("Read", systemImage: "checkmark.message") { chats.attempt { try await $0.markRead(chat.address) } }.tint(.blue)
    }

    private func pinButton(_ chat: YapMeshConversation) -> some View {
        Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin") {
            chats.attempt { try await $0.setPinned(chat.id, !chat.isPinned) }
        }
    }

    private func muteButton(_ chat: YapMeshConversation) -> some View {
        Button(chat.isMuted ? "Unmute" : "Mute", systemImage: chat.isMuted ? "bell" : "bell.slash") {
            chats.attempt { try await $0.setMuted(chat.id, !chat.isMuted) }
        }
    }

    // MARK: Who is near

    /// One of: hidden, never asked, no network, who is near. Visible with nobody near says nothing.
    @ViewBuilder private var nearby: some View {
        let people = book.sorted.filter { chats.status.linked.contains($0.id) }
        if chats.isGhost || (!chats.isNearbyOn && chats.hasAnsweredNearby) {
            notice("You’re hidden. Messages wait until you’re visible.", "Be Visible", "chats_hidden") { chats.beVisible() }
        } else if !chats.isNearbyOn {
            welcome
        } else if chats.status.isNetworkUnavailable {
            notice("Yap can’t look for people nearby. Allow Local Network in Settings.", "Open Settings", "chats_network") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        } else if !people.isEmpty {
            strip(people)
        }
    }

    /// Everybody who is near, by name. Nothing here offers to turn it off: that is a choice in the menu.
    private func strip(_ people: [YapperContact]) -> some View {
        Menu {
            ForEach(people) { person in Button(person.name) { chats.show(person.id) } }
            Divider()
            Button("Go Ghost", systemImage: "eye.slash") { chats.choose(.nobody) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                HStack(spacing: -8) {
                    ForEach(people.prefix(5)) { YapYapperAvatarView(yapper: model.yapper, card: $0.card, avatar: $0.avatar, size: 26) }
                }
                // As wide as the picture of a chat, so that the words begin under each other.
                .frame(minWidth: 52)
                Text(YapperReach.nearbyLine(people.map(\.name))).font(.yap(14, .medium, relativeTo: .subheadline, limit: 3))
                    .foregroundStyle(YapEditorialPalette.ink).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                Spacer(minLength: 0)
                Circle().fill(YapEditorialPalette.accent).frame(width: 8, height: 8).padding(.top, 9).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("chats_nearby_strip")
    }

    /// Under Makima and Spaces, and never in their place: what chats with people are, and the one tap that starts them.
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chat with people near you").font(.yap(17, .semibold, relativeTo: .headline, limit: 3))
            VStack(alignment: .leading, spacing: 6) {
                ForEach([
                    ("server.rack", "Yap has no server."),
                    ("arrow.left.arrow.right", "Messages go straight between your devices and your contacts’ when you’re near each other."),
                    ("person.crop.circle.badge.checkmark", "Only people whose card you have can tell it’s you."),
                ], id: \.1) { symbol, text in
                    Label {
                        Text(text).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
                    }
                    .font(.yap(14, relativeTo: .subheadline, limit: 3)).foregroundStyle(.secondary)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { answers }
                VStack(alignment: .leading, spacing: 8) { answers }
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapEditorialCard()
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chats_nearby_question")
    }

    @ViewBuilder private var answers: some View {
        Button("Start Chatting") { chats.startChatting() }.buttonStyle(YapAccentButtonStyle()).frame(minHeight: 44)
            .accessibilityIdentifier("chats_nearby_on")
        Button("Stay Hidden") { chats.answerNearby() }.buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
            .accessibilityIdentifier("chats_nearby_later")
    }

    private func notice(_ text: String, _ action: String, _ id: String, _ act: @escaping () -> Void) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { noticeParts(text, action, act) }
            VStack(alignment: .leading, spacing: 6) { noticeParts(text, action, act) }
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private func noticeParts(_ text: String, _ action: String, _ act: @escaping () -> Void) -> some View {
        Text(text).font(.yap(14, relativeTo: .subheadline, limit: 3)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        Button(action, action: act).buttonStyle(YapPillStyle())
    }

    @ViewBuilder private var trouble: some View {
        switch chats.status.trouble {
        case .notYours: YapChatOldChats(chats: chats, text: "The chats on this iPhone belong to an earlier Yapper ID.")
        case .unreadable: YapPeopleProblem(text: "Chats can’t be read right now. Nothing was changed.")
        case .removed: YapPeopleProblem(text: "This iPhone was removed from your devices. It gets no more messages.")
        case nil: EmptyView()
        }
    }

    /// Nobody to write to yet.
    private var empty: some View {
        VStack(spacing: 14) {
            Text(!chats.hasIdentity ? "Chat With People Too" : book.contacts.isEmpty ? "Add Somebody First" : "Nobody Here Yet")
                .font(.yap(20, .bold, relativeTo: .title3, limit: 2.4))
            Text("Chats travel between devices that are near each other. No account, no server.")
                .font(.yap(15, relativeTo: .subheadline, limit: 2.6)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if chats.hasIdentity {
                Button("Scan or Show a Code") { isSwapping = true }.buttonStyle(YapMatteButtonStyle(height: 44)).accessibilityIdentifier("chats_scan")
                if !book.contacts.isEmpty {
                    Button("Start a Chat") { isStarting = true }.buttonStyle(YapMatteButtonStyle(height: 44)).accessibilityIdentifier("chats_start")
                }
            } else {
                Button("Make My Yapper ID") { model.isSettingUpYapperID = true }.buttonStyle(YapMatteButtonStyle(height: 44))
                    .accessibilityIdentifier("chats_make_id")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chats_empty")
    }

    // MARK: The bar

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        if isPicking {
            ToolbarItem(placement: .confirmationAction) { Button("Done", action: stopPicking) }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    // Somebody without one is shown how to make it. Under the lock the page says that it is locked.
                    let face = YapMeAvatar.face(
                        isLocked: chats.isLocked || model.settings.privacyLockEnabled || model.yapper.isLocked,
                        isRead: model.yapper.isRead, hasCard: model.yapper.snapshot.card != nil)
                    if face == .nobody { model.isSettingUpYapperID = true } else { model.openSettings(.yapperID) }
                } label: {
                    YapMeAvatar(yapper: model.yapper, size: 28, isLocked: chats.isLocked || model.settings.privacyLockEnabled)
                }
                .accessibilityLabel("My Yapper ID")
                .accessibilityIdentifier("chats_my_id")
            }
            if chats.hasIdentity {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { isStarting = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New Chat")
                        .accessibilityIdentifier("chats_new")
                        .keyboardShortcut("n", modifiers: .command)
                }
            }
        }
    }

    private var actions: some View {
        let chosen = chats.conversations.filter { picked.contains($0.id) }
        return HStack {
            Button("Read") {
                for chat in chosen { chats.attempt { try await $0.markRead(chat.address) } }
                stopPicking()
            }
            Spacer()
            Button("Mute") {
                for chat in chosen { chats.attempt { try await $0.setMuted(chat.id, true) } }
                stopPicking()
            }
            Spacer()
            Button("Delete", role: .destructive) { deleting = chosen }
        }
        .disabled(chosen.isEmpty)
        .font(.yap(16, .medium, relativeTo: .body))
        .padding(.horizontal, 20)
        .frame(minHeight: 50)
        .yapChatGlass(in: Capsule())
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.bottom, 8)
    }

    private func stopPicking() {
        picked = []
        withAnimation(reduceMotion ? nil : .default) { editMode = .inactive }
    }
}

/// Chats of a Yapper ID that this device had before. Nothing here can go on with them.
struct YapChatOldChats: View {
    let chats: YapChatsModel
    let text: String
    @State private var isAsking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            YapPeopleProblem(text: text)
            Button("Delete Old Chats…", role: .destructive) { isAsking = true }.frame(minHeight: 44)
                .confirmationDialog("Delete the chats of your earlier Yapper ID?", isPresented: $isAsking, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { chats.eraseAll() }
                } message: { Text("They can’t be brought back.") }
        }
    }
}
