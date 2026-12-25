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
    @Environment(\.yapTabVisibility) private var tab
    @State private var asking: YapMeshMessage?
    @State private var details: YapMeshMessage?
    @State private var viewing: YapMeshMessage?
    @State private var finding = ""
    @State private var isFinding = false
    @State private var isDropping = false
    @State private var isPicking = false
    @State private var isClearing = false
    @State private var isOnScreen = false
    @State private var isAtEnd = true
    /// The page goes along with what Makima writes, until somebody moves it.
    @State private var isFollowing = false
    /// Before macOS 15 nothing says that somebody moves the page. There the end going out of sight has to stand for it,
    /// or nobody could read further up while she writes.
    private static var tellsWhoMoves: Bool { if #available(macOS 15.0, *) { true } else { false } }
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
            if thread.makima == nil, let questionID = thread.inlineMakimaQuestionID {
                ChatInlineMakimaCard(
                    makima: desk.makima,
                    questionID: questionID,
                    questionText: thread.inlineMakimaQuestionText ?? "",
                    onSend: { thread.shareInlineMakimaToChat($0) },
                    onInsert: { thread.insertInlineMakimaIntoDraft($0) },
                    onOpenMakima: {
                        thread.dismissInlineMakima()
                        model.open(YapMakima.id)
                    },
                    onDismiss: { thread.dismissInlineMakima() }
                )
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }
            if let group, group.isOver { YapperHint("You’re not in this group any more.").padding(14) } else if contact == nil, group == nil, thread.makima == nil {
                YapperHint("\(name) isn’t in your contacts any more.").padding(14)
            } else { ChatComposerView(thread: thread, recorder: thread.recorder, voice: model.voice, player: model.player, name: name, store: store, isPicking: $isPicking) }
        }
        .overlay { if isDropping { RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.accent, lineWidth: 2).padding(6) } }
        .overlay { if let viewing { viewer(viewing) } }
        .tabAwareChatShield(!thread.allowsScreenshots, visibility: tab)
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
            if let makima = thread.makima {
                Button("Delete", role: .destructive) { makima.delete(message.id) }
            } else if case .media = message.body, message.isMine {
                Button("Take Back", role: .destructive) { thread.attempt { try await $0.delete(message.id) } }
            } else {
                if message.isMine, isText(message) {
                    Button("Delete for Everyone", role: .destructive) { thread.attempt { try await $0.delete(message.id) } }
                }
                Button("Delete for Me", role: .destructive) { thread.attempt { try await $0.hide(message.id) } }
            }
        } message: { message in
            if thread.makima == nil, case .media = message.body, message.isMine {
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
                if let makima = thread.makima { ChatMakimaStanding(makima: makima) } else {
                    HStack(spacing: 4) {
                        if group == nil ? standing.isNear : near > 0 { Circle().fill(Palette.accent).frame(width: 6, height: 6) }
                        Text(words).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            Button { isFinding.toggle(); isFindFocused = isFinding } label: { Image(systemName: "magnifyingglass").frame(width: 28, height: 26) }
                .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command).help("Search in This Chat").accessibilityLabel("Search in This Chat")
            if let makima = thread.makima {
                ChatMakimaMenu(makima: makima, isClearing: $isClearing)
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

    /// What the lines are drawn from. A key in the field, a toast and a tick of what plays change nothing of it.
    private func seen(_ width: CGFloat) -> ChatSeen {
        ChatSeen(
            rows: thread.rowsRevision, finding: finding.trimmingCharacters(in: .whitespaces), width: min(width * 0.72, 520),
            typing: (group == nil ? desk.status.live[id] : nil) ?? (thread.makima.map { $0.isAnswering && $0.partial == nil } == true ? .typing : nil), name: name,
            names: group?.members.map { desk.contact($0.id)?.name ?? $0.name } ?? [], near: desk.status.linked, hasMore: thread.hasMore,
            isReady: thread.hasLoaded, hasRecord: !store.meetingSessions.isEmpty)
    }

    private var messages: some View {
        GeometryReader { place in
            ScrollViewReader { scroller in
                ScrollView {
                    ChatMessageList(
                        seen: seen(place.size.width), thread: thread, model: model, desk: desk,
                        does: .init(
                            open: { viewing = $0 }, info: { details = $0 }, remove: { asking = $0 },
                            source: { if !store.open($0) { thread.show("That isn’t there any more.") } }, atEnd: { isEnd in
                                if isEnd { return (isAtEnd, isFollowing) = (true, thread.makima != nil) }
                                if !Self.tellsWhoMoves { isFollowing = false }
                                if !isFollowing { isAtEnd = false }
                            }))
                        .equatable()
                }
                .modifier(ChatHeldAtEnd(isAtEnd: isAtEnd) { isFollowing = false })
                .onChange(of: thread.rowsRevision) { _, _ in
                    guard isFollowing else { return }
                    DispatchQueue.main.async { if isFollowing { scroller.scrollTo("end", anchor: .bottom) } }
                }
                .onChange(of: thread.hasLoaded, initial: true) { _, hasLoaded in
                    if hasLoaded, thread.firstNew != nil { DispatchQueue.main.async { scroller.scrollTo("new", anchor: .top) } }
                }
                .onChange(of: thread.messages.last?.id) { _, _ in
                    // Her answer does not take somebody away from what they read further up. A question does.
                    if thread.makima != nil {
                        guard isAtEnd || thread.messages.last?.isMine == true else { return }
                        (isFollowing, isAtEnd) = (true, true)
                    }
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { scroller.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }

    private var question: String {
        guard let asking else { return "" }
        if thread.makima == nil, asking.isMine, case .media(let media) = asking.body { return "Take back this \(YapMeshWords.name(media.attachment.kind))?" }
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

    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }

    private func drop(_ items: [NSItemProvider]) -> Bool {
        guard contact != nil || group.map({ !$0.isOver }) == true else { return false }
        let desk = desk, thread = thread
        return ChatMedia.take(items, isLocked: { desk.isLockedNow }, done: { thread.preview($0) })
    }
}

/// What the lines of a chat are drawn from. As long as it is the same, none of them is drawn again: not for a key in
/// the field, not for a toast, and not for the tenth of a second that a note has played on.
private struct ChatSeen: Equatable {
    /// `YapMeshThread.rowsRevision`: the messages, where the new ones begin, the day, and for Makima her cards and how
    /// far she is.
    var rows: Int
    /// The words that are looked for in this chat.
    var finding: String
    /// How wide a bubble may be.
    var width: CGFloat
    /// Somebody types or records, or Makima answers.
    var typing: YapMeshLive?
    var name: String
    /// Of a group: its people, as the contacts call them.
    var names: [String]
    var near: Set<String>
    var hasMore: Bool
    var isReady: Bool
    /// This Mac has heard something, whenever that was.
    var hasRecord: Bool
}

#if DEBUG
/// The pictures of the window are made without a pointer: with this on, the buttons beside a bubble are shown as if
/// it were over each of them. Not in a Yap that is given to anybody.
enum ChatHover { static var isShownForPictures = false }
#endif

/// A bubble with its buttons close beside it, in a pill that is there while the pointer is over the row. It takes no
/// click while it is not.
private struct ChatHoverRow<Bubble: View, Tools: View>: View {
    let isMine: Bool
    @ViewBuilder let bubble: Bubble
    @ViewBuilder let tools: Tools
    @Environment(\.colorScheme) private var scheme
    @State private var isOver = false

    private var isShown: Bool {
        #if DEBUG
        if ChatHover.isShownForPictures { return true }
        #endif
        return isOver
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if isMine {
                Spacer(minLength: 0)
                pill
            }
            bubble
            if !isMine {
                pill
                Spacer(minLength: 0)
            }
        }
        .onHover { isOver = $0 }
    }

    private var pill: some View {
        HStack(spacing: 0) { tools }
            .font(.system(size: 11.5)).foregroundStyle(.secondary)
            .background(Capsule().fill(Surface.card(scheme)))
            .overlay(Capsule().strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .animation(.easeOut(duration: 0.12), value: isShown)
    }
}

/// The newest message comes in from its own corner, and fades in. Without motion it fades alone. One that was there
/// when the chat was opened stands as it is.
private struct ChatArrival: ViewModifier {
    /// When it came, if it came while the chat was open.
    let since: Date?
    let isMine: Bool
    @State private var isIn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(since: Date?, isMine: Bool) {
        (self.since, self.isMine) = (since, isMine)
        _isIn = State(initialValue: since.map { Date().timeIntervalSince($0) > 1 } ?? true)
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(isIn || reduceMotion ? 1 : 0.96, anchor: isMine ? .bottomTrailing : .bottomLeading)
            .opacity(isIn ? 1 : 0)
            .onAppear {
                guard !isIn else { return }
                // Scrolled back to, long after it came.
                guard let since, Date().timeIntervalSince(since) < 2 else { return isIn = true }
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.28, bounce: 0.15)) { isIn = true }
            }
    }
}

/// Everything that was said, line by line.
private struct ChatMessageList: View, Equatable {
    /// What a line does to the page around it.
    struct Does {
        let open: (YapMeshMessage) -> Void
        let info: (YapMeshMessage) -> Void
        /// Asks before it is deleted or taken back.
        let remove: (YapMeshMessage) -> Void
        /// To where a card of Makima's is from.
        let source: (YapMakimaSource) -> Void
        /// The end came into sight, or went out of it.
        let atEnd: (Bool) -> Void
    }

    let seen: ChatSeen
    let thread: ChatThreadModel
    let model: ChatsModel
    let desk: MeshDesk
    let does: Does
    @Environment(\.colorScheme) private var scheme

    static func == (a: ChatMessageList, b: ChatMessageList) -> Bool { a.seen == b.seen }

    private var group: YapMeshGroup? { thread.group }
    private func author(_ message: YapMeshMessage) -> String { group == nil ? seen.name : desk.contact(message.author)?.name ?? message.authorName }

    /// All of them, or those with the words that are looked for.
    private var rows: [YapMeshRow] {
        guard !seen.finding.isEmpty else { return thread.rows }
        return YapMeshRow.rows(thread.messages.filter { message in
            var text = YapMeshWords.line(message.body, isMine: message.isMine, name: author(message)).text
            if case .media(let media) = message.body { text += " " + (media.transcript?.text ?? "") }
            return text.localizedCaseInsensitiveContains(seen.finding)
        }, firstNew: thread.firstNew)
    }

    var body: some View {
        LazyVStack(spacing: 0) {
            if seen.hasMore { Button("Earlier Messages") { thread.loadOlder() }.buttonStyle(QuietButtonStyle()).padding(8) }
            if seen.isReady, thread.messages.isEmpty {
                if let makima = thread.makima { ChatMakimaStart(makima: makima, hasMore: seen.hasRecord) } else {
                    YapperHint("Say something. It goes when you’re near each other.").padding(40)
                }
            }
            ForEach(rows) { row($0) }
            if let live = seen.typing {
                Text(live == .recording ? "recording…" : "typing…").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            Color.clear.frame(height: 1).id("end").onAppear { does.atEnd(true) }.onDisappear { does.atEnd(false) }
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
    }

    @ViewBuilder private func row(_ row: YapMeshRow) -> some View {
        switch row.content {
        case .day(let day):
            // As in Messages: a quiet line in the middle, and nothing around it.
            Text(day).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.top, 12).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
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
            ChatHoverRow(isMine: message.isMine) {
                ChatBubble(
                    message: message, name: author(message), isFirst: isFirst, isLast: isLast, maxWidth: seen.width,
                    tint: YapperCard.tint(thread.contact.color), isNear: seen.near.contains(message.author),
                    doing: ChatBubbleDoing(thread: thread, model: model, player: model.player, open: does.open))
                    .equatable()
                    .contextMenu { menu(message) }
            } tools: { tools(message) }
            .modifier(ChatArrival(since: thread.arrived.flatMap { $0.id == message.id ? $0.at : nil }, isMine: message.isMine))
            .padding(.top, isFirst ? 9 : 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(YapMeshWords.spoken(message, name: author(message)))
            .accessibilityActions { menu(message) }
            if let makima = thread.makima, !message.isMine, let turn = makima.turn(message.id) {
                ChatMakimaSources(turn: turn, makima: makima, maxWidth: seen.width, open: does.source).equatable()
            }
        }
    }

    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }
    private func isRemoved(_ message: YapMeshMessage) -> Bool { if case .removed = message.body { return true } else { return false } }

    /// Reply and React, each 26 by 24. To Makima there is only Reply, and the pill is as wide as that.
    @ViewBuilder private func tools(_ message: YapMeshMessage) -> some View {
        if !isRemoved(message) {
            Button { thread.answering = message } label: { Image(systemName: "arrowshape.turn.up.left").frame(width: 26, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("Reply").accessibilityHidden(true)
            if thread.makima == nil { Menu {
                ForEach(ChatInk.emoji, id: \.emoji) { one in Button("\(one.emoji)  \(one.name)") { thread.react(message, one.emoji) } }
            } label: { Image(systemName: "face.smiling") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).frame(width: 26, height: 24).help("React").accessibilityHidden(true) }
        }
    }

    @ViewBuilder private func menu(_ message: YapMeshMessage) -> some View {
        if !isRemoved(message) {
            Button("Reply") { thread.answering = message }
            if thread.makima == nil { Menu("React") { ForEach(ChatInk.emoji, id: \.emoji) { one in Button("\(one.emoji)  \(one.name)") { thread.react(message, one.emoji) } } } }
            if isText(message) { Button("Copy") { thread.copy(message) } }
            if thread.makima == nil { Button("Info") { does.info(message) } }
            if thread.makima == nil, message.isMine, isText(message) { Button("Edit") { thread.edit(message) } }
            Divider()
        }
        if thread.makima == nil, message.isMine, case .media = message.body { Button("Take Back…") { does.remove(message) } } else { Button("Delete…") { does.remove(message) } }
    }
}

/// What is said grows under whoever is at the end, and moves nothing for somebody who reads further up. Before macOS 15
/// one anchor is for all of it.
private struct ChatHeldAtEnd: ViewModifier {
    let isAtEnd: Bool
    let moved: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset).defaultScrollAnchor(isAtEnd ? .bottom : nil, for: .sizeChanges)
                .onScrollPhaseChange { _, phase in if phase == .interacting { moved() } }
        } else { content.defaultScrollAnchor(.bottom) }
    }
}

/// Private inline Makima card shown inside a peer or group chat on Mac when the user triggers `@makima ...`.
private struct ChatInlineMakimaCard: View {
    @ObservedObject var makima: YapMakimaChat
    let questionID: Data
    let questionText: String
    let onSend: (String) -> Void
    let onInsert: (String) -> Void
    let onOpenMakima: () -> Void
    let onDismiss: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let state = makima.replyTurn(for: questionID)
        let answerText = state.turn?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourceCount = state.turn?.sources.count ?? 0
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                ChatAvatar(card: YapMakima.card, size: 20)
                Text("Makima").font(.system(size: 12, weight: .semibold))
                Text("· Only you can see this").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if state.isStreaming {
                    Button("Stop") { makima.stop() }.buttonStyle(MatteButtonStyle())
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Makima")
            }
            if !questionText.isEmpty {
                Text(questionText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            if !answerText.isEmpty {
                ScrollView {
                    Text(answerText)
                        .font(.system(size: 12.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 120)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(makima.stage?.words ?? "Looking through your Yap…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            if !state.isStreaming, !answerText.isEmpty {
                HStack(spacing: 6) {
                    Button("Send to Chat") { onSend(answerText) }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Edit") { onInsert(answerText) }.buttonStyle(MatteButtonStyle())
                    Spacer(minLength: 0)
                    Button(sourceCount > 0 ? "\(sourceCount) source\(sourceCount == 1 ? "" : "s") ›" : "Open Makima ›", action: onOpenMakima)
                        .buttonStyle(QuietButtonStyle())
                        .font(.system(size: 11))
                }
            }
        }
        .padding(10)
        .background(shape.fill(Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
    }
}
