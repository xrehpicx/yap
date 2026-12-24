import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The sheets behind My Yapper ID. All of them close when People locks.

private struct YapperSheetFrame<Content: View, Buttons: View>: View {
    @ObservedObject var yapper: YapperModel
    let title: String
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content
            if let problem = yapper.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
            HStack(spacing: 8) {
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(width: 420)
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
    }
}

struct YapperHint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// A photo to click or to drop another one on, with what can be done about it beside it.
struct YapperPhotoWell<Face: View>: View {
    @ObservedObject var yapper: YapperModel
    let hasPhoto: Bool
    let hint: String
    let onPick: (Data) -> Void
    let onRemove: () -> Void
    @ViewBuilder var face: Face
    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: choose) {
                face.overlay { if isTargeted { Circle().strokeBorder(Color.accentColor, lineWidth: 3) } }.contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(hasPhoto ? "Change Photo" : "Choose Photo")
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Button("Choose Photo…", action: choose).buttonStyle(MatteButtonStyle())
                    if hasPhoto { Button("Remove Photo", action: onRemove).buttonStyle(QuietButtonStyle()).font(.system(size: 11.5)) }
                }
                YapperHint(yapper.arePhotosHidden ? "Photos are hidden during Privacy Mute." : hint)
            }
        }
        .disabled(yapper.arePhotosHidden)
        .onDrop(of: [.fileURL, .image], isTargeted: $isTargeted, perform: drop)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Choose"
        // The Mac may have been locked while it was open.
        guard panel.runModal() == .OK, let url = panel.url, !yapper.isLocked else { return }
        take(url)
    }

    private func take(_ url: URL) {
        Task { @MainActor in
            let data = await Task.detached { YapperDesk.read(url, upTo: YapperPhoto.maxSourceBytes) }.value
            onPick(data)
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard !yapper.isLocked, !yapper.arePhotosHidden, let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async { if let url, url.isFileURL { take(url) } }
            }
        } else {
            _ = provider.loadDataRepresentation(for: .image) { data, _ in
                DispatchQueue.main.async { if let data { onPick(data) } }
            }
        }
        return true
    }
}

struct YapperEditSheet: View {
    @ObservedObject var yapper: YapperModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tagline = ""
    @State private var monogram = ""
    @State private var color = 0

    var body: some View {
        YapperSheetFrame(yapper: yapper, title: "Edit Card") {
            YapperPhotoWell(
                yapper: yapper, hasPhoto: hasPhoto, hint: "Or drop one here. It goes to your own devices, and is never in your card.",
                onPick: { data in Task { await yapper.draft(photo: data) } }, onRemove: { yapper.draftNoPhoto() }
            ) { face }
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            TextField("A line about you (optional)", text: $tagline).textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                TextField("Monogram", text: $monogram).textFieldStyle(.roundedBorder).frame(width: 90)
                ForEach(YapperCard.palette.indices, id: \.self) { index in
                    Button { color = index } label: {
                        Circle().fill(YapperCard.tint(index)).frame(width: 20, height: 20)
                            .overlay { if color == index { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Color \(index + 1)")
                    .accessibilityAddTraits(color == index ? .isSelected : [])
                }
            }
            YapperHint("Contacts see this the next time you give them your card.")
        } buttons: {
            Button("Cancel") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Save") {
                if yapper.edit(name: name, tagline: tagline, color: color, monogram: monogram) { dismiss() }
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .disabled(YapperName.name(name).isEmpty)
            .keyboardShortcut(.defaultAction)
        }
        .onAppear {
            guard let card = yapper.snapshot.card else { return }
            (name, tagline, monogram, color) = (card.name, card.tagline, card.monogram, card.color)
            yapper.dropDraft()
        }
        .onDisappear { yapper.dropDraft() }
    }

    private var hasPhoto: Bool { yapper.draft.map { $0.picture != nil } ?? (yapper.snapshot.avatar?.hash != nil) }

    /// As it will be once it is saved.
    @ViewBuilder private var face: some View {
        if let card = yapper.snapshot.card, yapper.draft == nil, hasPhoto {
            YapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 72)
        } else {
            let typed = YapperName.monogram(monogram)
            YapperFace(
                monogram: YapperMonogram(text: typed.isEmpty ? YapperName.initials(of: name) : typed, color: color, size: 72),
                picture: yapper.draft?.picture)
        }
    }
}

struct YapperKitSheet: View {
    @ObservedObject var yapper: YapperModel
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var kit: Data?
    @State private var isWorking = false

