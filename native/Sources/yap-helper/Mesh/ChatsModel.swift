import AppKit
import Combine
import Foundation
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
    /// Photos of chats, decoded.
    private let pictures = NSCache<NSData, NSImage>()
    private let notifier = ChatNotifier()
    private var observations: Set<AnyCancellable> = []
    private var turn = 0
    /// The tab is in front: what comes into the open chat is read.
    private var isShown = false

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
        showsInfo = false
        search = ""
        isStarting = false
    }

    // MARK: Chats

    var shown: [YapMeshConversation] {
        let words = search.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? desk.conversations : desk.conversations.filter { name($0.peer).localizedCaseInsensitiveContains(words) }
    }

    func name(_ id: String) -> String { desk.contact(id)?.name ?? desk.conversation(id)?.title ?? "" }

    func open(_ id: String?) {
        guard id != selected, !desk.isLockedNow else { return }
        thread?.setSeen(false)
        thread?.recorder.cancel()
        selected = id
        thread = id.flatMap(desk.card).map { ChatThreadModel(contact: $0, chats: desk, voice: voice, player: player) }
        thread?.setSeen(isShown)
    }

    /// Somebody went to another tab. With the Ambient Vault on they are asked again when they come back.
    func left() { desk.gate.leave() }

    func setShown(_ shown: Bool) {
        isShown = shown
        if shown { desk.wake() } else {
            player.stop()
            thread?.recorder.cancel()
        }
        thread?.setSeen(shown)
    }

    /// Command-Down and Command-Up.
    func move(_ by: Int) {
        let ids = shown.map(\.peer)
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
    @Published var sending: ChatDraft?
    @Published private(set) var toast: String?
    private(set) var recorder: YapMeshVoiceRecorder!
    private let voice: ChatVoice
    private let player: ChatPlayer
    private var toastEnd: DispatchWorkItem?
    private var observations: Set<AnyCancellable> = []
    private var lastVoice: Task<Data?, Never>?

    init(contact: YapperCard, chats: MeshDesk, voice: ChatVoice, player: ChatPlayer) {
        self.voice = voice
        self.player = player
        super.init(contact: contact, chats: chats)
        recorder = YapMeshVoiceRecorder(
            microphone: voice, isLocked: { [weak chats] in chats?.isLockedNow ?? true }, send: { [weak self] in self?.send(note: $0) },
            sendWords: { [weak self] in self?.send(words: $0) })
        recorder.$phase.removeDuplicates().sink { [weak self, weak player] phase in
            guard let self else { return }
            self.objectWillChange.send()
            let isRecording = phase == .held || phase == .locked
            self.chats?.engine.tell(isRecording ? .recording : .nothing, to: self.contact)
            if isRecording { player?.stop() }
        }.store(in: &observations)
        recorder.$hint.compactMap { $0 }.sink { [weak self] in self?.show($0) }.store(in: &observations)
    }

    override func letGo() {
        super.letGo()
        recorder?.cancel()
        sending = nil
        toast = nil
        lastVoice = nil
    }

    func show(_ words: String) {
        toast = words
        toastEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: end)
    }

    func sendText() {
        send()
        ChatNotifier.ask()
    }

    func confirm(_ outgoing: YapMeshOutgoing) {
        sending = nil
        send(outgoing)
        ChatNotifier.ask()
    }

    private func send(note: YapMeshVoiceRecorder.Note) {
        guard let chats, !chats.isLocked else { return }
        var outgoing = YapMeshOutgoing(
            kind: .voice, file: note.audio, mime: YapMeshVoiceCodec.mime, source: .microphone, time: Date().addingTimeInterval(-note.duration))
        (outgoing.duration, outgoing.waveform, outgoing.transcript, outgoing.voices) = (note.duration, note.waveform, note.transcript, 1)
        let engine = chats.engine, contact = contact, answered = answering
        answering = nil
        lastVoice = Task { @MainActor [weak self] in
            do { return try await engine.send(outgoing, to: contact, replyTo: answered?.id) } catch {
                if self?.chats?.isLocked == false { self?.problem = YapMeshWords.problem(error) }
                return nil
            }
        }
    }

    private func send(words: YapMeshAttachment.Transcript) {
        guard let sent = lastVoice, let engine = chats?.engine else { return }
        let contact = contact
        Task {
            guard let id = await sent.value, let message = try? await engine.messages(with: contact, limit: 200).last(where: { $0.id == id })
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
            player.toggle(id, duration: media.attachment.duration, file: { try await engine.file(of: id) }, failed: { [weak self] in self?.show($0) })
            if !media.isPlayed { attempt { try await $0.markPlayed(id) } }
        case .asks: attempt { try await $0.fetch(id) }
        case .coming, .waiting: show("It comes when you’re near each other.")
        }
    }

    func copy(_ message: YapMeshMessage) {
        guard case .text(let text) = message.body, chats?.isLocked == false else { return }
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
