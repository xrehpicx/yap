import SwiftUI
import UniformTypeIdentifiers
import YapCore

// The pages and sheets behind My Yapper ID. All of them are taken down when Privacy Lock comes on.

// MARK: - Editing

struct YapYapperEditView: View {
    @ObservedObject var yapper: YapperModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tagline = ""
    @State private var monogram = ""
    @State private var color = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name).accessibilityIdentifier("yapper_edit_name")
                    TextField("A line about you (optional)", text: $tagline).accessibilityIdentifier("yapper_edit_tagline")
                    TextField("Monogram", text: $monogram).textInputAutocapitalization(.characters)
                } footer: {
                    Text("Contacts see this the next time you give them your card.")
                }
                Section("Colour") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 44)), count: 4), spacing: 8) {
                        ForEach(YapperCard.palette.indices, id: \.self) { index in
                            let value = YapperCard.palette[index]
                            Button { color = index } label: {
                                Circle()
                                    .fill(Color(
                                        red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
                                        blue: Double(value & 0xFF) / 255))
                                    .frame(width: 32, height: 32)
                                    .overlay { if color == index { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white) } }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Colour \(index + 1)")
                            .accessibilityAddTraits(color == index ? .isSelected : [])
                        }
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Edit Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let saved: Void? = yapper.attempt { try $0.edit(name: name, tagline: tagline, color: color, monogram: monogram) }
                        if saved != nil { dismiss() }
                    }
                    .disabled(YapperName.name(name).isEmpty)
                    .accessibilityIdentifier("yapper_edit_save")
                }
            }
        }
        .onAppear {
            guard let card = yapper.snapshot.card else { return }
            (name, tagline, monogram, color) = (card.name, card.tagline, card.monogram, card.color)
        }
    }
}

// MARK: - Recovery

struct YapYapperKitView: View {
    @ObservedObject var yapper: YapperModel
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var kit: Data?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                if let kit {
                    Section {
                        ShareLink(
                            item: YapYapperKitPage(kit: kit, name: yapper.snapshot.card?.name ?? ""),
                            preview: SharePreview("Yapper ID Recovery Kit", image: Image(systemName: "doc.text"))
                        ) { Label("Print or Save the Kit", systemImage: "printer") }
                            .accessibilityIdentifier("yapper_kit_share")
                        ShareLink(item: YapperRecovery.text(kit)) { Label("Send the Kit as Text", systemImage: "text.alignleft") }
                    } header: {
                        Text("Your Kit Is Ready")
                    } footer: {
                        Text("Keep it somewhere that isn’t this iPhone, and the passphrase somewhere else again.")
                    }
                    Section("Passphrase") {
                        Text(passphrase).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                    }
                } else {
                    Section {
                        TextField("Passphrase", text: $passphrase)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .accessibilityIdentifier("yapper_kit_passphrase")
                        Button("Suggest One") { passphrase = YapperRecovery.suggestedPassphrase() }
                            .accessibilityIdentifier("yapper_kit_suggest")
                    } footer: {
                        Text("Write it down. Nobody can open the kit without it, and that includes you. \(YapperRecovery.minPassphraseLength) characters or more.")
                    }
                    Section {
                        Button(isWorking ? "Making It…" : "Make the Kit") { make() }
                            .disabled(isWorking || !YapperRecovery.isStrong(passphrase))
                            .accessibilityIdentifier("yapper_kit_make")
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Recovery Kit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onChange(of: yapper.isLocked) { _, locked in if locked { forget() } }
        .onDisappear(perform: forget)
    }

    private func forget() {
        passphrase = ""
        kit = nil
    }

    private func make() {
        isWorking = true
        let passphrase = passphrase
        Task {
            kit = await yapper.attemptSlowly { try $0.recoveryKit(passphrase: passphrase) }
            isWorking = false
        }
    }
}

struct YapYapperRestoreView: View {
    @ObservedObject var yapper: YapperModel
    let isLocked: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var kit: Data?
    @State private var passphrase = ""
    @State private var isScanning = false
    @State private var isImporting = false
    @State private var isWorking = false
    @State private var isNotAKit = false

