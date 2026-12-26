import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import UserNotifications

/// What the Chats tab of this Mac's window has open. Main thread, and emptied by whatever shuts `MeshDesk`.
final class ChatsModel: ObservableObject {
    let desk: MeshDesk
    let voice = ChatVoice()
    let player: ChatPlayer
    /// The Yapper ID of whoever's chat is open.
    @Published private(set) var selected: String?
    @Published private(set) var thread: ChatThreadModel?
    @Published var showsInfo = false
    @Published var search = ""
    @Published var isStarting = false
    @Published var isMakingGroup = false
    /// Goes up when something of a chat was kept.
    @Published private(set) var keptRevision = 0
    /// Takes a photo into Ambient, and tells that there is another meeting. Set by the window.
    var takePhoto: ((Data) async -> Bool)?
    var meetingsChanged: () -> Void = {}
    /// Where a meeting that somebody sent is kept.
    var meetings: URL = MeetingStore.rootDirectory
    @MainActor var keeper: MeshKeeper { MeshKeeper(desk: desk, meetings: meetings, takePhoto: takePhoto) }
    /// Photos of chats, decoded.
    private let pictures = NSCache<NSData, NSImage>()
    private let notifier = ChatNotifier()
    private var observations: Set<AnyCancellable> = []
    private var turn = 0
    /// The tab is in front.
    private var isShown = false
    /// The page of a chat with nothing over it. With the tab in front, what comes into it is read.
    private var inFront: (page: UUID, chat: ObjectIdentifier)?

    init(desk: MeshDesk) {
        self.desk = desk
        player = ChatPlayer(isLocked: { [weak desk] in desk?.isLockedNow ?? true })
        pictures.totalCostLimit = 40 * 1_024 * 1_024
        notifier.isLocked = { [weak desk] in desk?.isLockedNow ?? true }
        desk.notices = YapMeshNotices(poster: notifier, isLocked: { [weak desk] in desk?.isLockedNow ?? true })
        // Told in the turn in which it goes on, after the chats have let go of theirs.
        desk.$isLocked.removeDuplicates().sink { [weak self] locked in if locked { self?.letGo() } }.store(in: &observations)
    }

    private func letGo() {
        turn += 1
        thread?.recorder.cancel()
        voice.cancel()
        player.stop()
        pictures.removeAllObjects()
        selected = nil
        thread = nil
        inFront = nil
        showsInfo = false
        search = ""
        isStarting = false
        isMakingGroup = false
        // What was opened to be looked at.
        MeshKeeper.removeAll()
        ChatMedia.removeWaiting()
    }

    // MARK: Chats

    var shown: [YapMeshConversation] {
        let words = search.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? desk.conversations : desk.conversations.filter { name($0.peer).localizedCaseInsensitiveContains(words) }
    }

    func name(_ id: String) -> String { id == YapMakima.id ? YapMakima.card.name : desk.contact(id)?.name ?? desk.conversation(id)?.title ?? "" }

    func showMakima() {
        desk.wake()
        desk.makima.open()
        open(YapMakima.id)
    }

    func open(_ id: String?) {
        guard id != selected, !desk.isLockedNow else { return }
        thread?.setSeen(false)
        thread?.recorder.cancel()
        thread?.stopChoosing()
        selected = id
        thread = id.flatMap { id in
            if let group = desk.group(id) {
                return group.member(group.admin).map { ChatThreadModel(contact: $0.card, group: group, chats: desk, voice: voice, player: player) }
            }
            return desk.card(id).map { ChatThreadModel(
                contact: $0, group: nil, chats: desk, voice: voice, player: player, makima: $0.yapperID == YapMakima.id ? desk.makima : nil) }
        }
        if id == YapMakima.id { showsInfo = false }
        inFront = nil
        thread?.reload()
    }

