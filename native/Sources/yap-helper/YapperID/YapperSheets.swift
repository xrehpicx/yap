import AppKit
import Combine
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

/// Gets a photo from a file that is chosen or dropped. The locks are asked afresh at every step: before
/// the panel opens, when it closes, before anything is read, and before it is handed on. When one comes on
/// the panel closes, and whatever is still on its way is for nobody, also once the lock is off again.
@MainActor
final class YapperPhotoPicker: ObservableObject {
    /// Shows a panel and says what was chosen, or nil. What it returns closes the panel.
    var present: (@escaping (URL?) -> Void) -> () -> Void = YapperPhotoPicker.openPanel
    var read: @Sendable (URL) -> Data = { YapperDesk.read($0, upTo: YapperPhoto.maxSourceBytes) }

    private var closePanel: (() -> Void)?
    private var work: Task<Void, Never>?
    private var loading: Progress?
    private var watch: AnyCancellable?
    /// Goes up with every photo that is asked for, and when nobody is to get one any more.
    private var round = 0

    func choose(for yapper: YapperModel, _ onPick: @escaping (Data) -> Void) {
        // One that is open already, and maybe behind another window, makes room for the new one.
        guard yapper.arePhotosOpen else { return }
        let round = begin(for: yapper)
        closePanel = present { [weak self] url in
            guard let self, round == self.round else { return }
            closePanel = nil
            guard let url else { return stop() }
            take(url, for: yapper, round, onPick)
        }
    }

    func drop(_ providers: [NSItemProvider], for yapper: YapperModel, _ onPick: @escaping (Data) -> Void) -> Bool {
        guard yapper.arePhotosOpen, let provider = providers.first else { return false }
        let round = begin(for: yapper)
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            loading = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                DispatchQueue.main.async {
                    guard let self, let url, url.isFileURL else { return }
                    self.take(url, for: yapper, round, onPick)
                }
            }
        } else {
            loading = provider.loadDataRepresentation(for: .image) { [weak self] data, _ in
                DispatchQueue.main.async {
                    guard let self, let data else { return }
                    self.give(data, for: yapper, round, onPick)
                }
            }
        }
        return true
    }

    /// The well is gone, or a lock came on.
    func stop() {
        round += 1
        watch = nil
        work?.cancel()
        work = nil
        loading?.cancel()
        loading = nil
        let close = closePanel
        // First, or the panel would say that it was closed to somebody who still listens.
        closePanel = nil
        close?()
    }

    private func begin(for yapper: YapperModel) -> Int {
        stop()
        // By itself, and not through the view: that one may be taken down before it hears of it.
        watch = yapper.$isLocked.combineLatest(yapper.$arePhotosHidden).sink { [weak self] locked, hidden in
            guard locked || hidden else { return }
            MainActor.assumeIsolated { self?.stop() }
        }
        return round
    }

    private func take(_ url: URL, for yapper: YapperModel, _ round: Int, _ onPick: @escaping (Data) -> Void) {
        guard round == self.round, yapper.arePhotosOpen else { return }
        let vault = yapper.vault, read = read
        work = Task { [weak self] in
            let data = await Task.detached { vault.arePhotosOpen ? read(url) : nil }.value
            guard !Task.isCancelled, let data else { return }
            self?.give(data, for: yapper, round, onPick)
        }
    }

    private func give(_ data: Data, for yapper: YapperModel, _ round: Int, _ onPick: (Data) -> Void) {
        guard round == self.round, yapper.arePhotosOpen else { return }
        onPick(data)
    }

    private static func openPanel(_ onDone: @escaping (URL?) -> Void) -> () -> Void {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Choose"
        // Not `runModal`: that would hold up whoever wants to close it.
        panel.begin { onDone($0 == .OK ? panel.url : nil) }
        return { panel.cancel(nil) }
    }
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
    @StateObject private var picker = YapperPhotoPicker()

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
        .onDrop(of: [.fileURL, .image], isTargeted: $isTargeted) { picker.drop($0, for: yapper, onPick) }
        .onDisappear { picker.stop() }
    }

    private func choose() { picker.choose(for: yapper, onPick) }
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
                Task { if await yapper.edit(name: name, tagline: tagline, color: color, monogram: monogram) { dismiss() } }
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .disabled(yapper.isSaving || YapperName.name(name).isEmpty)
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
                picture: yapper.draftPicture)
        }
    }
}

