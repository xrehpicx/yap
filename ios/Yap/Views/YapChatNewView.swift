import SwiftUI
import YapCore
import YapMesh

/// Whom to write to. Nothing is made until the first message.
struct YapChatNewView: View {
    @ObservedObject var chats: YapChatsModel
    @ObservedObject var yapper: YapperModel
    let chosen: (String) -> Void
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isSwapping = false

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Button { isSwapping = true } label: { row("Scan a Code", "qrcode.viewfinder") }.accessibilityIdentifier("chat_new_scan")
                    NavigationLink { YapChatNewGroupView(chats: chats, yapper: yapper) { dismiss() } } label: { row("New Group", "person.3") }
                        .accessibilityIdentifier("chat_new_group")
                    Button { model.openSettings(.yapperID); dismiss() } label: { row("My Yapper ID and Contacts", "person.crop.circle") }
                    ForEach(chats.sortedContacts(yapper.snapshot.book)) { contact in
                        Button { chosen(contact.id) } label: { YapChatContactRow(contact: contact, isNearby: chats.status.linked.contains(contact.id)) }
                            .accessibilityIdentifier("chat_new_contact")
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .yapEditorialCanvas()
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .fullScreenCover(isPresented: $isSwapping) { YapYapperSwapView(yapper: yapper, isLocked: { model.yapperLock.isLocked }) }
        .onChange(of: yapper.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    private func row(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44)
                .background(YapEditorialPalette.control, in: Circle()).accessibilityHidden(true)
            Text(title).font(.yap(16, .medium, relativeTo: .body, limit: 3))
            Spacer(minLength: 0)
        }
        .foregroundStyle(YapEditorialPalette.ink)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}