    /// One that was just made, as soon as it is in the list.
    func openWhenListed(_ id: String) {
        desk.reload()
        desk.$conversations.first { $0.contains { $0.peer == id } }.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.open(id) }
            .store(in: &observations)
    }

    // MARK: Keeping what somebody sent

    private func keep(_ body: @escaping @MainActor (MeshKeeper) async throws -> Void) {
        let turn = turn
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await body(self.keeper)
                self.keptRevision += 1
            } catch { if self.turn == turn, !self.desk.isLockedNow { self.thread?.show(YapMeshWords.problem(error)) } }
        }
    }

    func saveMeeting(_ message: YapMeshMessage, from name: String) {
        keep { [weak self] keeper in
            try await keeper.saveMeeting(message, from: name)
            self?.meetingsChanged()
            self?.thread?.show("Saved to Meetings")
        }
    }

    func addToAmbient(_ message: YapMeshMessage, from name: String) {
        keep { [weak self] keeper in
            try await keeper.addToAmbient(message, from: name)
            self?.thread?.show("Added to Ambient")
        }
    }

    func download(_ message: YapMeshMessage) { keep { try await $0.download(message, in: NSApp.keyWindow) } }

    /// Said by the page of a chat: whether it is there, and nothing hides it. A window that gets narrower draws the
    /// same chat on another page, and the one before may say that it is gone after the new one has come.
    func setInFront(_ thread: ChatThreadModel, page: UUID, _ isInFront: Bool) {
        if isInFront { inFront = (page, ObjectIdentifier(thread)) } else if inFront?.page == page { inFront = nil }
        thread === self.thread ? settleSeen() : thread.setSeen(false)
    }

    private func settleSeen() { if let thread { thread.setSeen(isShown && inFront?.chat == ObjectIdentifier(thread)) } }

    /// Somebody went to another tab. With the Ambient Vault on they are asked again when they come back.
    func left() { desk.gate.leave() }

    func setShown(_ shown: Bool) {
        isShown = shown
        if shown {
            desk.wake()
            desk.makima.open()
        } else {
            player.stop()
            thread?.recorder.cancel()
        }
        settleSeen()
    }

    /// Command-Down and Command-Up.
    func move(_ by: Int) {
        let ids = [YapMakima.id] + shown.map(\.peer)
        guard !ids.isEmpty else { return }
        let place = selected.flatMap { ids.firstIndex(of: $0) }.map { min(max($0 + by, 0), ids.count - 1) } ?? 0
        open(ids[place])
    }

    /// Those nearby first.
    var contacts: [YapperContact] {
        let all = desk.yapper.snapshot.book.sorted
        return all.filter { desk.status.linked.contains($0.id) } + all.filter { !desk.status.linked.contains($0.id) }
    }

    @MainActor
    func picture(_ message: YapMeshMessage) async -> NSImage? {
        let turn = turn, key = message.id as NSData
        if let ready = pictures.object(forKey: key) { return desk.isLockedNow ? nil : ready }
        guard let file = try? await desk.engine.file(of: message.id),
              let image = await Task.detached(priority: .userInitiated, operation: { ChatMedia.picture(file) }).value else { return nil }
        guard turn == self.turn, !desk.isLockedNow else { return nil }
        pictures.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height) * 4)
        return image
    }
}

/// One chat on the Mac: what `YapMeshThread` has of it, and what is about to go into it.
final class ChatThreadModel: YapMeshThread, @unchecked Sendable {
    /// When it does not go, whether by Cancel or by the lock, its file goes from the disk.
    @Published var sending: ChatDraft? {
        didSet { if let oldValue, oldValue.id != sending?.id, !isConfirming { oldValue.discard() } }
    }
    private var isConfirming = false
    @Published private(set) var toast: String?
    /// When the user triggers `@makima ...` inside a peer or group chat, tracks their own private Makima turn.
    @Published private(set) var inlineMakimaQuestionID: Data?
    @Published private(set) var inlineMakimaQuestionText: String?
    private(set) var recorder: YapMeshVoiceRecorder!
    private let voice: ChatVoice
    private let player: ChatPlayer
    private var toastEnd: DispatchWorkItem?
    private var observations: Set<AnyCancellable> = []
    private var lastVoice: Task<Data?, Never>?
    /// The same, to Makima.
    private var asked: Data?
    /// Open while a photo is being chosen.
    private var panel: NSOpenPanel?

    /// The lock as it is now, and not as it was last told.
    var isLockedNow: Bool { (chats as? MeshDesk)?.isLockedNow ?? true }

    init(contact: YapperCard, group: YapMeshGroup? = nil, chats: MeshDesk, voice: ChatVoice, player: ChatPlayer, makima: YapMakimaChat? = nil) {
        self.voice = voice
        self.player = player
        super.init(contact: contact, group: group, chats: chats, makima: makima)
        recorder = YapMeshVoiceRecorder(
            microphone: voice, isLocked: { [weak chats] in chats?.isLockedNow ?? true }, send: { [weak self] in self?.send(note: $0) },
            sendWords: { [weak self] in self?.send(words: $0) })
        recorder.$phase.removeDuplicates().sink { [weak self, weak player] phase in
            guard let self else { return }
            self.objectWillChange.send()
            let isRecording = phase == .held || phase == .locked
            self.tell(isRecording ? .recording : .nothing)
            if isRecording { player?.stop() }
        }.store(in: &observations)
        recorder.$hint.compactMap { $0 }.sink { [weak self] in self?.show($0) }.store(in: &observations)
    }

