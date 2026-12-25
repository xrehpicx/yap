import SwiftUI

struct ChatGroupAvatar: View {
    let group: YapMeshGroup
    @ObservedObject var desk: MeshDesk
    var size: CGFloat = 36

    var body: some View {
        let others = group.members.filter { $0.id != desk.myID }.sorted { $0.name < $1.name }
        ZStack {
            if others.count < 2 {
                Image(systemName: "person.3.fill").font(.system(size: size * 0.3)).frame(width: size, height: size).background(Circle().fill(.quaternary))
            } else {
                ChatAvatar(card: others[1].card, size: size * 0.68).offset(x: size * 0.16, y: -size * 0.16)
                ChatAvatar(card: others[0].card, size: size * 0.68)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)).offset(x: -size * 0.14, y: size * 0.14)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if others.contains(where: desk.isNear) {
                Circle().fill(Palette.accent).frame(width: size * 0.24, height: size * 0.24)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
            }
        }
        .accessibilityHidden(true)
    }
}

/// People to choose from. Those only added from a link cannot be: nobody has made sure yet who they are.
struct ChatPeoplePicker: View {
    @ObservedObject var desk: MeshDesk
    let people: [YapperContact]
    @Binding var chosen: Set<String>

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(people) { person in
                    let isVerified = person.trust != .addedViaLink
                    Toggle(isOn: Binding(get: { chosen.contains(person.id) }, set: { if $0 { chosen.insert(person.id) } else { chosen.remove(person.id) } })) {
                        HStack(spacing: 8) {
                            ChatAvatar(card: person.card, size: 26, isNearby: desk.status.linked.contains(person.id))
                            Text(person.name).font(.system(size: 13)).lineLimit(1)
                            Spacer(minLength: 0)
                            if !isVerified { Text("Compare codes first").font(.system(size: 11)).foregroundStyle(.secondary) }
                        }
                    }
                    .toggleStyle(.checkbox).disabled(!isVerified).padding(.vertical, 4)
                }
                if people.isEmpty { YapperHint("Nobody else yet. Add somebody in People → My Yapper ID.").padding(10) }
            }
        }
    }
}

/// A new group, or more people for one.
struct ChatGroupSheet: View {
    @ObservedObject var desk: MeshDesk
    /// Nil for a new one.
    let group: YapMeshGroup?
    let made: (String) -> Void
    let close: () -> Void
    @State private var name = ""
    @State private var chosen: Set<String> = []
    @State private var sharesHistory = false

    private var people: [YapperContact] { desk.yapper.snapshot.book.sorted.filter { group?.member($0.id) == nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(group == nil ? "New Group" : "Add People").font(.system(size: 13, weight: .semibold))
            if group == nil { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }
            ChatPeoplePicker(desk: desk, people: people, chosen: $chosen).frame(height: 200)
            if group == nil {
                YapperHint("Everybody in it carries its messages: you get them from whoever you meet first. Nobody else can read them.")
            } else {
                Toggle("Share what was said before", isOn: $sharesHistory).font(.system(size: 12))
                YapperHint(sharesHistory ? "They can read everything in this group from its beginning."
                    : "They read from here on. Nothing tells them what was said before.")
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button(group == nil ? "Make" : "Add", action: act).buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty || group == nil && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18).frame(width: 360)
        .onChange(of: desk.isLocked) { _, isLocked in if isLocked { close() } }
    }

    private func act() {
        let cards = people.filter { chosen.contains($0.id) && $0.trust != .addedViaLink }.map(\.card), name = name, shares = sharesHistory, made = made
        if let group { desk.attempt { try await $0.changeGroup(group.id, adding: cards, sharesHistory: shares) } } else {
            desk.attempt { engine in
                let id = try await engine.makeGroup(name, with: cards)
                await MainActor.run { made(YapMeshGroup.key(id)) }
            }
        }
        close()
    }
}

/// Who is in it, and what its admin can do about that.
struct ChatGroupMembers: View {
    let group: YapMeshGroup
    @ObservedObject var desk: MeshDesk
    @State private var isAdding = false
    @State private var removing: YapMeshMember?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(group.members.count) People").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if group.isAdmin, !group.isOver { Button("Add…") { isAdding = true }.buttonStyle(QuietButtonStyle()) }
            }
            ForEach(group.members.sorted { ($0.id != group.admin ? 1 : 0, $0.name) < ($1.id != group.admin ? 1 : 0, $1.name) }) { member in
                let isMe = member.id == desk.myID
                HStack(spacing: 8) {
                    ChatAvatar(card: member.card, size: 24, isNearby: desk.isNear(member))
                    Text(isMe ? "You" : desk.name(member)).font(.system(size: 12.5)).lineLimit(1)
                    Spacer(minLength: 4)
                    if member.id == group.admin { Text("Admin").font(.system(size: 11)).foregroundStyle(.secondary) }
                    if group.isAdmin, !isMe, !group.isOver {
                        Button { removing = member } label: { Image(systemName: "minus.circle").frame(width: 24, height: 24) }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove \(desk.name(member))")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $isAdding) { ChatGroupSheet(desk: desk, group: group, made: { _ in }) { isAdding = false } }
        .confirmationDialog(
            "Remove \(removing.map(desk.name) ?? "") from the group?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { member in
            Button("Remove", role: .destructive) { desk.attempt { try await $0.changeGroup(group.id, removing: [member.card]) } }
        } message: { _ in Text("They keep what they have, and get nothing that is said from now on.") }
    }
}

struct ChatScreenshotSwitch: View {
    @ObservedObject var thread: ChatThreadModel
    let name: String

    private var canChange: Bool { thread.group.map { $0.isAdmin && !$0.isOver } ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Allow Screenshots", isOn: Binding(get: { thread.iAllowScreenshots }, set: { thread.allowScreenshots($0) }))
                .font(.system(size: 12.5)).toggleStyle(.switch).controlSize(.small).disabled(!canChange)
            YapperHint(words)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var words: String {
        let autoRefreshes = ChatShield.Windows.canProtectAgain || ChatShield.Windows.shared.onNeedsFreshUnprotectedWindow != nil
        let again = autoRefreshes ? "" : " Close this window and open it again to take one."
        if thread.group != nil, thread.allowsScreenshots, !again.isEmpty { return "Everybody in the group may take them.\(again)" }
        if thread.group == nil, thread.allowsScreenshots { return "You and \(name) both allow them.\(again)" }
        if thread.group != nil { return canChange ? "Everybody in the group is told when you change this." : "The admin of the group decides." }
        return thread.iAllowScreenshots ? "They stay off until \(name) allows them too."
            : "This window is left out of screenshots and shared screens. Both of you have to allow them."
    }
}
