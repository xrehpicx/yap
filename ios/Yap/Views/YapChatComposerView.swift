import Combine
import SwiftUI
import YapCore
import YapMesh

/// Under a thread: attach, the field, and the microphone, which is Send as soon as there are words.
///
/// The words are the field's own while they are typed. The chat hears of the first key at once, and of the rest when
/// the fingers have rested for a moment, so nothing above the field is drawn again for a key.
struct YapChatComposerView: View {
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var recorder: YapMeshVoiceRecorder
    let voice: YapChatVoiceService
    let player: YapChatPlayer
    let name: String
    /// Nil where there is nothing to attach for: to Makima.
    let attach: ((YapChatAttachSource) -> Void)?
    /// Image-based search attachment for Makima (on-device Vision OCR + visual labels).
    var attachImageForMakima: (() -> Void)? = nil
    /// Something that was chosen is being made ready.
    var isAttaching = false
    @FocusState private var isWriting: Bool
    @State private var text = ""
    /// What the chat was last told from here. When it says the same, that is no news for the field.
    @State private var told: String?
    @State private var settling: Task<Void, Never>?
    /// Makima is on an answer, which can be stopped.
    @State private var isAnswering = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// For every chat but Makima's. One for all of them: another publisher with every drawing would be listened to anew.
    private static let neverAnswering = Empty<Bool, Never>(completeImmediately: false).eraseToAnyPublisher()
    /// How long the fingers rest before the chat is told what is in the field.
    private static let rest: Duration = .milliseconds(150)

    private var canSend: Bool { !Self.isBlank(text) }
    private static func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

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
                        HStack(spacing: 8) {
                            YapChatAvatar(card: YapMakima.card, size: 22)
                            Text("@Makima").font(.yap(14, .semibold, relativeTo: .subheadline))
                            Text("Ask your Makima · only you see it")
                                .font(.yap(12, relativeTo: .caption1))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .yapChatGlass(in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat_mention_makima")
                    Spacer(minLength: 0)
                }
                .transition(.opacity)
            }
            if recorder.phase == .idle { answered }
            YapChatGlassGroup {
                HStack(alignment: .bottom, spacing: 8) {
                    // By itself beside the field, as in Messages. Not there while a note is recorded: there is nothing to attach to one.
                    if let attach, recorder.phase == .idle {
                        YapChatAttachMenu(isWorking: isAttaching, choose: attach).yapChatGlass(in: Circle()).transition(turn)
                    } else if let attachImageForMakima, recorder.phase == .idle {
                        Button(action: attachImageForMakima) {
                            ZStack {
                                if isAttaching {
                                    ProgressView()
                                } else {
                                    Image(systemName: "photo.badge.magnifyingglass")
                                        .font(.system(size: 16, weight: .medium))
                                }
                            }
                            .yapChatTarget()
                        }
                        .buttonStyle(.plain)
                        .tint(YapEditorialPalette.ink)
                        .disabled(isAttaching)
                        .yapChatGlass(in: Circle())
                        .accessibilityLabel(isAttaching ? "Reading image" : "Search by Photo")
                        .accessibilityIdentifier("makima_attach_photo")
                        .transition(turn)
                    }
                    // The field stays under a note: without it the keyboard would go, and the microphone slide from under the finger.
                    ZStack(alignment: .bottom) {
                        field.allowsHitTesting(recorder.phase == .idle)
                            .accessibilityHidden(recorder.phase != .idle)
                        if recorder.phase != .idle { YapChatVoiceRecorderView(recorder: recorder, player: player) }
                    }
                    // There for as long as she answers, also beside Send: the next question may be typed meanwhile.
                    if isAnswering, recorder.phase == .idle { stopButton.transition(turn) }
                    // The finger that began a note stays on this one: it does not go while there is one.
                    Group {
                        if canSend, recorder.phase == .idle {
                            sendButton.transition(turn)
                        } else if isAnswering, recorder.phase == .idle {
                            EmptyView()
                        } else if recorder.phase == .idle || recorder.phase == .held {
                            YapChatMicButton(recorder: recorder, voice: voice) { thread.show($0) }.transition(turn)
                        }
                    }
                }
                .animation(.spring(duration: 0.22, bounce: 0.2), value: canSend)
                .animation(.spring(duration: 0.22, bounce: 0.2), value: isAnswering)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .onChange(of: thread.answering?.id) { _, id in if id != nil { isWriting = true } }
        .onChange(of: thread.editing?.id) { _, id in if id != nil { isWriting = true } }
        // What the chat puts into the field: what was kept, the words of one that is edited, nothing after Send or the lock.
        .onChange(of: thread.draft, initial: true) { _, draft in
            // Its own words coming back, with more typed since, are not put in the place of those.
            guard draft != text, draft != told else { return }
            settling?.cancel()
            (text, told) = (draft, nil)
        }
        .onChange(of: text) { _, _ in typed() }
        .onChange(of: isWriting) { _, isWriting in if !isWriting { settle() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { settle() } }
        .onDisappear(perform: settle)
        .onReceive(thread.makima?.answering ?? Self.neverAnswering) { isAnswering = $0 }
    }

    /// One symbol in the place of the other. Without motion, it fades.
    private var turn: AnyTransition { reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity) }

