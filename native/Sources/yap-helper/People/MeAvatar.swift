import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The user as People & Voices shows them, the people they linked to a contact, and the setup of a Yapper ID:
// three short steps as a sheet, and the first of them as a step of the walkthrough.

/// The user's own face: their photo, or their monogram. A plain symbol when nobody may know who this is,
/// and when it cannot be told.
///
///   People locked, or the vault not read   `person.crop.circle`
///   Privacy Mute on, at the top of a window  the same: what is over every page shows no face
///   a Yapper ID                            the photo, or the coloured monogram
///   none                                   a plain symbol, with a dot until setup is done or dismissed
struct MeAvatar: View {
    @ObservedObject var yapper: YapperModel
    var size: CGFloat = 40
    /// At the top of a window, over whatever page is open.
    var isChrome = false
    /// Privacy Mute as it is now.
    var isMuted = false
    /// What a You card shows of somebody without an ID.
    var glyph = "person.crop.circle"
    @AppStorage(MeAvatar.dismissedKey) private var isSetupDismissed = false

    /// The user said "Not Now": the dot that points at the setup goes.
    static let dismissedKey = "yapper.setup.dismissed"

    enum Face: Equatable {
        case hidden
        case card
        case nobody
    }

    /// Hidden unless the vault was read with the lock off and said who this is, or that it is nobody.
    static func face(isLocked: Bool, isRead: Bool, hasCard: Bool, isChrome: Bool = false, isMuted: Bool = false) -> Face {
        guard !isLocked, isRead, !(isChrome && isMuted) else { return .hidden }
        return hasCard ? .card : .nobody
    }

    private var face: Face {
        Self.face(isLocked: yapper.isLocked, isRead: yapper.isRead, hasCard: yapper.snapshot.card != nil, isChrome: isChrome, isMuted: isMuted)
    }

    var body: some View {
        switch face {
        case .hidden: symbol("person.crop.circle")
        case .card:
            if let card = yapper.snapshot.card { YapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: size) }
        case .nobody:
            symbol(glyph).overlay(alignment: .topTrailing) {
                if !isSetupDismissed { Circle().fill(Palette.accent).frame(width: 7, height: 7).accessibilityHidden(true) }
            }
        }
    }

    private func symbol(_ name: String) -> some View {
        let isGlyph = name == "person.fill"
        return Image(systemName: name)
            .font(.system(size: isGlyph ? size * 0.44 : size * 0.86))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background { if isGlyph { Circle().fill(Color.secondary.opacity(0.14)) } }
            .accessibilityHidden(true)
    }
}

/// Somebody in People & Voices. Linked to a contact they have that contact's photo or monogram, with a
/// small mark that says so; anybody else keeps their initials.
struct PersonAvatar: View {
    let yapper: YapperModel
    let person: QuickSortDesk.Person
    let contact: YapperContact?
    var size: CGFloat = 34

    var body: some View {
        if let contact {
            YapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: size)
                .overlay(alignment: .bottomTrailing) {
                    let isVerified = contact.trust == .verifiedInPerson
                    Image(systemName: isVerified ? "checkmark.seal.fill" : "link")
                        .font(.system(size: isVerified ? 13 : 7.5, weight: .bold))
                        .foregroundStyle(isVerified ? Color.green : Color.primary)
                        .frame(width: 14, height: 14)
                        .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                        .offset(x: 3, y: 3)
                        .accessibilityHidden(true)
                }
        } else {
            PersonInitials(name: person.name, colorHex: person.entry.colorHex, isYou: person.entry.isSelfProfile, size: size)
        }
    }
}

// MARK: - Setup

/// A name, a colour and a photo for those who want one: step 1, and the step of the walkthrough.
struct YapperSetupFields: View {
    @ObservedObject var yapper: YapperModel
    @Binding var name: String
    @Binding var color: Int
    var faceSize: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            YapperPhotoWell(
                yapper: yapper, hasPhoto: yapper.draft?.picture != nil, hint: "Optional. It goes to your own devices, and is never in your card.",
                onPick: { data in Task { await yapper.draft(photo: data) } }, onRemove: { yapper.draftNoPhoto() }
            ) {
                let initials = YapperName.initials(of: name)
                YapperFace(monogram: YapperMonogram(text: initials.isEmpty ? "?" : initials, color: color, size: faceSize), picture: yapper.draftPicture)
            }
            TextField("Your name", text: $name).textFieldStyle(.roundedBorder).accessibilityLabel("Your name")
            HStack(spacing: 7) {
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
        }
    }
}

