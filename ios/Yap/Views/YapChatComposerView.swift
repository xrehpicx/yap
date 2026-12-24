import SwiftUI
import YapCore
import YapMesh

/// Under a thread: attach, the field, and the microphone, which is Send as soon as there are words.
struct YapChatComposerView: View {
    @ObservedObject var thread: YapChatThreadModel
    @ObservedObject var recorder: YapMeshVoiceRecorder
    let voice: YapChatVoiceService
    let player: YapChatPlayer
    let name: String
    /// Nil where there is nothing to attach for: to Lyla.
    let attach: (() -> Void)?
    @FocusState private var isWriting: Bool

    var body: some View {
        VStack(spacing: 6) {
            if recorder.phase == .idle { answered }
            YapChatGlassGroup {
                HStack(alignment: .bottom, spacing: 8) {
                    // The field stays under a note: without it the keyboard would go, and the microphone slide from under the finger.
                    ZStack(alignment: .bottom) {
                        field.allowsHitTesting(recorder.phase == .idle)
                            .accessibilityHidden(recorder.phase != .idle)
                        if recorder.phase != .idle { YapChatVoiceRecorderView(recorder: recorder, player: player) }
                    }
                    // The finger that began a note stays on this one: it does not go while there is one.
                    if thread.canSend, recorder.phase == .idle {
                        sendButton
                    } else if recorder.phase == .idle || recorder.phase == .held {
                        YapChatMicButton(recorder: recorder, voice: voice) { thread.show($0) }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .onChange(of: thread.answering?.id) { _, id in if id != nil { isWriting = true } }
        .onChange(of: thread.editing?.id) { _, id in if id != nil { isWriting = true } }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if let attach {
                Button(action: attach) { Image(systemName: "plus").font(.system(size: 18, weight: .medium)).yapChatTarget() }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Attach")
                    .accessibilityIdentifier("chat_attach")
            }
            TextField(thread.lyla == nil ? "Message" : "Ask Lyla", text: $thread.draft, axis: .vertical)
                .lineLimit(1...6)
                .font(.yap(17, relativeTo: .body, limit: 2.6))
                .focused($isWriting)
                .padding(.vertical, 11)
                .padding(.leading, attach == nil ? 16 : 0)
                .padding(.trailing, 14)
                .onKeyPress(keys: [.return], phases: .down) { press in
                    // Shift-Return makes a line.
                    guard !press.modifiers.contains(.shift) else { return .ignored }
                    thread.sendText()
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
        Button { thread.sendText() } label: {
            Image(systemName: thread.editing == nil ? "arrow.up" : "checkmark").font(.system(size: 17, weight: .bold))
                .foregroundStyle(YapEditorialPalette.canvas)
                .frame(width: 44, height: 44)
                .background(YapEditorialPalette.ink, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(thread.editing == nil ? "Send" : "Save Changes")
        .accessibilityIdentifier("chat_send")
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
