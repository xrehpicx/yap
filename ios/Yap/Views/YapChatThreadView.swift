import SwiftUI
import UIKit
import YapCore
import YapMesh

/// One chat: days, what was said, the "New" line, and the composer under it.
struct YapChatThreadView: View {
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var chats: YapChatsModel
    let player: YapChatPlayer
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.yapIsTabShown) private var isTabShown
    @Environment(\.scenePhase) private var scenePhase

    private enum Asking: Identifiable {
        case delete(YapMeshMessage), takeBack(YapMeshMessage)
        var message: YapMeshMessage {
            switch self { case .delete(let message), .takeBack(let message): return message }
        }
        var id: Data { message.id }
    }

    @State private var isOnScreen = false
    @State private var isAtEnd = true
    /// Before the keyboard came up.
    @State private var wasAtEnd = false
    @State private var footHeight: CGFloat = 0
    @State private var hasLanded = false
    @State private var cameMeanwhile = 0
    @State private var flashing: Data?
    @State private var asking: Asking?
    @State private var details: YapMeshMessage?
    @State private var viewing: YapMeshMessage?
    @State private var isAttaching = false
    @State private var isClearing = false
    @AppStorage("yap.chats.unverified.small") private var isNoteSmall = false

    private static let end = "end"
    private var id: String { thread.address.key }
    private var group: YapMeshGroup? { thread.group }
    private var contact: YapperContact? { group == nil ? chats.contact(id) : nil }
    private var name: String { group?.name ?? contact?.name ?? thread.contact.name }
    /// Whoever wrote it, as the contacts know them.
    private func author(_ message: YapMeshMessage) -> String { group == nil ? name : chats.contact(message.author)?.name ?? message.authorName }
    /// Something lies over the chat, and what comes in under it is not seen.
    private var isCovered: Bool { isAttaching || thread.sending != nil || details != nil || viewing != nil }
    private var isLocked: Bool { chats.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group {
            if isLocked { YapChatsLockedView() } else {
                YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken) { page }.ignoresSafeArea(.container)
                    // Also round the corners of the keyboard.
                    .background { YapEditorialPalette.canvas.ignoresSafeArea() }
            }
        }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .toolbar { if !isLocked { bar } }
            .onAppear { isOnScreen = true }
            .onDisappear {
                isOnScreen = false
                chats.leave(id)
            }
            .onChange(of: isOnScreen && isTabShown && !isCovered && scenePhase == .active, initial: true) { _, isSeen in thread.setSeen(isSeen) }
            .onChange(of: isLocked) { _, isLocked in
                if isLocked { (asking, details, viewing, isAttaching, isClearing, flashing) = (nil, nil, nil, false, false, nil) }
            }
    }

    private var page: some View {
        GeometryReader { place in
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if thread.hasMore {
                            Button("Earlier Messages") { thread.loadOlder() }.buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
                        }
                        if thread.hasLoaded, thread.messages.isEmpty {
                            if let lyla = thread.lyla { YapChatLylaStart(lyla: lyla) } else { empty }
                        }
                        ForEach(YapMeshRow.rows(thread.messages, firstNew: thread.firstNew)) { row($0, place.size, scroller) }
                        if let live = (group == nil ? chats.status.live[id] : nil) ?? (thread.lyla?.isAnswering == true ? .typing : nil) { typing(live) }
                        Color.clear.frame(height: 1).id(Self.end).onAppear { arrivedAtEnd() }.onDisappear { isAtEnd = false }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .safeAreaInset(edge: .top, spacing: 0) { note }
                .safeAreaInset(edge: .bottom, spacing: 0) { foot(scroller) }
                .onChange(of: thread.hasLoaded, initial: true) { _, hasLoaded in if hasLoaded { land(scroller) } }
                .onChange(of: thread.messages.last?.id) { old, _ in newest(after: old, scroller) }
                // What is under it grew, and the last message is not to be behind it.
                .onChange(of: footHeight) { old, new in if new > old, isAtEnd || wasAtEnd { toEnd(scroller) } }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    wasAtEnd = isAtEnd
                    guard isAtEnd else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { toEnd(scroller) }
                }
            }
        }
        .yapEditorialCanvas()
        .sheet(isPresented: $isAttaching) {
            YapChatAttachSheet(chats: chats) { draft in
                // Closed, or locked, while it was being made.
                guard isAttaching, !isLocked else { return draft.discard() }
                isAttaching = false
                thread.sending = draft
            }
        }
        .sheet(item: $thread.sending) { draft in
            // A sheet is outside of the layer the messages are in, and has one of its own.
            protected {
                NavigationStack {
                    YapChatSendPreview(draft: draft, name: name, media: chats.media) { thread.confirm($0) }
                        // What was put on the disk for it goes with it, here and when the sheet is drawn down.
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { thread.sending = nil } } }
                }
            }
        }
        .sheet(item: $details) { message in
            protected { YapChatMessageInfo(message: message, name: author(message)) }.presentationDetents([.medium, .large])
        }
        .fullScreenCover(item: $viewing) { message in
            if case .media(let media) = message.body, media.attachment.kind.isFile {
                YapChatFileViewer(message: message, name: author(message), thread: thread, chats: chats)
            } else { YapChatPhotoViewer(message: message, name: author(message), thread: thread, chats: chats) }
        }
        .confirmationDialog(
            asking.map(question) ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            titleVisibility: .visible, presenting: asking, actions: answers
        ) { asked in
            if case .takeBack = asked {
                Text("It will be removed from their devices when they’re next in reach. A copy they were allowed to keep stays.")
            }
        }
    }

    private func protected<Sheet: View>(@ViewBuilder _ sheet: @escaping () -> Sheet) -> some View {
        YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken, content: sheet).ignoresSafeArea(.container)
            .background { YapEditorialPalette.canvas.ignoresSafeArea() }
    }

    // MARK: Rows

    @ViewBuilder private func row(_ row: YapMeshRow, _ size: CGSize, _ scroller: ScrollViewProxy) -> some View {
        switch row.content {
        case .day(let day):
            Text(day).font(.yap(12, .medium, relativeTo: .caption1, limit: 1.8)).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .yapChatGlass(in: Capsule(), isInteractive: false)
                .padding(.vertical, 12)
                .accessibilityAddTraits(.isHeader)
        case .new:
            HStack(spacing: 8) {
                YapAmbientCaret(animate: false)
                Text("New").font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.8))
                YapHairline()
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("New messages")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("chat_new_line")
        case .event(let message, let event):
            Text(YapMeshWords.line(event, isMine: message.isMine, name: author(message)))
                .font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(event == .screenshotTaken ? YapEditorialPalette.ochre : Color.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.vertical, 8)
                .accessibilityIdentifier("chat_event")
        case .message(let message, let isFirst, let isLast):
            bubble(message, isFirst, isLast, size, scroller).padding(.top, isFirst ? 8 : 2)
            if let lyla = thread.lyla, !message.isMine, let turn = lyla.turn(message.id) {
                YapChatLylaSources(
                    turn: turn, lyla: lyla, maxWidth: typeSize.isAccessibilitySize ? size.width - 40 : YapChatMetrics.bubble(size) + 24,
                    onGone: { thread.show("That isn’t there any more.") })
            }
            if message.id == thread.messages.last?.id, thread.showsWaitingNote {
                Text("Yap has no server. Messages travel when your devices are near each other, or by way of your Mac.")
                    .font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.vertical, 6)
            }
        }
    }

    private func bubble(
        _ message: YapMeshMessage, _ isFirst: Bool, _ isLast: Bool, _ size: CGSize, _ scroller: ScrollViewProxy
    ) -> some View {
        let isGone = isRemoved(message)
        return YapChatSwipeToReply(isOn: !isGone, answer: { thread.answering = message }) {
            YapChatBubble(
                message: message, name: author(message), isFirst: isFirst, isLast: isLast,
                maxWidth: typeSize.isAccessibilitySize ? size.width - 40 : YapChatMetrics.bubble(size), isFlashing: flashing == message.id,
                thread: thread, chats: chats, player: player, onOpen: { viewing = $0 }, onQuote: { show($0, scroller) })
                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: YapChatMetrics.radius, style: .continuous))
                .modifier(YapChatLift(isProtected: !thread.allowsScreenshots, line: YapMeshWords.time(message.date)) { menu(message) })
                .onTapGesture(count: 2) { if !isGone, thread.lyla == nil { thread.react(message, "❤️") } }
        }
        .modifier(YapChatSpoken(message: message, name: author(message), thread: thread, player: player, onOpen: { viewing = $0 }))
        .accessibilityActions { spokenActions(message) }
        .accessibilityIdentifier(message.isMine ? "chat_message_mine" : "chat_message_theirs")
    }

    private func isRemoved(_ message: YapMeshMessage) -> Bool { if case .removed = message.body { return true } else { return false } }
    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }

    // MARK: What can be done

    @ViewBuilder private func menu(_ message: YapMeshMessage) -> some View {
        if thread.lyla != nil {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { thread.answering = message }
            if isText(message) { Button("Copy", systemImage: "doc.on.doc") { thread.copy(message) } }
        } else if !isRemoved(message), !thread.recorder.isRecording {
            ControlGroup {
                ForEach(YapChatEmoji.all, id: \.emoji) { one in
                    Button { thread.react(message, one.emoji) } label: {
                        Label { Text(one.name) } icon: { Image(uiImage: YapChatEmoji.image(one.emoji)) }
                    }
                }
            }
            .controlGroupStyle(.palette)
            Button("Reply", systemImage: "arrowshape.turn.up.left") { thread.answering = message }
            if isText(message) { Button("Copy", systemImage: "doc.on.doc") { thread.copy(message) } }
            Button("Info", systemImage: "info.circle") { details = message }
            if message.isMine, isText(message) { Button("Edit", systemImage: "pencil") { thread.edit(message) } }
        }
        removal(message)
    }

    @ViewBuilder private func removal(_ message: YapMeshMessage) -> some View {
        if thread.lyla == nil, message.isMine, case .media = message.body {
            Button("Take Back…", systemImage: "arrow.uturn.backward", role: .destructive) { asking = .takeBack(message) }
        }
        Button("Delete…", systemImage: "trash", role: .destructive) { asking = .delete(message) }
    }

    /// All of it without a swipe, a double tap or a hold.
    @ViewBuilder private func spokenActions(_ message: YapMeshMessage) -> some View {
        if thread.lyla != nil {
            Button("Reply") { thread.answering = message }
            if isText(message) { Button("Copy") { thread.copy(message) } }
        } else if !isRemoved(message) {
            Button("Reply") { thread.answering = message }
            ForEach(YapChatEmoji.all, id: \.emoji) { one in Button("React with \(one.name)") { thread.react(message, one.emoji) } }
            if isText(message) { Button("Copy") { thread.copy(message) } }
            Button("Info") { details = message }
            if message.isMine, isText(message) { Button("Edit") { thread.edit(message) } }
        }
        removal(message)
    }

    private func question(_ asked: Asking) -> String {
        guard case .takeBack(let message) = asked, case .media(let media) = message.body else { return "Delete this message?" }
        return "Take back this \(YapMeshWords.name(media.attachment.kind))?"
    }

    @ViewBuilder private func answers(_ asked: Asking) -> some View {
        let id = asked.message.id
        if let lyla = thread.lyla {
            Button("Delete", role: .destructive) { lyla.delete(id) }
        } else if case .takeBack = asked {
            Button("Take Back", role: .destructive) { thread.attempt { try await $0.delete(id) } }
        } else {
            Button("Delete for Me", role: .destructive) { thread.attempt { try await $0.hide(id) } }
            if asked.message.isMine, isText(asked.message) {
                Button("Delete for Everyone", role: .destructive) { thread.attempt { try await $0.delete(id) } }
            }
        }
    }

    // MARK: Around the messages

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        if let lyla = thread.lyla {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(name).font(.yap(16, .semibold, relativeTo: .headline, limit: 1.25)).foregroundStyle(YapEditorialPalette.ink)
                    // Where her answers are written when that is not here. Everything else stays on this iPhone.
                    Text(chats.lyla.computer.map { "With \($0)" } ?? "On this iPhone")
                        .font(.yap(12, relativeTo: .caption1, limit: 1.25)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .yapChatGlass(in: Capsule(), isInteractive: false)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat_title")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Clear Chat…", systemImage: "trash", role: .destructive) { isClearing = true }.disabled(thread.messages.isEmpty)
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("chat_lyla_more")
                    .modifier(YapChatLylaClearing(lyla: lyla, isAsking: $isClearing))
            }
        } else {
            ToolbarItem(placement: .principal) {
                Button { model.chatsNavigation.path.append(.info(id)) } label: {
                    VStack(spacing: 0) {
                        HStack(spacing: 4) {
                            Text(name).font(.yap(16, .semibold, relativeTo: .headline, limit: 1.25)).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
                            if contact?.trust == .verifiedInPerson {
                                Image(systemName: "checkmark.seal").font(.system(size: 12)).foregroundStyle(.secondary)
                            } else if contact?.trust == .addedViaLink, isNoteSmall {
                                Image(systemName: "seal").font(.system(size: 12)).foregroundStyle(YapEditorialPalette.ochre)
                            }
                        }
                        HStack(spacing: 4) {
                            if standing.isNear { Circle().fill(YapEditorialPalette.accent).frame(width: 6, height: 6) }
                            Text(standing.text).font(.yap(12, relativeTo: .caption1, limit: 1.25)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .yapChatGlass(in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name), \(standing.text)")
                .accessibilityHint("Shows Chat Info")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("chat_title")
            }
        }
    }

    private var standing: (text: String, isNear: Bool) {
        if let group {
            let near = group.members.filter { $0.id != chats.myID && chats.isNear($0) }.count
            if group.isOver { return ("You’re not in this group", false) }
            return near > 0 ? ("\(near) of \(group.members.count - 1) nearby", true) : ("\(group.members.count) people", false)
        }
        return YapMeshWords.standing(
            of: id, name: name, status: chats.status, isNearbyOn: chats.isNearbyOn, isGhost: chats.isGhost,
            waitsOnOwnDevice: thread.waitsOnOwnDevice, lastLink: thread.lastLink)
    }

    @ViewBuilder private var note: some View {
        if thread.lyla != nil { EmptyView() } else if let group { YapChatJoinBar(group: group, chats: chats) } else if chats.status.wrongIdentity.contains(id) {
            line("This isn’t the \(name) you added. Nothing was sent. Ask them in person.") { EmptyView() }
        } else if chats.status.needsUpdate.contains(id) {
            line("\(name)’s Yap is another version. Update Yap to keep chatting.") { EmptyView() }
        } else if contact?.trust == .addedViaLink, !isNoteSmall {
            line("Added from a link. Compare codes when you’re together.") {
                HStack(spacing: 16) {
                    Button("Compare Codes") { model.chatsNavigation.path.append(.codes(id)) }.buttonStyle(YapQuietActionStyle(emphasized: true))
                        .frame(minHeight: 44)
                    Button("Not Now") { isNoteSmall = true }.buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
                }
            }
        }
    }

    private func line<Actions: View>(_ text: String, @ViewBuilder _ actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(text).font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(YapEditorialPalette.ochre)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
            actions()
        }
        .padding(.bottom, 4)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapEditorialPalette.canvas)
        .overlay(alignment: .bottom) { YapHairline() }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            if let group { YapChatGroupAvatar(group: group, chats: chats, size: 72) } else { YapChatAvatar(card: thread.contact, size: 72) }
            Text(name).font(.yap(20, .bold, relativeTo: .title3, limit: 2.4))
            if let contact { Text(contact.trust.label).font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary) }
            Text("Say something. It goes when you’re near each other.").font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func typing(_ live: YapMeshLive) -> some View {
        HStack(spacing: 4) {
            if live == .recording { Image(systemName: "mic.fill").imageScale(.small) }
            ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 6, height: 6) }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 34)
        .background(YapEditorialPalette.card, in: Capsule())
        .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .accessibilityElement()
        .accessibilityLabel(live == .recording ? "\(name) is recording" : "\(name) is typing")
    }

    private func foot(_ scroller: ScrollViewProxy) -> some View {
        VStack(spacing: 8) {
            if let toast = thread.toast {
                Text(toast).font(.yap(13, .medium, relativeTo: .footnote, limit: 2.2)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8).yapChatGlass(in: Capsule(), isInteractive: false)
                    .transition(.opacity)
            }
            if !isAtEnd, thread.hasLoaded, thread.messages.count > 6, !thread.recorder.isRecording {
                Button { toEnd(scroller) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.down").font(.system(size: 15, weight: .semibold))
                        if cameMeanwhile > 0 { Text("\(cameMeanwhile)").font(.yap(13, .semibold, mono: true, relativeTo: .footnote, limit: 1.2)) }
                    }
                    .padding(.horizontal, cameMeanwhile > 0 ? 12 : 0)
                    .frame(minWidth: 44, minHeight: 44)
                    .yapChatGlass(in: Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 12)
                .accessibilityLabel(cameMeanwhile > 0 ? "\(cameMeanwhile) new messages" : "To the latest message")
            }
            if let part = chats.preparing {
                HStack(spacing: 10) {
                    ProgressView(value: part).progressViewStyle(.circular)
                    Text("Getting it ready · \(YapMeshWords.percent(part))").font(.yap(13, .medium, relativeTo: .footnote, limit: 2.2))
                }
                .padding(.horizontal, 14).padding(.vertical, 8).yapChatGlass(in: Capsule(), isInteractive: false).accessibilityIdentifier("chat_preparing")
            }
            if let problem = thread.problem { YapPeopleProblem(text: problem).padding(.horizontal, 16) }
            if let group, group.isOver {
                Text("You’re not in this group any more.").font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52).background(YapEditorialPalette.canvas)
            } else if contact == nil, group == nil, thread.lyla == nil {
                Text("\(name) isn’t in your contacts any more.").font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52).background(YapEditorialPalette.canvas)
            } else {
                YapChatComposerView(thread: thread, recorder: thread.recorder, voice: chats.voice, player: player, name: name,
                    attach: thread.lyla == nil ? { isAttaching = true } : nil)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: thread.toast)
        // What scrolls on under the field fades out there: neither read through it, nor cut off below it.
        .background {
            LinearGradient(
                stops: [.init(color: YapEditorialPalette.canvas.opacity(0), location: 0), .init(color: YapEditorialPalette.canvas, location: 0.35)],
                startPoint: .top, endPoint: .bottom)
                .padding(.top, -20).ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
        }
        .background { GeometryReader { place in Color.clear.onChange(of: place.size.height, initial: true) { _, height in footHeight = height } } }
    }

    // MARK: Moving

    /// On the line where the new ones begin, and not at the end.
    private func land(_ scroller: ScrollViewProxy) {
        guard !hasLanded else { return }
        hasLanded = true
        if thread.firstNew != nil { DispatchQueue.main.async { scroller.scrollTo("new", anchor: .top) } }
    }

    private func arrivedAtEnd() {
        isAtEnd = true
        cameMeanwhile = 0
    }

    private func newest(after old: Data?, _ scroller: ScrollViewProxy) {
        guard hasLanded, let last = thread.messages.last, let old, let place = thread.messages.lastIndex(where: { $0.id == old }) else { return }
        if last.isMine || isAtEnd {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { scroller.scrollTo(Self.end, anchor: .bottom) }
        } else { cameMeanwhile += thread.messages[(place + 1)...].filter { !$0.isMine }.count }
        if !last.isMine { AccessibilityNotification.Announcement(YapMeshWords.spoken(last, name: author(last))).post() }
    }

    private func toEnd(_ scroller: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { scroller.scrollTo(Self.end, anchor: .bottom) }
    }

    private func show(_ id: Data, _ scroller: ScrollViewProxy) {
        guard thread.messages.contains(where: { $0.id == id }) else { return thread.show("That is further back.") }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { scroller.scrollTo(YapMeshRow.id(of: id), anchor: .center) }
        flashing = id
        Task {
            try? await Task.sleep(for: .seconds(0.9))
            withAnimation(.easeOut(duration: 0.3)) { if flashing == id { flashing = nil } }
        }
    }
}

