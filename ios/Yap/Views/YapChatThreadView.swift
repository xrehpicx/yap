import PhotosUI
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import Vision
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

    fileprivate enum Asking: Identifiable {
        case delete(YapMeshMessage), takeBack(YapMeshMessage)
        var message: YapMeshMessage {
            switch self { case .delete(let message), .takeBack(let message): return message }
        }
        var id: Data { message.id }
    }

    @State private var isOnScreen = false
    @State private var isAtEnd = true
    /// The page goes along with what Makima writes, until somebody moves it. A long piece at once takes the end out of
    /// sight, which is not somebody reading further up.
    @State private var isFollowing = false
    /// Before iOS 18 nothing says that a finger moves the page. There the end going out of sight has to stand for it, or
    /// nobody could read further up while she writes.
    private static var tellsWhoMoves: Bool { if #available(iOS 18.0, *) { true } else { false } }
    /// Before the keyboard came up.
    @State private var wasAtEnd = false
    @State private var footHeight: CGFloat = 0
    @State private var hasLanded = false
    @State private var cameMeanwhile = 0
    @State private var showJumpButton = false
    @State private var distanceFromBottom: CGFloat = 0
    @State private var jumpToken = 0
    @State private var jumpTask: Task<Void, Never>?
    @State private var flashing: Data?
    @State private var asking: Asking?
    @State private var details: YapMeshMessage?
    @State private var viewing: YapMeshMessage?
    /// The photo picker, the files, Yap's camera or a list to choose from, and what is being made of the choice.
    @State private var attaching = YapChatAttaching()
    @State private var isPickingMakimaPhoto = false
    @State private var makimaPhotoItem: PhotosPickerItem?
    @State private var isReadingMakimaPhoto = false
    @State private var isClearing = false
    @AppStorage("yap.chats.unverified.small") private var isNoteSmall = false

    fileprivate static let end = "end"
    private var id: String { thread.address.key }
    private var group: YapMeshGroup? { thread.group }
    private var contact: YapperContact? { group == nil ? chats.contact(id) : nil }
    private var name: String { group?.name ?? contact?.name ?? thread.contact.name }
    /// Whoever wrote it, as the contacts know them.
    private func author(_ message: YapMeshMessage) -> String { group == nil ? name : chats.contact(message.author)?.name ?? message.authorName }
    /// Something to attach is being chosen or made ready.
    private var isAttaching: Bool { attaching.isUp }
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
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .toolbar { if !isLocked { bar } }
            .onAppear { isOnScreen = true }
            .onDisappear {
                jumpTask?.cancel()
                jumpTask = nil
                isOnScreen = false
                chats.leave(id)
            }
            .onChange(of: isOnScreen && isTabShown && !isCovered && scenePhase == .active, initial: true) { _, isSeen in thread.setSeen(isSeen) }
            .onChange(of: isLocked) { _, isLocked in
                guard isLocked else { return }
                (asking, details, viewing, isClearing, flashing) = (nil, nil, nil, false, nil)
                isPickingMakimaPhoto = false
                makimaPhotoItem = nil
                isReadingMakimaPhoto = false
                // The picker, the list and the camera's turn go, and nobody waits for what was being made.
                attaching = YapChatAttaching()
            }
            .photosPicker(isPresented: $isPickingMakimaPhoto, selection: $makimaPhotoItem, matching: .images)
            .onChange(of: makimaPhotoItem) { _, item in
                guard let item else { return }
                makimaPhotoItem = nil
                searchMakimaWithPhoto(item)
            }
    }

    /// What the lines are drawn from. A key in the field, a toast and a tick of what plays change nothing of it.
    private func seen(_ page: CGSize) -> YapChatSeen {
        let live = (group == nil ? chats.status.live[id] : nil) ?? (thread.makima.map { $0.isAnswering && $0.partial == nil } == true ? .typing : nil)
        return YapChatSeen(
            rows: thread.rowsRevision, width: page.width, isLarge: typeSize.isAccessibilitySize, flashing: flashing, typing: live, name: name,
            names: group?.members.map { chats.name($0) } ?? [], near: group == nil ? [] : chats.status.linked, hasMore: thread.hasMore,
            isReady: thread.hasLoaded, showsWaitingNote: thread.showsWaitingNote, isProtected: !thread.allowsScreenshots,
            isRecording: thread.recorder.isRecording, isNear: chats.status.linked.contains(id))
    }

    private func does(_ scroller: ScrollViewProxy) -> YapChatMessageList.Does {
        .init(
            open: { viewing = $0 }, quote: { show($0, scroller) }, info: { details = $0 }, delete: { asking = .delete($0) },
            takeBack: { asking = .takeBack($0) }, atEnd: { $0 ? arrivedAtEnd() : leftEnd() })
    }

    private func leftEnd() {
        if !Self.tellsWhoMoves { isFollowing = false }
        if !isFollowing { isAtEnd = false }
    }

    private func updateScrollDistance(_ distance: CGFloat) {
        distanceFromBottom = distance
        let atBottom = distance <= 36
        if atBottom {
            if !isAtEnd { arrivedAtEnd() }
            if showJumpButton { showJumpButton = false }
        } else {
            if !isFollowing && distance > 64 && isAtEnd { isAtEnd = false }
            let shouldShow = distance > 120
            if showJumpButton != shouldShow { showJumpButton = shouldShow }
        }
    }

    private var showsScrollToBottom: Bool {
        guard thread.hasLoaded, !thread.recorder.isRecording else { return false }
        if #available(iOS 18.0, *) {
            return showJumpButton
        } else {
            return !isAtEnd && thread.messages.count > 6
        }
    }

    private var page: some View {
        GeometryReader { place in
            ScrollViewReader { scroller in
                ScrollView {
                    YapChatMessageList(seen: seen(place.size), thread: thread, chats: chats, player: player, does: does(scroller)).equatable()
                }
                .scrollDismissesKeyboard(.interactively)
                .modifier(YapChatSoftScrollEdges())
                .modifier(YapChatHeldAtEnd(
                    isAtEnd: isAtEnd,
                    jumpToken: jumpToken,
                    reduceMotion: reduceMotion,
                    moved: {
                        jumpTask?.cancel()
                        jumpTask = nil
                        isFollowing = false
                    },
                    distanceChanged: { updateScrollDistance($0) }
                ))
                .onChange(of: thread.rowsRevision) { _, _ in
                    guard isFollowing else { return }
                    // Once it has been laid out.
                    DispatchQueue.main.async { if isFollowing { scroller.scrollTo(Self.end, anchor: .bottom) } }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsScrollToBottom {
                        Button { jumpToEnd(scroller) } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 15, weight: .semibold))
                                    .accessibilityHidden(true)
                                if cameMeanwhile > 0 {
                                    Text("\(cameMeanwhile)")
                                        .font(YapChatType.figures(13, .semibold, relativeTo: .footnote, limit: 1.2))
                                }
                            }
                            .padding(.horizontal, cameMeanwhile > 0 ? 12 : 0)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Capsule())
                            .yapChatGlass(in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isButton)
                        .contentShape(Capsule())
                        .padding(.trailing, YapChatMetrics.margin)
                        .padding(.bottom, 10)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                        .accessibilityLabel(cameMeanwhile > 0 ? "\(cameMeanwhile) new messages" : "To the latest message")
                        .accessibilityIdentifier("chat_scroll_to_bottom")
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: showsScrollToBottom)
                .safeAreaInset(edge: .top, spacing: 0) { head }
                .safeAreaInset(edge: .bottom, spacing: 0) { foot(scroller) }
                .onChange(of: thread.hasLoaded, initial: true) { _, hasLoaded in if hasLoaded { land(scroller) } }
                .onChange(of: thread.messages.last?.id) { old, _ in newest(after: old, scroller) }
                .onChange(of: thread.makima?.isAnswering) { was, _ in
                    guard was == true, hasLanded, let last = thread.makima?.messages.last, !last.isMine else { return }
                    AccessibilityNotification.Announcement(YapMeshWords.spoken(last, name: name)).post()
                }
                // What is under it grew, and the last message is not to be behind it.
                .onChange(of: footHeight) { old, new in if new > old, isAtEnd || wasAtEnd { toEnd(scroller) } }
                // The keyboard takes its room: the end stays in sight as it comes, and not a moment after it.
                .onChange(of: place.size.height) { old, new in if new < old, isAtEnd || wasAtEnd { scroller.scrollTo(Self.end, anchor: .bottom) } }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { coming in
                    wasAtEnd = isAtEnd
                    guard isAtEnd else { return }
                    // In the keyboard's own time.
                    let seconds = coming.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
                    withAnimation(reduceMotion ? nil : .easeOut(duration: seconds)) { scroller.scrollTo(Self.end, anchor: .bottom) }
                }
            }
        }
        .yapEditorialCanvas()
        .modifier(YapChatAttachFlow(
            attaching: $attaching, chats: chats, isLocked: { isLocked || thread.isLockedNow }, failed: { thread.show($0) }, chosen: { draft in
                // Closed, or locked, while it was being made.
                guard isAttaching, !isLocked else { return draft.discard() }
                thread.sending = draft
            }))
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
        .alert("Clear Makima Chat History?", isPresented: $isClearing) {
            Button("Clear Chat", role: .destructive) { thread.makima?.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What you asked and what Makima replied will be deleted. Your recordings, notes, and photos stay where they are.")
        }
    }

    private func protected<Sheet: View>(@ViewBuilder _ sheet: @escaping () -> Sheet) -> some View {
        YapChatShield(isOn: !thread.allowsScreenshots, onScreenshot: thread.screenshotTaken, content: sheet).ignoresSafeArea(.container)
            .background { YapEditorialPalette.canvas.ignoresSafeArea() }
    }

    /// Chosen on the `+`. Privacy Lock is asked as it is saved now, and not as this page was last told.
    private func attach(_ source: YapChatAttachSource) {
        guard !thread.isLockedNow, !isLocked, thread.sending == nil else { return }
        attaching.begin(source)
    }

    /// Reads text and visual concepts from a chosen photo strictly on-device via Vision, then asks Makima.
    private func searchMakimaWithPhoto(_ item: PhotosPickerItem) {
        guard let makima = thread.makima, !thread.isLockedNow, !isLocked else { return }
        let userNote = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        isReadingMakimaPhoto = true
        Task {
            defer { Task { @MainActor in isReadingMakimaPhoto = false } }
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let uiImage = UIImage(data: data),
                  let cgImage = uiImage.cgImage
            else {
                await MainActor.run { thread.show("Couldn’t read that photo.") }
                return
            }
            let summary: String = await Task.detached(priority: .userInitiated) {
                let textReq = VNRecognizeTextRequest()
                textReq.recognitionLevel = .accurate
                textReq.usesLanguageCorrection = true
                let classReq = VNClassifyImageRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
                try? handler.perform([textReq])
                try? handler.perform([classReq])
                let lines = (textReq.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let ocr = String(lines.joined(separator: " ").prefix(260))
                let labels = (classReq.results ?? [])
                    .filter { $0.confidence >= 0.45 }
                    .prefix(5)
                    .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
                var parts: [String] = []
                if !ocr.isEmpty { parts.append("text \"\(ocr)\"") }
                if !labels.isEmpty { parts.append("visual elements: \(labels.joined(separator: ", "))") }
                return parts.joined(separator: "; ")
            }.value
            await MainActor.run {
                guard !thread.isLockedNow, !isLocked else { return }
                guard !summary.isEmpty else {
                    thread.show("Couldn’t read text or objects in that image.")
                    return
                }
                if !userNote.isEmpty {
                    thread.draft = ""
                    thread.keepDraftNow()
                    makima.ask("\(userNote) (from photo: \(summary))")
                } else {
                    makima.ask("Search my Yap for anything matching this photo (\(summary))")
                }
            }
        }
    }

    // MARK: What can be done

    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }

    private func question(_ asked: Asking) -> String {
        guard case .takeBack(let message) = asked, case .media(let media) = message.body else { return "Delete this message?" }
        return "Take back this \(YapMeshWords.name(media.attachment.kind))?"
    }

    @ViewBuilder private func answers(_ asked: Asking) -> some View {
        let id = asked.message.id
        if let makima = thread.makima {
            Button("Delete", role: .destructive) { makima.delete(id) }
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

    /// As in Messages: who it is in the middle of the bar, and the chat's own page beside it. Their name is on glass
    /// right under it (`title`), over what was said.
    @ToolbarContentBuilder private var bar: some ToolbarContent {
        if let makima = thread.makima {
            ToolbarItem(placement: .principal) { YapChatAvatar(card: YapMakima.card, size: YapChatTitle<EmptyView>.face) }
            ToolbarItem(placement: .topBarTrailing) {
                YapChatMakimaMenu(makima: makima, isClearing: $isClearing)
            }
        } else {
            ToolbarItem(placement: .principal) {
                Button { model.chatsNavigation.path.append(.info(id)) } label: {
                    if let group { YapChatGroupAvatar(group: group, chats: chats, size: YapChatTitle<EmptyView>.face) } else {
                        YapChatAvatar(card: contact?.card ?? thread.contact, size: YapChatTitle<EmptyView>.face, isNearby: standing.isNear)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name), \(standing.text)")
                .accessibilityHint("Shows Chat Info")
                .accessibilityIdentifier("chat_face")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { model.chatsNavigation.path.append(.info(id)) } label: { Image(systemName: "info.circle") }
                    .accessibilityLabel("Chat Info")
                    .accessibilityIdentifier("chat_info")
            }
        }
    }

    /// The name under the picture, and under that what the chat has to say before anything else.
    private var head: some View {
        VStack(spacing: 0) {
            if let makima = thread.makima { YapChatMakimaTitle(makima: makima, name: name, service: chats.makima, isClearing: $isClearing) } else {
                Button { model.chatsNavigation.path.append(.info(id)) } label: {
                    YapChatTitle(name: name, line: standing.text, sign: "chevron.right") {
                        if contact?.trust == .verifiedInPerson {
                            Image(systemName: "checkmark.seal").font(.system(size: 11)).foregroundStyle(.secondary)
                        } else if contact?.trust == .addedViaLink, isNoteSmall {
                            Image(systemName: "seal").font(.system(size: 11)).foregroundStyle(YapEditorialPalette.ochre)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name), \(standing.text)")
                .accessibilityHint("Shows Chat Info")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("chat_title")
            }
            note
        }
        .frame(maxWidth: .infinity)
        // On iOS 26, `.scrollEdgeEffectStyle(.soft, for: .all)` provides the native progressive blur
        // without an opaque veil. Earlier iOS versions fall back to a light masked material blur.
        .modifier(YapChatEdgeBackdrop(edge: .top))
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
        if thread.makima != nil { EmptyView() } else if let group { YapChatJoinBar(group: group, chats: chats) } else if chats.status.wrongIdentity.contains(id) {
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

    private func foot(_ scroller: ScrollViewProxy) -> some View {
        VStack(spacing: 8) {
            if let toast = thread.toast {
                Text(toast).font(.yap(13, .medium, relativeTo: .footnote, limit: 2.2)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8).yapChatGlass(in: Capsule(), isInteractive: false)
                    .transition(.opacity)
            }
            if let part = chats.preparing {
                HStack(spacing: 10) {
                    ProgressView(value: part).progressViewStyle(.circular)
                    Text("Getting it ready · \(YapMeshWords.percent(part))").font(YapChatType.figures(13, .medium, relativeTo: .footnote, limit: 2.2))
                }
                .padding(.horizontal, 14).padding(.vertical, 8).yapChatGlass(in: Capsule(), isInteractive: false).accessibilityIdentifier("chat_preparing")
            }
            if let problem = thread.problem { YapPeopleProblem(text: problem).padding(.horizontal, 16) }
            if thread.makima == nil, let questionID = thread.inlineMakimaQuestionID {
                YapInlineMakimaCard(
                    makima: chats.makima.chat,
                    questionID: questionID,
                    questionText: thread.inlineMakimaQuestionText ?? "",
                    onSend: { thread.shareInlineMakimaToChat($0) },
                    onInsert: { thread.insertInlineMakimaIntoDraft($0) },
                    onOpenMakima: {
                        thread.dismissInlineMakima()
                        model.chatsNavigation.path = [.thread(YapMakima.id)]
                    },
                    onDismiss: { thread.dismissInlineMakima() }
                )
                .padding(.horizontal, 16)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if let group, group.isOver {
                Text("You’re not in this group any more.").font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52).background(YapEditorialPalette.canvas)
            } else if contact == nil, group == nil, thread.makima == nil {
                Text("\(name) isn’t in your contacts any more.").font(.yap(14, relativeTo: .subheadline, limit: 2.4)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52).background(YapEditorialPalette.canvas)
            } else {
                YapChatComposerView(
                    thread: thread, recorder: thread.recorder, voice: chats.voice, player: player, name: name,
                    attach: thread.makima == nil ? { attach($0) } : nil,
                    attachImageForMakima: thread.makima != nil ? {
                        guard !thread.isLockedNow, !isLocked, !isReadingMakimaPhoto else { return }
                        isPickingMakimaPhoto = true
                    } : nil,
                    isAttaching: attaching.isWorking || isReadingMakimaPhoto)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: thread.toast)
        .modifier(YapChatEdgeBackdrop(edge: .bottom))
        .background { GeometryReader { place in Color.clear.onChange(of: place.size.height, initial: true) { _, height in footHeight = height } } }
    }

    // MARK: Moving

    /// On the line where the new ones begin, and not at the end.
    private func land(_ scroller: ScrollViewProxy) {
        guard !hasLanded else { return }
        hasLanded = true
        if thread.firstNew != nil { DispatchQueue.main.async { scroller.scrollTo("new", anchor: .top) } } else if thread.makima != nil {
            // Her cards are only as high as they are once they are drawn, and the end is further down each time.
            Task {
                for pause in [0, 60, 160] {
                    try? await Task.sleep(for: .milliseconds(pause))
                    scroller.scrollTo(Self.end, anchor: .bottom)
                }
            }
        }
    }

    private func arrivedAtEnd() {
        isAtEnd = true
        cameMeanwhile = 0
        if thread.makima != nil { isFollowing = true }
    }

    private func newest(after old: Data?, _ scroller: ScrollViewProxy) {
        guard hasLanded, let last = thread.messages.last, let old, let place = thread.messages.lastIndex(where: { $0.id == old }) else { return }
        if last.isMine || isAtEnd {
            if thread.makima != nil { (isFollowing, isAtEnd) = (true, true) }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { scroller.scrollTo(Self.end, anchor: .bottom) }
        } else { cameMeanwhile += thread.messages[(place + 1)...].filter { !$0.isMine }.count }
        // One that is still being written is read out when it is done.
        if !last.isMine, thread.makima == nil { AccessibilityNotification.Announcement(YapMeshWords.spoken(last, name: author(last))).post() }
    }

    private func toEnd(_ scroller: ScrollViewProxy) {
        jumpToken &+= 1
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { scroller.scrollTo(Self.end, anchor: .bottom) }
    }

    /// Reliably jumps all the way to the bottom even when scrolled far up in a long LazyVStack
    /// with unmeasured rows or dynamic-height Makima cards.
    private func jumpToEnd(_ scroller: ScrollViewProxy) {
        jumpTask?.cancel()
        cameMeanwhile = 0
        if thread.makima != nil { isFollowing = true }
        let lastRowID = thread.rows.last?.id
        jumpToken &+= 1
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.32)) {
            if let lastRowID { scroller.scrollTo(lastRowID, anchor: .bottom) }
            scroller.scrollTo(Self.end, anchor: .bottom)
        }
        jumpTask = Task { @MainActor in
            for delay in [120, 280] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                if distanceFromBottom > 12 || !isAtEnd {
                    jumpToken &+= 1
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scroller.scrollTo(Self.end, anchor: .bottom)
                    }
                } else {
                    break
                }
            }
        }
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

/// The name of who a chat is with, on glass right under their picture in the bar, as in Messages. With it a line
/// about how things stand.
struct YapChatTitle<Mark: View>: View {
    let name: String
    let line: String
    /// What a press does: to the page about the chat, or a menu under it.
    let sign: String
    @ViewBuilder let mark: Mark

    /// The picture in the bar over it.
    static var face: CGFloat { 44 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(name).font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.3)).foregroundStyle(YapEditorialPalette.ink)
                mark
                Image(systemName: sign).font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
            }
            Text(line).font(.yap(11, relativeTo: .caption2, limit: 1.3)).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .padding(.horizontal, 14).padding(.vertical, 5)
        .yapChatGlass(in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .padding(.top, 2).padding(.bottom, 6)
    }
}

/// Soft progressive scroll edge transitions on iOS 26 so messages glide smoothly behind header and composer glass.
private struct YapChatSoftScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .all)
        } else { content }
        #else
        content
        #endif
    }
}

