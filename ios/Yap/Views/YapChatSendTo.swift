import SwiftUI
import YapCore
import YapMesh

/// "Send To": people and groups, several at once. What the camera took is in Ambient already, and is shown as such.
struct YapChatSendToSheet: View {
    @ObservedObject var chats: YapChatsModel
    let title: String
    /// Kept in Ambient whatever is chosen here.
    var isInAmbient = false
    let make: (YapChatMediaService) async -> YapChatDraft?
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: YapChatDraft?
    @State private var isGone = false
    @State private var chosen: Set<String> = []
    @State private var caption = ""
    @State private var maySave = true
    @State private var withSound = false
    @State private var givesNames = false
    @State private var problem: String?
    @State private var isSending = false
    @State private var detent = PresentationDetent.medium

    private var isLocked: Bool { chats.isLockedForSending || model.settings.privacyLockEnabled }
    private var book: YapperBook { model.yapper.snapshot.book }
    private var groups: [YapMeshConversation] { chats.conversations.filter { $0.group.map { !$0.isOver } ?? false } }

    var body: some View {
        NavigationStack {
            Group { if isLocked { YapChatsLockedView() } else { list } }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        // What can be said about it is under the people, and there is room for both only then.
        .onChange(of: chosen.isEmpty) { _, isEmpty in if !isEmpty { withAnimation { detent = .large } } }
        .task {
            guard !isLocked else { return }
            chats.wake()
            if !model.yapper.hasLoaded { model.yapper.reload() }
            guard draft == nil, let media = chats.media else { return }
            let made = await make(media)
            // Closed, or locked, while it was being made.
            guard !Task.isCancelled, !isGone, !isLocked else {
                made?.discard()
                return
            }
            draft = made
            if made == nil { problem = "That couldn’t be read. Try another one." }
        }
        .onDisappear {
            isGone = true
            // What was sent is removed once it has gone.
            if !isSending { draft?.discard() }
        }
        .onChange(of: isLocked) { _, isLocked in if isLocked { dismiss() } }
        .accessibilityIdentifier("chat_send_to")
    }

    private var list: some View {
        List {
            if let problem { YapPeopleProblem(text: problem).listRowBackground(Color.clear) }
            Section {
                if isInAmbient {
                    row(isOn: true) {
                        Image(systemName: "waveform").font(.system(size: 17, weight: .medium)).frame(width: 44, height: 44)
                            .background(YapEditorialPalette.control, in: Circle())
                    } words: { words("My Ambient", "Saved") }
                    .accessibilityIdentifier("send_to_ambient")
                }
                ForEach(groups) { chat in
                    if let group = chat.group {
                        choice(group.key) {
                            YapChatGroupAvatar(group: group, chats: chats, size: 44)
                        } words: { words(group.name, "\(group.members.count) people", isNear: group.members.contains { $0.id != chats.myID && chats.isNear($0) }) }
                        .accessibilityIdentifier("send_to_group")
                    }
                }
                ForEach(chats.sortedContacts(book)) { contact in
                    let isNear = chats.status.linked.contains(contact.id)
                    choice(contact.id) { YapChatAvatar(card: contact.card, size: 44, isNearby: isNear) } words: {
                        words(contact.name, isNear ? "" : contact.trust.label, isNear: isNear)
                    }
                    .accessibilityIdentifier("send_to_contact")
                }
                if groups.isEmpty, book.contacts.isEmpty {
                    Text("Add somebody in Chats, and they show up here.").font(.yap(14, relativeTo: .subheadline, limit: 2.6)).foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }
            if !chosen.isEmpty { options }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            if !chosen.isEmpty {
                Button(action: send) {
                    HStack(spacing: 8) {
                        if draft == nil || isSending { ProgressView().tint(YapEditorialPalette.canvas) }
                        Text("Send to \(YapMeshWords.list(names))").lineLimit(1)
                    }
                }
                .buttonStyle(YapPrimaryButtonStyle())
                .disabled(draft == nil || isSending)
                .padding(.horizontal, YapEditorialPalette.margin).padding(.vertical, 8)
                .accessibilityIdentifier("send_to_send")
            }
        }
        .yapEditorialCanvas()
    }

    @ViewBuilder private var options: some View {
        Section {
            if draft?.meeting == nil {
                TextField("Add a caption", text: $caption, axis: .vertical).lineLimit(1...3).font(.yap(16, relativeTo: .body, limit: 2.6)).frame(minHeight: 44)
                    .accessibilityIdentifier("send_to_caption")
            } else {
                if draft?.sound != nil {
                    Picker("Send", selection: $withSound) {
                        Text("Notes and Transcript").tag(false)
                        Text("With Audio").tag(true)
                    }
                    .pickerStyle(.segmented).frame(minHeight: 44).accessibilityIdentifier("send_to_audio")
                }
                if let notice = draft?.notice {
                    Text(notice).font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if draft?.namesOthers == true { Toggle("Tell them who spoke", isOn: $givesNames).frame(minHeight: 44).accessibilityIdentifier("send_to_names") }
            }
            Toggle(draft?.meeting == nil ? "They can add it to their Ambient" : "They can save it to their Meetings", isOn: $maySave).frame(minHeight: 44)
                .accessibilityIdentifier("send_to_keep")
        } footer: {
            Text(maySave ? "A copy they keep stays with them when you take yours back." : "It stays yours, and you can take it back.")
                .font(.yap(12, relativeTo: .caption1, limit: 2.4))
        }
        .font(.yap(15, relativeTo: .subheadline, limit: 2.6))
        // The camera's own tint is white, and so is the knob of a switch.
        .tint(YapEditorialPalette.accent)
        .listRowBackground(Color.clear)
    }

    // MARK: Rows

    private func words(_ name: String, _ detail: String, isNear: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.yap(16, .medium, relativeTo: .body, limit: 3)).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
            HStack(spacing: 4) {
                if isNear { Circle().fill(YapEditorialPalette.accent).frame(width: 7, height: 7) }
                Text([isNear ? "Nearby" : "", detail].filter { !$0.isEmpty }.joined(separator: " · ")).font(.yap(13, relativeTo: .footnote, limit: 3))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func choice<Icon: View, Words: View>(_ id: String, @ViewBuilder _ icon: () -> Icon, @ViewBuilder words: () -> Words) -> some View {
        let isOn = chosen.contains(id)
        return Button { if isOn { chosen.remove(id) } else { chosen.insert(id) } } label: { row(isOn: isOn, icon, words: words) }
            .buttonStyle(.plain).listRowBackground(Color.clear).accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func row<Icon: View, Words: View>(isOn: Bool, @ViewBuilder _ icon: () -> Icon, @ViewBuilder words: () -> Words) -> some View {
        HStack(spacing: 12) {
            icon()
            words()
            Spacer(minLength: 0)
            Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 22)).foregroundStyle(isOn ? YapEditorialPalette.ink : Color.secondary)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        // Under the words, the same in every row.
        .alignmentGuide(.listRowSeparatorLeading) { _ in 56 }
        .listRowBackground(Color.clear)
    }

    // MARK: Sending

    private var addresses: [YapMeshAddress] {
        groups.filter { chosen.contains($0.peer) }.map(\.address) + chats.sortedContacts(book).filter { chosen.contains($0.id) }.map { .person($0.card) }
    }

    private var names: [String] {
        groups.filter { chosen.contains($0.peer) }.compactMap { $0.group?.name } + chats.sortedContacts(book).filter { chosen.contains($0.id) }.map(\.name)
    }

    private func send() {
        guard !isLocked, let draft, !isSending else { return }
        isSending = true
        let to = addresses, withSound = withSound && draft.sound != nil, givesNames = givesNames
        Task {
            var ready = draft
            if draft.meeting != nil {
                guard let made = await chats.media.finished(meeting: draft, withSound: withSound, givesNames: givesNames) else {
                    isSending = false
                    problem = "That couldn’t be read. Try another one."
                    return
                }
                ready = made
            } else { ready.outgoing.caption = String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000)) }
            ready.outgoing.maySave = maySave
            // Closed, or locked, while its sound was being put to it.
            guard !isLocked, !isGone else {
                ready.discard()
                return
            }
            chats.send(ready, to: to) { chats.problem = $0 }
            YapHaptics.light()
            // Not over the camera: nothing is asked there. The first message from a chat asks.
            if !isInAmbient { chats.askToNotify() }
            dismiss()
        }
    }
}

/// "Send in a Chat" for all of a meeting: its notes and its words, and its sound when that is chosen.
struct YapSendMeetingInChatButton: View {
    let entry: YapMeetingLibraryEntry
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        if model.chats.hasIdentity, !model.settings.privacyLockEnabled, !entry.isLocked, !entry.isRecording, entry.hasTranscript || !entry.notes.isEmpty {
            Button { model.chats.sharingMeeting = entry } label: { Label("Send in a Chat", systemImage: "bubble.left.and.bubble.right") }
                .accessibilityIdentifier("send_meeting_in_chat")
        }
    }
}
