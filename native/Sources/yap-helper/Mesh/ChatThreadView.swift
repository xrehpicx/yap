import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One chat in the middle of the window.
struct ChatThreadView: View {
    @ObservedObject var thread: ChatThreadModel
    @ObservedObject var model: ChatsModel
    @ObservedObject var desk: MeshDesk
    @ObservedObject var store: AppStore
    /// Chat Info lies over most of it.
    let isUnderInfo: Bool
    /// In a narrow window the list is behind it.
    let goBack: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Data?
    @State private var asking: YapMeshMessage?
    @State private var details: YapMeshMessage?
    @State private var viewing: YapMeshMessage?
    @State private var finding = ""
    @State private var isFinding = false
    @State private var isDropping = false
    @State private var isPicking = false
    @State private var isClearing = false
    @State private var isOnScreen = false
    @State private var page = UUID()
    @FocusState private var isFindFocused: Bool

    private var id: String { thread.address.key }
    private var group: YapMeshGroup? { thread.group }
    private var contact: YapperContact? { group == nil ? desk.contact(id) : nil }
    private var name: String { group?.name ?? contact?.name ?? thread.contact.name }
    private func author(_ message: YapMeshMessage) -> String { group == nil ? name : desk.contact(message.author)?.name ?? message.authorName }

