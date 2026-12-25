import SwiftUI

/// Who it is, what is shared and which devices are theirs, at the right of the window.
struct ChatInfoView: View {
    @ObservedObject var thread: ChatThreadModel
    @ObservedObject var model: ChatsModel
    @ObservedObject var desk: MeshDesk
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.yapTabVisibility) private var tab
    @State private var media: [YapMeshMessage] = []
    @State private var showsCodes = false

    @State private var isLeaving = false
    @State private var isRenaming = false
    @State private var newName = ""

    private var id: String { thread.address.key }
    private var group: YapMeshGroup? { desk.group(id) ?? thread.group }
    private var contact: YapperContact? { group == nil ? desk.contact(id) : nil }
    private var chat: YapMeshConversation? { desk.conversation(id) }
    private var name: String { group?.name ?? contact?.name ?? thread.contact.name }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Spacer()
                    Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24) }
                        .buttonStyle(.plain).accessibilityLabel("Close Chat Info")
                }
                if let group { ChatGroupAvatar(group: group, desk: desk, size: 72) } else {
                    ChatAvatar(card: contact?.card ?? thread.contact, size: 72, isNearby: desk.status.linked.contains(id))
                        .overlay(alignment: .topTrailing) { YapperBadgeView(badge: thread.contact.badge, size: 20).offset(x: 8) }
                }
                VStack(spacing: 2) {
                    Text(name).font(.system(size: 16, weight: .semibold)).multilineTextAlignment(.center)
                    if let contact { Text(contact.trust.label).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                }
                HStack(spacing: 8) {
                    if contact != nil { Button("Codes") { showsCodes.toggle() }.buttonStyle(MatteButtonStyle()) }
                    if let chat {
                        Button(chat.isMuted ? "Unmute" : "Mute") { desk.attempt { try await $0.setMuted(chat.id, !chat.isMuted) } }.buttonStyle(MatteButtonStyle())
                    }
                }
                if let group, !group.isOver {
                    HStack(spacing: 8) {
                        if group.isAdmin { Button("Rename…") { (newName, isRenaming) = (group.name, true) }.buttonStyle(MatteButtonStyle()) }
                        Button(group.isAdmin ? "End Group…" : "Leave…") { isLeaving = true }.buttonStyle(MatteButtonStyle())
                    }
                }
                if showsCodes { codes }
                ChatScreenshotSwitch(thread: thread, name: name)
                if let group { ChatGroupMembers(group: group, desk: desk) } else { section("Their Devices") {
                    if thread.devices.isEmpty { YapperHint("Known once you’ve been near each other.") }
                    ForEach(thread.devices) { device in
                        HStack {
                            Image(systemName: device.kind == .mac ? "laptopcomputer" : device.kind == .iPad ? "ipad" : "iphone").frame(width: 18)
                            Text(YapMeshWords.device(device.kind))
                            Spacer(minLength: 4)
                            Text(desk.status.linkedDevices.contains(device.id) ? "here now" : device.lastLink.map { "last here \(YapMeshWords.day($0))" } ?? "not here yet")
                                .foregroundStyle(.secondary)
                        }
                        .font(.system(size: 12))
                    }
                } }
                section("Shared") {
                    if media.isEmpty { YapperHint("Nothing here. What is taken back or expired is gone from here too.") }
                    ForEach(media.prefix(30)) { message in
                        let line = YapMeshWords.line(message.body, isMine: message.isMine, name: thread.name(of: message, name))
                        HStack(spacing: 6) {
                            if let symbol = line.symbol { Image(systemName: symbol).frame(width: 18) }
                            Text(line.text).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(YapMeshWords.row(message.date)).foregroundStyle(.secondary)
                        }
                        .font(.system(size: 12))
                    }
                }
                if group == nil { YapperHint("Your Mac is always on. A message for \(name) can rest on it, sealed, until the two of you meet.") }
            }
            .padding(14)
        }
        .frame(maxHeight: .infinity)
        .tabAwareChatShield(!thread.allowsScreenshots, visibility: tab)
        .confirmationDialog(group?.isAdmin == true ? "End “\(name)” for everybody?" : "Leave “\(name)”?", isPresented: $isLeaving) {
            Button(group?.isAdmin == true ? "End Group" : "Leave", role: .destructive) {
                if let group { desk.attempt { try await $0.leaveGroup(group.id) } }
            }
        } message: { Text("What was said stays here. Nothing more comes.") }
        .alert("Rename Group", isPresented: $isRenaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { if let group { desk.attempt { [newName] in try await $0.changeGroup(group.id, name: newName) } } }
        }
        .task(id: desk.revision) {
            guard let read = try? await desk.engine.media(in: thread.address), !desk.isLocked else { return }
            media = read.reversed()
        }
    }

    private var codes: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                if let contact, let digits = try? desk.yapper.vault.safetyCode(with: contact) {
                    Text(digits).font(.system(size: 13, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity)
                    YapperHint("Read these out. If \(name) sees the same numbers, nobody is in between.")
                    Button(contact.trust == .verifiedInPerson ? "They Don’t Match Any More" : "They Match") {
                        desk.yapper.attempt { try $0.changeBook { try $0.setVerified(contact.trust != .verifiedInPerson, contact.id) } }
                    }
                    .buttonStyle(MatteButtonStyle(prominent: contact.trust != .verifiedInPerson))
                }
            }
        }
    }

    private func section<Inner: View>(_ title: String, @ViewBuilder _ inner: () -> Inner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            inner()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
