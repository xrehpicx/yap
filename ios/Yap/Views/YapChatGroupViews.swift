import SwiftUI
import YapCore
import YapMesh

/// A group: the first two of its people, one over the other.
struct YapChatGroupAvatar: View {
    let group: YapMeshGroup
    @ObservedObject var chats: YapChatsModel
    var size: CGFloat = 52

    var body: some View {
        // One's own face says nothing about which group it is.
        let me = chats.myID, others = group.members.filter { $0.id != me }.sorted { $0.name < $1.name }
        ZStack {
            if others.count < 2 {
                Image(systemName: "person.3.fill").font(.system(size: size * 0.32)).foregroundStyle(YapEditorialPalette.ink)
                    .frame(width: size, height: size).background(YapEditorialPalette.control, in: Circle())
            } else {
                YapChatAvatar(card: others[1].card, size: size * 0.68).offset(x: size * 0.16, y: -size * 0.16)
                YapChatAvatar(card: others[0].card, size: size * 0.68)
                    .padding(2).background(YapEditorialPalette.canvas, in: Circle()).offset(x: -size * 0.16, y: size * 0.16)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if others.contains(where: chats.isNear) {
                Circle().fill(YapEditorialPalette.accent).frame(width: size * 0.23, height: size * 0.23)
                    .padding(2).background(YapEditorialPalette.canvas, in: Circle())
            }
        }
        .accessibilityHidden(true)
    }
}

/// People to choose from. Those who were only added from a link are shown, and cannot be: nobody has made sure yet who
/// they are.
struct YapChatPeoplePicker: View {
    @ObservedObject var chats: YapChatsModel
    let people: [YapperContact]
    @Binding var chosen: Set<String>

    var body: some View {
        ForEach(people) { person in
            let isVerified = person.trust != .addedViaLink, isChosen = chosen.contains(person.id)
            Button { if isChosen { chosen.remove(person.id) } else { chosen.insert(person.id) } } label: {
                HStack(spacing: 12) {
                    YapChatContactRow(contact: person, isNearby: chats.status.linked.contains(person.id))
                    if isVerified {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                            .foregroundStyle(isChosen ? YapEditorialPalette.ink : Color.secondary)
                    } else { Text("Compare codes first").font(.yap(12, relativeTo: .caption1, limit: 2)).foregroundStyle(YapEditorialPalette.ochre) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isVerified)
            .listRowBackground(Color.clear)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            .accessibilityIdentifier("chat_group_person")
        }
    }
}

/// A new group: who is in it, and what it is called.
struct YapChatNewGroupView: View {
    @ObservedObject var chats: YapChatsModel
    @ObservedObject var yapper: YapperModel
    let done: () -> Void
    @State private var chosen: Set<String> = []
    @State private var name = ""

    private var canMake: Bool { !chosen.isEmpty && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        List {
            Section {
                TextField("Name", text: $name).font(.yap(17, relativeTo: .body, limit: 2.6)).frame(minHeight: 44)
                    .listRowBackground(YapEditorialPalette.card).accessibilityIdentifier("chat_group_name")
            } footer: {
                Text("Everybody in it carries its messages: you get them from whoever you meet first. Nobody else can read them.")
            }
            Section("People") { YapChatPeoplePicker(chats: chats, people: chats.sortedContacts(yapper.snapshot.book), chosen: $chosen) }
        }
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .navigationTitle("New Group")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Make") {
                    chats.makeGroup(name, with: yapper.snapshot.book.contacts.filter { chosen.contains($0.id) && $0.trust != .addedViaLink }.map(\.card))
                    done()
                }
                .disabled(!canMake).accessibilityIdentifier("chat_group_make")
            }
        }
    }
}

/// Adds people to a group. What was said before stays closed to them, unless that is switched on.
struct YapChatAddPeopleView: View {
    @ObservedObject var chats: YapChatsModel
    let group: YapMeshGroup
    let book: YapperBook
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []
    @State private var sharesHistory = false

    var body: some View {
        NavigationStack {
            List {
                Section { YapChatPeoplePicker(chats: chats, people: chats.sortedContacts(book).filter { group.member($0.id) == nil }, chosen: $chosen) }
                Section {
                    Toggle("Share what was said before", isOn: $sharesHistory).frame(minHeight: 44).listRowBackground(YapEditorialPalette.card)
                        .accessibilityIdentifier("chat_group_history")
                } footer: {
                    Text(sharesHistory ? "They can read everything in this group from its beginning."
                        : "They read from here on. Nothing tells them what was said before.")
                }
            }
            .scrollContentBackground(.hidden)
            .yapEditorialCanvas()
            .navigationTitle("Add People")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let cards = book.contacts.filter { chosen.contains($0.id) && $0.trust != .addedViaLink }.map(\.card), shares = sharesHistory
                        chats.attempt { try await $0.changeGroup(group.id, adding: cards, sharesHistory: shares) }
                        dismiss()
                    }
                    .disabled(chosen.isEmpty).accessibilityIdentifier("chat_group_add")
                }
            }
        }
        .onChange(of: chats.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }
}