extension YapperModel {
    /// Makes the ID, with the photo that was picked for it. Whether there is one now.
    @MainActor
    func setUp(name: String, color: Int) async -> Bool {
        let typed = YapperName.name(name)
        guard attempt({ try $0.create(name: typed.isEmpty ? CollabNames.defaultDisplayName : typed, color: color) }) != nil,
              let card = snapshot.card else { return false }
        // The card is there whatever becomes of the photo: it can be added again from the card.
        if draft != nil { _ = await edit(name: card.name, tagline: card.tagline, color: card.color, monogram: card.monogram) }
        return true
    }
}

/// Your Card, Who Can Find You, You're Set. Opened from the You card, the empty My Yapper ID page and Chats.
struct YapperSetupSheet: View {
    @ObservedObject var store: AppStore
    @ObservedObject var desk: YapperDesk
    @ObservedObject var yapper: YapperModel
    @ObservedObject var phoneSync: PhoneSyncModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MeAvatar.dismissedKey) private var isSetupDismissed = false

    private enum Step: Int { case card, reach, done }
    private enum Sheet: String, Identifiable {
        case restore, kit
        var id: String { rawValue }
    }

    @State private var step = Step.card
    @State private var name = CollabNames.defaultDisplayName
    @State private var color = 0
    @State private var chosenReach: YapperReach = .everyone
    @State private var isWorking = false
    @State private var madeHere = false
    @State private var foundOn: String?
    @State private var sheet: Sheet?

    private var phoneNote: YapperPhoneNote? {
        YapperPhoneNote.of(phoneSync.snapshot.devices, isRunning: phoneSync.snapshot.isRunning, phones: desk.phones, snapshot: yapper.snapshot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Opened while it was locked already: no name, no card and nothing to type, only the way out.
            if yapper.isLocked {
                PeopleNote(symbol: "lock.fill", text: "People & Voices is locked. You can make your Yapper ID when it’s unlocked.")
                HStack(spacing: 8) {
                    Spacer()
                    Button("Close") { dismiss() }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                }
            } else {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { index in
                        Capsule().fill(Color.primary.opacity(index <= step.rawValue ? 0.9 : 0.2)).frame(width: index == step.rawValue ? 16 : 5, height: 5)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Step \(step.rawValue + 1) of 3")
                switch step {
                case .card: card
                case .reach: reach
                case .done: done
                }
                if let problem = yapper.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
                HStack(spacing: 8) {
                    Spacer()
                    buttons
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear {
            yapper.reload()
            yapper.dropDraft()
            if yapper.snapshot.card != nil { step = .done }
            desk.ask()
        }
        .onChange(of: yapper.snapshot.card?.yapperID) { _, id in
            // It came from the iPhone while this was open: there is nothing left to ask.
            guard id != nil, step == .card, !madeHere else { return }
            foundOn = phoneSync.snapshot.devices.first { desk.phones[$0.deviceId]?.card != nil }?.deviceName ?? "your iPhone"
            step = .done
        }
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
        .onDisappear { yapper.dropDraft() }
        .sheet(item: $sheet, onDismiss: { if step == .card, yapper.snapshot.card != nil { step = .done } }) { sheet in
            switch sheet {
            case .restore: YapperRestoreSheet(yapper: yapper)
            case .kit: YapperKitSheet(yapper: yapper)
            }
        }
    }

    private func heading(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 1 Your Card

    @ViewBuilder private var card: some View {
        heading(
            "Your Card",
            yapper.snapshot.hasForgottenIdentity
                ? "This Mac still has the ID you had before. It is used again."
                : "What you hand to people you meet. No account and no server: it is made on this Mac and stays with you.")
        YapperSetupFields(yapper: yapper, name: $name, color: $color)
        if case .coming(let phone)? = phoneNote {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                PeopleNote(symbol: "iphone", text: "Found a Yapper ID on \(phone). Syncing it here…")
            }
        }
        Menu("I already have one") {
            Button("From My iPhone…") {
                dismiss()
                // Deleted here on purpose: then it only comes back when asked for.
                if yapper.snapshot.wasErased { desk.useThePhones() } else {
                    store.selectedSettingsCategory = .devices
                    store.selectedTab = .settings
                }
            }
            Button("From a Recovery Kit…") { sheet = .restore }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.system(size: 12))
    }

    // MARK: 2 Who Can Find You

    @ViewBuilder private var reach: some View {
        heading(
            "Who Can Find You",
            "Yap has no server. Messages go straight between your devices and nearby Yaps. Everyone is on by default so people nearby can find you right away, with no extra battery use.")
        VStack(spacing: 0) {
            choice("Everyone", "Anyone nearby with Yap can see your name and connect.", isOn: chosenReach == .everyone) { chosenReach = .everyone }
            Divider()
            choice("Contacts Only", "Only people whose card you have can tell when you’re near.", isOn: chosenReach == .contactsOnly) { chosenReach = .contactsOnly }
            Divider()
            choice("Nobody for Now", "You stay hidden. Messages wait until you change this.", isOn: chosenReach == .nobody) { chosenReach = .nobody }
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
        if chosenReach.givesConsent { YapperHint("macOS may ask to find devices on your network. Yap uses it only for this.") }
    }

    private func choice(_ title: String, _ text: String, isOn: Bool, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 16))
                    .foregroundStyle(isOn ? Palette.accent : Color.secondary.opacity(0.5))
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: 3 You're Set

    @ViewBuilder private var done: some View {
        heading(
            "You’re Set",
            foundOn.map { "Found your Yapper ID on \($0). Your contacts and teams come with it." }
                ?? "This is your card. Hand it to somebody and you can chat when you’re near each other.")
        if let card = yapper.snapshot.card {
            PeopleCard {
                HStack(spacing: 12) {
                    YapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.name).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                        if !card.tagline.isEmpty { Text(card.tagline).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer(minLength: 6)
                    YapperBadgeView(badge: card.badge, size: 30)
                }
            }
        }
        HStack(spacing: 8) {
            Menu("Add Your First Contact") {
                Button("Paste Link") {
                    // The clipboard is not read behind the lock.
                    guard !yapper.isLocked else { return }
                    yapper.paste(NSPasteboard.general.string(forType: .string) ?? "")
                    finish(opensPage: true)
                }
                Button("Open .yapper File…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.yapperCard]
                    // The lock may have come on while the panel was open.
                    guard panel.runModal() == .OK, let url = panel.url, !yapper.isLocked else { return }
                    finish(opensPage: false)
                    _ = desk.open(url)
                }
            }
            .fixedSize()
            Button("Make a Recovery Kit…") { sheet = .kit }.buttonStyle(MatteButtonStyle())
        }
        YapperHint("There’s no account, so nobody can reset this for you. A recovery kit is the way back if every device is gone.")
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        switch step {
        case .card:
            Button("Not Now") {
                isSetupDismissed = true
                dismiss()
            }
            .buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            Button(isWorking ? "Making It…" : "Continue") {
                isWorking = true
                madeHere = true
                Task { @MainActor in
                    let made = await yapper.setUp(name: name, color: color)
                    isWorking = false
                    if made { step = .reach } else { madeHere = false }
                }
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .disabled(isWorking)
            .keyboardShortcut(.defaultAction)
        case .reach:
            Button("Continue") {
                // One of the clicks that say this Mac may be looked for.
                if chosenReach.givesConsent { store.mesh.choose(chosenReach) } else { store.mesh.answerNearby() }
                step = .done
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
            .keyboardShortcut(.defaultAction)
        case .done:
            Button("Done") { finish(opensPage: false) }.buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
        }
    }

    private func finish(opensPage: Bool) {
        isSetupDismissed = true
        if opensPage { desk.wantsPage = true }
        dismiss()
    }
}

/// The walkthrough's step: a name that is there already, one click to make the card, or "Not Now".
struct OnboardingYapperStage: View {
    @ObservedObject var store: AppStore
    @ObservedObject var desk: YapperDesk
    @ObservedObject var yapper: YapperModel
    @ObservedObject var phoneSync: PhoneSyncModel
    /// "Not Now", and what follows a card that was made.
    let onNext: () -> Void
    @State private var name = CollabNames.defaultDisplayName
    @State private var color = 0
    @State private var isWorking = false

    init(store: AppStore, onNext: @escaping () -> Void) {
        self.store = store
        desk = store.yapper
        yapper = store.yapper.model
        phoneSync = store.phoneSync
        self.onNext = onNext
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if yapper.isLocked {
                PeopleNote(symbol: "lock.fill", text: "People & Voices is locked. You can make your Yapper ID there later.")
            } else if let card = yapper.snapshot.card {
                HStack(spacing: 10) {
                    YapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        Text("Your Yapper ID is ready.").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
            } else if case .coming(let phone)? = YapperPhoneNote.of(
                phoneSync.snapshot.devices, isRunning: phoneSync.snapshot.isRunning, phones: desk.phones, snapshot: yapper.snapshot) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Syncing your Yapper ID from \(phone)…").font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                YapperSetupFields(yapper: yapper, name: $name, color: $color, faceSize: 48)
                if let problem = yapper.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
                HStack(spacing: 8) {
                    Button(isWorking ? "Making It…" : "Create My Yapper ID") {
                        isWorking = true
                        Task { @MainActor in
                            _ = await yapper.setUp(name: name, color: color)
                            isWorking = false
                        }
                    }
                    .buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(isWorking)
                    Button("Not Now", action: onNext).buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            yapper.reload()
            desk.ask()
        }
        .onDisappear { yapper.dropDraft() }
    }
}

// MARK: - An iPhone asks

/// The four digits, and who becomes who. In place of an alert: there is room to see both cards, and Return
/// does nothing here. It would give an identity away, or replace one.
struct YapperApprovalSheet: View {
    @ObservedObject var desk: YapperDesk
    @ObservedObject var yapper: YapperModel
    let question: YapperHandoffQuestion

    /// What is on this Mac now, and what the iPhone has: the one that is replaced, and the one that stays.
    private var cards: (stays: YapperCard, staysOn: String, goes: YapperCard?, goesOn: String) {
        let theirs = desk.phones.values.first { $0.name == question.deviceName }?.card
        switch question.kind {
        case .adopt(let card): return (card, "On \(question.deviceName)", yapper.snapshot.card, "On this Mac")
        case .give(let card): return (card, "On this Mac", theirs?.identityKey == card.identityKey ? nil : theirs, "On \(question.deviceName)")
        }
    }

    var body: some View {
        let cards = cards
        VStack(spacing: 14) {
            Text(title).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
            Text(question.matchCode)
                .font(.system(size: 44, weight: .semibold, design: .monospaced)).tracking(4)
                .accessibilityLabel(question.matchCode.map(String.init).joined(separator: " "))
            Text("Does \(question.deviceName) show this number?").font(.system(size: 12.5)).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 10) {
                side(cards.stays, cards.staysOn, "Kept on both", isKept: true)
                if let goes = cards.goes { side(goes, cards.goesOn, "Replaced", isKept: false) }
            }
            Text(detail(hasOther: cards.goes != nil))
                .font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                // Escape says no. Nothing here answers to Return.
                Button("Don’t Allow") { desk.answer(false) }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Allow") { desk.answer(true) }.buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
        .padding(22)
        .frame(width: 440)
        .interactiveDismissDisabled()
    }

    private var title: String {
        if case .adopt = question.kind { return "Use the Yapper ID From \(question.deviceName)?" }
        return "Give Your Yapper ID to \(question.deviceName)?"
    }

    private func detail(hasOther: Bool) -> String {
        switch question.kind {
        case .adopt(let card):
            return "Then this Mac becomes \(card.name), with the same contacts."
                + (hasOther ? " The ID that is on this Mac now signs that it moved." : "")
                + " If the number is another one, or you aren’t doing this right now, don’t allow it."
        case .give(let card):
            return "Then \(question.deviceName) becomes \(card.name) too, with the same contacts. If the number is another one, or you aren’t doing this right now, don’t allow it."
        }
    }

    private func side(_ card: YapperCard, _ place: String, _ fate: String, isKept: Bool) -> some View {
        VStack(spacing: 6) {
            YapperMonogram(text: card.monogram, color: card.color, size: 40)
            Text(card.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center)
            Text(place).font(.system(size: 11)).foregroundStyle(.secondary)
            YapperBadgeView(badge: card.badge, size: 22)
            Text(fate).font(.system(size: 10.5, weight: .medium)).foregroundStyle(isKept ? Color.green : Color.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay { if isKept { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.green.opacity(0.45), lineWidth: 1) } }
        .accessibilityElement(children: .combine)
    }
}