    var body: some View {
        YapperSheetFrame(yapper: yapper, title: kit == nil ? "Recovery Kit" : "Your Kit Is Ready") {
            if let kit {
                YapperHint("Keep it somewhere that isn’t this Mac, and the passphrase somewhere else again.")
                HStack(spacing: 8) {
                    Button("Save as PDF…") { save(kit) }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Copy as Text") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(YapperRecovery.text(kit), forType: .string)
                    }
                    .buttonStyle(MatteButtonStyle())
                }
                Text(passphrase).font(.system(size: 13, design: .monospaced)).textSelection(.enabled).privacySensitive()
            } else {
                HStack(spacing: 8) {
                    TextField("Passphrase", text: $passphrase).textFieldStyle(.roundedBorder).font(.system(size: 12.5, design: .monospaced))
                    Button("Suggest One") { passphrase = YapperRecovery.suggestedPassphrase() }.buttonStyle(MatteButtonStyle())
                }
                YapperHint("Write it down. Nobody can open the kit without it, and that includes you. \(YapperRecovery.minPassphraseLength) characters or more.")
            }
        } buttons: {
            Button(kit == nil ? "Cancel" : "Done") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            if kit == nil {
                Button(isWorking ? "Making It…" : "Make the Kit", action: make).buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(isWorking || !YapperRecovery.isStrong(passphrase))
            }
        }
        .onDisappear { passphrase = ""; kit = nil }
    }

    private func make() {
        isWorking = true
        let passphrase = passphrase
        Task { @MainActor in
            kit = await yapper.attemptSlowly { try $0.recoveryKit(passphrase: passphrase) }
            isWorking = false
        }
    }

    private func save(_ kit: Data) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "Yapper ID Recovery Kit.pdf"
        guard panel.runModal() == .OK, let url = panel.url, !yapper.isLocked else { return }
        do {
            try YapperKitPage.pdf(kit, name: yapper.snapshot.card?.name ?? "").write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { yapper.problem = "The kit couldn’t be saved there." }
    }
}

struct YapperRestoreSheet: View {
    @ObservedObject var yapper: YapperModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var passphrase = ""
    @State private var isWorking = false

    private var kit: Data? { YapperRecovery.kit(inText: text) }

    var body: some View {
        YapperSheetFrame(yapper: yapper, title: "Restore from a Recovery Kit") {
            TextField("Paste the kit’s text, or type what is under the code", text: $text, axis: .vertical)
                .lineLimit(3...5).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
            if !text.isEmpty, kit == nil { PeopleNote(symbol: "exclamationmark.circle", text: "That isn’t a whole recovery kit.", tint: .orange) }
            SecureField("Passphrase", text: $passphrase).textFieldStyle(.roundedBorder)
            YapperHint(yapper.snapshot.card == nil ? "The passphrase you wrote down when you made the kit."
                : "This replaces the ID on this Mac. Your contacts stay, and people who have your current card follow you to the restored one.")
        } buttons: {
            Button("Cancel") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            Button(isWorking ? "Opening It…" : "Restore", action: restore).buttonStyle(MatteButtonStyle(prominent: true))
                .disabled(isWorking || kit == nil || passphrase.isEmpty)
        }
        .onDisappear { text = ""; passphrase = "" }
    }

    private func restore() {
        guard let kit else { return }
        isWorking = true
        let passphrase = passphrase
        Task { @MainActor in
            let done: Void? = await yapper.attemptSlowly { try $0.restore(kit: kit, passphrase: passphrase) }
            isWorking = false
            if done != nil { dismiss() }
        }
    }
}

struct YapperTeamSheet: View {
    @ObservedObject var yapper: YapperModel
    /// Nil makes a new one.
    let team: YapperTeam?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members = Set<String>()

