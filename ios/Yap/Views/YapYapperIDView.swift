import SwiftUI
import UniformTypeIdentifiers
import YapCore

/// Settings → My Yapper ID: who you are to other Yappers, the people you know, and who may see you.
struct YapYapperIDView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @ObservedObject var yapper: YapperModel
    @ObservedObject var autoSync: YapperAutoSync

    private enum Sheet: String, Identifiable {
        case edit, kit, restore, mac, pair, team, add
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var isSwapping = false
    @State private var isErasing = false
    /// The sheet that opens once the one that is up has gone.
    @State private var next: Sheet?
    /// What was picked in Add Contact, done once that sheet is gone.
    @State private var picked: YapYapperAddContactView.Pick?

    private var snapshot: YapperSnapshot { yapper.snapshot }

    var body: some View {
        Group {
            if yapper.isLocked {
                YapYapperLockedView(isHolding: yapper.isHolding)
            } else {
                Form {
                    messages
                    conflict
                    if let card = snapshot.card, let share = snapshot.share {
                        mine(card, share)
                        chats
                        contacts
                        teams
                        visibility
                        safekeeping
                    } else if yapper.hasLoaded, yapper.problem == nil {
                        start
                    }
                }
            }
        }
        .yapSettingsPage()
        .navigationTitle("My Yapper ID")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Asked again: when the lock went off, saving that may have taken a second try.
            model.setYapperLocked(model.settings.privacyLockEnabled)
            yapper.reload()
            autoSync.request()
        }
        .onChange(of: yapper.isLocked) { _, locked in
            guard locked else { return }
            sheet = nil
            isSwapping = false
            isErasing = false
            (next, picked) = (nil, nil)
        }
        .sheet(item: $sheet, onDismiss: afterSheet) { sheet in
            switch sheet {
            case .edit: YapYapperEditView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
            case .kit: YapYapperKitView(yapper: yapper) { next = .restore }
            case .restore: YapYapperRestoreView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
            case .add: YapYapperAddContactView(yapper: yapper) { picked = $0 }
            case .mac:
                YapYapperHandoffView(
                    yapper: yapper, macs: handoffMacs, isLocked: model.yapperLock, onCreate: { model.isSettingUpYapperID = true }
                ) { autoSync.settled(with: $0) }
            // It syncs the ID as soon as the Mac is paired: nothing else has to be opened.
            case .pair: PairMacSheet().environmentObject(sync)
            case .team: YapYapperTeamView(yapper: yapper, team: nil)
            }
        }
        .fullScreenCover(isPresented: $isSwapping) {
            YapYapperSwapView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
        }
    }

    private var handoffMacs: [YapPairedMac] { sync.pairedMacs.filter(YapperHandoffClient.canHandOff) }
    /// A Mac that was paired before pairings were encrypted from the start, the primary before any other. An
    /// ID never goes over one of those.
    private var oldPairing: YapPairedMac? {
        let old = sync.pairedMacs.filter { !YapperHandoffClient.canHandOff(to: $0) }
        return old.first(where: \.isPrimarySync) ?? old.first
    }

    /// Said, and not left out: with the button simply gone nobody can tell why.
    @ViewBuilder private var pairAgain: some View {
        if let mac = oldPairing {
            Section {
                Button("Pair \(mac.macName) Again…") { sheet = .pair }.accessibilityIdentifier("yapper_pair_again")
            } footer: {
                Text("This pairing is from before Yap could sync your Yapper ID encrypted. Pair once more, and your ID, contacts and teams stay the same on both by themselves.")
            }
        }
    }

    /// What the sheet that just went asked for.
    private func afterSheet() {
        yapper.dropDraft()
        autoSync.request()
        if let next {
            self.next = nil
            if !yapper.isLocked { sheet = next }
        }
        guard let picked else { return }
        self.picked = nil
        // Asked again: the page may not have heard of the lock yet.
        guard !model.yapperLock.isLocked else { return model.setYapperLocked(true) }
        switch picked {
        case .scan: isSwapping = true
        case .paste(let text): yapper.paste(text)
        case .file(let data): yapper.open(file: data)
        }
    }

    @ViewBuilder private var conflict: some View {
        if YapYapperConflictBanner.theirs(autoSync.status, mine: snapshot.card, macs: handoffMacs) != nil {
            Section {
                YapYapperConflictBanner(autoSync: autoSync, yapper: yapper, macs: handoffMacs) { sheet = .mac }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
        }
    }

    @ViewBuilder private var messages: some View {
        if let problem = yapper.problem {
            Section { YapPeopleProblem(text: problem) }
        } else if let notice = yapper.notice {
            Section {
                Label(notice, systemImage: "checkmark.circle")
                    .font(.footnote)
                    .accessibilityIdentifier("yapper_notice")
            }
        }
    }

    // MARK: Nobody yet

    private var start: some View {
        Group {
            Section {
                VStack(spacing: 14) {
                    YapSoftSymbol(name: "person.crop.circle.badge.plus", size: 64)
                    Text("Your Yapper ID").font(.yap(20, .bold, relativeTo: .title3, limit: 1.4))
                    Text(snapshot.hasForgottenIdentity
                        ? "This iPhone still has the ID you had before. It is used again."
                        : "A card you hand to people you meet. No account and no server: it is made on this iPhone and stays with you.")
                        .font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button("Set Up Your Yapper ID") { model.isSettingUpYapperID = true }
                        .buttonStyle(YapCardActionStyle(isAccent: true))
                        .accessibilityIdentifier("yapper_set_up")
                }
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            pairAgain
            Section {
                if autoSync.status == .asking {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Looking on your Mac…").foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("yapper_looking")
                }
                if !handoffMacs.isEmpty {
                    Button("Use the One on My Mac…") { sheet = .mac }.accessibilityIdentifier("yapper_from_mac")
                }
                Button("Restore from a Recovery Kit…") { sheet = .restore }.accessibilityIdentifier("yapper_restore")
            } header: {
                Text("Already Have One?")
            } footer: {
                if snapshot.wasErased, !handoffMacs.isEmpty {
                    Text("You deleted your ID on this iPhone, so the one on your Mac doesn’t come back by itself.")
                }
            }
        }
    }

    // MARK: Me

    @ViewBuilder private func mine(_ card: YapperCard, _ share: YapperShare) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 16) {
                YapYapperHero(yapper: yapper, card: card) { sheet = .edit }
                HStack(spacing: 10) {
                    Button { isSwapping = true } label: { Label("Swap in Person", systemImage: "qrcode.viewfinder") }
                        .buttonStyle(YapCardActionStyle(isAccent: true))
                        .accessibilityIdentifier("yapper_swap")
                    ShareLink(item: share.webLink, preview: SharePreview("\(card.name)’s Yapper ID")) {
                        Label("Share Card", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(YapCardActionStyle())
                    .accessibilityIdentifier("yapper_share_link")
                }
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        Button("Copy Link") {
                            // Asked again: the page may not have heard of the lock yet.
                            guard !model.yapperLock.isLocked else { return model.setYapperLocked(true) }
                            UIPasteboard.general.string = share.webLink.absoluteString
                            yapper.notice = "Link copied."
                        }
                        .buttonStyle(YapQuietActionStyle(emphasized: true)).frame(minHeight: 44)
                        .accessibilityIdentifier("yapper_copy_link")
                        Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                        ShareLink(item: YapYapperCardFile(share: share), preview: SharePreview("\(card.name)’s Yapper ID")) {
                            Text("Send as a File")
                        }
                        .buttonStyle(YapQuietActionStyle(emphasized: true)).frame(minHeight: 44)
                        .accessibilityIdentifier("yapper_share_file")
                    }
                    Text("A file works with no internet.").font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            // Straight on the page, with nothing drawn round it.
            .padding(.horizontal, 2)
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            Text("Your card has your name and your public keys. Never your photo, your voice or your contacts. Whoever gets it can pass it on.")
        }
    }

    // MARK: Chats

    private var chats: some View {
        Section {
            Button {
                model.chats.wake()
                model.selectedTab = .chats
            } label: { Label("Open Chats", systemImage: "bubble.left.and.bubble.right") }
                .accessibilityIdentifier("yapper_open_chats")
        } footer: {
            Text("You can chat with your contacts now. Look for Chats below.")
        }
    }

    // MARK: People

    private var contacts: some View {
        Section {
            ForEach(snapshot.book.sorted) { contact in
                NavigationLink { YapYapperContactView(yapper: yapper, people: model.people, contactID: contact.id) } label: {
                    YapYapperContactRow(yapper: yapper, contact: contact)
                }
                .accessibilityIdentifier("yapper_contact")
            }
            if snapshot.book.contacts.isEmpty {
                Text("Nobody yet. Swap in person, or add somebody from a link or a file.").foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Contacts")
                Spacer()
                Button { sheet = .add } label: { Label("Add", systemImage: "plus") }
                    .buttonStyle(YapPillStyle())
                    .textCase(nil)
                    .accessibilityLabel("Add Contact")
                    .accessibilityIdentifier("yapper_add_contact")
            }
        }
    }

    private var teams: some View {
        Section {
            ForEach(snapshot.book.teams) { team in
                NavigationLink { YapYapperTeamView(yapper: yapper, team: team) } label: {
                    LabeledContent(team.name, value: "\(team.members.count)")
                }
            }
            Button("New Team…") { sheet = .team }
                .disabled(snapshot.book.contacts.isEmpty)
                .accessibilityIdentifier("yapper_new_team")
        } header: {
            Text("Teams")
        } footer: {
            Text("Your own lists. The people in them aren’t told.")
        }
    }

    // MARK: Who sees me

    private var visibility: some View {
        Section {
            YapWhoCanFindYouPicker(chats: model.chats, yapper: yapper)
        } header: {
            Text("Who Can Find You")
        } footer: {
            Text("Contacts Only lets the people whose card you have tell when you’re near. Everyone shows your name to Yaps nearby for ten minutes. As Nobody you’re a Ghost, and messages wait. With Privacy Lock on you’re always a Ghost.")
        }
    }

    // MARK: Not losing it

    /// What the row of the Mac says.
    private var macStatus: String {
        if YapYapperConflictBanner.theirs(autoSync.status, mine: snapshot.card, macs: handoffMacs) != nil { return "Different ID" }
        if autoSync.status == .asking { return "Checking…" }
        return (handoffMacs.first(where: \.isPrimarySync) ?? handoffMacs.first)?.macName ?? ""
    }

    @ViewBuilder private var safekeeping: some View {
        pairAgain
        Section {
            if !handoffMacs.isEmpty {
                Button { sheet = .mac } label: { LabeledContent("Your Mac", value: macStatus) }
                    .tint(.primary)
                    .accessibilityIdentifier("yapper_mac")
            } else if oldPairing == nil {
                Button { sheet = .pair } label: { LabeledContent("Your Mac", value: "Pair a Mac") }
                    .tint(.primary)
                    .accessibilityIdentifier("yapper_pair_mac")
            }
            Button { sheet = .kit } label: { LabeledContent("Recovery Kit", value: "Make or Restore") }
                .tint(.primary)
                .accessibilityIdentifier("yapper_kit")
            Button("Delete My Yapper ID…", role: .destructive) { isErasing = true }
                .accessibilityIdentifier("yapper_erase")
                .confirmationDialog("Delete Your Yapper ID?", isPresented: $isErasing, titleVisibility: .visible) {
                    Button("Delete ID, Contacts & Teams", role: .destructive) { yapper.attempt { try $0.erase() } }
                } message: {
                    Text("It is deleted from this iPhone only. Without a recovery kit or your Mac nobody can bring it back, and your contacts have to add you again.")
                }
        } header: {
            Text("Devices & Recovery")
        } footer: {
            Text("There’s no account, so nobody can reset this for you. If every device is gone, the kit is the only way back.")
        }
    }
}