/// Progressive edge backdrop behind the floating header/composer.
/// On iOS 26, `.scrollEdgeEffectStyle(.soft, for: .all)` handles the progressive Gaussian blur cleanly
/// without painting an opaque veil over messages. On iOS 17–25, a soft masked material provides the blur.
private struct YapChatEdgeBackdrop: ViewModifier {
    let edge: VerticalEdge

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
        } else {
            legacyBlur(content)
        }
        #else
        legacyBlur(content)
        #endif
    }

    @ViewBuilder private func legacyBlur(_ content: Content) -> some View {
        let isTop = edge == .top
        content.background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask {
                    LinearGradient(
                        stops: isTop
                            ? [.init(color: .black, location: 0), .init(color: .black, location: 0.55), .init(color: .clear, location: 1)]
                            : [.init(color: .clear, location: 0), .init(color: .black, location: 0.45), .init(color: .black, location: 1)],
                        startPoint: .top, endPoint: .bottom)
                }
                .padding(isTop ? .bottom : .top, -24)
                .ignoresSafeArea(edges: isTop ? .top : .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The end of what was said stays in sight when the page gets lower or what is on it grows: the keyboard, a field with
/// another line. Only for whoever is at the end: somebody who reads further up is left where they are.
/// On iOS 18+, also binds `ScrollPosition` and observes exact scroll geometry so the jump-to-bottom button
/// always reaches the true bottom even when `LazyVStack` has unmeasured rows far below.
private struct YapChatHeldAtEnd: ViewModifier {
    let isAtEnd: Bool
    let jumpToken: Int
    let reduceMotion: Bool
    /// A finger moves the page.
    let moved: () -> Void
    let distanceChanged: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(YapChatHeldAtEnd18(
                isAtEnd: isAtEnd,
                jumpToken: jumpToken,
                reduceMotion: reduceMotion,
                moved: moved,
                distanceChanged: distanceChanged
            ))
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

@available(iOS 18.0, *)
private struct YapChatHeldAtEnd18: ViewModifier {
    let isAtEnd: Bool
    let jumpToken: Int
    let reduceMotion: Bool
    let moved: () -> Void
    let distanceChanged: (CGFloat) -> Void

    @State private var scrollPosition = ScrollPosition(edge: .bottom)

    func body(content: Content) -> some View {
        content
            .scrollPosition($scrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(isAtEnd ? .bottom : nil, for: .sizeChanges)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { moved() }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                let remaining = geo.contentSize.height - geo.visibleRect.maxY
                return max(0, remaining)
            } action: { _, distance in
                distanceChanged(distance)
            }
            .onChange(of: jumpToken) { _, _ in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
    }
}

/// What the lines of a chat are drawn from. As long as it is the same, none of them is drawn again: not for a key in
/// the field, not for a toast, and not for the tenth of a second that a note has played on.
private struct YapChatSeen: Equatable {
    /// `YapMeshThread.rowsRevision`: the messages, where the new ones begin, the day, and for Makima her cards and how
    /// far she is.
    var rows: Int
    var width: CGFloat
    var isLarge: Bool
    /// A quote led to this one.
    var flashing: Data?
    /// Somebody types or records, or Makima answers.
    var typing: YapMeshLive?
    var name: String
    /// Of a group: its people, as the contacts call them.
    var names: [String]
    /// Of a group: who of them is in reach.
    var near: Set<String>
    var hasMore: Bool
    var isReady: Bool
    var showsWaitingNote: Bool
    var isProtected: Bool
    var isRecording: Bool
    /// Of a chat of two: the other one is in reach.
    var isNear: Bool
}

/// Everything that was said, line by line.
private struct YapChatMessageList: View, Equatable {
    /// What a line does to the page around it.
    struct Does {
        let open: (YapMeshMessage) -> Void
        let quote: (Data) -> Void
        let info: (YapMeshMessage) -> Void
        let delete: (YapMeshMessage) -> Void
        let takeBack: (YapMeshMessage) -> Void
        /// The end came into sight, or went out of it.
        let atEnd: (Bool) -> Void
    }

    let seen: YapChatSeen
    let thread: YapChatThreadModel
    let chats: YapChatsModel
    let player: YapChatPlayer
    let does: Does

    static func == (a: YapChatMessageList, b: YapChatMessageList) -> Bool { a.seen == b.seen }

    private var id: String { thread.address.key }
    private var group: YapMeshGroup? { thread.group }
    private var contact: YapperContact? { group == nil ? chats.contact(id) : nil }
    /// Whoever wrote it, as the contacts know them.
    private func author(_ message: YapMeshMessage) -> String { group == nil ? seen.name : chats.contact(message.author)?.name ?? message.authorName }
    private var maxWidth: CGFloat { seen.isLarge ? seen.width - 40 : YapChatMetrics.bubble(CGSize(width: seen.width, height: 0)) }

    var body: some View {
        LazyVStack(spacing: 0) {
            if seen.hasMore {
                Button("Earlier Messages") { thread.loadOlder() }.buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
            }
            if seen.isReady, thread.messages.isEmpty {
                if let makima = thread.makima { YapChatMakimaStart(makima: makima, service: chats.makima) } else { empty }
            }
            ForEach(thread.rows) { row($0) }
            if let live = seen.typing { typing(live) }
            // The end is the room under the last message as well: going to it leaves that room over the field.
            Color.clear.frame(height: YapChatMetrics.foot).id(YapChatThreadView.end).onAppear { does.atEnd(true) }.onDisappear { does.atEnd(false) }
        }
        .padding(.horizontal, YapChatMetrics.margin)
        .padding(.top, 6)
    }

    // MARK: Rows

    @ViewBuilder private func row(_ row: YapMeshRow) -> some View {
        switch row.content {
        case .day(let day):
            // As in Messages: a quiet line in the middle, and nothing around it.
            Text(day).font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.8)).foregroundStyle(.secondary)
                .padding(.top, 16).padding(.bottom, 6)
                .frame(maxWidth: .infinity)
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
            bubble(message, isFirst, isLast).padding(.top, isFirst ? YapChatMetrics.apart : YapChatMetrics.together)
            if let makima = thread.makima, !message.isMine, let turn = makima.turn(message.id) {
                YapChatMakimaSources(turn: turn, makima: makima, maxWidth: maxWidth, onGone: { gone in
                    thread.show(gone.mac.map { "That one is on \($0)." } ?? "That isn’t there any more.")
                })
                    .equatable()
            }
            if message.id == thread.messages.last?.id, seen.showsWaitingNote {
                Text("Yap has no server. Messages travel when your devices are near each other, or by way of your Mac.")
                    .font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.vertical, 6)
            }
        }
    }

    private func bubble(_ sent: YapMeshMessage, _ isFirst: Bool, _ isLast: Bool) -> some View {
        let message = shown(sent), isGone = isRemoved(message), isMakima = thread.makima != nil
        let doing = YapChatBubbleDoing(thread: thread, chats: chats, player: player, open: does.open, quote: does.quote, menu: { AnyView(menu($0)) })
        return YapChatSwipeToReply(isOn: !isGone, answer: { thread.answering = message }) {
            YapChatBubble(
                message: message, name: author(message), isFirst: isFirst, isLast: isLast, maxWidth: maxWidth, isFlashing: seen.flashing == message.id,
                tint: thread.contact.tint, isNear: group == nil ? seen.isNear : seen.near.contains(message.author), isProtected: seen.isProtected,
                takesHeart: !isGone && !isMakima, isRecording: seen.isRecording, doing: doing)
                .equatable()
        }
        .modifier(YapChatArrival(since: thread.arrived.flatMap { $0.id == message.id ? $0.at : nil }, isMine: message.isMine))
        .modifier(YapChatSpoken(message: message, name: author(message), thread: thread, player: player, onOpen: does.open))
        .accessibilityActions { spokenActions(message) }
        .accessibilityIdentifier(message.isMine ? "chat_message_mine" : "chat_message_theirs")
    }

    private func isRemoved(_ message: YapMeshMessage) -> Bool { if case .removed = message.body { return true } else { return false } }
    private func isText(_ message: YapMeshMessage) -> Bool { if case .text = message.body { return true } else { return false } }

    /// As it is, but for what the Simulator dresses up to be looked at.
    private func shown(_ message: YapMeshMessage) -> YapMeshMessage {
        #if DEBUG && targetEnvironment(simulator)
        return YapChatSamples.shown(message)
        #else
        return message
        #endif
    }

    // MARK: What can be done

    @ViewBuilder private func menu(_ message: YapMeshMessage) -> some View {
        if thread.makima != nil {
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
            Button("Info", systemImage: "info.circle") { does.info(message) }
            if message.isMine, isText(message) { Button("Edit", systemImage: "pencil") { thread.edit(message) } }
        }
        removal(message)
    }

    @ViewBuilder private func removal(_ message: YapMeshMessage) -> some View {
        if thread.makima == nil, message.isMine, case .media = message.body {
            Button("Take Back…", systemImage: "arrow.uturn.backward", role: .destructive) { does.takeBack(message) }
        }
        Button("Delete…", systemImage: "trash", role: .destructive) { does.delete(message) }
    }

    /// All of it without a swipe, a double tap or a hold.
    @ViewBuilder private func spokenActions(_ message: YapMeshMessage) -> some View {
        if thread.makima != nil {
            Button("Reply") { thread.answering = message }
            if isText(message) { Button("Copy") { thread.copy(message) } }
        } else if !isRemoved(message) {
            Button("Reply") { thread.answering = message }
            ForEach(YapChatEmoji.all, id: \.emoji) { one in Button("React with \(one.name)") { thread.react(message, one.emoji) } }
            if isText(message) { Button("Copy") { thread.copy(message) } }
            Button("Info") { does.info(message) }
            if message.isMine, isText(message) { Button("Edit") { thread.edit(message) } }
        }
        removal(message)
    }

    // MARK: Around them

    private var empty: some View {
        VStack(spacing: 10) {
            if let group { YapChatGroupAvatar(group: group, chats: chats, size: 72) } else { YapChatAvatar(card: thread.contact, size: 72) }
            Text(seen.name).font(.yap(20, .bold, relativeTo: .title3, limit: 2.4))
            if let contact { Text(contact.trust.label).font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary) }
            Text("Say something. It goes when you’re near each other.").font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    /// A bubble of theirs with three dots in it, which swell one after the other.
    private func typing(_ live: YapMeshLive) -> some View {
        let shape = YapChatBubbleShape(isMine: false, isFirst: true, isLast: true)
        return HStack(spacing: 5) {
            if live == .recording { Image(systemName: "mic.fill").imageScale(.small) }
            YapChatTypingDots()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).frame(height: 38)
        .background(YapEditorialPalette.card, in: shape)
        .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, YapChatMetrics.apart)
        .transition(.opacity)
        .accessibilityElement()
        .accessibilityLabel(live == .recording ? "\(seen.name) is recording" : "\(seen.name) is typing")
        .accessibilityIdentifier("chat_typing")
    }
}

/// Three dots, each darker for a moment after the one before it. They stand still when things are not to move.
private struct YapChatTypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle().frame(width: 7, height: 7)
                    .phaseAnimator(reduceMotion ? [0] : [0, 1, 2, 3]) { dot, phase in
                        dot.opacity(phase == index + 1 ? 1 : 0.4).scaleEffect(phase == index + 1 ? 1.15 : 1)
                    } animation: { _ in .easeInOut(duration: 0.32) }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The newest message comes in from its own corner, and fades in. Without motion it fades alone. One that is only
/// scrolled to, or that was there when the chat was opened, stands as it is.
private struct YapChatArrival: ViewModifier {
    /// When it came, if it came while the chat was open.
    let since: Date?
    let isMine: Bool
    @State private var isIn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    init(since: Date?, isMine: Bool) {
        (self.since, self.isMine) = (since, isMine)
        _isIn = State(initialValue: since.map { Date().timeIntervalSince($0) > 1 } ?? true)
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(isIn || reduceMotion ? 1 : 0.96, anchor: UnitPoint(x: isMine == (direction == .leftToRight) ? 1 : 0, y: 1))
            .opacity(isIn ? 1 : 0)
            .onAppear {
                guard !isIn else { return }
                // Scrolled back to, long after it came.
                guard let since, Date().timeIntervalSince(since) < 2 else { return isIn = true }
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.28, bounce: 0.15)) { isIn = true }
            }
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
    /// The one tap of this pull was given.
    @State private var isPast = false
    private static var needed: CGFloat { 56 }

    var body: some View {
        let row = content
            .offset(x: direction == .leftToRight ? -pull : pull)
            .overlay(alignment: .trailing) {
                Image(systemName: "arrowshape.turn.up.left.fill").foregroundStyle(.secondary)
                    .opacity(min(1, pull / Self.needed)).scaleEffect(pull >= Self.needed ? 1 : 0.7).padding(.trailing, 8).accessibilityHidden(true)
            }
        if #available(iOS 18.0, *) {
            row.gesture(YapChatReplyPan(isOn: isOn, isLeftToRight: direction == .leftToRight, moved: moved, ended: ended))
        } else {
            row.simultaneousGesture(DragGesture(minimumDistance: 24).onChanged { drag in
                let across = direction == .leftToRight ? -drag.translation.width : drag.translation.width
                guard isOn, across > abs(drag.translation.height) * 1.5 || pull > 0 else { return }
                moved(across - 24)
            }.onEnded { _ in ended(true) })
        }
    }

    /// It follows the finger as far as it has to go, and gives only a little after that.
    private func moved(_ across: CGFloat) {
        let travel = max(0, across), over = max(0, travel - Self.needed)
        if travel >= Self.needed, !isPast { YapHaptics.light() }
        isPast = travel >= Self.needed
        pull = min(travel, Self.needed) + (reduceMotion ? 0 : 14 * (1 - 1 / (over / 36 + 1)))
    }

    private func ended(_ isLetGo: Bool) {
        if isLetGo, isPast { answer() }
        isPast = false
        withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.25)) { pull = 0 }
    }
}