    // MARK: What is typed

    private func typed() {
        guard text != thread.draft else { return }
        settling?.cancel()
        // The first key and the last one that is taken out: Send and the microphone change places for the chat as well,
        // and what was kept for this chat does not come into a field that somebody has begun to write in.
        guard Self.isBlank(text) == Self.isBlank(thread.draft) else { return settle() }
        // The other end goes on seeing that somebody types.
        if canSend, !thread.isLockedNow { thread.typed() }
        settling = Task {
            try? await Task.sleep(for: Self.rest)
            if !Task.isCancelled { settle() }
        }
    }

    /// The chat has what is in the field, and keeps it. Under Privacy Lock nothing is handed on: it goes.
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

    private func send() {
        // Privacy Lock as it is saved: what the chat was last handed is not sent under it either, and the field is empty.
        guard !thread.isLockedNow else { return (text, told) = ("", nil) }
        settle()
        thread.sendText()
        // Out of the field at once, as it is out of the chat's.
        (text, told) = (thread.draft, nil)
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 0) {
            TextField(thread.makima == nil ? "Message" : "Ask Makima", text: $text, axis: .vertical)
                .lineLimit(1...6)
                .font(.yap(17, relativeTo: .body, limit: 2.6))
                .focused($isWriting)
                .padding(.vertical, 11)
                .padding(.horizontal, 16)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    // Shift-Return makes a line.
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    send()
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard thread.answering != nil || thread.editing != nil else { return .ignored }
                    leave()
                    return .handled
                }
                .accessibilityIdentifier("chat_field")
        }
        // Inside the glass: what is in it does not mind how clear the whole is.
        .opacity(recorder.phase == .idle ? 1 : 0)
        .yapChatGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: thread.editing == nil ? "arrow.up" : "checkmark").font(.system(size: 17, weight: .bold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(YapEditorialPalette.canvas)
                .frame(width: 44, height: 44)
                .background(YapEditorialPalette.ink, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(thread.editing == nil ? "Send" : "Save Changes")
        .accessibilityIdentifier("chat_send")
    }

    /// Beside Send it is the quieter of the two.
    private var stopButton: some View {
        Button {
            YapHaptics.light()
            thread.makima?.stop()
        } label: {
            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(canSend ? YapEditorialPalette.ink : YapEditorialPalette.canvas)
                .frame(width: 14, height: 14)
                .frame(width: 44, height: 44)
                .background(YapEditorialPalette.ink.opacity(canSend ? 0.12 : 1), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("chat_stop")
    }

    private func leave() {
        thread.answering = nil
        thread.stopEditing()
    }

    @ViewBuilder private var answered: some View {
        if let message = thread.editing ?? thread.answering {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1).fill(message.isMine ? YapEditorialPalette.ink : thread.contact.tint).frame(width: 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(thread.editing != nil ? "Edit" : "Reply to \(message.isMine ? "Yourself" : thread.name(of: message, name))")
                        .font(.yap(13, .semibold, relativeTo: .footnote, limit: 2))
                    Text(YapMeshWords.line(message.body, isMine: message.isMine, name: thread.name(of: message, name)).text)
                        .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(action: leave) { Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).yapChatTarget() }
                    .buttonStyle(.plain)
                    .accessibilityLabel(thread.editing != nil ? "Stop Editing" : "Don’t Reply")
            }
            .padding(.leading, 14)
            .fixedSize(horizontal: false, vertical: true)
            .yapChatGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), isInteractive: false)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat_reply_bar")
        }
    }
}