struct YapperKitSheet: View {
    @ObservedObject var yapper: YapperModel
    /// "Restore from a Recovery Kit…": the same button holds both. Nil where there is nothing to restore over.
    var onRestore: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var kit: Data?
    @State private var isWorking = false

    var body: some View {
        YapperSheetFrame(yapper: yapper, title: kit == nil ? "Recovery Kit" : "Your Kit Is Ready") {
            step("1 Passphrase")
            if kit != nil {
                Text(passphrase).font(.system(size: 13, design: .monospaced)).textSelection(.enabled).privacySensitive()
                YapperHint("Keep it somewhere else.")
            } else {
                HStack(spacing: 8) {
                    TextField("Passphrase", text: $passphrase).textFieldStyle(.roundedBorder).font(.system(size: 12.5, design: .monospaced))
                    Button("Suggest Another") { passphrase = YapperRecovery.suggestedPassphrase() }.buttonStyle(MatteButtonStyle())
                }
                YapperHint("Write it down, or type your own: \(YapperRecovery.minPassphraseLength) characters or more. Nobody can open the kit without it, and that includes you.")
            }
            step("2 Save the kit")
            if let kit {
                HStack(spacing: 8) {
                    Button("Save or Print the Kit…") { save(kit) }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Copy as Text") {
                        guard !yapper.isLocked else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(YapperRecovery.text(kit), forType: .string)
                    }
                    .buttonStyle(MatteButtonStyle())
                }
                YapperHint("Keep it somewhere that isn’t this Mac.")
            } else {
                YapperHint("A page with a code on it. It brings your Yapper ID back when every device is gone.")
                if let onRestore {
                    Button("Restore from a Recovery Kit…") {
                        onRestore()
                        dismiss()
                    }
                    .buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
            }
        } buttons: {
            Button(kit == nil ? "Cancel" : "Done") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            if kit == nil {
                Button(isWorking ? "Making It…" : "Make the Kit", action: make).buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(isWorking || !YapperRecovery.isStrong(passphrase))
            }
        }
        // One is there to start with: most people keep it.
        .onAppear { if passphrase.isEmpty, !yapper.isLocked { passphrase = YapperRecovery.suggestedPassphrase() } }
        .onDisappear { passphrase = ""; kit = nil }
    }

    private func step(_ title: String) -> some View {
        Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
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
                : "This replaces the ID on this Mac. Your contacts stay.")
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

    /// Somebody with their name, whom the user has not said no to.
    private var suggested: QuickSortDesk.Person? {
        guard linked == nil,
              let id = YapperVoiceLinks.suggestions(people, in: yapper.snapshot.book).first(where: { $0.contactID == contact.id })?.personID
        else { return nil }
        return people.first { $0.id == id }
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
        Button {
            store.selectedTab = .chats
            store.mesh.wake()
            store.chats.open(contact.id)
        } label: { Label("Message", systemImage: "bubble.left") }
            .buttonStyle(MatteButtonStyle())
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
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Person in People & Voices").font(.system(size: 12.5, weight: .semibold))
                        YapperHint("Says whose voice in your meetings this is. It syncs to your own devices, sealed, and to nobody else.")
                    }
                    Spacer(minLength: 8)
                    // Nobody until the user says who: the one that is suggested is offered below, and can be
                    // chosen here. Only those with a voice, and the one that is linked whatever it has.
                    Picker("Person", selection: Binding(get: { linked?.id }, set: link)) {
                        Text("Nobody").tag(String?.none)
                        ForEach(people.filter { $0.entry.hasVoiceprint || $0.id == linked?.id }) { Text($0.name).tag(String?.some($0.id)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if let suggested {
                    HStack(spacing: 8) {
                        Text("Suggested: \(suggested.name)").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Button("Link") { link(suggested.id) }.buttonStyle(MatteButtonStyle())
                        Button("Not Them") {
                            YapperVoiceLinks.dismiss(.init(personID: suggested.id, contactID: contact.id))
                            store.peopleVoices.reload()
                        }
                        .buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                    }
                }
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
        do {
            if let profile {
                try YapperVoiceLinks.link(profile, to: contact, in: yapper)
            } else {
                try YapperVoiceLinks.unlink(contact, from: linked?.id, in: yapper)
            }
            store.peopleVoices.reload()
        } catch { yapper.problem = "That couldn’t be saved. Try again." }
    }
}