/// Not how many contacts, and not whose card is waiting.
struct YapYapperLockedView: View {
    let isHolding: Bool

    var body: some View {
        ContentUnavailableView(
            "Privacy Lock Is On", systemImage: "lock.fill",
            description: Text(isHolding
                ? "A card you opened is waiting. Turn Privacy Lock off to look at it."
                : "Your ID and contacts are hidden. Turn Privacy Lock off to see them.")
        )
        .accessibilityIdentifier(isHolding ? "yapper_locked_holding" : "yapper_locked")
    }
}

// MARK: - Pieces

extension YapperCard {
    var tint: Color { Self.tint(color) }

    static func tint(_ color: Int) -> Color {
        let value = palette[color]
        return Color(
            red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// The pattern of a key. It helps to tell people apart, and proves nothing.
struct YapYapperBadgeView: View {
    let badge: YapperBadge
    var size: CGFloat = 40

    var body: some View {
        Canvas { context, bounds in
            let cell = bounds.width / CGFloat(YapperBadge.side)
            for (index, isOn) in badge.cells.enumerated() where isOn {
                let column = index % YapperBadge.side, row = index / YapperBadge.side
                let isInner = column == YapperBadge.side / 2
                context.fill(
                    Path(roundedRect: CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                        .insetBy(dx: cell * 0.06, dy: cell * 0.06), cornerRadius: cell * 0.28),
                    with: .color(Color(hue: isInner ? badge.secondHue : badge.hue, saturation: 0.62, brightness: 0.78)))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct YapYapperMonogram: View {
    let text: String
    let color: Int
    var size: CGFloat = 40

    var body: some View {
        let tint = YapperCard.tint(color)
        Text(text)
            .font(.system(size: size * 0.38, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.18), in: Circle())
            .accessibilityHidden(true)
    }
}

/// A photo, or the monogram when there is none to show.
struct YapYapperFace: View {
    let monogram: YapYapperMonogram
    let picture: CGImage?

    var body: some View {
        if let picture {
            Image(decorative: picture, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: monogram.size, height: monogram.size)
                .clipShape(Circle())
                .overlay { Circle().strokeBorder(Color.primary.opacity(0.08)) }
        } else {
            monogram
        }
    }
}

/// Somebody as they are shown everywhere: their monogram while the photo is read, and when they have none.
struct YapYapperAvatarView: View {
    @ObservedObject var yapper: YapperModel
    let card: YapperCard
    let avatar: YapperAvatar?
    var size: CGFloat = 40

    private struct Wanted: Equatable {
        let avatar: YapperAvatar?
        let round: Int
    }

    var body: some View {
        YapYapperFace(
            monogram: YapYapperMonogram(text: card.monogram, color: card.color, size: size), picture: yapper.picture(of: avatar))
            .task(id: Wanted(avatar: avatar, round: yapper.pictureRound)) { await yapper.loadPicture(of: avatar) }
    }
}

/// A card as it is held out to somebody: always dark on white, or a camera cannot read it.
struct YapYapperCardView: View {
    /// Watched here: another photo changes neither the card nor what is shared.
    @ObservedObject var yapper: YapperModel
    let card: YapperCard
    let share: YapperShare

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                YapYapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.name).font(.yap(19, .bold, relativeTo: .title3, limit: 1.3)).lineLimit(2)
                        .accessibilityIdentifier("yapper_card_name")
                    if !card.tagline.isEmpty {
                        Text(card.tagline).font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                YapYapperBadgeView(badge: card.badge, size: 38)
            }
            if let code = YapQRCodeImage.make(share.link.absoluteString) {
                Image(decorative: code, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .aspectRatio(1, contentMode: .fit)
                    .padding(12)
                    .frame(maxWidth: 280)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityElement()
                    .accessibilityLabel("QR code of your Yapper ID")
                    .accessibilityIdentifier("yapper_qr")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .yapEditorialCard()
    }
}

struct YapYapperContactRow: View {
    let yapper: YapperModel
    let contact: YapperContact

    var body: some View {
        HStack(spacing: 12) {
            YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name).lineLimit(1)
                Text(contact.trust.label).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            YapYapperBadgeView(badge: contact.card.badge, size: 26)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Somebody new, from a link or a file.
struct YapYapperQuestionView: View {
    @ObservedObject var yapper: YapperModel
    let question: YapperModel.Question

    var body: some View {
        VStack(spacing: 16) {
            YapYapperMonogram(text: question.card.monogram, color: question.card.color, size: 72)
            Text("Add \(question.card.name)?").font(.yap(22, .bold, relativeTo: .title2, limit: 1.3)).multilineTextAlignment(.center)
            if !question.card.tagline.isEmpty { Text(question.card.tagline).foregroundStyle(.secondary) }
            YapYapperBadgeView(badge: question.card.badge, size: 52)
            Text(question.namesakes > 0
                ? "You already have a contact with this name, and this is somebody else’s key. Check with them before you add it."
                : "A link is only as sure as the chat it came through. Swap in person when you meet.")
                .font(.footnote)
                .foregroundStyle(question.namesakes > 0 ? YapEditorialPalette.ochre : Color.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Not Now") { yapper.answer(false) }
                    .buttonStyle(YapCardActionStyle())
                    .accessibilityIdentifier("yapper_question_no")
                Button("Add") { yapper.answer(true) }
                    .buttonStyle(YapCardActionStyle(isAccent: true))
                    .accessibilityIdentifier("yapper_question_yes")
            }
        }
        .padding(24)
        .presentationDetents([.medium, .large])
        // Swiping it away is a no as well.
        .onDisappear { if yapper.question == nil, !yapper.isLocked { yapper.reload() } }
        .interactiveDismissDisabled()
    }
}