    var body: some View {
        YapperSheetFrame(yapper: yapper, title: team == nil ? "New Team" : "Edit Team") {
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(yapper.snapshot.book.sorted) { contact in
                        Toggle(isOn: Binding(
                            get: { members.contains(contact.id) },
                            set: { if $0 { members.insert(contact.id) } else { members.remove(contact.id) } }
                        )) { YapperCardLine(yapper: yapper, contact: contact) }
                            .toggleStyle(.checkbox)
                    }
                }
            }
            .frame(maxHeight: 220)
        } buttons: {
            if let team {
                Button("Delete Team") {
                    yapper.attempt { try $0.changeBook { $0.removeTeam(team.id) } }
                    dismiss()
                }
                .buttonStyle(QuietButtonStyle())
            }
            Button("Cancel") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            Button("Save") {
                let saved = yapper.attempt { try $0.changeBook { try $0.saveTeam(team?.id, name: name, members: Array(members)) } }
                if saved != nil { dismiss() }
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .disabled(YapperName.name(name).isEmpty)
        }
        .onAppear {
            guard let team else { return }
            name = team.name
            members = Set(team.members)
        }
    }
}

// MARK: - One contact

struct YapperContactPage: View {
    @ObservedObject var store: AppStore
    @ObservedObject var yapper: YapperModel
    let contact: YapperContact
    let people: [QuickSortDesk.Person]
    let onRemoved: () -> Void
    @State private var isRemoving = false

    private var linked: QuickSortDesk.Person? {
        people.first { $0.entry.linkedYapperID.map(contact.allIDs.contains) == true }
    }

    var body: some View {
        HStack(spacing: 12) {
            YapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(contact.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text([contact.card.tagline, contact.trust.label].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 6)
            YapperBadgeView(badge: contact.card.badge, size: 36)
        }
        if let mesh = store.mesh { MeshRehearsalView(mesh: mesh, yapper: yapper, contact: contact) }
        if let code = try? yapper.vault.safetyCode(with: contact) {
            PeopleCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Safety Code").font(.system(size: 12.5, weight: .semibold))
                    Text(code).font(.system(size: 17, design: .monospaced)).textSelection(.enabled)
                    YapperHint("Open each other’s contact side by side. The same numbers on both mean that nobody is in between.")
                    if contact.trust == .verifiedInPerson {
                        Button("It Doesn’t Match Any More") { verify(false) }.buttonStyle(MatteButtonStyle())
                    } else {
                        Button("It’s the Same on Their Screen") { verify(true) }.buttonStyle(MatteButtonStyle())
                    }
                }
            }
        }
        PeopleCard {
            YapperPhotoWell(
                yapper: yapper, hasPhoto: contact.avatar?.hash != nil,
                hint: "A photo of your own for \(contact.name). They aren’t told, and it stays on your devices.",
                onPick: { data in Task { await yapper.setPhoto(data, ofContact: contact.id) } },
                onRemove: { Task { await yapper.setPhoto(nil, ofContact: contact.id) } }
            ) { YapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 56) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        PeopleCard {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Person in People & Voices").font(.system(size: 12.5, weight: .semibold))
                    YapperHint("Says whose voice in your meetings this is. Only this Mac knows.")
                }
                Spacer(minLength: 8)
                Picker("Person", selection: Binding(get: { linked?.id }, set: link)) {
                    Text("Nobody").tag(String?.none)
                    ForEach(people) { Text($0.name).tag(String?.some($0.id)) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        Button("Remove \(contact.name)…") { isRemoving = true }
            .buttonStyle(QuietButtonStyle())
            .font(.system(size: 11.5))
            .confirmationDialog("Remove \(contact.name)?", isPresented: $isRemoving) {
                Button("Remove", role: .destructive) {
                    link(nil)
                    yapper.attempt { try $0.changeBook { $0.remove(contact.id) } }
                    onRemoved()
                }
            } message: { Text("They aren’t told.") }
    }

    private func verify(_ isSame: Bool) {
        yapper.attempt { try $0.changeBook { try $0.setVerified(isSame, contact.id) } }
    }

    private func link(_ profile: String?) {
        guard let target = profile ?? linked?.id else { return }
        do {
            try SpeakerVoiceprintStore.linkYapperID(profile == nil ? nil : contact.id, toProfile: target, known: contact.allIDs)
            store.peopleVoices.reload()
        } catch { yapper.problem = "That couldn’t be saved. Try again." }
    }
}
