import SwiftUI
import YapCore

/// Contacts, pushed on the Meetings tab from the user's own face at the top left: who you are, the people
/// whose card you have, and under them the voices Yap has heard that are nobody's contact yet.
///
/// With Privacy Lock on it shows nothing: not who the user is, not how many contacts, and not who was heard.
struct YapContactsView: View {
    @ObservedObject var yapper: YapperModel
    @ObservedObject var people: YapPeopleModel
    @ObservedObject var autoSync: YapperAutoSync
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    @State private var isAdding = false
    @State private var isSwapping = false
    @State private var isResolving = false
    /// What was picked in Add Contact, done once that sheet is gone.
    @State private var picked: YapYapperAddContactView.Pick?

    private var isLocked: Bool { yapper.isLocked || people.isLocked || model.settings.privacyLockEnabled }
    private var book: YapperBook { yapper.snapshot.book }
    private var handoffMacs: [YapPairedMac] { sync.pairedMacs.filter(YapperHandoffClient.canHandOff) }
    /// Heard in a meeting, and nobody's contact.
    private var others: [YapPersonSummary] { people.contents.people.filter { $0.linkedYapperID.flatMap { book.contact($0) } == nil } }

    var body: some View {
        Group {
            if isLocked {
                YapYapperLockedView(isHolding: yapper.isHolding)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        if let problem = yapper.problem {
                            YapPeopleProblem(text: problem)
                        } else if let notice = yapper.notice {
                            Label(notice, systemImage: "checkmark.circle").font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
                                .accessibilityIdentifier("contacts_notice")
                        }
                        YapYapperConflictBanner(autoSync: autoSync, yapper: yapper, macs: handoffMacs) { isResolving = true }
                        me
                        if yapper.snapshot.card != nil { contacts }
                        voices
                    }
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.vertical, 14)
                }
                .yapFloatingBarClearance()
            }
        }
        .yapEditorialCanvas()
        .navigationTitle("Contacts")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Asked again: when the lock went off, saving that may have taken a second try.
            model.setYapperLocked(model.settings.privacyLockEnabled)
            yapper.reload()
            people.reload()
            people.reconcileLinks(with: yapper)
            autoSync.request()
        }
        .onChange(of: model.turns.count) { _, _ in people.reload() }
        .onChange(of: isLocked) { _, locked in
            guard locked else { return }
            (isAdding, isSwapping, isResolving, picked) = (false, false, false, nil)
        }
        .sheet(isPresented: $isAdding, onDismiss: afterAdding) { YapYapperAddContactView(yapper: yapper) { picked = $0 } }
        .sheet(isPresented: $isResolving, onDismiss: { autoSync.request() }) {
            YapYapperHandoffView(
                yapper: yapper, macs: handoffMacs, isLocked: model.yapperLock, onCreate: { model.isSettingUpYapperID = true }
            ) { autoSync.settled(with: $0) }
        }
        .fullScreenCover(isPresented: $isSwapping) {
            YapYapperSwapView(yapper: yapper, isLocked: { model.yapperLock.isLocked })
        }
    }

    private func afterAdding() {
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

    // MARK: Me

    @ViewBuilder private var me: some View {
        if let card = yapper.snapshot.card, let share = yapper.snapshot.share {
            // Straight on the page, with nothing drawn round it: who this is, and the two things to do with the card.
            VStack(alignment: .leading, spacing: 18) {
                Button { model.openSettings(.yapperID) } label: {
                    HStack(spacing: 16) {
                        YapMeAvatar(yapper: yapper, size: 68, isLocked: isLocked)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(card.name).font(.yap(24, .bold, relativeTo: .title2, limit: 1.4)).foregroundStyle(YapEditorialPalette.ink).lineLimit(2)
                                .accessibilityIdentifier("contacts_me_name")
                            HStack(spacing: 4) {
                                Text(card.tagline.isEmpty ? "My Card" : card.tagline).lineLimit(1)
                                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                            }
                            .font(.yap(14, relativeTo: .subheadline, limit: 1.6)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 68)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens My Card")
                .accessibilityIdentifier("contacts_me")
                HStack(spacing: 10) {
                    Button { isSwapping = true } label: { Label("Swap in Person", systemImage: "qrcode.viewfinder") }
                        .buttonStyle(YapCardActionStyle(isAccent: true))
                        .accessibilityIdentifier("contacts_swap")
                    ShareLink(item: share.webLink, preview: SharePreview("\(card.name)’s Yapper ID")) {
                        Label("Share Card", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(YapCardActionStyle())
                    .accessibilityIdentifier("contacts_share")
                }
            }
            .padding(.top, 6)
        } else if yapper.isRead {
            VStack(spacing: 14) {
                YapMeAvatar(yapper: yapper, size: 68, isLocked: isLocked, glyph: "person.fill")
                VStack(spacing: 6) {
                    Text("Your Yapper ID").font(.yap(22, .bold, relativeTo: .title2, limit: 1.4))
                    Text("A card to hand to people you meet, so you can chat when you’re near each other. No account, no server.")
                        .font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                Button("Set Up Your Yapper ID") { model.isSettingUpYapperID = true }
                    .buttonStyle(YapCardActionStyle(isAccent: true))
                    .accessibilityIdentifier("contacts_set_up")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        }
    }

    // MARK: Your Contacts

    private var contacts: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                YapSoftHeader(title: "Your Contacts", count: book.contacts.isEmpty ? nil : book.contacts.count)
                Spacer(minLength: 8)
                Button { isAdding = true } label: { Label("Add", systemImage: "plus") }
                    .buttonStyle(YapPillStyle())
                    .accessibilityLabel("Add Contact")
                    .accessibilityIdentifier("contacts_add")
            }
            if book.contacts.isEmpty {
                VStack(spacing: 10) {
                    YapSoftSymbol(name: "person.2")
                    Text("Nobody yet").font(.yap(17, .semibold, relativeTo: .headline))
                    Text("Swap in person when you meet somebody, or add them from a link or a file.")
                        .font(.yap(14, relativeTo: .subheadline, limit: 2)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            }
            ForEach(book.sorted) { contact in
                HStack(spacing: 2) {
                    NavigationLink(value: YapMeetingsRoute.contact(contact.id)) { row(contact) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("contacts_row")
                    Button { model.chats.show(contact.id) } label: {
                        Image(systemName: "bubble.left").font(.system(size: 16, weight: .medium)).foregroundStyle(YapEditorialPalette.ink)
                            .frame(width: 38, height: 38).background(YapEditorialPalette.control, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Message \(contact.name)")
                    .accessibilityIdentifier("contacts_message")
                }
            }
        }
    }

    private func row(_ contact: YapperContact) -> some View {
        let voice = people.contents.people.first { $0.linkedYapperID.map(contact.allIDs.contains) == true }
        return HStack(spacing: 14) {
            YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 46)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(contact.name).font(.yap(17, .medium, relativeTo: .body)).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
                    if contact.trust == .verifiedInPerson { YapStatusPill(text: "Verified", tone: .good) }
                }
                Text([Self.trust(contact.trust), voice == nil ? nil : "Voice known"].compactMap { $0 }.joined(separator: " · "))
                    .font(.yap(13, relativeTo: .footnote, limit: 1.6)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([contact.name, contact.trust.label, voice == nil ? nil : "Voice known"].compactMap { $0 }.joined(separator: ", "))
    }

    /// How they were added, under their name. That they were verified is said beside the name.
    static func trust(_ trust: YapperTrust) -> String {
        switch trust {
        case .addedViaLink: return "Added via link"
        case .scannedInPerson, .verifiedInPerson: return "Met in person"
        }
    }

    // MARK: Voices & Other People

    /// A few of those who were heard and are nobody's contact, and the way to all of them: sorting, Sync History
    /// and Remember Voices are on that page, and not on this one.
    @ViewBuilder private var voices: some View {
        let cards = people.contents.cards.count, book = book
        let suggested = Set(people.suggestions(in: book).map(\.personID)), shown = Array(others.prefix(3))
        VStack(alignment: .leading, spacing: 4) {
            NavigationLink(value: YapMeetingsRoute.voices) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    YapSoftHeader(title: "Voices & Other People")
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens People & Voices")
            .accessibilityIdentifier("contacts_all_voices")
            Text(Self.summary(people: people.contents.people.count, toSort: cards))
                .font(.yap(13, relativeTo: .footnote, limit: 1.6)).foregroundStyle(cards > 0 ? YapEditorialPalette.ochreInk : Color.secondary)
                .padding(.top, -8).padding(.bottom, 4)
            ForEach(shown) { person in
                NavigationLink(value: YapMeetingsRoute.person(person.id)) {
                    HStack(spacing: 14) {
                        YapPersonInitials(name: person.name, size: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.name).font(.yap(17, .medium, relativeTo: .body)).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
                            Text(YapPeopleFormat.heard(person)).font(.yap(13, relativeTo: .footnote, limit: 1.6)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if suggested.contains(person.id) { YapLinkChip() }
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.quaternary)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("contacts_voice_row")
            }
        }
    }

    /// "4 people · 2 voices to sort", or what that page is for when nobody was heard yet.
    static func summary(people: Int, toSort: Int) -> String {
        let heard = people == 0 ? nil : YapEditorialFormat.count(people, "person", "people")
        let sort = toSort == 0 ? nil : "\(YapEditorialFormat.count(toSort, "voice")) to sort"
        let parts = [heard, sort].compactMap { $0 }
        return parts.isEmpty ? "Your voice, who Yap has heard, and Sync History" : "Heard in your meetings: " + parts.joined(separator: " · ")
    }
}

/// On somebody who may be one of the user's contacts: the page asks.
struct YapLinkChip: View {
    var body: some View {
        YapStatusPill(text: "Link?", tone: .ask)
            .accessibilityLabel("May be one of your contacts")
            .accessibilityIdentifier("people_link_chip")
    }
}

/// A card somebody handed over, from a link or a file: asked about once, at the root, over whichever page is there.
struct YapYapperQuestionHost: ViewModifier {
    @ObservedObject var yapper: YapperModel

    func body(content: Content) -> some View {
        content.sheet(item: $yapper.question) { YapYapperQuestionView(yapper: yapper, question: $0) }
    }
}
