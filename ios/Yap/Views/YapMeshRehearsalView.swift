import SwiftUI
import YapCore
import YapMesh

/// A plain thread with one contact, to try the engine with. Reached from a contact, and only when Yap was
/// started with `-YapMeshRehearsal YES`.
struct YapMeshRehearsalView: View {
    @ObservedObject var mesh: YapMeshService
    @ObservedObject var yapper: YapperModel
    let contactID: String

    @State private var messages: [YapMeshMessage] = []
    @State private var draft = ""
    @State private var problem: String?
    @State private var isDeleting = false

    private var contact: YapperContact? { yapper.snapshot.book.contact(contactID) }

    var body: some View {
        Group {
            if yapper.isLocked {
                ContentUnavailableView(
                    "Chats Are Locked", systemImage: "lock.fill", description: Text("Turn off Privacy Lock to read and send."))
                    .accessibilityIdentifier("mesh_locked")
            } else if let contact {
                thread(contact)
            } else {
                ContentUnavailableView("Not a Contact Any More", systemImage: "person.slash")
            }
        }
        .navigationTitle(yapper.isLocked ? "" : contact?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: yapper.isLocked) { _, isLocked in if isLocked { letGo() } }
    }

    /// Nothing that was read or typed stays in memory.
    private func letGo() {
        messages = []
        draft = ""
        problem = nil
        isDeleting = false
    }

    private func thread(_ contact: YapperContact) -> some View {
        VStack(spacing: 0) {
            Toggle("Find Contacts Nearby", isOn: Binding(get: { mesh.isNearbyOn }, set: { mesh.setNearby($0) }))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .accessibilityIdentifier("mesh_nearby")
            Text(standing(contact)).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .accessibilityIdentifier("mesh_status")
            Divider()
            ScrollView {
                LazyVStack(spacing: 8) { ForEach(messages) { bubble($0, contact) } }.padding(16)
            }
            .defaultScrollAnchor(.bottom)
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 6)
            }
            if mesh.status.trouble == .notYours {
                Button("Delete Old Chats…", role: .destructive) { isDeleting = true }.frame(minHeight: 44)
                    .confirmationDialog("Delete the chats of your earlier Yapper ID?", isPresented: $isDeleting, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            do { try mesh.deleteAll() } catch { problem = "They couldn’t be deleted. Try again." }
                        }
                    }
            }
            composer(contact)
        }
        .yapEditorialCanvas()
        .task(id: mesh.revision) { await reload(contact) }
        .task(id: mesh.status.isOpen) { await reload(contact) }
    }

    private func bubble(_ message: YapMeshMessage, _ contact: YapperContact) -> some View {
        VStack(alignment: message.isMine ? .trailing : .leading, spacing: 3) {
            Text(words(message)).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.primary.opacity(message.isMine ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            Text([message.date.formatted(date: .omitted, time: .shortened), state(message)].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(message.isMine ? "You" : contact.name), \(words(message)), \(state(message) ?? "")")
        .accessibilityIdentifier("mesh_message")
    }

    private func composer(_ contact: YapperContact) -> some View {
        HStack(spacing: 8) {
            TextField("Message", text: $draft, axis: .vertical).lineLimit(1...6).frame(minHeight: 44)
                .accessibilityIdentifier("mesh_field")
            Button { send(contact) } label: { Image(systemName: "arrow.up").font(.body.bold()).frame(width: 44, height: 44) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("mesh_send")
        }
        .padding(.horizontal, 16)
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

    private func standing(_ contact: YapperContact) -> String {
        let status = mesh.status
        if status.trouble == .notYours { return "These chats belong to your earlier Yapper ID." }
        if status.trouble == .removed { return "This iPhone was removed from your devices." }
        if status.trouble == .unreadable { return "Chats can’t be read right now. Nothing was changed." }
        if status.wrongIdentity.contains(contact.id) { return "This isn’t the \(contact.name) you added. Nothing was sent. Ask them in person." }
        if status.needsUpdate.contains(contact.id) { return "\(contact.name)’s Yap is another version. Update Yap to keep chatting." }
        if status.linked.contains(contact.id) { return "Nearby" }
        if !mesh.isNearbyOn { return "Nearby is off. Messages wait." }
        if status.presence == .silent { return "Ghost is on. Messages wait." }
        if status.isNetworkUnavailable { return "Yap can’t look for people nearby. Allow Local Network in Settings." }
        return "Not nearby. Messages wait."
    }

    // MARK: Doing it

    private func reload(_ contact: YapperContact) async {
        guard let read = try? await mesh.messages(with: contact.card), !yapper.isLocked, !Task.isCancelled else { return }
        messages = read
        await mesh.markRead(contact.card)
    }

    private func send(_ contact: YapperContact) {
        let text = draft
        draft = ""
        problem = nil
        Task {
            do { try await mesh.send(text, to: contact.card) } catch {
                guard !yapper.isLocked else { return }
                draft = text
                problem = switch error as? YapMesh.Failure {
                case .tooManyWaiting: "Too many messages are waiting."
                case .tooLarge: "That’s too long for one message."
                default: "That couldn’t be saved. Try again."
                }
            }
        }
    }
}
