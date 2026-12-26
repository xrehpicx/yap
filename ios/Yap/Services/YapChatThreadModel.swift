import Combine
import Foundation
import UIKit
import YapCore
import YapMesh

/// One chat on the screen of an iPhone, of two people or of a group: what `YapMeshThread` has of it, and what is about
/// to go into it.
@MainActor
final class YapChatThreadModel: YapMeshThread, @unchecked Sendable {
    /// The photo, moment or clip that is being looked at before it goes. When it does not go, whether by Cancel, by drawing
    /// the sheet down or by the lock, its file goes from the disk.
    @Published var sending: YapChatDraft? {
        didSet { if let oldValue, oldValue.id != sending?.id, oldValue.id != going { oldValue.discard() } }
    }
    /// This one was sent, and is removed once it has gone.
    private var going: UUID?
    /// A line over the field, for two seconds.
    @Published private(set) var toast: String?
    /// "Yap has no server…", under the first message that ever waited here. Once per install.
    @Published private(set) var showsWaitingNote = false
    /// When the user triggers `@makima ...` inside a peer or group chat, this tracks their own private Makima turn.
    @Published private(set) var inlineMakimaQuestionID: Data?
    @Published private(set) var inlineMakimaQuestionText: String?

    private(set) var recorder: YapMeshVoiceRecorder!
    private unowned let app: YapAppModel
    private var toastEnd: Task<Void, Never>?
    private var observations: Set<AnyCancellable> = []
    /// The note that went without its words.
    private var lastVoice: Task<Data?, Never>?
    /// The same, to Makima.
    private var asked: Data?
    private static let notedKey = "yap.chats.waiting.noted"

    /// Privacy Lock as it is saved, and not as this was last told.
    var isLockedNow: Bool { app.yapperLock.isLocked }

    init(contact: YapperCard, group: YapMeshGroup? = nil, chats: YapChatsModel, app: YapAppModel, makima: YapMakimaChat? = nil) {
        self.app = app
        super.init(contact: contact, group: group, chats: chats, makima: makima)
        let lock = app.yapperLock
        recorder = YapMeshVoiceRecorder(
            microphone: chats.voice, isLocked: { lock.isLocked }, send: { [weak self] in self?.send(note: $0) },
            sendWords: { [weak self] in self?.send(words: $0) })
        recorder.$phase.removeDuplicates().sink { [weak self] phase in
            guard let self else { return }
            self.objectWillChange.send()
            self.tell(phase == .held || phase == .locked ? .recording : .nothing)
            if phase == .held || phase == .locked { (self.chats as? YapChatsModel)?.player.stop() }
        }.store(in: &observations)
        recorder.$hint.compactMap { $0 }.sink { [weak self] in self?.show($0) }.store(in: &observations)
        $messages.receive(on: DispatchQueue.main).sink { [weak self] in self?.noteWaiting($0) }.store(in: &observations)
    }

    override func letGo() {
        super.letGo()
        MainActor.assumeIsolated { letGoOfWhatIsHere() }
    }

    private func letGoOfWhatIsHere() {
        recorder?.cancel()
        sending = nil
        toastEnd?.cancel()
        toast = nil
        showsWaitingNote = false
        inlineMakimaQuestionID = nil
        inlineMakimaQuestionText = nil
        lastVoice = nil
        asked = nil
    }

    func show(_ words: String) {
        toast = words
        toastEnd?.cancel()
        toastEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    private func noteWaiting(_ messages: [YapMeshMessage]) {
        guard let waiting = Self.waiting(messages) else {
            showsWaitingNote = false
            return
        }
        guard !showsWaitingNote, !UserDefaults.standard.bool(forKey: Self.notedKey) else { return }
        // Everything waits for an instant, also with the other one right here.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, Self.waiting(self.messages) == waiting, !UserDefaults.standard.bool(forKey: Self.notedKey) else { return }
            UserDefaults.standard.set(true, forKey: Self.notedKey)
            self.showsWaitingNote = true
        }
    }

    private static func waiting(_ messages: [YapMeshMessage]) -> Data? {
        guard let last = messages.last, last.isMine, case .waiting = last.state else { return nil }
        return last.id
    }

    // MARK: Voice

    private func send(note: YapMeshVoiceRecorder.Note) {
        guard let chats = chats as? YapChatsModel, !app.yapperLock.isLocked else { return }
        if let makima {
            let answered = answering
            answering = nil
            YapHaptics.light()
            asked = makima.ask(note: note.audio, duration: note.duration, waveform: note.waveform, words: note.transcript?.text, answering: answered?.id)
            return
        }
        var outgoing = YapMeshOutgoing(
            kind: .voice, file: note.audio, mime: YapMeshVoiceCodec.mime, source: .microphone, time: Date().addingTimeInterval(-note.duration))
        outgoing.duration = note.duration
        outgoing.waveform = note.waveform
        outgoing.transcript = note.transcript
        outgoing.voices = 1
        let engine = chats.engine, address = address, answered = answering
        answering = nil
        YapHaptics.light()
        lastVoice = Task { @MainActor [weak self] in
            do { return try await engine.send(outgoing, to: address, replyTo: answered?.id) } catch {
                if self?.chats?.isLocked == false { self?.problem = YapMeshWords.problem(error) }
                return nil
            }
        }
        chats.askToNotify()
    }