    /// Something lies over the chat, and what comes in under it is not seen.
    private var isCovered: Bool { isUnderInfo || isPicking || thread.sending != nil || details != nil || viewing != nil }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(Surface.hairline(scheme)).frame(height: 0.5)
            if isFinding { find }
            if let group { join(group) }
            messages
            if let toast = thread.toast { Text(toast).font(.system(size: 12, weight: .medium)).padding(.horizontal, 12).padding(.vertical, 6).chatGlass(in: Capsule()).padding(4) }
            if let problem = thread.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange).padding(.horizontal, 14) }
            if let group, group.isOver { YapperHint("You’re not in this group any more.").padding(14) } else if contact == nil, group == nil, thread.lyla == nil {
                YapperHint("\(name) isn’t in your contacts any more.").padding(14)
            } else { ChatComposerView(thread: thread, recorder: thread.recorder, voice: model.voice, player: model.player, name: name, store: store, isPicking: $isPicking) }
        }
        .overlay { if isDropping { RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.accent, lineWidth: 2).padding(6) } }
        .overlay { if let viewing { viewer(viewing) } }
        .chatShield(!thread.allowsScreenshots)
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropping, perform: drop)
        .background { keys }
        .onAppear { isOnScreen = true }
        .onDisappear {
            isOnScreen = false
            model.setInFront(thread, page: page, false)
        }
        .onChange(of: isOnScreen && !isCovered, initial: true) { _, isInFront in model.setInFront(thread, page: page, isInFront) }
        .sheet(item: $thread.sending) { draft in
            ChatSendPreview(draft: draft, name: name, myName: desk.yapper.snapshot.card?.name ?? "", cancel: { _ in thread.sending = nil }, send: thread.confirm).chatShield(!thread.allowsScreenshots)
        }
        .sheet(item: $details) { message in
            VStack(alignment: .leading, spacing: 8) {
                Text(message.isMine ? "To \(name)" : "From \(author(message))").font(.system(size: 13, weight: .semibold))
                Text("\(YapMeshWords.day(message.date)), \(YapMeshWords.time(message.date))")
                if let state = message.state { Label(YapMeshWords.detail(state, name: name), systemImage: YapMeshWords.state(state).symbol) }
                HStack {
                    Spacer()
                    Button("Done") { details = nil }.keyboardShortcut(.defaultAction)
                }
            }
            .font(.system(size: 12.5)).padding(18).frame(width: 320).chatShield(!thread.allowsScreenshots)
        }
        .confirmationDialog(question, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { message in
            if let lyla = thread.lyla {
                Button("Delete", role: .destructive) { lyla.delete(message.id) }
            } else if case .media = message.body, message.isMine {
                Button("Take Back", role: .destructive) { thread.attempt { try await $0.delete(message.id) } }
            } else {
                if message.isMine, isText(message) {
                    Button("Delete for Everyone", role: .destructive) { thread.attempt { try await $0.delete(message.id) } }
                }
                Button("Delete for Me", role: .destructive) { thread.attempt { try await $0.hide(message.id) } }
            }
        } message: { message in
            if thread.lyla == nil, case .media = message.body, message.isMine {
                Text("It will be removed from their devices when they’re next in reach. A copy they were allowed to keep stays.")
            }
        }
    }

    // MARK: The bar

    private var bar: some View {
        let standing = YapMeshWords.standing(
            of: id, name: name, status: desk.status, isNearbyOn: desk.isNearbyOn, isGhost: desk.isGhost,
            waitsOnOwnDevice: thread.waitsOnOwnDevice, lastLink: thread.lastLink)
        let near = group.map { $0.members.filter { $0.id != desk.myID && desk.isNear($0) }.count } ?? 0
        let words = group.map { $0.isOver ? "You’re not in this group" : near > 0 ? "\(near) of \($0.members.count - 1) nearby" : "\($0.members.count) people" } ?? standing.text
        return HStack(spacing: 8) {
            if let goBack {
                Button(action: goBack) { Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).frame(width: 26, height: 26) }
                    .buttonStyle(.plain).accessibilityLabel("Chats")
            }
            if let group { ChatGroupAvatar(group: group, desk: desk, size: 30) } else { ChatAvatar(card: contact?.card ?? thread.contact, size: 28) }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if contact?.trust == .verifiedInPerson { Image(systemName: "checkmark.seal").font(.system(size: 10)).foregroundStyle(.secondary) }
                }
                HStack(spacing: 4) {
                    if thread.lyla == nil, (group == nil ? standing.isNear : near > 0) { Circle().fill(Palette.accent).frame(width: 6, height: 6) }
                    Text(thread.lyla == nil ? words : "On this Mac").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button { isFinding.toggle(); isFindFocused = isFinding } label: { Image(systemName: "magnifyingglass").frame(width: 28, height: 26) }
                .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command).help("Search in This Chat").accessibilityLabel("Search in This Chat")
            if let lyla = thread.lyla {
                Button { isClearing = true } label: { Image(systemName: "trash").frame(width: 28, height: 26) }
                    .buttonStyle(.plain).disabled(lyla.turns.isEmpty).help("Clear Chat…").accessibilityLabel("Clear Chat")
                    .modifier(ChatLylaClearing(lyla: lyla, isAsking: $isClearing))
            } else { Button { model.showsInfo.toggle() } label: { Image(systemName: "info.circle").frame(width: 28, height: 26) }
                .buttonStyle(.plain).keyboardShortcut("i", modifiers: .command).help("Chat Info").accessibilityLabel("Chat Info") }
        }
        .padding(.horizontal, 12).frame(height: 46)
    }

    /// Before somebody said yes, nobody in it who is a stranger to them can tell that they are near.
    @ViewBuilder private func join(_ group: YapMeshGroup) -> some View {
        let strangers = group.members.filter { $0.id != desk.myID && desk.contact($0.id) == nil }.map(\.name)
        if !group.hasJoined, !group.isOver, !strangers.isEmpty {
            HStack(spacing: 10) {
                YapperHint("\(YapMeshWords.list(Array(strangers.prefix(3)))) \(strangers.count == 1 ? "is" : "are") not in your contacts. Join, and their devices can bring you messages and tell when you’re near.")
                Button("Join") { desk.attempt { try await $0.joinGroup(group.id) } }.buttonStyle(MatteButtonStyle(prominent: true))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private var find: some View {
        HStack {
            TextField("Find in these messages", text: $finding).textFieldStyle(.roundedBorder).font(.system(size: 12.5)).focused($isFindFocused)
            Button("Done") { (isFinding, finding) = (false, "") }.buttonStyle(QuietButtonStyle())
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    /// Command-Up and Command-Down between chats. Escape closes the photo, the search, then the pane.
    private var keys: some View {
        Group {
            Button("Next Chat") { model.move(1) }.keyboardShortcut(.downArrow, modifiers: .command)
            Button("Previous Chat") { model.move(-1) }.keyboardShortcut(.upArrow, modifiers: .command)
            Button("Close") {
                if viewing != nil { viewing = nil } else if thread.answering != nil { thread.answering = nil } else if thread.editing != nil {
                    thread.stopEditing()
                } else if isFinding { (isFinding, finding) = (false, "") } else { model.showsInfo = false }
            }
            .keyboardShortcut(.cancelAction)
        }
        .opacity(0).accessibilityHidden(true)
    }

    // MARK: Messages

    private var shown: [YapMeshMessage] {
        let words = finding.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return thread.messages }
        return thread.messages.filter { message in
            var text = YapMeshWords.line(message.body, isMine: message.isMine, name: author(message)).text
            if case .media(let media) = message.body { text += " " + (media.transcript?.text ?? "") }
            return text.localizedCaseInsensitiveContains(words)
        }
    }

    private var messages: some View {
        GeometryReader { place in
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if thread.hasMore { Button("Earlier Messages") { thread.loadOlder() }.buttonStyle(QuietButtonStyle()).padding(8) }
                        if thread.hasLoaded, thread.messages.isEmpty {
                            if let lyla = thread.lyla { ChatLylaStart(lyla: lyla) } else {
                                YapperHint("Say something. It goes when you’re near each other.").padding(40)
                            }
                        }
                        ForEach(YapMeshRow.rows(shown, firstNew: thread.firstNew)) { row($0, min(place.size.width * 0.72, 520)) }
                        if let live = (group == nil ? desk.status.live[id] : nil) ?? (thread.lyla?.isAnswering == true ? .typing : nil) {
                            Text(live == .recording ? "recording…" : "typing…").font(.system(size: 12)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 14).padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: thread.hasLoaded, initial: true) { _, hasLoaded in
                    if hasLoaded, thread.firstNew != nil { DispatchQueue.main.async { scroller.scrollTo("new", anchor: .top) } }
                }
                .onChange(of: thread.messages.last?.id) { _, _ in
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { scroller.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder private func row(_ row: YapMeshRow, _ width: CGFloat) -> some View {
        switch row.content {
        case .day(let day):
            Text(day).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 3)
                .chatGlass(in: Capsule()).padding(.vertical, 10).accessibilityAddTraits(.isHeader)
        case .new:
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1).fill(Palette.accent).frame(width: 2, height: 11)
                Text("New").font(.system(size: 11, weight: .semibold))
                Rectangle().fill(Surface.hairline(scheme)).frame(height: 0.5)
            }
            .padding(.vertical, 6)
        case .event(let message, let event):
            Text(YapMeshWords.line(event, isMine: message.isMine, name: author(message))).font(.system(size: 11.5))
                .foregroundStyle(event == .screenshotTaken ? ChatInk.ochre : Color.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.vertical, 7)
        case .message(let message, let isFirst, let isLast):
            HStack(spacing: 4) {
                if message.isMine { Spacer(minLength: 0); tools(message) }
                ChatBubble(
                    message: message, name: author(message), isFirst: isFirst, isLast: isLast, maxWidth: width, thread: thread, model: model,
                    player: model.player, onOpen: { viewing = $0 })
                    .contextMenu { menu(message) }
                if !message.isMine { tools(message); Spacer(minLength: 0) }
            }
            .padding(.top, isFirst ? 7 : 2)
            .onHover { hovered = $0 ? message.id : hovered == message.id ? nil : hovered }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(YapMeshWords.spoken(message, name: author(message)))
            .accessibilityActions { menu(message) }
            if let lyla = thread.lyla, !message.isMine, let turn = lyla.turn(message.id) {
                ChatLylaSources(turn: turn, lyla: lyla, maxWidth: width) { if !store.open($0) { thread.show("That isn’t there any more.") } }
            }
        }
    }

    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }
    private func isRemoved(_ message: YapMeshMessage) -> Bool { if case .removed = message.body { return true } else { return false } }

    /// Reply and React beside the bubble that the pointer is over.
    @ViewBuilder private func tools(_ message: YapMeshMessage) -> some View {
        if !isRemoved(message) {
            HStack(spacing: 0) {
                Button { thread.answering = message } label: { Image(systemName: "arrowshape.turn.up.left").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).help("Reply").accessibilityHidden(true)
                if thread.lyla == nil { Menu {
                    ForEach(ChatInk.emoji, id: \.emoji) { one in Button("\(one.emoji)  \(one.name)") { thread.react(message, one.emoji) } }
                } label: { Image(systemName: "face.smiling") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).frame(width: 24, height: 24).help("React").accessibilityHidden(true) }
            }
            .font(.system(size: 11.5)).foregroundStyle(.secondary).opacity(hovered == message.id ? 1 : 0)
        }
    }

    @ViewBuilder private func menu(_ message: YapMeshMessage) -> some View {
        if !isRemoved(message) {
            Button("Reply") { thread.answering = message }
            if thread.lyla == nil { Menu("React") { ForEach(ChatInk.emoji, id: \.emoji) { one in Button("\(one.emoji)  \(one.name)") { thread.react(message, one.emoji) } } } }
            if isText(message) { Button("Copy") { thread.copy(message) } }
            if thread.lyla == nil { Button("Info") { details = message } }
            if thread.lyla == nil, message.isMine, isText(message) { Button("Edit") { thread.edit(message) } }
            Divider()
        }
        if thread.lyla == nil, message.isMine, case .media = message.body { Button("Take Back…") { asking = message } } else { Button("Delete…") { asking = message } }
    }

    private var question: String {
        guard let asking else { return "" }
        if thread.lyla == nil, asking.isMine, case .media(let media) = asking.body { return "Take back this \(YapMeshWords.name(media.attachment.kind))?" }
        return "Delete this message?"
    }

    // MARK: A photo, whole

    @ViewBuilder private func viewer(_ message: YapMeshMessage) -> some View {
        if case .media(let media)? = thread.messages.first(where: { $0.id == message.id })?.body {
            if media.attachment.kind.isFile { ChatFileViewer(message: message, media: media, name: author(message), model: model) { viewing = nil } } else {
            ZStack(alignment: .topLeading) {
                Color.black
                ChatPicture(message: message, media: media, model: model, isWhole: true).padding(24)
                Button { viewing = nil } label: { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 30, height: 30) }
                    .buttonStyle(.plain).chatGlass(in: Circle()).padding(12).accessibilityLabel("Close")
                Text(YapMeshWords.strip(media.attachment, isMine: message.isMine, name: author(message))).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.85))
                    .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            .environment(\.colorScheme, .dark)
            }
        }
    }

    private func drop(_ items: [NSItemProvider]) -> Bool {
        guard contact != nil || group.map({ !$0.isOver }) == true else { return false }
        let desk = desk, thread = thread
        return ChatMedia.take(items, isLocked: { desk.isLockedNow }, done: { thread.preview($0) })
    }
}