/// The menu of a message. What iOS lifts off the page for it is outside of the shield, so of a protected chat only the
/// time is lifted.
private struct YapChatLift<Items: View>: ViewModifier {
    let isProtected: Bool
    let line: String
    @ViewBuilder let items: () -> Items

    func body(content: Content) -> some View {
        if isProtected {
            content.contextMenu(menuItems: items) {
                Label(line, systemImage: "bubble.left").font(.yap(15, .medium, relativeTo: .subheadline, limit: 2)).padding(.horizontal, 18).padding(.vertical, 12)
            }
        } else { content.contextMenu(menuItems: items) }
    }
}

/// Drawn toward the leading edge, an arrow settles in, and letting go answers the message.
private struct YapChatSwipeToReply<Content: View>: View {
    let isOn: Bool
    let answer: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var pull: CGFloat = 0
    private static var needed: CGFloat { 56 }

    var body: some View {
        content
            .offset(x: direction == .leftToRight ? -pull : pull)
            .overlay(alignment: .trailing) {
                Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(.secondary)
                    .opacity(pull / Self.needed).scaleEffect(pull >= Self.needed ? 1 : 0.7).padding(.trailing, 8).accessibilityHidden(true)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 24).onChanged { drag in
                let across = direction == .leftToRight ? -drag.translation.width : drag.translation.width
                guard isOn, across > abs(drag.translation.height) * 1.6 || pull > 0 else { return }
                let next = min(max(0, across - 24), Self.needed + (reduceMotion ? 0 : 12))
                if next >= Self.needed, pull < Self.needed { YapHaptics.light() }
                pull = next
            }.onEnded { _ in
                if pull >= Self.needed { answer() }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { pull = 0 }
            })
    }
}

/// How one message stands.
struct YapChatMessageInfo: View {
    let message: YapMeshMessage
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section(message.isMine ? "To \(name)" : "From \(name)") {
                    LabeledContent("Written", value: "\(YapMeshWords.day(message.date)), \(YapMeshWords.time(message.date))")
                    if let edited = message.editedAt { LabeledContent("Edited", value: YapMeshWords.time(edited)) }
                    if let state = message.state {
                        Label(YapMeshWords.detail(state, name: name), systemImage: YapMeshWords.state(state).symbol)
                            .accessibilityIdentifier("chat_info_state")
                    }
                    if case .media(let media) = message.body {
                        Text(YapMeshWords.strip(media.attachment, isMine: message.isMine, name: name)).foregroundStyle(.secondary)
                    }
                }
            }
            .yapSettingsPage()
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
