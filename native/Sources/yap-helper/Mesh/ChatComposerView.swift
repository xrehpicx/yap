import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatComposerView: View {
    @ObservedObject var thread: ChatThreadModel
    @ObservedObject var recorder: YapMeshVoiceRecorder
    let voice: ChatVoice
    @ObservedObject var player: ChatPlayer
    let name: String
    @ObservedObject var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @FocusState private var isWriting: Bool
    @State private var isPicking = false
    @State private var isDown = false
    /// Falls back by itself, also when the system takes the press away and the gesture never ends.
    @GestureState private var isTouched = false
    private static let preview = Data("preview".utf8)

    var body: some View {
        VStack(spacing: 6) {
            if let message = thread.editing ?? thread.answering, recorder.phase == .idle { answered(message) }
            HStack(alignment: .bottom, spacing: 8) {
                if recorder.phase == .idle { field } else { recording }
                if thread.canSend, recorder.phase == .idle { send } else if recorder.phase == .idle || recorder.phase == .held { mic }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background {
            Button("Record a Voice Note") { recorder.isRecording ? recorder.stopForPreview() : start(isHeld: false) }
                .keyboardShortcut("r", modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true)
        }
        .sheet(isPresented: $isPicking) { ChatConversationPicker(store: store, thread: thread) { isPicking = false } }
        .onAppear { isWriting = true }
        .onChange(of: thread.answering?.id) { _, _ in isWriting = true }
        .onChange(of: thread.editing?.id) { _, _ in isWriting = true }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 4) {
            Menu {
                Button("Photo…", action: choosePhoto)
                Button("Moment or Meeting Clip…") { isPicking = true }
            } label: { Image(systemName: "plus").font(.system(size: 13, weight: .medium)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(Palette.ink(scheme)).frame(width: 26, height: 30).accessibilityLabel("Attach")
            TextField("Message", text: $thread.draft, axis: .vertical).lineLimit(1...6).textFieldStyle(.plain).font(.system(size: 13))
                .focused($isWriting).padding(.vertical, 7)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    thread.sendText()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard thread.draft.isEmpty, thread.editing == nil else { return .ignored }
                    thread.editLast()
                    return .handled
                }
        }
        .padding(.leading, 6).padding(.trailing, 10)
        .chatGlass(in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private var send: some View {
        Button { thread.sendText() } label: {
            Image(systemName: thread.editing == nil ? "arrow.up" : "checkmark").font(.system(size: 13, weight: .bold))
                .foregroundStyle(Palette.paper(scheme)).frame(width: 30, height: 30).background(Circle().fill(Palette.ink(scheme)))
        }
        .buttonStyle(.plain).accessibilityLabel(thread.editing == nil ? "Send" : "Save Changes")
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
                ChatWaveform(bars: note.waveform, progress: player.progress(of: Self.preview), filled: Palette.ink(scheme), rest: .secondary).frame(height: 20)
                Text(YapMeshWords.clock(note.duration)).font(.system(size: 11.5, design: .monospaced))
            } else {
                Circle().fill(Color.red).frame(width: 8, height: 8)
                Text(YapMeshWords.clock(recorder.seconds)).font(.system(size: 12, weight: .medium, design: .monospaced))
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
                Text(thread.editing != nil ? "Edit" : "Reply to \(message.isMine ? "Yourself" : name)").font(.system(size: 11, weight: .semibold))
                Text(YapMeshWords.line(message.body, isMine: message.isMine, name: name).text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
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

    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            let draft = await Task.detached(priority: .userInitiated) { (try? Data(contentsOf: url)).flatMap { ChatMedia.photo($0) } }.value
            guard thread.chats?.isLocked == false else { return }
            if let draft { thread.sending = draft } else { thread.show("That picture couldn’t be read.") }
        }
    }
}

/// The one look at something before it goes.
struct ChatSendPreview: View {
    let draft: ChatDraft
    let name: String
    let myName: String
    let cancel: () -> Void
    let send: (YapMeshOutgoing) -> Void
    @State private var caption = ""
    @State private var days = 0
    @State private var givesNames = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let image = draft.image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 260).clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Text(draft.outgoing.title.isEmpty ? YapMeshWords.moment(draft.outgoing.time) : draft.outgoing.title).font(.system(size: 13, weight: .semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(draft.lines.enumerated()), id: \.offset) { _, line in
                            (Text("\(line.speaker) ").fontWeight(.semibold) + Text(line.text)).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            TextField("Add a caption", text: $caption).textFieldStyle(.roundedBorder)
            if let notice = draft.notice { YapperHint(notice) }
            if draft.namesOthers { Toggle("Tell \(name) who they are", isOn: $givesNames).font(.system(size: 12)) }
            Picker("Keep", selection: $days) {
                Text("Until I take it back").tag(0)
                Text("1 day").tag(1)
                Text("1 week").tag(7)
            }
            .font(.system(size: 12))
            YapperHint("It stays yours. \(name) can’t save it or pass it on, and you can take it back.")
            HStack {
                Spacer()
                Button("Cancel", action: cancel).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Send to \(name)") {
                    send(draft.finished(
                        caption: caption, expires: days == 0 ? nil : Date().addingTimeInterval(Double(days) * 86_400), myName: myName, givesNames: givesNames))
                }
                .buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 380)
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
            Text(doc == nil ? "Send a Moment or a Meeting Clip" : "Choose the first and the last line").font(.system(size: 13, weight: .semibold))
            if let doc { lines(doc.lines) } else { list }
            HStack {
                if doc != nil { Button("Back") { (doc, first, last) = (nil, nil, nil) }.buttonStyle(MatteButtonStyle()) }
                Spacer()
                Button("Cancel", action: close).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Next", action: next).buttonStyle(MatteButtonStyle(prominent: true)).disabled(first == nil || isWorking)
            }
        }
        .padding(18).frame(width: 440, height: 420)
    }

    private var list: some View {
        List(sessions) { session in
            Button {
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

    private func next() {
        guard let doc, let first else { return }
        let from = min(first, last ?? first), to = max(first, last ?? first)
        isWorking = true
        Task { @MainActor in
            let draft = await Task.detached(priority: .userInitiated) { ChatMedia.clip(doc.document, in: doc.folder, from: from, to: to) }.value
            isWorking = false
            guard thread.chats?.isLocked == false else { return close() }
            close()
            if let draft { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if thread.chats?.isLocked == false { thread.sending = draft } } }
        }
    }
}