/// A pan of UIKit's that gives up before it begins unless the finger goes across, toward the leading edge: up and
/// down is the page's, which then scrolls as if this were not here, and the very edge is for going back. Whether
/// it is across is told from its first few points, at least one and a half times as far that way as up or down.
final class YapChatReplyRecognizer: UIPanGestureRecognizer {
    var isOn = true
    var isLeftToRight = true
    private var start: CGPoint?

    /// How far the finger goes before it is known which way: less than UIKit takes to call it a pan.
    private static let look: CGFloat = 6
    private static let edge: CGFloat = 24

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard isOn, let place = touches.first?.location(in: nil), let width = view?.window?.bounds.width,
              (isLeftToRight ? place.x : width - place.x) > Self.edge else { return state = .failed }
        start = place
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, let start, let place = touches.first?.location(in: nil) {
            let x = place.x - start.x, y = place.y - start.y, across = isLeftToRight ? -x : x
            if hypot(x, y) >= Self.look, across <= 0 || abs(x) < abs(y) * 1.5 { return state = .failed }
        }
        super.touchesMoved(touches, with: event)
    }

    override func reset() {
        super.reset()
        start = nil
    }
}

@available(iOS 18.0, *)
private struct YapChatReplyPan: UIGestureRecognizerRepresentable {
    let isOn: Bool
    let isLeftToRight: Bool
    /// How far toward the leading edge.
    let moved: (CGFloat) -> Void
    /// Whether the finger was lifted, and the pull not taken away.
    let ended: (Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> YapChatReplyRecognizer {
        let pan = YapChatReplyRecognizer()
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: YapChatReplyRecognizer, context: Context) {
        (recognizer.isOn, recognizer.isLeftToRight) = (isOn, isLeftToRight)
    }

    func handleUIGestureRecognizerAction(_ recognizer: YapChatReplyRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            let across = recognizer.translation(in: nil).x
            moved(isLeftToRight ? -across : across)
        case .ended: ended(true)
        case .cancelled, .failed: ended(false)
        default: break
        }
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

/// Private inline Makima card shown inside a peer or group chat when the user triggers `@makima ...`.
private struct YapInlineMakimaCard: View {
    @ObservedObject var makima: YapMakimaChat
    let questionID: Data
    let questionText: String
    let onSend: (String) -> Void
    let onInsert: (String) -> Void
    let onOpenMakima: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let state = makima.replyTurn(for: questionID)
        let answerText = state.turn?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourceCount = state.turn?.sources.count ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                YapChatAvatar(card: YapMakima.card, size: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Makima").font(.yap(13, .semibold, relativeTo: .footnote))
                    Text("Only you can see this").font(.yap(11, relativeTo: .caption2)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if state.isStreaming {
                    Button { makima.stop() } label: {
                        Text("Stop").font(.yap(12, .semibold, relativeTo: .caption1))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(YapEditorialPalette.ink.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Makima")
            }
            if !questionText.isEmpty {
                Text(questionText)
                    .font(.yap(12, .medium, relativeTo: .caption1))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !answerText.isEmpty {
                ScrollView {
                    Text(answerText)
                        .font(.yap(14, relativeTo: .subheadline))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 140)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(makima.stage?.words ?? "Looking through your Yap…")
                        .font(.yap(13, relativeTo: .footnote))
                        .foregroundStyle(.secondary)
                }
            }
            if !state.isStreaming, !answerText.isEmpty {
                HStack(spacing: 8) {
                    Button { onSend(answerText) } label: {
                        Label("Send to Chat", systemImage: "arrow.up.circle.fill")
                            .font(.yap(12, .semibold, relativeTo: .caption1))
                            .foregroundStyle(YapEditorialPalette.canvas)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(YapEditorialPalette.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button("Edit") { onInsert(answerText) }
                        .font(.yap(12, .medium, relativeTo: .caption1))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(YapEditorialPalette.ink.opacity(0.08), in: Capsule())
                        .buttonStyle(.plain)
                    Spacer(minLength: 0)
                    Button(action: onOpenMakima) {
                        Text(sourceCount > 0 ? "\(sourceCount) source\(sourceCount == 1 ? "" : "s") ›" : "Open Makima ›")
                            .font(.yap(12, .medium, relativeTo: .caption1))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.6)
        }
        .accessibilityIdentifier("chat_inline_makima")
    }
}