    override func letGo() {
        super.letGo()
        recorder?.cancel()
        stopChoosing()
        sending = nil
        toast = nil
        inlineMakimaQuestionID = nil
        inlineMakimaQuestionText = nil
        lastVoice = nil
        asked = nil
    }

    func show(_ words: String) {
        toast = words
        toastEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: end)
    }

    // MARK: A photo

    /// Nothing waits for the panel, so the lock can close it.
    @MainActor
    func choosePhoto() { choose([.image]) { ChatMedia.photo(at: $0) } }

    /// Any file, of any size.
    @MainActor
    func chooseFile() { choose([.item]) { ChatMedia.file(at: $0) } }

    @MainActor
    private func choose(_ types: [UTType], _ make: @escaping @Sendable (URL) -> ChatDraft?) {
        guard makima == nil, !isLockedNow, panel == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        self.panel = panel
        panel.begin { [weak self, weak panel] answer in
            guard let self, let panel, self.panel === panel else { return }
            self.panel = nil
            guard answer == .OK, let url = panel.url, !self.isLockedNow else { return }
            Task { @MainActor in
                let draft = await Task.detached(priority: .userInitiated) { make(url) }.value
                self.preview(draft)
            }
        }
    }

    func stopChoosing() {
        guard let open = panel else { return }
        panel = nil
        MainActor.assumeIsolated { open.cancel(nil) }
    }

    /// The one look at it before it goes. Nil when it was no picture.
    func preview(_ draft: ChatDraft?) {
        guard makima == nil, !isLockedNow, chats?.isLocked == false else {
            draft?.discard()
            return
        }
        if let draft { sending = draft } else { show("That can’t be read.") }
    }

    /// Nothing goes under the lock as it is now, whatever the chats were last told.
    func sendText() {
        guard !isLockedNow else { return }
        if makima == nil, editing == nil, let question = YapMakimaMention.question(in: draft), let desk = chats as? MeshDesk {
            // Trigger ONLY the sender's own private Makima — never send the prompt over the mesh.
            draft = ""
            keepDraftNow()
            tell(.nothing)
            // Pass the active chat thread's recent visible messages as inline context for Makima (never leaves the device).
            let chatTitle = group?.name ?? contact.name
            let chatIDHex = address.key
            let recentLines: [YapJournalChatMessage] = messages.suffix(12).compactMap { msg in
                guard case .text(let body) = msg.body else { return nil }
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let sender = msg.isMine ? "You" : (group?.member(msg.author)?.card.name ?? contact.name)
                return YapJournalChatMessage(
                    id: msg.id.base64EncodedString(), chatId: chatIDHex, chatTitle: chatTitle,
                    sender: sender, isMine: msg.isMine, text: trimmed,
                    at: YapMeshClock.date(msg.time))
            }
            let inlineCtx = YapAgentInlineContext(chatTitle: chatTitle, recentMessages: recentLines)
            if let qID = desk.makima.ask(question, inlineContext: inlineCtx) {
                inlineMakimaQuestionID = qID
                inlineMakimaQuestionText = question
            }
            return
        }
        send()
        if makima == nil { ChatNotifier.ask() }
    }

    func dismissInlineMakima() {
        inlineMakimaQuestionID = nil
        inlineMakimaQuestionText = nil
    }

    func insertInlineMakimaIntoDraft(_ answer: String) {
        guard !isLockedNow else { return }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draft = trimmed
        keepDraftNow()
        dismissInlineMakima()
    }

    func shareInlineMakimaToChat(_ answer: String) {
        guard !isLockedNow, makima == nil else { return }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dismissInlineMakima()
        draft = trimmed
        send()
        ChatNotifier.ask()
    }

    func confirm(_ outgoing: YapMeshOutgoing) {
        isConfirming = true
        sending = nil
        isConfirming = false
        guard !isLockedNow, chats?.isLocked == false else {
            if let url = outgoing.url { ChatMedia.discard(url) }
            return
        }
        let address = address, answered = answering
        answering = nil
        if outgoing.url != nil { show("Getting it ready…") }
        attempt {
            defer { if let url = outgoing.url { ChatMedia.discard(url) } }
            try await $0.send(outgoing, to: address, replyTo: answered?.id)
        }
        ChatNotifier.ask()
    }

    private func send(note: YapMeshVoiceRecorder.Note) {
        guard let chats, !chats.isLocked else { return }
        if let makima {
            let answered = answering
            answering = nil
            asked = makima.ask(note: note.audio, duration: note.duration, waveform: note.waveform, words: note.transcript?.text, answering: answered?.id)
            return
        }
        var outgoing = YapMeshOutgoing(
            kind: .voice, file: note.audio, mime: YapMeshVoiceCodec.mime, source: .microphone, time: Date().addingTimeInterval(-note.duration))
        (outgoing.duration, outgoing.waveform, outgoing.transcript, outgoing.voices) = (note.duration, note.waveform, note.transcript, 1)
        let engine = chats.engine, address = address, answered = answering
        answering = nil
        lastVoice = Task { @MainActor [weak self] in
            do { return try await engine.send(outgoing, to: address, replyTo: answered?.id) } catch {
                if self?.chats?.isLocked == false { self?.problem = YapMeshWords.problem(error) }
                return nil
            }
        }
    }

    private func send(words: YapMeshAttachment.Transcript) {
        if let makima { return asked.map { makima.heard(words.text, in: $0) } ?? () }
        guard let sent = lastVoice, let engine = chats?.engine else { return }
        let address = address
        Task {
            guard let id = await sent.value, let message = try? await engine.messages(in: address, limit: 200).last(where: { $0.id == id })
            else { return }
            try? await engine.add(words, to: message)
        }
    }

    func transcribe(_ message: YapMeshMessage) {
        show("Reading it on this Mac…")
        attempt { [weak self, voice] engine in
            let file = try await engine.file(of: message.id)
            guard let samples = YapMeshVoiceCodec.decode(file), let read = await voice.transcribe(samples), !read.text.isEmpty else {
                await MainActor.run { [weak self] in self?.show("Nothing could be made out.") }
                return
            }
            try await engine.add(ChatVoice.transcript(read), to: message)
        }
    }

    func press(_ message: YapMeshMessage) {
        guard case .media(let media) = message.body, media.attachment.bytes > 0, let engine = chats?.engine else { return }
        let id = message.id
        switch media.standing {
        case .here:
            player.toggle(id, duration: media.attachment.duration, file: { [makima] in
                if let makima { return try await makima.voice(of: id) }
                return try await engine.file(of: id)
            }, failed: { [weak self] in self?.show($0) })
            if !media.isPlayed { attempt { try await $0.markPlayed(id) } }
        case .asks, .paused, .noRoom: attempt { try await $0.fetch(id) }
        case .coming, .waiting: show("It comes when you’re near each other.")
        }
    }

    /// One that was not sent says why. Its words go back into the field, when that is empty, to be sent again.
    func again(_ message: YapMeshMessage, name: String) {
        guard !isLockedNow, chats?.isLocked == false, let state = message.state, case .notSent = state else { return }
        if case .text(let text) = message.body, draft.isEmpty, editing == nil { draft = text }
        show(YapMeshWords.detail(state, name: name))
    }

    func copy(_ message: YapMeshMessage) {
        guard case .text(let text) = message.body, !isLockedNow else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show("Copied")
    }
}

