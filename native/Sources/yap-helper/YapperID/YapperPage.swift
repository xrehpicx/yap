import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// People → My Yapper ID: who you are to other Yappers, the people you know, and who may see you.
/// `PeopleHubView` shows it only while People is unlocked.
struct YapperPage: View {
    @ObservedObject var store: AppStore
    @ObservedObject var desk: YapperDesk
    @ObservedObject var yapper: YapperModel
    /// Which iPhones are paired, and how.
    @ObservedObject var phoneSync: PhoneSyncModel
    let people: [QuickSortDesk.Person]
    let onBack: () -> Void

    private enum Sheet: String, Identifiable {
        case edit, kit, restore, team
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var editedTeam: YapperTeam?
    @State private var openContactId: String?
    @State private var isErasing = false
    @State private var name = ""

    private var snapshot: YapperSnapshot { yapper.snapshot }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button { if openContactId == nil { onBack() } else { openContactId = nil } } label: {
                    Label(openContactId == nil ? "People" : "My Yapper ID", systemImage: "chevron.left").font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(QuietButtonStyle())
                .keyboardShortcut(.cancelAction)
                if let problem = yapper.problem {
                    PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange)
                } else if let notice = yapper.notice {
                    PeopleNote(symbol: "checkmark.circle", text: notice, tint: .green)
                }
                if let contact = openContactId.flatMap({ snapshot.book.contact($0) }) {
                    YapperContactPage(store: store, yapper: yapper, contact: contact, people: people) { openContactId = nil }
                } else if let card = snapshot.card, let share = snapshot.share {
                    if let phone = desk.other(among: phoneSync.snapshot.devices), let theirs = phone.card { conflict(phone.name, theirs) }
                    mine(card, share)
                    contacts
                    teams
                    visibility
                    safekeeping
                } else if yapper.hasLoaded, yapper.problem == nil {
                    start
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            yapper.reload()
            desk.ask()
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .edit: YapperEditSheet(yapper: yapper)
            case .kit: YapperKitSheet(yapper: yapper)
            case .restore: YapperRestoreSheet(yapper: yapper)
            case .team: YapperTeamSheet(yapper: yapper, team: editedTeam)
            }
        }
    }

    // MARK: Nobody yet

    private var start: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 11) {
                Text("My Yapper ID").font(.system(size: 13.5, weight: .semibold))
                Text(snapshot.hasForgottenIdentity
                    ? "This Mac still has the ID you had before. It is used again."
                    : "A card you hand to people you meet. No account and no server: it is made on this Mac and stays with you.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    TextField("Your name", text: $name, prompt: Text(CollabNames.defaultDisplayName))
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 220).onSubmit(create)
                    Button("Create My Yapper ID", action: create).buttonStyle(MatteButtonStyle(prominent: true))
                }
                Button("Restore from a Recovery Kit…") { sheet = .restore }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                phoneNote
            }
        }
    }

    @ViewBuilder private var phoneNote: some View {
        let phones = phoneSync.snapshot
        let note = YapperPhoneNote.of(phones.devices, isRunning: phones.isRunning, phones: desk.phones, snapshot: snapshot)
        HStack(spacing: 8) {
            if case .coming = note { ProgressView().controlSize(.small) }
            PeopleNote(symbol: "iphone", text: note?.text ?? "Have one on your iPhone? Pair it with this Mac, and your ID comes here by itself.")
            Spacer(minLength: 4)
            switch note {
            case nil: Button("Pair iPhone…", action: openPairing).buttonStyle(MatteButtonStyle())
            case .pairAgain: Button("Pair Again…", action: openPairing).buttonStyle(MatteButtonStyle())
            // Only when there is one to get.
            case .deleted(_, true): Button("Sync from iPhone") { desk.useThePhones() }.buttonStyle(MatteButtonStyle())
            default: EmptyView()
            }
        }
    }

    /// Settings → iPhone & Nearby, where the code to type into the iPhone is shown.
    private func openPairing() {
        store.selectedSettingsCategory = .devices
        store.selectedTab = .settings
    }

    /// Chosen on the iPhone, which is the one that can ask, and confirmed here with the same four digits.
    private func conflict(_ name: String, _ theirs: YapperCard) -> some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(name) Has a Different ID").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                YapperCardLine(card: theirs, detail: "On \(name)")
                Text("Nothing was changed. To choose the one to keep, open Settings → My Yapper ID on \(name). This Mac asks you before anything is replaced.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func create() {
        let typed = YapperName.name(name)
        if yapper.attempt({ try $0.create(name: typed.isEmpty ? CollabNames.defaultDisplayName : typed) }) != nil { name = "" }
    }

    // MARK: Me

    private func mine(_ card: YapperCard, _ share: YapperShare) -> some View {
        PeopleCard {
            HStack(alignment: .top, spacing: 18) {
                if let code = YapperQRCode.image(share.link.absoluteString) {
                    Image(decorative: code, scale: 1)
                        .interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
                        .padding(9)
                        .frame(width: 208, height: 208)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityElement()
                        .accessibilityLabel("QR code of your Yapper ID")
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        YapperAvatarView(yapper: yapper, card: card, avatar: snapshot.avatar, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                            if !card.tagline.isEmpty { Text(card.tagline).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        Spacer(minLength: 4)
                        YapperBadgeView(badge: card.badge, size: 32)
                    }
                    Text("Let them scan this with Yap on an iPhone. It holds your name and your keys, never your photo or your voice.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        ShareLink(item: YapperCardFile(share: share), preview: SharePreview("\(card.name)’s Yapper ID")) { Text("AirDrop…") }
                            .buttonStyle(MatteButtonStyle(prominent: true))
                        Menu("Copy Link") {
                            Button("For Any Messenger") { copy(share.webLink) }
                            Button("For Yap (yap://)") { copy(share.link) }
                        }
                        .fixedSize()
                        Button("Edit…") { sheet = .edit }.buttonStyle(MatteButtonStyle())
                    }
                }
            }
        }
    }

    private func copy(_ url: URL) {
        guard !yapper.isLocked else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        yapper.notice = "Copied."
    }

    // MARK: People

    private var contacts: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Contacts").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Paste Link") { yapper.paste(NSPasteboard.general.string(forType: .string) ?? "") }.buttonStyle(MatteButtonStyle())
                    Button("Open File…", action: openFile).buttonStyle(MatteButtonStyle())
                }
                if snapshot.book.contacts.isEmpty {
                    Text("Nobody yet. Paste a link somebody sent you, or open their .yapper file.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                ForEach(snapshot.book.sorted) { contact in
                    Button { openContactId = contact.id } label: {
                        YapperCardLine(yapper: yapper, contact: contact, detail: contact.trust.label).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.yapperCard]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = desk.open(url)
    }

    private var teams: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Teams").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("New Team…") { editedTeam = nil; sheet = .team }
                        .buttonStyle(MatteButtonStyle()).disabled(snapshot.book.contacts.isEmpty)
                }
                Text("Your own lists. The people in them aren’t told.").font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(snapshot.book.teams) { team in
                    Button { editedTeam = team; sheet = .team } label: {
                        HStack {
                            Text(team.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Spacer()
                            Text(snapshot.book.members(of: team).map(\.name).joined(separator: ", "))
                                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Who sees me

    private var visibility: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Nearby").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                TimelineView(.periodic(from: .now, by: 10)) { context in
                    Picker("Visible to", selection: Binding(
                        get: { snapshot.visibility.mode(at: context.date) },
                        set: { mode in yapper.attempt { try $0.setVisibility(mode) } }
                    )) {
                        Text("Contacts Only").tag(YapperVisibility.Mode.contactsOnly)
                        Text("Public (10 min)").tag(YapperVisibility.Mode.everyone)
                        Text("Ghost").tag(YapperVisibility.Mode.ghost)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Visible to")
                }
                Text("Public shows your name to Macs nearby. Contacts Only leaves the name out. A Ghost isn’t announced at all, except that Ambient is listening, without saying whose Mac it is. While People is locked this Mac is a Ghost.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Not losing it

    private var safekeeping: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Keep It Safe").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("There’s no account, so nobody can reset this for you. If every device is gone, the kit is the only way back.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Recovery Kit…") { sheet = .kit }.buttonStyle(MatteButtonStyle())
                    Button("Restore…") { sheet = .restore }.buttonStyle(MatteButtonStyle())
                    Spacer()
                    Button("Delete…") { isErasing = true }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
                let phones = phoneSync.snapshot
                if let note = YapperPhoneNote.of(phones.devices, isRunning: phones.isRunning, phones: [:], snapshot: snapshot),
                   case .pairAgain = note {
                    HStack(spacing: 8) {
                        PeopleNote(symbol: "iphone", text: note.text)
                        Spacer(minLength: 4)
                        Button("Pair Again…", action: openPairing).buttonStyle(MatteButtonStyle())
                    }
                }
            }
        }
        .confirmationDialog("Delete Your Yapper ID?", isPresented: $isErasing) {
            Button("Delete ID, Contacts & Teams", role: .destructive) { yapper.attempt { try $0.erase() } }
        } message: {
            Text("It is deleted from this Mac only. Without a recovery kit or your iPhone nobody can bring it back.")
        }
    }
}

// MARK: - Pieces

extension YapperCard {
    static func tint(_ color: Int) -> Color {
        let value = palette[color]
        return Color(
            red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// The pattern of a key. It helps to tell people apart, and proves nothing.
struct YapperBadgeView: View {
    let badge: YapperBadge
    var size: CGFloat = 32

    var body: some View {
        Canvas { context, bounds in
            let cell = bounds.width / CGFloat(YapperBadge.side)
            for (index, isOn) in badge.cells.enumerated() where isOn {
                let column = index % YapperBadge.side, row = index / YapperBadge.side
                context.fill(
                    Path(roundedRect: CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                        .insetBy(dx: cell * 0.06, dy: cell * 0.06), cornerRadius: cell * 0.28),
                    with: .color(Color(
                        hue: column == YapperBadge.side / 2 ? badge.secondHue : badge.hue, saturation: 0.62, brightness: 0.78)))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct YapperMonogram: View {
    let text: String
    let color: Int
    var size: CGFloat = 30

    var body: some View {
        Text(text)
            .font(.system(size: size * 0.38, weight: .bold))
            .foregroundStyle(YapperCard.tint(color))
            .frame(width: size, height: size)
            .background(YapperCard.tint(color).opacity(0.18), in: Circle())
            .accessibilityHidden(true)
    }
}

/// A photo, or the monogram when there is none to show.
struct YapperFace: View {
    let monogram: YapperMonogram
    let picture: CGImage?

    var body: some View {
        if let picture {
            Image(decorative: picture, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: monogram.size, height: monogram.size)
                .clipShape(Circle())
                .overlay { Circle().strokeBorder(.primary.opacity(0.08)) }
        } else {
            monogram
        }
    }
}

/// Somebody as they are shown everywhere: their monogram while the photo is read, while photos are
/// hidden, and when they have none.
struct YapperAvatarView: View {
    @ObservedObject var yapper: YapperModel
    let card: YapperCard
    let avatar: YapperAvatar?
    var size: CGFloat = 30

    private struct Wanted: Equatable {
        let avatar: YapperAvatar?
        let round: Int
    }

    var body: some View {
        YapperFace(monogram: YapperMonogram(text: card.monogram, color: card.color, size: size), picture: yapper.picture(of: avatar))
            .task(id: Wanted(avatar: avatar, round: yapper.pictureRound)) { await yapper.loadPicture(of: avatar) }
    }
}

struct YapperCardLine: View {
    let yapper: YapperModel?
    let card: YapperCard
    let avatar: YapperAvatar?
    var detail: String?

    init(yapper: YapperModel, contact: YapperContact, detail: String? = nil) {
        self.yapper = yapper
        card = contact.card
        avatar = contact.avatar
        self.detail = detail
    }

    init(card: YapperCard, detail: String? = nil) {
        yapper = nil
        self.card = card
        avatar = nil
        self.detail = detail
    }

    var body: some View {
        HStack(spacing: 10) {
            if let yapper {
                YapperAvatarView(yapper: yapper, card: card, avatar: avatar)
            } else {
                YapperMonogram(text: card.monogram, color: card.color)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(card.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 6)
            YapperBadgeView(badge: card.badge, size: 22)
        }
        .accessibilityElement(children: .combine)
    }
}

/// On the People page: you to others, and how to get to all of it.
struct YapperHubCard: View {
    @ObservedObject var yapper: YapperModel
    let onOpen: () -> Void

    var body: some View {
        PeopleCard {
            HStack(spacing: 11) {
                if let card = yapper.snapshot.card {
                    YapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 34)
                } else {
                    Image(systemName: "person.text.rectangle").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 34, height: 34)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("My Yapper ID").font(.system(size: 12.5, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Button(yapper.snapshot.card == nil ? "Set Up" : "Open", action: onOpen).buttonStyle(MatteButtonStyle())
            }
        }
        .onAppear { yapper.reload() }
    }

    private var detail: String {
        guard yapper.snapshot.card != nil else { return "A card to hand to people you meet, without an account." }
        let count = yapper.snapshot.book.contacts.count
        return count == 0 ? "No contacts yet" : count == 1 ? "1 contact" : "\(count) contacts"
    }
}

/// On the locked page: that a card waits, and not whose.
struct YapperHoldingNote: View {
    @ObservedObject var yapper: YapperModel

    var body: some View {
        if yapper.isHolding { PeopleNote(symbol: "person.text.rectangle", text: "A Yapper ID you opened is waiting here.") }
    }
}

/// Somebody new, from a link or a file. And an iPhone that wants to be the same person as this Mac.
struct YapperQuestions: ViewModifier {
    @ObservedObject var desk: YapperDesk
    @ObservedObject var yapper: YapperModel

    func body(content: Content) -> some View {
        content
            .alert(
                "Add \(yapper.question?.card.name ?? "")?",
                isPresented: Binding(get: { yapper.question != nil }, set: { _ in }), presenting: yapper.question
            ) { _ in
                Button("Add") { yapper.answer(true) }
                Button("Not Now", role: .cancel) { yapper.answer(false) }
            } message: { question in
                Text(question.namesakes > 0
                    ? "You already have a contact with this name, and this is somebody else’s key. Check with them before you add it."
                    : "A link is only as sure as the chat it came through. Swap in person when you meet.")
            }
            .alert(
                title, isPresented: Binding(get: { desk.handoff != nil }, set: { _ in }), presenting: desk.handoff
            ) { question in
                // Not what Return does: it gives an identity away, or replaces one.
                Button("Don’t Allow", role: .cancel) { desk.answer(false) }
                Button("Allow") { desk.answer(true) }
            } message: { question in
                switch question.kind {
                case .adopt(let card):
                    Text("\(question.deviceName) shows \(question.matchCode)? Then this Mac becomes \(card.name), with the same contacts. An ID that is on this Mac now signs that it moved. If the number is another one, or you aren’t doing this right now, don’t allow it.")
                case .give(let card):
                    Text("\(question.deviceName) shows \(question.matchCode)? Then it becomes \(card.name) too, with the same contacts. If the number is another one, or you aren’t doing this right now, don’t allow it.")
                }
            }
    }

    private var title: String {
        guard let question = desk.handoff else { return "" }
        if case .adopt = question.kind { return "Use the Yapper ID From Your iPhone? \(question.matchCode)" }
        return "Give Your Yapper ID to Your iPhone? \(question.matchCode)"
    }
}
