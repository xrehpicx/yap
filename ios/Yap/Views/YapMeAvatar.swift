import SwiftUI
import YapCore

// The user as the top of a page shows them, the people they linked to a contact, and the two things about
// a Yapper ID that more than one page says: that the Mac has another one, and who can find this iPhone.

/// What is kept of the setup of a Yapper ID, in the app's own defaults: no extension has any use for it.
enum YapYapperSetup {
    /// The user said "Not Now" or closed it: the dot that points at it goes.
    static let dismissedKey = "yap.yapper.setup.dismissed"
}

/// The user's own face: their photo, or their monogram. A plain symbol when nobody may know who this is,
/// and when it cannot be told.
///
///   Privacy Lock on, or the vault not read   `person.crop.circle`
///   a Yapper ID                              the photo, or the coloured monogram
///   none                                     `person.crop.circle`, with a dot until setup is done or dismissed
struct YapMeAvatar: View {
    @ObservedObject var yapper: YapperModel
    var size: CGFloat = 28
    /// Privacy Lock as the page has it. Either this or the model's own hides who it is.
    var isLocked = false
    /// What a You card shows of somebody without an ID.
    var glyph = "person.crop.circle"
    @AppStorage(YapYapperSetup.dismissedKey) private var isSetupDismissed = false

    enum Face: Equatable {
        case hidden
        case card
        case nobody
    }

    /// Hidden unless the vault was read with the lock off and said who this is, or that it is nobody.
    static func face(isLocked: Bool, isRead: Bool, hasCard: Bool) -> Face {
        guard !isLocked, isRead else { return .hidden }
        return hasCard ? .card : .nobody
    }

    private var face: Face {
        Self.face(isLocked: isLocked || yapper.isLocked, isRead: yapper.isRead, hasCard: yapper.snapshot.card != nil)
    }

    var body: some View {
        switch face {
        case .hidden: symbol("person.crop.circle")
        case .card:
            if let card = yapper.snapshot.card {
                let avatar = yapper.snapshot.avatar
                Group {
                    if let picture = yapper.picture(of: avatar) {
                        YapYapperFace(monogram: YapYapperMonogram(text: card.monogram, color: card.color, size: size), picture: picture)
                    } else {
                        monogram(card)
                    }
                }
                .task(id: "\(avatar?.revision ?? 0).\(yapper.pictureRound)") { await yapper.loadPicture(of: avatar) }
            }
        case .nobody:
            symbol(glyph).overlay(alignment: .topTrailing) {
                if !isSetupDismissed {
                    Circle().fill(YapEditorialPalette.accent).frame(width: 7, height: 7)
                        .overlay { Circle().strokeBorder(YapEditorialPalette.canvas, lineWidth: 1) }
                        .accessibilityHidden(true)
                }
            }
        }
    }

    /// The letters, drawn and not set as text: a bar takes a label of text for a word to make room for, and
    /// this is a face, as round as a photo.
    private func monogram(_ card: YapperCard) -> some View {
        let tint = YapperCard.tint(card.color), letters = card.monogram
        return Canvas { context, bounds in
            context.fill(Path(ellipseIn: CGRect(origin: .zero, size: bounds)), with: .color(tint.opacity(0.18)))
            context.draw(
                Text(letters).font(.system(size: bounds.width * 0.38, weight: .bold)).foregroundColor(tint),
                at: CGPoint(x: bounds.width / 2, y: bounds.height / 2))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: name == "person.fill" ? size * 0.46 : size * 0.86, weight: .regular))
            .foregroundStyle(name == "person.fill" ? Color.secondary : YapEditorialPalette.ink)
            .frame(width: size, height: size)
            .background { if name == "person.fill" { Circle().fill(YapEditorialPalette.control) } }
            .accessibilityHidden(true)
    }
}

/// Somebody in People & Voices. Linked to a contact they have that contact's photo or monogram, with a
/// small mark that says so; anybody else keeps their initials.
struct YapPersonAvatar: View {
    let yapper: YapperModel
    let name: String
    let contact: YapperContact?
    var size: CGFloat = 40

    var body: some View {
        if let contact {
            YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: size)
                .overlay(alignment: .bottomTrailing) {
                    let isVerified = contact.trust == .verifiedInPerson
                    Image(systemName: isVerified ? "checkmark.seal.fill" : "link")
                        .font(.system(size: isVerified ? 13 : 7.5, weight: .bold))
                        .foregroundStyle(isVerified ? Color.green : YapEditorialPalette.ink)
                        .frame(width: 14, height: 14)
                        .background(YapEditorialPalette.card, in: Circle())
                        .overlay { if !isVerified { Circle().strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) } }
                        .offset(x: 2, y: 2)
                        .accessibilityHidden(true)
                }
        } else {
            YapPersonInitials(name: name, size: size)
        }
    }
}

