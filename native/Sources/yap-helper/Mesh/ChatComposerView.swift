import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Under a chat on the Mac. The words are the field's own while they are typed: the chat hears of the first key at
/// once, and of the rest when the fingers have rested for a moment, so nothing above the field is drawn again for a key.
struct ChatComposerView: View {
    @ObservedObject var thread: ChatThreadModel
    @ObservedObject var recorder: YapMeshVoiceRecorder
    let voice: ChatVoice
    @ObservedObject var player: ChatPlayer
    let name: String
    @ObservedObject var store: AppStore
    /// The chat is under the list of moments and meetings.
    @Binding var isPicking: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isWriting: Bool
    @State private var text = ""
    /// What the chat was last told from here. When it says the same, that is no news for the field.
    @State private var told: String?
    @State private var settling: Task<Void, Never>?
    @State private var isDown = false
    /// Makima is on an answer, which can be stopped.
    @State private var isAnswering = false
    /// Falls back by itself, also when the system takes the press away and the gesture never ends.
    @GestureState private var isTouched = false
    private static let preview = Data("preview".utf8)
    /// For every chat but Makima's. One for all of them: another publisher with every drawing would be listened to anew.
    private static let neverAnswering = Empty<Bool, Never>(completeImmediately: false).eraseToAnyPublisher()
    /// How long the fingers rest before the chat is told what is in the field.
    private static let rest: Duration = .milliseconds(150)