/// Notifications of Chats, on their way to macOS. What is told is decided in `YapMeshNotices`.
final class ChatNotifier: YapMeshNoticePosting {
    var isLocked: @Sendable () -> Bool = { true }
    private static var isApp: Bool { Bundle.main.bundleURL.pathExtension == "app" && !TestDataGuard.isRunningUnderXCTest }

    /// Once, after the first message was sent.
    static func ask() { if isApp { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } } }

    /// macOS answers in its own time. Never on the main thread, or the lock would wait with it, and one after the
    /// other, so that nothing overtakes a withdrawal.
    private static let lane = DispatchQueue(label: "yap.chat-notices", qos: .userInitiated)

    func post(id: String, chat: String, title: String, body: String) {
        guard Self.isApp else { return }
        let isLocked = isLocked
        Self.lane.async {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = chat
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            // The last thing before it leaves Yap.
            guard !isLocked() else { return }
            UNUserNotificationCenter.current().add(request) { _ in
                // The lock came on while macOS was taking it.
                guard isLocked() else { return }
                Self.lane.async {
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
                }
            }
        }
    }

    func withdraw(chat: String?) {
        guard Self.isApp else { return }
        let prefix = chat ?? "yap.chat."
        Self.lane.async {
            UNUserNotificationCenter.current().getPendingNotificationRequests { waiting in
                let ids = waiting.filter { $0.content.threadIdentifier.hasPrefix(prefix) }.map(\.identifier)
                Self.lane.async { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids) }
            }
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
                let ids = delivered.map(\.request).filter { $0.content.threadIdentifier.hasPrefix(prefix) }.map(\.identifier)
                Self.lane.async { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
            }
        }
    }
}