    var body: some View {
        NavigationStack {
            Form {
                if kit == nil {
                    Section {
                        if isScanning {
                            YapYapperScanner(isLocked: isLocked) { take($0) }
                                .aspectRatio(1, contentMode: .fit)
                                .listRowInsets(EdgeInsets())
                        } else {
                            Button { isScanning = true } label: { Label("Scan the Code", systemImage: "qrcode.viewfinder") }
                        }
                        Button { isImporting = true } label: { Label("Choose a Text File", systemImage: "folder") }
                        PasteButton(payloadType: String.self) { texts in
                            let text = texts.first ?? ""
                            DispatchQueue.main.async { if !take(text) { isNotAKit = true } }
                        }
                        .accessibilityIdentifier("yapper_restore_paste")
                    } footer: {
                        Text(isNotAKit ? "That isn’t a recovery kit." : "Scan the code on the page you printed, or paste the kit’s text.")
                    }
                } else {
                    Section {
                        SecureField("Passphrase", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("yapper_restore_passphrase")
                        Button(isWorking ? "Opening It…" : "Restore") { restore() }
                            .disabled(isWorking || passphrase.isEmpty)
                            .accessibilityIdentifier("yapper_restore_go")
                    } footer: {
                        Text(yapper.snapshot.card == nil
                            ? "The passphrase you wrote down when you made the kit."
                            : "This replaces the ID on this iPhone. Your contacts stay, and people who have your current card follow you to the restored one.")
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Restore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.plainText, .text]) { result in
            guard case .success(let url) = result else { return }
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            let data = (try? FileHandle(forReadingFrom: url)).flatMap { file -> Data? in
                defer { try? file.close() }
                return try? file.read(upToCount: 16_384)
            } ?? Data()
            isNotAKit = !take(String(decoding: data, as: UTF8.self))
        }
        .onDisappear {
            passphrase = ""
            kit = nil
        }
    }

    private func take(_ text: String) -> Bool {
        guard let found = YapperRecovery.kit(inText: text) else { return false }
        kit = found
        isScanning = false
        isNotAKit = false
        return true
    }

    private func restore() {
        guard let kit else { return }
        isWorking = true
        let passphrase = passphrase
        Task {
            let done: Void? = await yapper.attemptSlowly { try $0.restore(kit: kit, passphrase: passphrase) }
            isWorking = false
            if done != nil { dismiss() }
        }
    }
}

// MARK: - The paired Mac

/// One ID on both. Asked for here, and approved at the Mac, with the same four digits on each.
struct YapYapperHandoffView: View {
    @ObservedObject var yapper: YapperModel
    let macs: [YapPairedMac]
    let isLocked: YapYapperLock
    /// The two are the same person now.
    let onSettled: (YapPairedMac) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Step {
        case choosing
        case asking
        /// The Mac's card, or nil when it has none.
        case found(YapperCard?)
        case waiting(code: String)
        case received(YapperHandoffClient.Received, from: YapPairedMac)
        case done
    }

    @State private var step = Step.choosing
    @State private var mac: YapPairedMac?
    @State private var task: Task<Void, Never>?

    private var client: YapperHandoffClient {
        let lock = isLocked
        return YapperHandoffClient(vault: yapper.vault, isPrivacyLocked: { lock.isLocked })
    }

    private var macName: String { mac?.macName ?? "Your Mac" }

    var body: some View {
        NavigationStack {
            Form {
                switch step {
                case .choosing:
                    Section("Which Mac?") {
                        ForEach(macs) { mac in Button(mac.macName) { look(at: mac) } }
                    }
                case .asking:
                    Section { HStack { ProgressView(); Text("Asking \(macName)…").padding(.leading, 6) } }
                case .found(let theirs): choices(theirs)
                case .waiting(let code):
                    Section {
                        VStack(spacing: 10) {
                            Text(code).font(.system(size: 44, weight: .semibold, design: .monospaced))
                                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                            Text("Approve it on \(macName) if it shows this number.").multilineTextAlignment(.center)
                            ProgressView()
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                case .received(let received, let mac):
                    Section {
                        YapYapperContactLine(card: received.card)
                        Button("Be \(received.card.name) on This iPhone") { accept(received, mac) }
                    } footer: {
                        Text(yapper.snapshot.card == nil ? "The same ID as on your Mac, and its contacts."
                            : "This replaces the ID on this iPhone. Your contacts stay, and people who have your current card follow you.")
                    }
                case .done:
                    Section {
                        Label("The same Yapper ID on both, with keys of its own on each.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                if let problem = yapper.problem {
                    Section {
                        YapPeopleProblem(text: problem)
                        Button("Try Again") { restart() }
                    }
                }
            }
            .navigationTitle("Your Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear(perform: restart)
        // The Mac takes its question back when the connection goes.
        .onDisappear { task?.cancel() }
    }

    private func restart() {
        task?.cancel()
        yapper.problem = nil
        step = .choosing
        if macs.count == 1 { look(at: macs[0]) }
    }

    @ViewBuilder private func choices(_ theirs: YapperCard?) -> some View {
        let mine = yapper.snapshot.card
        if let mine, mine.identityKey == theirs?.identityKey {
            Section {
                Text("You’re the same on both.")
                Button("Bring Contacts in Step") { run { try await $0.merge(with: $1) } }
            }
        } else {
            if let mine {
                Section {
                    YapYapperContactLine(card: mine)
                    Button("Use This One on \(macName)") { send() }.accessibilityIdentifier("yapper_handoff_send")
                } header: {
                    Text("On This iPhone")
                }
            }
            if let theirs {
                Section {
                    YapYapperContactLine(card: theirs)
                    Button("Use This One on This iPhone") { fetch() }.accessibilityIdentifier("yapper_handoff_fetch")
                } header: {
                    Text("On \(macName)")
                }
            }
            if mine == nil, theirs == nil {
                Section { Text("There’s no Yapper ID on \(macName) either. Make one here first.") }
            } else if mine != nil, theirs != nil {
                Section { Text("You keep one. The other signs that it moved, so people who have it follow you.").font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    // MARK: Doing it

    private func look(at mac: YapPairedMac) {
        self.mac = mac
        step = .asking
        let client = client
        task?.cancel()
        task = Task {
            // Two optionals: it could not be asked, or it has none.
            let found: YapperCard?? = await yapper.attemptSlowly { _ in try await client.status(of: mac) }
            guard !Task.isCancelled else { return }
            step = found.map(Step.found) ?? .choosing
        }
    }

    private func run(_ work: @escaping @Sendable (YapperHandoffClient, YapPairedMac) async throws -> Void) {
        guard let mac else { return }
        step = .asking
        let client = client
        task?.cancel()
        task = Task {
            let done: Void? = await yapper.attemptSlowly { _ in try await work(client, mac) }
            // Also when the page was closed meanwhile: it was done.
            if done != nil { onSettled(mac) }
            guard !Task.isCancelled else { return }
            step = done == nil ? .choosing : .done
        }
    }

    private func send() {
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        run { client, _ in try await client.send(exchange) }
        step = .waiting(code: exchange.matchCode)
    }

    private func fetch() {
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        step = .waiting(code: exchange.matchCode)
        let client = client
        task?.cancel()
        task = Task {
            let received = await yapper.attemptSlowly { _ in try await client.fetch(exchange) }
            guard !Task.isCancelled else { return }
            step = received.map { .received($0, from: mac) } ?? .choosing
        }
    }

    private func accept(_ received: YapperHandoffClient.Received, _ mac: YapPairedMac) {
        let client = client
        guard yapper.attempt({ _ in try client.accept(received) }) != nil else { return }
        // So that the Mac knows who this iPhone was, and its contacts.
        run { try await $0.merge(with: $1) }
    }
}

struct YapYapperContactLine: View {
    let card: YapperCard

    var body: some View {
        HStack(spacing: 12) {
            YapYapperMonogram(card: card)
            Text(card.name)
            Spacer()
            YapYapperBadgeView(badge: card.badge, size: 26)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - One contact

struct YapYapperContactView: View {
    @ObservedObject var yapper: YapperModel
    @ObservedObject var people: YapPeopleModel
    let contactID: String
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isRemoving = false

    private var contact: YapperContact? { yapper.snapshot.book.contact(contactID) }

    var body: some View {
        Group {
            if yapper.isLocked {
                YapYapperLockedView(isHolding: yapper.isHolding)
            } else if let contact {
                page(contact)
            } else {
                ContentUnavailableView("Not a Contact Any More", systemImage: "person.slash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { people.reload() }
    }

    private func page(_ contact: YapperContact) -> some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    YapYapperMonogram(card: contact.card, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(contact.name).font(.title3.bold())
                        if !contact.card.tagline.isEmpty { Text(contact.card.tagline).font(.subheadline).foregroundStyle(.secondary) }
                        Text(contact.trust.label).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("yapper_contact_trust")
                    }
                    Spacer(minLength: 0)
                    YapYapperBadgeView(badge: contact.card.badge, size: 38)
                }
            }
            if let mesh = model.mesh {
                Section {
                    NavigationLink("Chat (Rehearsal)") { YapMeshRehearsalView(mesh: mesh, yapper: yapper, contactID: contact.id) }
                        .accessibilityIdentifier("mesh_open")
                }
            }
            if let code = try? yapper.vault.safetyCode(with: contact) {
                Section {
                    Text(code).font(.title3.monospaced()).frame(maxWidth: .infinity).textSelection(.enabled)
                        .accessibilityIdentifier("yapper_safety_code")
                    if contact.trust == .verifiedInPerson {
                        Button("It Doesn’t Match Any More", role: .destructive) { verify(contact, false) }
                    } else {
                        Button("It’s the Same on Their Screen") { verify(contact, true) }.accessibilityIdentifier("yapper_verify")
                    }
                } header: {
                    Text("Safety Code")
                } footer: {
                    Text("Open each other’s contact side by side. The same numbers on both mean that nobody is in between.")
                }
            }
            Section {
                Picker("Person", selection: Binding(
                    get: { people.contents.people.first { $0.linkedYapperID.map(contact.allIDs.contains) == true }?.id },
                    set: { id in link(contact, to: id) }
                )) {
                    Text("Nobody").tag(String?.none)
                    ForEach(people.contents.people.filter { $0.profileID != nil }) { Text($0.name).tag(String?.some($0.id)) }
                }
                .accessibilityIdentifier("yapper_link_person")
            } header: {
                Text("People & Voices")
            } footer: {
                Text("Says whose voice in your meetings this is. Only this iPhone knows.")
            }
            Section {
                Button("Remove \(contact.name)", role: .destructive) { isRemoving = true }
                    .confirmationDialog("Remove \(contact.name)?", isPresented: $isRemoving, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) {
                            link(contact, to: nil)
                            yapper.attempt { try $0.changeBook { $0.remove(contact.id) } }
                            dismiss()
                        }
                    } message: {
                        Text("They aren’t told.")
                    }
            }
        }
        .navigationTitle(contact.name)
    }

    /// `contact` as it was drawn: the page may have been opened with an ID they no longer have.
    private func verify(_ contact: YapperContact, _ isSame: Bool) {
        yapper.attempt { try $0.changeBook { try $0.setVerified(isSame, contact.id) } }
    }

    private func link(_ contact: YapperContact, to id: String?) {
        if let id, let person = people.contents.people.first(where: { $0.id == id }) {
            people.link(person, toYapperID: contact.id, known: contact.allIDs)
        } else if let person = people.contents.people.first(where: { $0.linkedYapperID.map(contact.allIDs.contains) == true }) {
            people.link(person, toYapperID: nil, known: contact.allIDs)
        }
    }
}

// MARK: - A team

struct YapYapperTeamView: View {
    @ObservedObject var yapper: YapperModel
    /// Nil makes a new one.
    let team: YapperTeam?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members = Set<String>()

    var body: some View {
        if yapper.isLocked {
            YapYapperLockedView(isHolding: yapper.isHolding)
        } else if team == nil {
            NavigationStack {
                form.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            }
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section { TextField("Name", text: $name).accessibilityIdentifier("yapper_team_name") }
            Section("Who’s in It") {
                ForEach(yapper.snapshot.book.sorted) { contact in
                    Button {
                        if members.remove(contact.id) == nil { members.insert(contact.id) }
                    } label: {
                        HStack {
                            YapYapperContactLine(card: contact.card)
                            Image(systemName: members.contains(contact.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(members.contains(contact.id) ? YapEditorialPalette.accent : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(members.contains(contact.id) ? .isSelected : [])
                }
            }
            if let team {
                Section {
                    Button("Delete Team", role: .destructive) {
                        yapper.attempt { try $0.changeBook { $0.removeTeam(team.id) } }
                        dismiss()
                    }
                }
            }
            if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
        }
        .navigationTitle(team?.name ?? "New Team")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let saved = yapper.attempt { try $0.changeBook { try $0.saveTeam(team?.id, name: name, members: Array(members)) } }
                    if saved != nil { dismiss() }
                }
                .disabled(YapperName.name(name).isEmpty)
                .accessibilityIdentifier("yapper_team_save")
            }
        }
        .onAppear {
            guard name.isEmpty, let team else { return }
            name = team.name
            members = Set(team.members)
        }
    }
}