    private var canSend: Bool { !Self.isBlank(text) }
    private static func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// One symbol in the place of the other. Without motion, it fades.
    private var turn: AnyTransition { reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity) }

    private var showsMakimaSuggestion: Bool {
        thread.makima == nil && thread.editing == nil && recorder.phase == .idle && YapMakimaMention.suggestsCompletion(in: text)
    }

    var body: some View {
        VStack(spacing: 6) {
            if showsMakimaSuggestion {
                HStack(spacing: 0) {
                    Button {
                        text = "@Makima "
                        isWriting = true
                    } label: {
                        HStack(spacing: 6) {
                            ChatAvatar(card: YapMakima.card, size: 18)
                            Text("@Makima").font(.system(size: 12, weight: .semibold))
                            Text("Ask your Makima · only you see it")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .chatGlass(in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .transition(.opacity)
            }
            if let message = thread.editing ?? thread.answering, recorder.phase == .idle { answered(message) }
            HStack(alignment: .bottom, spacing: 8) {
                if recorder.phase == .idle { field } else { recording }
                // There for as long as she answers, also beside Send: the next question may be typed meanwhile.
                if isAnswering, recorder.phase == .idle { stop.transition(turn) }
                Group {
                    if canSend, recorder.phase == .idle { send.transition(turn) } else if isAnswering, recorder.phase == .idle { EmptyView() } else if recorder.phase == .idle || recorder.phase == .held { mic.transition(turn) }
                }
            }
            .animation(.spring(duration: 0.22, bounce: 0.2), value: canSend)
            .animation(.spring(duration: 0.22, bounce: 0.2), value: isAnswering)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background {
            Button("Record a Voice Note") { recorder.isRecording ? recorder.stopForPreview() : start(isHeld: false) }
                .keyboardShortcut("r", modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true)
            // Also while a note is recorded, when the button is not there.
            if isAnswering { Button("Stop") { thread.makima?.stop() }.keyboardShortcut(".", modifiers: .command).opacity(0).accessibilityHidden(true) }
        }
        .sheet(isPresented: $isPicking) { ChatConversationPicker(store: store, thread: thread) { isPicking = false } }
        .onAppear { isWriting = true }
        .onReceive(thread.makima?.answering ?? Self.neverAnswering) { isAnswering = $0 }
        .onChange(of: thread.answering?.id) { _, _ in isWriting = true }
        .onChange(of: thread.editing?.id) { _, _ in isWriting = true }
        // What the chat puts into the field: what was kept, the words of one that is edited, nothing after Send or the lock.
        .onChange(of: thread.draft, initial: true) { _, draft in
            // Its own words coming back, with more typed since, are not put in the place of those.
            guard draft != text, draft != told else { return }
            settling?.cancel()
            (text, told) = (draft, nil)
        }
        .onChange(of: text) { _, _ in typed() }
        .onChange(of: isWriting) { _, isWriting in if !isWriting { settle() } }
        .onDisappear(perform: settle)
    }

    // MARK: What is typed

    private func typed() {
        guard text != thread.draft else { return }
        settling?.cancel()
        // The first key and the last one that is taken out: Send and the microphone change places for the chat as well.
        guard Self.isBlank(text) == Self.isBlank(thread.draft) else { return settle() }
        // The other end goes on seeing that somebody types.
        if canSend, !thread.isLockedNow { thread.typed() }
        settling = Task { @MainActor in
            try? await Task.sleep(for: Self.rest)
            if !Task.isCancelled { settle() }
        }
    }

    /// The chat has what is in the field, and keeps it. With Chats shut nothing is handed on: it goes.
    private func settle() {
        settling?.cancel()
        settling = nil
        guard !thread.isLockedNow else {
            if !text.isEmpty { text = "" }
            return
        }
        if thread.draft != text {
            told = text
            thread.draft = text
        }
        thread.keepDraftNow()
    }

    private func sendText() {
        // The lock as it is now: what the chat was last handed is not sent under it either, and the field is empty.
        guard !thread.isLockedNow else { return (text, told) = ("", nil) }
        settle()
        thread.sendText()
        // Out of the field at once, as it is out of the chat's.
        (text, told) = (thread.draft, nil)
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if thread.makima == nil { Menu {
                Button("Photo…") { thread.choosePhoto() }
                Button("Video or File…") { thread.chooseFile() }
                Button("Meeting, or a Moment…") { if !thread.isLockedNow { isPicking = true } }
            } label: { Image(systemName: "plus").font(.system(size: 13, weight: .medium)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(Palette.ink(scheme)).frame(width: 26, height: 30).accessibilityLabel("Attach") }
            TextField(thread.makima == nil ? "Message" : "Ask Makima", text: $text, axis: .vertical).lineLimit(1...6).textFieldStyle(.plain).font(.system(size: 13))
                .focused($isWriting).padding(.vertical, 7)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    sendText()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard text.isEmpty, thread.editing == nil else { return .ignored }
                    settle()
                    thread.editLast()
                    return .handled
                }
        }
        .padding(.leading, thread.makima == nil ? 6 : 12).padding(.trailing, 10)
        .chatGlass(in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var send: some View {
        Button(action: sendText) {
            Image(systemName: thread.editing == nil ? "arrow.up" : "checkmark").font(.system(size: 13, weight: .bold))
                .foregroundStyle(Palette.paper(scheme)).frame(width: 30, height: 30).background(Circle().fill(Palette.ink(scheme)))
        }
        .buttonStyle(.plain).accessibilityLabel(thread.editing == nil ? "Send" : "Save Changes")
    }

    /// Beside Send it is the quieter of the two.
    private var stop: some View {
        Button { thread.makima?.stop() } label: {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(canSend ? Palette.ink(scheme) : Palette.paper(scheme)).frame(width: 10, height: 10)
                .frame(width: 30, height: 30).background(Circle().fill(Palette.ink(scheme).opacity(canSend ? 0.12 : 1))).contentShape(Circle())
        }
        .buttonStyle(.plain).help("Stop (⌘.)").accessibilityLabel("Stop")
    }

    /// Held down, or once for whoever does not hold: then there are buttons for the rest.
    private var mic: some View {
        Image(systemName: "mic.fill").font(.system(size: 13, weight: .semibold))
            .foregroundStyle(recorder.phase == .held ? Color.black : Palette.ink(scheme))
            .frame(width: 30, height: 30)
            .background { if recorder.phase == .held { Circle().fill(Palette.accent) } }
            .chatGlass(in: Circle())
            .gesture(DragGesture(minimumDistance: 0).updating($isTouched) { _, isTouched, _ in isTouched = true }.onChanged { _ in
                guard !isDown else { return }
                isDown = true
                start(isHeld: true)
            }.onEnded { _ in
                isDown = false
                if recorder.phase == .held { recorder.finish() }
            })
            .onChange(of: isTouched) { _, isTouched in
                guard !isTouched else { return }
                DispatchQueue.main.async {
                    guard isDown, !self.isTouched else { return }
                    isDown = false
                    recorder.interrupt()
                }
            }
            .help("Hold to record a voice note, or press ⇧⌘R")
            .accessibilityElement().accessibilityLabel("Record a Voice Note").accessibilityAddTraits(.isButton)
            .accessibilityAction { start(isHeld: false) }
    }

    private func start(isHeld: Bool) {
        if let obstacle = voice.obstacle() { return thread.show(obstacle) }
        recorder.start(isHeld: isHeld)
    }

    private var recording: some View {
        HStack(spacing: 8) {
            if recorder.phase == .preview, let note = recorder.note {
                Button {
                    player.toggle(Self.preview, duration: note.duration, file: { note.audio }, failed: { thread.show($0) })
                } label: { Image(systemName: player.current == Self.preview && player.isPlaying ? "pause.fill" : "play.fill").frame(width: 24, height: 24) }
                    .accessibilityLabel("Play")
                // How far it is, is the clock's: the player says only what plays.
                ChatPlayhead(clock: player.clock(of: Self.preview)) {
                    ChatWaveform(bars: note.waveform, progress: player.progress(of: Self.preview), filled: Palette.ink(scheme), rest: .secondary)
                }
                .frame(height: 20)
                Text(YapMeshWords.clock(note.duration)).font(.system(size: 11.5).monospacedDigit())
            } else {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(YapMeshWords.clock(recorder.seconds)).font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(recorder.isNearlyOver ? ChatInk.ochre : Palette.ink(scheme))
                Canvas { context, size in
                    for (index, level) in recorder.levels.suffix(Int(size.width / 4)).reversed().enumerated() {
                        let height = max(2, CGFloat(level) * size.height)
                        context.fill(
                            Path(roundedRect: CGRect(x: size.width - CGFloat(index + 1) * 4, y: (size.height - height) / 2, width: 2.4, height: height), cornerRadius: 1.2),
                            with: .color(Palette.accent))
                    }
                }
                .frame(height: 20)
            }
            if recorder.phase == .held { Text("Let go to send").font(.system(size: 11.5)).foregroundStyle(.secondary) } else {
                Button { recorder.cancel() } label: { Image(systemName: "trash").frame(width: 24, height: 24) }.accessibilityLabel("Delete")
                if recorder.phase == .locked {
                    Button { recorder.stopForPreview() } label: { Image(systemName: "stop.fill").foregroundStyle(.red).frame(width: 24, height: 24) }
                        .accessibilityLabel("Stop and Preview")
                }
                Button { recorder.finish() } label: {
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.paper(scheme))
                        .frame(width: 26, height: 26).background(Circle().fill(Palette.ink(scheme)))
                }
                .keyboardShortcut(.return, modifiers: []).accessibilityLabel("Send")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10).frame(minHeight: 34)
        .chatGlass(in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func answered(_ message: YapMeshMessage) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(message.isMine ? Palette.ink(scheme) : YapperCard.tint(thread.contact.color)).frame(width: 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(thread.editing != nil ? "Edit" : "Reply to \(message.isMine ? "Yourself" : thread.name(of: message, name))").font(.system(size: 11, weight: .semibold))
                Text(YapMeshWords.line(message.body, isMine: message.isMine, name: thread.name(of: message, name)).text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                thread.answering = nil
                thread.stopEditing()
            } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 24, height: 24) }
            .buttonStyle(.plain).accessibilityLabel(thread.editing != nil ? "Stop Editing" : "Don’t Reply")
        }
        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
    }

}

/// The one look at something before it goes.
struct ChatSendPreview: View {
    let draft: ChatDraft
    let name: String
    let myName: String
    let cancel: (ChatDraft) -> Void
    let send: (YapMeshOutgoing) -> Void
    @State private var caption = ""
    @State private var days = 0
    @State private var givesNames = false
    @State private var maySave = false
    @State private var withSound = false
    @State private var isWorking = false
    @State private var isGone = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let image = draft.image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 260).clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Text(!draft.outgoing.name.isEmpty ? draft.outgoing.name : draft.outgoing.title.isEmpty ? YapMeshWords.moment(draft.outgoing.time) : draft.outgoing.title)
                    .font(.system(size: 13, weight: .semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(draft.lines.enumerated()), id: \.offset) { _, line in
                            (Text("\(line.speaker) ").fontWeight(.semibold) + Text(line.text)).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: draft.lines.isEmpty ? 1 : 180)
            }
            if draft.meeting == nil { TextField("Add a caption", text: $caption).textFieldStyle(.roundedBorder) } else if draft.sound != nil {
                Picker("Send", selection: $withSound) {
                    Text("Notes and Transcript").tag(false)
                    Text("With Audio").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if let notice = draft.notice { YapperHint(notice) }
            if draft.namesOthers { Toggle("Tell \(name) who they are", isOn: $givesNames).font(.system(size: 12)) }
            Picker("Keep", selection: $days) {
                Text("Until I take it back").tag(0)
                Text("1 day").tag(1)
                Text("1 week").tag(7)
            }
            .font(.system(size: 12))
            if ![.voice, .moment, .clip].contains(draft.outgoing.kind) {
                Toggle(draft.meeting == nil ? "\(name) can keep a copy" : "\(name) can save it to Meetings", isOn: $maySave).font(.system(size: 12))
            }
            YapperHint(maySave ? "A copy they keep stays with them when you take yours back."
                : "It stays yours. \(name) can’t save it or pass it on, and you can take it back.")
            HStack {
                Spacer()
                Button("Cancel") { cancel(draft) }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Send to \(name)", action: finish).disabled(isWorking)
                .buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 380)
        .onAppear { maySave = draft.meeting != nil }
        .onDisappear { isGone = true }
    }

    private func finish() {
        let expires = days == 0 ? nil : Date().addingTimeInterval(Double(days) * 86_400)
        guard draft.meeting != nil else {
            return send(draft.finished(caption: caption, expires: expires, myName: myName, givesNames: givesNames, maySave: maySave))
        }
        isWorking = true
        let draft = draft, withSound = withSound, myName = myName, givesNames = givesNames, maySave = maySave
        Task { @MainActor in
            let made = await Task.detached(priority: .userInitiated) { ChatMedia.finished(draft, withSound: withSound, myName: myName, givesNames: givesNames) }.value
            isWorking = false
            guard var made else { return }
            // Closed, or locked, while its sound was being put to it.
            guard !isGone else {
                if let url = made.url { ChatMedia.discard(url) }
                return
            }
            (made.expires, made.maySave) = (expires, maySave)
            send(made)
        }
    }
}

/// A moment of Ambient or a meeting, and which part of it: two minutes at most.
private struct ChatConversationPicker: View {
    @ObservedObject var store: AppStore
    let thread: ChatThreadModel
    let close: () -> Void
    @State private var doc: (document: MeetingTranscriptDocument, folder: URL, lines: [YapMeshSpoken])?
    @State private var first: Int?
    @State private var last: Int?
    @State private var isWorking = false

    private var sessions: [MeetingSessionRecord] {
        Array(store.meetingSessions.filter { !$0.isEncrypted && $0.wordCount > 0 && $0.status != .recording }.prefix(60))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(doc == nil ? "Send a Moment or a Meeting" : "Choose the first and the last line, or send all of it").font(.system(size: 13, weight: .semibold))
            if let doc { lines(doc.lines) } else { list }
            HStack {
                if doc != nil { Button("Back") { (doc, first, last) = (nil, nil, nil) }.buttonStyle(MatteButtonStyle()) }
                Spacer()
                Button("Cancel", action: close).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                if let doc, !doc.document.isAmbient { Button("Send All of It") { all(doc.document, doc.folder) }.buttonStyle(MatteButtonStyle()).disabled(isWorking) }
                Button("Next", action: next).buttonStyle(MatteButtonStyle(prominent: true)).disabled(first == nil || isWorking)
            }
        }
        .padding(18).frame(width: 440, height: 420)
    }

    private var list: some View {
        List(sessions) { session in
            Button {
                guard !thread.isLockedNow else { return leave() }
                let folder = URL(fileURLWithPath: session.directoryPath, isDirectory: true)
                guard let read = MeetingStore.loadTranscript(in: folder), let spoken = ChatMedia.spoken(read) else { return thread.show("That can’t be read.") }
                doc = (read, folder, spoken.lines)
            } label: {
                HStack {
                    Image(systemName: session.isAmbient ? "waveform" : "person.2.wave.2").frame(width: 20)
                    Text(session.title).lineLimit(1)
                    Spacer()
                    Text(YapMeshWords.clock(session.durationSeconds)).foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.system(size: 12.5)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .listStyle(.inset)
    }

    private func lines(_ all: [YapMeshSpoken]) -> some View {
        let range = first.map { min($0, last ?? $0)...max($0, last ?? $0) }
        return List(Array(all.enumerated()), id: \.offset) { index, line in
            Button { if first == nil || last != nil { (first, last) = (index, nil) } else { last = index } } label: {
                (Text("\(line.speaker) ").fontWeight(.semibold) + Text(line.text)).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).listRowBackground(range?.contains(index) == true ? Palette.accent.opacity(0.16) : Color.clear)
        }
        .listStyle(.inset)
    }

    /// Nothing that was read stays.
    private func leave() {
        (doc, first, last) = (nil, nil, nil)
        close()
    }

    private func all(_ document: MeetingTranscriptDocument, _ folder: URL) {
        let draft = thread.isLockedNow ? nil : ChatMedia.meeting(document, in: folder)
        leave()
        guard let draft else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if !thread.isLockedNow { thread.sending = draft } }
    }

    private func next() {
        guard !thread.isLockedNow else { return leave() }
        guard let doc, let first else { return }
        let from = min(first, last ?? first), to = max(first, last ?? first)
        isWorking = true
        Task { @MainActor in
            let draft = await Task.detached(priority: .userInitiated) {
                thread.isLockedNow ? nil : ChatMedia.clip(doc.document, in: doc.folder, from: from, to: to)
            }.value
            isWorking = false
            leave()
            guard !thread.isLockedNow, let draft else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if !thread.isLockedNow { thread.sending = draft } }
        }
    }
}