    /// They were not ready when the note went.
    private func send(words: YapMeshAttachment.Transcript) {
        if let makima { return asked.map { makima.heard(words.text, in: $0) } ?? () }
        guard let sent = lastVoice, let chats else { return }
        let engine = chats.engine, address = address
        Task {
            guard let id = await sent.value, let message = try? await engine.messages(in: address, limit: 200).last(where: { $0.id == id })
            else { return }
            try? await engine.add(words, to: message)
        }
    }

    /// One that came without words is read here, and nobody is told.
    func transcribe(_ message: YapMeshMessage) {
        guard let chats = chats as? YapChatsModel else { return }
        show("Reading it on this iPhone…")
        attempt { engine in
            let file = try await engine.file(of: message.id)
            guard let transcript = await chats.voice.read(file) else {
                await MainActor.run { [weak self] in self?.show("Nothing could be made out.") }
                return
            }
            try await engine.add(transcript, to: message)
        }
    }

    // MARK: Doing it

    /// Plays or pauses a note or a clip, or asks for it when it is not here.
    func press(_ message: YapMeshMessage) {
        guard case .media(let media) = message.body, media.attachment.bytes > 0, let chats = chats as? YapChatsModel else { return }
        let engine = chats.engine, id = message.id
        switch media.standing {
        case .here:
            chats.player.toggle(
                id, duration: media.attachment.duration, file: { [makima] in
                    if let makima { return try await makima.voice(of: id) }
                    return try await engine.file(of: id)
                }, failed: { [weak self] in self?.show($0) })
            if !media.isPlayed { attempt { try await $0.markPlayed(id) } }
        case .asks, .paused, .noRoom: attempt { try await $0.fetch(id) }
        case .coming, .waiting: show("It comes when you’re near each other.")
        }
    }

    /// Five seconds on or back, for whoever does not drag.
    func step(_ message: YapMeshMessage, isForward: Bool) {
        guard case .media(let media) = message.body, media.attachment.duration > 0, let player = (chats as? YapChatsModel)?.player else { return }
        player.seek(message.id, to: (player.position + (isForward ? 5 : -5)) / media.attachment.duration)
    }

    /// Nothing goes under Privacy Lock as it is saved, whatever the chats were last told.
    func sendText() {
        guard !isLockedNow else { return }
        if makima == nil, editing == nil, let question = YapMakimaMention.question(in: draft), let chats = chats as? YapChatsModel {
            // Trigger ONLY the sender's own private Makima — never send the prompt over the mesh.
            let chatTitle = group?.name ?? contact.name
            let chatIDHex = address.key
            let recent: [YapJournalChatMessage] = messages.suffix(12).compactMap { msg in
                guard case .text(let body) = msg.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let sender = msg.isMine ? "You" : (group?.member(msg.author)?.card.name ?? contact.name)
                return YapJournalChatMessage(
                    id: msg.id.base64EncodedString(), chatId: chatIDHex, chatTitle: chatTitle,
                    sender: sender, isMine: msg.isMine, text: body,
                    at: YapMeshClock.date(msg.time))
            }
            let inlineCtx = YapAgentInlineContext(chatTitle: chatTitle, recentMessages: recent)
            draft = ""
            keepDraftNow()
            tell(.nothing)
            YapHaptics.light()
            if let qID = chats.makima.chat.ask(question, inlineContext: inlineCtx) {
                inlineMakimaQuestionID = qID
                inlineMakimaQuestionText = question
            }
            return
        }
        send()
        if makima == nil { (chats as? YapChatsModel)?.askToNotify() }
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
        (chats as? YapChatsModel)?.askToNotify()
    }

    func confirm(_ draft: YapChatDraft) {
        going = draft.id
        sending = nil
        guard let chats = chats as? YapChatsModel else { return draft.discard() }
        chats.send(draft, to: [address], replyTo: answering?.id) { [weak self] in self?.problem = $0 }
        answering = nil
        chats.askToNotify()
    }

    /// One that was not sent says why. Its words go back into the field, when that is empty, to be sent again.
    func again(_ message: YapMeshMessage, name: String) {
        guard !isLockedNow, let state = message.state, case .notSent = state else { return }
        if case .text(let text) = message.body, draft.isEmpty, editing == nil { draft = text }
        show(YapMeshWords.detail(state, name: name))
    }

    func copy(_ message: YapMeshMessage) {
        guard case .text(let text) = message.body, !app.yapperLock.isLocked else { return }
        app.copyToClipboard(text)
        show("Copied")
    }
}
