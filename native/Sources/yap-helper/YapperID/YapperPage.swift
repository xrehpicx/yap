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
        case edit, kit, restore, team, setup
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var editedTeam: YapperTeam?
    @State private var openContactId: String?
    @State private var isErasing = false
    /// The sheet that opens once the one that is up has gone.
    @State private var next: Sheet?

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
                    if let phone = desk.other(among: phoneSync.snapshot.devices), let theirs = phone.card { conflict(phone.name, card, theirs) }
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
        .sheet(item: $sheet, onDismiss: {
            guard let next else { return }
            self.next = nil
            if !yapper.isLocked { sheet = next }
        }) { sheet in
            switch sheet {
            case .edit: YapperEditSheet(yapper: yapper)
            case .kit: YapperKitSheet(yapper: yapper) { next = .restore }
            case .restore: YapperRestoreSheet(yapper: yapper)
            case .team: YapperTeamSheet(yapper: yapper, team: editedTeam)
            case .setup: YapperSetupSheet(store: store, desk: desk, yapper: yapper, phoneSync: phoneSync)
            }
        }
    }

    // MARK: Nobody yet

    private var start: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 12) {
                    MeAvatar(yapper: yapper, size: 44, glyph: "person.fill")
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Your Yapper ID").font(.system(size: 14, weight: .semibold))
                        Text(snapshot.hasForgottenIdentity
                            ? "This Mac still has the ID you had before. It is used again."
                            : "A card you hand to people you meet. No account and no server: it is made on this Mac and stays with you.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 8) {
                    Button("Set Up Your Yapper ID…") { sheet = .setup }.buttonStyle(MatteButtonStyle(prominent: true))
                    Button("Restore from a Recovery Kit…") { sheet = .restore }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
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
    private func conflict(_ name: String, _ mine: YapperCard, _ theirs: YapperCard) -> some View {
        PeopleCard(isHighlighted: true) {
            VStack(alignment: .leading, spacing: 11) {
                Text("Two Yapper IDs").font(.system(size: 13.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("This Mac and \(name) each have their own. Nothing was changed. Keep one on both, and your contacts stay.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 10) {
                    side(mine, snapshot.avatar, "On this Mac")
                    side(theirs, nil, "On \(name)")
                }
                VStack(alignment: .leading, spacing: 6) {
                    numbered(1, "Open Yap on \(name)")
                    numbered(2, "Choose the one to keep")
                    numbered(3, "Click Allow here when both show the same four digits")
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for \(name)…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Button("Check Again") { desk.ask() }.buttonStyle(MatteButtonStyle())
                        .help("Asks \(name) again. Yap has to be open there.")
                }
            }
        }
    }

    private func side(_ card: YapperCard, _ avatar: YapperAvatar?, _ place: String) -> some View {
        HStack(spacing: 10) {
            YapperAvatarView(yapper: yapper, card: card, avatar: avatar, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                Text(place).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            YapperBadgeView(badge: card.badge, size: 24)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
        .accessibilityElement(children: .combine)
    }

    private func numbered(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .frame(width: 17, height: 17).background(Circle().fill(Color.primary.opacity(0.09)))
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number): \(text)")
    }

    // MARK: Me

    private func mine(_ card: YapperCard, _ share: YapperShare) -> some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 12) {
                            Button { sheet = .edit } label: { YapperAvatarView(yapper: yapper, card: card, avatar: snapshot.avatar, size: 64) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Edit Photo")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(card.name).font(.system(size: 20, weight: .bold)).lineLimit(2)
                                if !card.tagline.isEmpty { Text(card.tagline).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2) }
                                YapperBadgeView(badge: card.badge, size: 24).padding(.top, 4)
                            }
                            Spacer(minLength: 6)
                            Button("Edit") { sheet = .edit }.buttonStyle(MatteButtonStyle())
                        }
                        HStack(spacing: 8) {
                            ShareLink(item: share.webLink, preview: SharePreview("\(card.name)’s Yapper ID")) { Text("Share Card…") }
                                .buttonStyle(MatteButtonStyle(prominent: true))
                            Button("Copy Link") { copy(share.webLink) }.buttonStyle(MatteButtonStyle())
                            ShareLink(item: YapperCardFile(share: share), preview: SharePreview("\(card.name)’s Yapper ID")) { Text("AirDrop File…") }
                                .buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                                .help("A file works with no internet.")
                        }
                        Text("Your card has your name and your public keys. Never your photo, your voice or your contacts. Whoever gets it can pass it on.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(spacing: 6) {
                        if let code = YapperQRCode.image(share.link.absoluteString) {
                            Image(decorative: code, scale: 1)
                                .interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
                                .padding(7)
                                .frame(width: 148, height: 148)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .accessibilityElement()
                                .accessibilityLabel("QR code of your Yapper ID")
                        }
                        Text("Let them scan this with Yap on an iPhone.")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true).frame(width: 148)
                    }
                }
            }
        }
    }

    private func copy(_ url: URL) {
        guard !yapper.isLocked else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        yapper.notice = "Link copied."
    }

    // MARK: People

    private var contacts: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Contacts").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Menu("Add Contact") {
                        Button("Paste Link") { yapper.paste(NSPasteboard.general.string(forType: .string) ?? "") }
                        Button("Open .yapper File…", action: openFile)
                    }
                    .fixedSize()
                    .accessibilityLabel("Add Contact")
                }
                if snapshot.book.contacts.isEmpty {
                    Text("Nobody yet. Add somebody from a link they sent you, or from their .yapper file.")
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
                Text("Who Can Find You").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                WhoCanFindYouPicker(desk: store.mesh, yapper: yapper)
                Text("Contacts Only lets the people whose card you have tell when you’re near. Everyone shows your name to Yaps nearby for ten minutes. As Nobody you’re a Ghost: this Mac isn’t announced at all, except that Ambient is listening, without saying whose Mac it is. While People is locked this Mac is a Ghost.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Not losing it

    private var safekeeping: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Devices & Recovery").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("There’s no account, so nobody can reset this for you. If every device is gone, the kit is the only way back.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Recovery Kit…") { sheet = .kit }.buttonStyle(MatteButtonStyle()).help("Make a kit, or restore from one")
                    Spacer()
                    Button("Delete My Yapper ID…") { isErasing = true }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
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

/// The one setting. Picking who can find this Mac is also what says that it may be looked for at all, and
/// nothing else says so.
struct WhoCanFindYouPicker: View {
    @ObservedObject var desk: MeshDesk
    /// Watched here: Everyone ends by itself, and the choice is kept in the vault.
    @ObservedObject var yapper: YapperModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            Picker("Who Can Find You", selection: Binding(get: { desk.reach(at: context.date) }, set: { desk.choose($0) })) {
                ForEach(YapperReach.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Who Can Find You")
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
            // A sheet, and not an alert: both cards fit on it, and Return allows nothing.
            .sheet(item: Binding(get: { desk.handoff }, set: { _ in })) { question in
                YapperApprovalSheet(desk: desk, yapper: yapper, question: question)
            }
    }
}