/// A pill: the main things to do on Contacts, My Card and the setup. The first of two is on the caret orange.
struct YapCardActionStyle: ButtonStyle {
    var isAccent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(YapCardActionLabel())
            .font(.yap(16, .semibold, relativeTo: .body, limit: 1.3))
            .foregroundStyle(isAccent ? YapEditorialPalette.accentInk : YapEditorialPalette.ink)
            .lineLimit(1)
            // Two of these share a row on a narrow iPhone: a word shrinks before it is cut.
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Capsule().fill(isAccent ? YapEditorialPalette.accent : YapEditorialPalette.control))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

/// A small pill beside a heading or in a row: "Add", "Edit", "Record 10 s".
struct YapPillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(YapCardActionLabel())
            .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.3))
            .foregroundStyle(YapEditorialPalette.ink)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .background(Capsule().fill(YapEditorialPalette.control))
            // As tall as a thumb needs, however small it is drawn.
            .frame(minWidth: 44, minHeight: 44)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// What a section is, in ink, with how many beside it.
struct YapSoftHeader: View {
    let title: String
    var count: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(title).font(.yap(18, .semibold, relativeTo: .headline, limit: 1.6)).foregroundStyle(YapEditorialPalette.ink)
            if let count { Text("\(count)").font(.yap(16, relativeTo: .callout, limit: 1.6).monospacedDigit()).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A word about somebody at the end of their row: how sure their card is, or that they may be a contact.
struct YapStatusPill: View {
    enum Tone { case good, quiet, ask }
    let text: String
    var tone = Tone.quiet

    var body: some View {
        let color: Color = tone == .good ? .green : tone == .ask ? YapEditorialPalette.ochreInk : YapEditorialPalette.ink2
        Text(text)
            .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.3))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background((tone == .quiet ? YapEditorialPalette.control : color.opacity(0.14)), in: Capsule())
            .fixedSize()
    }
}

/// A symbol in a soft circle, over the title of a page that explains something.
struct YapSoftSymbol: View {
    let name: String
    var size: CGFloat = 56

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size * 0.4, weight: .medium))
            .foregroundStyle(YapEditorialPalette.ink)
            .frame(width: size, height: size)
            .background(YapEditorialPalette.control, in: Circle())
            .accessibilityHidden(true)
    }
}

private struct YapCardActionLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.imageScale(.medium)
            configuration.title
        }
    }
}

// MARK: - The Mac is somebody else

/// At the top of Chats and of My Card: nothing was changed, and one tap leads to the choice.
struct YapYapperConflictBanner: View {
    @ObservedObject var autoSync: YapperAutoSync
    @ObservedObject var yapper: YapperModel
    /// The Macs an ID can be handed to.
    let macs: [YapPairedMac]
    let onChoose: () -> Void

    /// The Mac's card, when it is another person than this iPhone and can be asked.
    static func theirs(_ status: YapperAutoSync.Status, mine: YapperCard?, macs: [YapPairedMac]) -> YapperCard? {
        #if DEBUG && targetEnvironment(simulator)
        if let sample = YapYapperSamples.conflict, mine != nil { return sample }
        #endif
        guard case .differs(let theirs, let id, _) = status, let mine, theirs.identityKey != mine.identityKey,
              macs.contains(where: { $0.id == id }) else { return nil }
        return theirs
    }

    var body: some View {
        if Self.theirs(autoSync.status, mine: yapper.snapshot.card, macs: macs) != nil {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text("Your Mac has a different Yapper ID").font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(YapEditorialPalette.ochre)
                }
                Text("Nothing was changed. Until you choose, each device keeps its own.")
                    .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Choose Which to Keep", action: onChoose)
                    .buttonStyle(YapMatteButtonStyle(height: 44))
                    .accessibilityIdentifier("yapper_conflict_choose")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("yapper_conflict")
        }
    }
}

// MARK: - Who can find this iPhone

/// The one setting. Picking who can find this iPhone is also what says that it may be looked for at all,
/// and nothing else says so.
struct YapWhoCanFindYouPicker: View {
    @ObservedObject var chats: YapChatsModel
    /// Watched here: Everyone ends by itself, and the choice is kept in the vault.
    @ObservedObject var yapper: YapperModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Picker("Visible To", selection: Binding(get: { chats.reach(at: context.date) }, set: { chats.choose($0) })) {
                ForEach(YapperReach.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("yapper_visibility")
        }
    }
}
