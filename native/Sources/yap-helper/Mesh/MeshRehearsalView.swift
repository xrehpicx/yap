import SwiftUI

/// A plain thread with one contact, to try the engine with. On a contact's page, and only when Yap was
/// started with `-YapMeshRehearsal YES`. `PeopleHubView` shows that page only while People is unlocked.
struct MeshRehearsalView: View {
    @ObservedObject var mesh: MeshDesk
    @ObservedObject var yapper: YapperModel
    let contact: YapperContact

    @State private var messages: [YapMeshMessage] = []
    @State private var draft = ""
    @State private var problem: String?
    @State private var isDeleting = false

    var body: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Chat (Rehearsal)").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Toggle("Find Contacts Nearby", isOn: Binding(get: { mesh.isNearbyOn }, set: { mesh.setNearby($0) }))
                        .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11.5))
                }
                YapperHint(standing)
                ScrollView {
                    LazyVStack(spacing: 6) { ForEach(messages) { bubble($0) } }
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 220)
                if let problem { YapperHint(problem) }
                if mesh.status.trouble == .notYours {
                    Button("Delete Old Chats…") { isDeleting = true }.buttonStyle(MatteButtonStyle())
                        .confirmationDialog("Delete the chats of your earlier Yapper ID?", isPresented: $isDeleting) {
                            Button("Delete", role: .destructive) {
                                do { try mesh.deleteAll() } catch { problem = "They couldn’t be deleted. Try again." }
                            }
                        }
                }
                HStack {
                    TextField("Message", text: $draft).textFieldStyle(.roundedBorder).onSubmit(send)
                    Button("Send", action: send).buttonStyle(MatteButtonStyle())
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .task(id: mesh.revision) { await reload() }
        .task(id: mesh.status.isOpen) { await reload() }
        .onChange(of: yapper.isLocked) { _, isLocked in
            guard isLocked else { return }
            messages = []
            draft = ""
            problem = nil
        }
    }

    private func bubble(_ message: YapMeshMessage) -> some View {
        VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
            Text(words(message)).font(.system(size: 13)).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.primary.opacity(message.isMine ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text([message.date.formatted(date: .omitted, time: .shortened), state(message)].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(message.isMine ? "You" : contact.name), \(words(message)), \(state(message) ?? "")")
    }

    // MARK: Words

    private func words(_ message: YapMeshMessage) -> String {
        if case .text(let text) = message.body { return text }
        return "Update Yap to see this."
    }

    private func state(_ message: YapMeshMessage) -> String? {
        switch message.state {
        case nil: return nil
        case .waiting(on: .here): return "Waiting"
        case .waiting(on: .ownDevice): return "Waiting on your other device"
        case .delivered(let kind, _): return "Delivered · \(kind.label)"
        case .notSent: return "Not sent"
        }
    }

    private var standing: String {
        let status = mesh.status
        if status.trouble == .notYours { return "These chats belong to your earlier Yapper ID." }
        if status.trouble == .removed { return "This Mac was removed from your devices." }
        if status.trouble == .unreadable { return "Chats can’t be read right now. Nothing was changed." }
        if status.wrongIdentity.contains(contact.id) { return "This isn’t the \(contact.name) you added. Nothing was sent. Ask them in person." }
        if status.needsUpdate.contains(contact.id) { return "\(contact.name)’s Yap is another version. Update Yap to keep chatting." }
        if status.linked.contains(contact.id) { return "Nearby" }
        if !mesh.isNearbyOn { return "Nearby is off. Messages wait." }
        if status.presence == .silent { return "Ghost is on. Messages wait." }
        if status.isNetworkUnavailable { return "Yap can’t look for people nearby. Allow Local Network in System Settings." }
        return "Not nearby. Messages wait."
    }

    // MARK: Doing it

    private func reload() async {
        guard let read = try? await mesh.messages(with: contact.card), !yapper.isLocked, !Task.isCancelled else { return }
        messages = read
        await mesh.markRead(contact.card)
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        problem = nil
        Task { @MainActor in
            do { try await mesh.send(text, to: contact.card) } catch {
                guard !yapper.isLocked else { return }
                draft = text
                switch error as? YapMesh.Failure {
                case .tooManyWaiting: problem = "Too many messages are waiting."
                case .tooLarge: problem = "That’s too long for one message."
                default: problem = "That couldn’t be saved. Try again."
                }
            }
        }
    }
}