/// Who is in a group, and what its admin can do about it. In the place of the devices of somebody.
struct YapChatGroupMembers: View {
    let group: YapMeshGroup
    @ObservedObject var chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel
    @State private var isAdding = false
    @State private var removing: YapMeshMember?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            YapEditorialSectionHeader(title: group.members.count == 1 ? "1 Person" : "\(group.members.count) People")
            VStack(spacing: 0) {
                if group.isAdmin, !group.isOver {
                    Button { isAdding = true } label: {
                        Label("Add People", systemImage: "person.badge.plus").frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("chat_group_add_people")
                    YapHairline()
                }
                ForEach(group.members.sorted { ($0.id != group.admin ? 1 : 0, $0.name) < ($1.id != group.admin ? 1 : 0, $1.name) }) { row($0) }
            }
            .font(.yap(15, relativeTo: .subheadline, limit: 2.4))
            .padding(.horizontal, 14)
            .yapEditorialCard()
        }
        .sheet(isPresented: $isAdding) { YapChatAddPeopleView(chats: chats, group: group, book: model.yapper.snapshot.book) }
        .confirmationDialog(
            "Remove \(removing.map(chats.name) ?? "") from the group?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { member in
            Button("Remove", role: .destructive) { chats.attempt { try await $0.changeGroup(group.id, removing: [member.card]) } }
        } message: { _ in Text("They keep what they have, and get nothing that is said from now on.") }
        .onChange(of: chats.isLocked) { _, isLocked in if isLocked { (isAdding, removing) = (false, nil) } }
    }

    private func row(_ member: YapMeshMember) -> some View {
        let isMe = member.id == chats.myID, isNear = chats.isNear(member)
        return HStack(spacing: 12) {
            YapChatAvatar(card: member.card, size: 36, isNearby: isNear)
            VStack(alignment: .leading, spacing: 1) {
                Text(isMe ? "You" : chats.name(member)).font(.yap(15, .medium, relativeTo: .subheadline, limit: 2.4))
                if let detail = isNear ? "nearby" : member.id == group.admin ? "Admin" : chats.contact(member.id) == nil && !isMe ? "Not in your contacts" : nil {
                    Text(detail).font(.yap(12, relativeTo: .caption1, limit: 2.4)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if group.isAdmin, !isMe, !group.isOver {
                Button { removing = member } label: { Image(systemName: "minus.circle").foregroundStyle(.secondary).yapChatTarget() }
                    .buttonStyle(.plain).accessibilityLabel("Remove \(chats.name(member))")
            }
        }
        .frame(minHeight: 52)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat_group_member")
    }
}

/// Above the messages of a group somebody was put into: before they say yes, nobody in it who is a stranger to them can
/// tell that they are near.
struct YapChatJoinBar: View {
    let group: YapMeshGroup
    @ObservedObject var chats: YapChatsModel

    var body: some View {
        let strangers = group.members.filter { $0.id != chats.myID && chats.contact($0.id) == nil }.map(\.name)
        if !group.hasJoined, !group.isOver, !strangers.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(YapMeshWords.list(Array(strangers.prefix(3)))) \(strangers.count == 1 ? "is" : "are") in this group and not in your contacts. Join, and their devices can bring you messages and tell when you’re near.")
                    .font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Join") { chats.attempt { try await $0.joinGroup(group.id) } }.buttonStyle(YapQuietActionStyle(emphasized: true)).frame(minHeight: 44)
                    .accessibilityIdentifier("chat_group_join")
            }
            .padding(.horizontal, 16).padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(YapEditorialPalette.canvas)
            .overlay(alignment: .bottom) { YapHairline() }
        }
    }
}

/// Whether screenshots are allowed. Off for every chat, and told in it when that changes.
struct YapChatScreenshotSwitch: View {
    @ObservedObject var thread: YapChatThreadModel
    let name: String

    private var canChange: Bool { thread.group.map { $0.isAdmin && !$0.isOver } ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            YapEditorialSectionHeader(title: "Screenshots")
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Allow Screenshots", isOn: Binding(get: { thread.iAllowScreenshots }, set: { thread.allowScreenshots($0) }))
                    .font(.yap(15, relativeTo: .subheadline, limit: 2.4)).frame(minHeight: 44).disabled(!canChange)
                    .accessibilityIdentifier("chat_screenshots")
                Text(words).font(.yap(13, relativeTo: .footnote, limit: 2.4)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)
            }
            .padding(.horizontal, 14)
            .yapEditorialCard()
        }
    }

    private var words: String {
        if thread.group != nil {
            return canChange ? "Everybody in the group is told when you change this." : "The admin of the group decides."
        }
        if thread.allowsScreenshots { return "You and \(name) both allow them." }
        return thread.iAllowScreenshots ? "They stay off until \(name) allows them too."
            : "Messages are left out of screenshots and recordings, and \(name) is told if you take one. Both of you have to allow them."
    }
}
