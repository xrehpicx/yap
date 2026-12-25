import SwiftUI
import YapCore
import YapMesh
import YapSpaces

// A meeting with contacts, from the Meetings tab: everybody's own device writes down its own person, and all of them
// have the one transcript. What goes on underneath is the table (`YapTableSession`): nobody is recorded who did not say
// yes on their own device.
//
//   the card      under the recorder: begin one, the one that goes on, or somebody who asks
//   the picker    whom to ask
//
// Recording alone stays the key above it: one tap, and nothing here is asked about it.

extension YapMeetingsRoute {
    /// A page with the names of others on it, which Privacy Lock takes away.
    var isTogether: Bool {
        switch self {
        case .together, .togetherRecord: return true
        default: return false
        }
    }
}

// MARK: - The card

/// Under the recorder of the Meetings tab.
struct YapMeetingsTogetherCard: View {
    /// Says so too when the table or the one who sits at it does.
    @ObservedObject var spaces: YapSpacesModel
    @ObservedObject var chats: YapChatsModel
    @ObservedObject var yapper: YapperModel
    let choose: () -> Void
    let open: () -> Void
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    private var table: YapTableDesk { spaces.table }
    private var session: YapTableSession { spaces.table.session }
    private var isLocked: Bool { spaces.isLocked || spaces.gate.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        VStack(spacing: 10) {
            if !isLocked, session.isSeated {
                live
            } else {
                let circle = spaces.circle()
                YapMeetingInvitations(spaces: spaces, invitations: circle.invitations)
                // One microphone: while a meeting is recorded alone there is nothing to begin here.
                if model.activeMeeting == nil, circle.invitations.isEmpty {
                    if isLocked || circle.obstacle == .locked { locked } else { start(circle) }
                }
            }
        }
    }

    private func start(_ circle: YapTableCircle) -> some View {
        Button {
            YapHaptics.light()
            choose()
        } label: {
            row("person.2.fill", "With Contacts", Self.line(circle)) {
                HStack(spacing: -8) {
                    ForEach(circle.near.prefix(3)) { contact in
                        YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 28)
                            .padding(2).background(YapEditorialPalette.card, in: Circle())
                    }
                }
                .accessibilityHidden(true)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .buttonStyle(YapMeetingCardButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Choose who to record with")
        .accessibilityIdentifier("meetings_with_contacts")
    }

    static func line(_ circle: YapTableCircle) -> String {
        if circle.obstacle == .ghost { return "You’re in Ghost Mode" }
        guard !circle.near.isEmpty else { return "Everybody’s phone writes down its own person" }
        return circle.near.count <= 2 ? YapperReach.nearbyLine(circle.near.map { firstName($0.name) }) : "\(circle.near.count) contacts nearby"
    }

    static func firstName(_ name: String) -> String { name.split(separator: " ").first.map(String.init) ?? name }

    /// The one that goes on, and the way back to it.
    private var live: some View {
        Button {
            YapHaptics.light()
            open()
        } label: {
            row(nil, session.title, liveLine) {
                TimelineView(.periodic(from: session.startedAt, by: 1)) { context in
                    Text(YapEditorialFormat.clock(max(0, context.date.timeIntervalSince(session.startedAt))))
                        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.3)).monospacedDigit()
                }
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .buttonStyle(YapMeetingCardButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the meeting")
        .accessibilityIdentifier("meetings_with_contacts_live")
    }

    private var liveLine: String {
        if session.isOut { return "You’re sitting out" }
        // Nobody has sat down yet but the one who asked.
        if session.seats.count == 1, !spaces.asked.isEmpty { return "Waiting for \(YapSpaceWords.firstNames(spaces.asked.map(\.name)))" }
        return "\(session.present.count) here"
    }

    /// Nobody's name, and not that there is somebody.
    private var locked: some View {
        row("lock.fill", "With Contacts", "Off while Privacy Lock is on") { EmptyView() }
            .opacity(0.6)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("meetings_with_contacts_locked")
    }

    private func row(_ symbol: String?, _ title: String, _ line: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(YapEditorialPalette.control)
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                } else {
                    Circle().fill(session.isOut || table.isMuted ? YapEditorialPalette.ink2 : YapEditorialPalette.accent).frame(width: 12, height: 12)
                }
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.yap(16, .semibold, relativeTo: .body, limit: 1.8)).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                Text(line).font(.yap(13, relativeTo: .footnote, limit: 1.8)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .foregroundStyle(YapEditorialPalette.ink)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 64)
        .yapEditorialCard()
        .contentShape(Rectangle())
    }
}

/// Dims under the finger.
private struct YapMeetingCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.6 : 1) }
}

/// Whoever asks this person to a meeting now. Nobody does in Ghost Mode, and none is shown under Privacy Lock.
struct YapMeetingInvitations: View {
    @ObservedObject var spaces: YapSpacesModel
    /// Of `YapTableCircle`: empty under the lock and in Ghost Mode.
    let invitations: [YapTableInvitation]
    @EnvironmentObject private var model: YapAppModel

    private var table: YapTableDesk { spaces.table }
    private var session: YapTableSession { spaces.table.session }

    var body: some View {
        if !session.isSeated {
            ForEach(invitations) { invitation in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        YapChatAvatar(card: invitation.from, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(invitation.title).font(.yap(16, .semibold, relativeTo: .body, limit: 1.8)).foregroundStyle(YapEditorialPalette.ink).lineLimit(2)
                            Text("\(invitation.from.name) is asking you to join").font(.yap(13, relativeTo: .footnote, limit: 1.8))
                                .foregroundStyle(YapEditorialPalette.ink2)
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                    if let problem = table.problem { YapPeopleProblem(text: problem) }
                    Text(words(invitation)).font(.yap(13, relativeTo: .footnote, limit: 1.8)).foregroundStyle(YapEditorialPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Not Now") { session.decline(invitation) }.buttonStyle(YapMeetingChoiceStyle())
                            .accessibilityIdentifier("table_decline")
                        Button(session.phase == .unheard ? "Try Again" : "Join") { spaces.join(invitation) }.buttonStyle(YapMeetingChoiceStyle(isMain: true))
                            .disabled(session.phase == .knocking || model.activeMeeting != nil)
                            .accessibilityIdentifier("table_join")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .yapEditorialCard()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("meetings_invitation")
            }
        }
    }

    private func words(_ invitation: YapTableInvitation) -> String {
        if model.activeMeeting != nil { return "You can join once the meeting you’re recording is over." }
        switch session.phase {
        case .knocking: return "Listening for the chime…"
        case .unheard: return "The chime wasn’t made out. Come closer and try again, or have \(invitation.from.name) let you in."
        default: return "Your iPhone writes down what you say. Nobody gets any sound."
        }
    }
}

/// Two beside each other, each half as wide.
private struct YapMeetingChoiceStyle: ButtonStyle {
    var isMain = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.4))
            .foregroundStyle(isMain ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isMain ? YapEditorialPalette.ink : YapEditorialPalette.control, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

// MARK: - The picker

/// Whom to ask: the contacts who are here, and below them those who are not. Nobody is asked before Start is tapped.
struct YapMeetingContactsPicker: View {
    /// Another page that this one makes way for.
    enum Way { case identity, contacts }

    @ObservedObject var spaces: YapSpacesModel
    @ObservedObject var chats: YapChatsModel
    @ObservedObject var yapper: YapperModel
    let go: (Way) -> Void

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var title = ""
    @State private var search = ""
    @State private var chosen: [String] = []

    private var table: YapTableDesk { spaces.table }
    private var session: YapTableSession { spaces.table.session }
    private var isLocked: Bool { spaces.isLocked || spaces.gate.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        let circle = spaces.circle()
        NavigationStack {
            Group {
                switch circle.obstacle {
                case .locked: YapMeetingsLockedView()
                case .noIdentity:
                    empty("person.crop.circle.badge.plus", "Make Your Yapper ID First", "It tells the others who’s asking them.", "Make My Yapper ID") { leave(.identity) }
                case .ghost:
                    empty("eye.slash", "You’re in Ghost Mode", "Nobody can find you, so you can’t ask anybody. You can still record on your own.", "Be Visible") { chats.beVisible() }
                        .accessibilityIdentifier("with_contacts_ghost")
                case .noContacts:
                    empty("person.2", "No Contacts Yet", "Add the people you meet. You both need Yap.", "Open Contacts") { leave(.contacts) }
                case .notLooking, nil: people(circle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .navigationTitle(isLocked ? "" : "With Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close").accessibilityIdentifier("with_contacts_close")
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onAppear {
            guard !spaces.gate.isLocked else { return dismiss() }
            chats.wake()
            if !yapper.hasLoaded { yapper.reload() }
        }
        .onChange(of: isLocked, initial: true) { _, isLocked in
            guard isLocked else { return }
            (title, search, chosen) = ("", "", [])
            dismiss()
        }
        // It has begun, or somebody else's was joined.
        .onChange(of: session.isSeated) { _, isSeated in if isSeated { dismiss() } }
        // A recording was begun from outside, by the Action Button for one.
        .onChange(of: model.activeMeeting != nil) { _, isRecording in if isRecording { dismiss() } }
    }

    private func leave(_ way: Way) {
        go(way)
        dismiss()
    }

    // MARK: Whom

    private func people(_ circle: YapTableCircle) -> some View {
        let near = found(circle.near), away = found(circle.away), isSearching = !words.isEmpty, teams = isSearching ? [] : circle.teams
        return List {
            Group {
                YapMeetingInvitations(spaces: spaces, invitations: circle.invitations)
                header(circle)
                if let problem = table.problem, circle.invitations.isEmpty { YapPeopleProblem(text: problem) }
                if circle.obstacle == .notLooking { looking } else if chats.status.isNetworkUnavailable { network }
            }
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: YapEditorialPalette.margin, bottom: 4, trailing: YapEditorialPalette.margin))
            if isSearching, near.isEmpty, away.isEmpty {
                Text("No matches").font(.yap(17, .semibold, relativeTo: .headline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                    .frame(maxWidth: .infinity).padding(.top, 40)
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    .accessibilityIdentifier("with_contacts_no_matches")
            }
            if !isSearching || !near.isEmpty { Section {
                ForEach(teams) { team in
                    let members = circle.members(of: team).map(\.id)
                    choice(team.name, YapSpaceWords.names(circle.members(of: team).map(\.name)), isOn: Set(chosen) == Set(members), isLast: near.isEmpty && team.id == teams.last?.id) {
                        Image(systemName: "person.3.fill").font(.system(size: 14)).frame(width: 44, height: 44).background(YapEditorialPalette.control, in: Circle())
                    } act: { chosen = Set(chosen) == Set(members) ? [] : members }
                }
                ForEach(near) { contact in
                    choice(contact.name, isOn: chosen.contains(contact.id), isLast: contact.id == near.last?.id) { avatar(contact) } act: {
                        if let place = chosen.firstIndex(of: contact.id) { chosen.remove(at: place) } else { chosen.append(contact.id) }
                    }
                    .accessibilityIdentifier("table_person")
                }
                if near.isEmpty, circle.obstacle == nil {
                    Text("Nobody you know is nearby yet.")
                        .font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).frame(minHeight: 44)
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
            } header: { heading("Nearby") } }
            if !away.isEmpty {
                Section {
                    ForEach(away) { contact in
                        HStack(spacing: 12) {
                            avatar(contact).opacity(0.5)
                            Text(contact.name).font(.yap(16, relativeTo: .body, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                        .modifier(YapMeetingPersonRow(isLast: contact.id == away.last?.id))
                        .accessibilityElement(children: .combine)
                        .accessibilityValue("Not nearby")
                    }
                } header: { heading("Not Nearby", "They need Yap open, and to be near.") }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, 44)
        .modifier(YapMeetingSearch(text: $search, isOn: circle.near.count + circle.away.count > 8))
        // Not over the foot, whose button would take it for its own.
        .accessibilityIdentifier("with_contacts_list")
        .safeAreaInset(edge: .bottom) { foot(circle.cards(chosen)) }
    }

    private var words: String { search.trimmingCharacters(in: .whitespaces) }

    private func found(_ contacts: [YapperContact]) -> [YapperContact] {
        words.isEmpty ? contacts : contacts.filter { $0.name.localizedCaseInsensitiveContains(words) }
    }

    private func avatar(_ contact: YapperContact) -> some View { YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 44) }

    private func heading(_ text: String, _ line: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text).font(.yap(13, .semibold, relativeTo: .footnote, limit: 2))
            if let line { Text(line).font(.yap(13, relativeTo: .footnote, limit: 2)).fixedSize(horizontal: false, vertical: true) }
        }
        .foregroundStyle(YapEditorialPalette.ink2).textCase(nil)
        .listRowInsets(EdgeInsets(top: 8, leading: YapEditorialPalette.margin, bottom: 4, trailing: YapEditorialPalette.margin))
    }

    /// What it is called, and who is in it so far. A tap on a face takes it out again.
    private func header(_ circle: YapTableCircle) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Meeting title", text: $title, prompt: Text("Meeting title").foregroundStyle(YapEditorialPalette.ink.opacity(0.3)))
                .font(.yap(22, .bold, relativeTo: .title2, limit: 1.6)).submitLabel(.done).frame(minHeight: 44)
                .accessibilityHint("Optional").accessibilityIdentifier("table_title")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    if let card = yapper.snapshot.card {
                        VStack(spacing: 5) {
                            YapYapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 52)
                            Text("You").font(.yap(12, .medium, relativeTo: .caption1, limit: 1.4))
                        }
                        .accessibilityElement(children: .combine)
                    }
                    ForEach(chosen.compactMap { id in circle.near.first { $0.id == id } }) { contact in
                        Button {
                            YapHaptics.selection()
                            chosen.removeAll { $0 == contact.id }
                        } label: {
                            VStack(spacing: 5) {
                                YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 52)
                                    .overlay(alignment: .topTrailing) {
                                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(YapEditorialPalette.canvas)
                                            .frame(width: 20, height: 20).background(YapEditorialPalette.ink, in: Circle())
                                            .padding(1.5).background(YapEditorialPalette.canvas, in: Circle()).offset(x: 5, y: -4)
                                    }
                                Text(YapMeetingsTogetherCard.firstName(contact.name))
                                    .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.4)).lineLimit(1).frame(maxWidth: 64)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(contact.name)")
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .foregroundStyle(YapEditorialPalette.ink)
                .padding(.vertical, 5)
            }
            .scrollClipDisabled()
            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: chosen)
        }
        .padding(.top, 4)
    }

    private func choice(_ name: String, _ line: String? = nil, isOn: Bool, isLast: Bool, @ViewBuilder _ picture: () -> some View, act: @escaping () -> Void) -> some View {
        Button {
            YapHaptics.selection()
            act()
        } label: {
            HStack(spacing: 12) {
                picture()
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.yap(16, .medium, relativeTo: .body, limit: 2)).foregroundStyle(YapEditorialPalette.ink)
                    if let line { Text(line).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1) }
                }
                Spacer(minLength: 0)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 23))
                    .foregroundStyle(isOn ? YapEditorialPalette.ink : YapEditorialPalette.ink.opacity(0.25)).accessibilityHidden(true)
            }
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(YapMeetingPersonRow(isLast: isLast))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: Start

    /// Counted anew from those who are here: somebody who walked off meanwhile is not waited for.
    private func foot(_ cards: [YapperCard]) -> some View {
        VStack(spacing: 8) {
            Button(cards.isEmpty ? "Start" : "Start with \(YapSpaceWords.names(cards.map(\.name)))") {
                if spaces.meet(title: title, with: chosen) { YapHaptics.medium() }
            }
            .buttonStyle(YapPrimaryButtonStyle()).lineLimit(1).minimumScaleFactor(0.75)
            .disabled(cards.isEmpty || session.phase == .knocking || model.activeMeeting != nil)
            .accessibilityIdentifier("table_start")
            Text("They’re asked on their own phone. Nobody is recorded unless they join, and only words are shared.")
                .font(.yap(12, relativeTo: .caption1, limit: 1.6)).foregroundStyle(YapEditorialPalette.ink2).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, YapEditorialPalette.margin).padding(.top, 10).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(YapEditorialPalette.canvas)
    }

    // MARK: Why there is nobody

    private var looking: some View {
        notice("Yap isn’t looking for people nearby. Your contacts can find you once you’re visible.") {
            Button("Be Visible") { chats.startChatting() }.buttonStyle(YapPillStyle()).accessibilityIdentifier("with_contacts_visible")
        }
    }

    private var network: some View {
        notice("Yap can’t look for people nearby. Allow Local Network in Settings.") {
            Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }.buttonStyle(YapPillStyle())
        }
    }

    private func notice(_ text: String, @ViewBuilder _ action: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).font(.yap(14, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).fixedSize(horizontal: false, vertical: true)
            action()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func empty(_ symbol: String, _ title: String, _ text: String, _ action: String, act: @escaping () -> Void) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(text)
        } actions: {
            Button(action, action: act).buttonStyle(YapPrimaryButtonStyle()).lineLimit(1).minimumScaleFactor(0.7).frame(width: 240)
        }
    }
}

/// One person in the list, with the line below them under their name.
private struct YapMeetingPersonRow: ViewModifier {
    /// None under the last one, and none over the first.
    var isLast = false

    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: 2, leading: YapEditorialPalette.margin, bottom: 2, trailing: YapEditorialPalette.margin))
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(YapEditorialPalette.hairline)
            .listRowSeparator(.hidden, edges: isLast ? .all : .top)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 56 }
    }
}

/// A field to look for somebody by name, once there are more contacts than fit.
private struct YapMeetingSearch: ViewModifier {
    @Binding var text: String
    let isOn: Bool

    func body(content: Content) -> some View {
        if isOn { content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search contacts") } else { content }
    }
}

/// Privacy Lock is on: nobody's name, and not that there is a meeting.
struct YapMeetingsLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Privacy Lock Is On", systemImage: "lock.fill",
            description: Text("Meetings with contacts are off, and nobody nearby can ask you. Turn Privacy Lock off to use them."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .accessibilityIdentifier("with_contacts_locked")
    }
}

// MARK: - One that is over

/// In the list of the meetings, among those of its day.
struct YapMeetingTogetherRow: View {
    let table: YapTableRecord

    var body: some View {
        HStack(spacing: 12) {
            YapEditorialCoverSleeve(seed: table.id.uuidString, style: .crispThumb, glyph: "person.2.fill")
            VStack(alignment: .leading, spacing: 3) {
                Text(table.title).font(.yap(15, .semibold, relativeTo: .subheadline)).tracking(-0.2).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
                Text("\(table.startedAt.formatted(date: .omitted, time: .shortened)) · \(YapEditorialFormat.clock(table.duration))")
                    .font(.yap(12, relativeTo: .caption1).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Text(YapSpaceWords.names(table.names.values.sorted())).font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Image(systemName: "person.2.fill").font(.yap(12, relativeTo: .caption1, limit: 1.2)).foregroundStyle(.tertiary)
                Image(systemName: "chevron.right").font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2)).foregroundStyle(.quaternary)
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The meetings of one day, recorded alone or with contacts, the newest first.
struct YapMeetingsDay: Identifiable {
    enum Row: Identifiable {
        case alone(YapMeetingLibraryEntry), together(YapTableRecord)

        var id: String {
            switch self {
            case .alone(let entry): return entry.id
            case .together(let table): return table.id.uuidString
            }
        }

        var startedAt: Date {
            switch self {
            case .alone(let entry): return entry.startedAt
            case .together(let table): return table.startedAt
            }
        }
    }

    /// `yyyy-MM-dd`.
    let id: String
    let label: String
    var rows: [Row]

    static func days(_ alone: [YapMeetingLibraryEntry], _ together: [YapTableRecord], calendar: Calendar = .current) -> [YapMeetingsDay] {
        (alone.map(Row.alone) + together.map(Row.together)).sorted { $0.startedAt > $1.startedAt }.reduce(into: []) { days, row in
            let key = YapVibesDates.dayKey(for: row.startedAt, calendar: calendar)
            if days.last?.id == key { days[days.count - 1].rows.append(row) } else {
                days.append(YapMeetingsDay(id: key, label: YapMeetingLibrary.dayLabel(key, calendar: calendar), rows: [row]))
            }
        }
    }
}

// MARK: - Over whichever page is open

/// A contact nearby asks this person to a meeting. On the Meetings tab the card under the recorder says so; anywhere
/// else it is asked once. And whoever sits down, by whichever way, is taken to the meeting.
struct YapMeetingInvitationHost: ViewModifier {
    @ObservedObject var session: YapTableSession
    @ObservedObject var chats: YapChatsModel
    let spaces: YapSpacesModel
    @EnvironmentObject private var model: YapAppModel
    @State private var seen: Set<UUID> = []

    /// The card is there to be seen.
    private var isListed: Bool {
        model.selectedTab == .meetings && model.meetingsSegment == .meetings && model.meetingsNavigation.path.isEmpty && spaces.isCardOnScreen
    }

    /// Never over a recording: the card can wait until that is over.
    private var invitation: YapTableInvitation? {
        guard !session.invitations.isEmpty, session.phase == .idle, model.activeMeeting == nil, !isListed else { return nil }
        return spaces.circle().invitations.first { !seen.contains($0.id) }
    }

    func body(content: Content) -> some View {
        content.alert(
            invitation?.title ?? "", isPresented: Binding(get: { invitation != nil }, set: { if !$0, let id = invitation?.id { seen.insert(id) } }),
            presenting: invitation
        ) { invitation in
            Button("Join") {
                seen.insert(invitation.id)
                model.showMeetingsTab(.meetings)
                spaces.join(invitation)
                // How it goes is said on the card, which may be scrolled away.
                spaces.cardIsWanted.send()
            }
            .keyboardShortcut(.defaultAction)
            Button("Not Now", role: .cancel) { seen.insert(invitation.id) }
        } message: { Text("\($0.from.name) is asking you to join a meeting. Your iPhone writes down what you say, and nobody gets any sound.") }
        // Read on the card already: not asked a second time on the next page.
        .onChange(of: session.invitations.map(\.id)) { _, ids in if isListed { seen.formUnion(ids) } }
        .onChange(of: session.isSeated) { _, isSeated in
            if isSeated {
                model.showMeetingsTab(.meetings, route: .together)
            } else if model.meetingsNavigation.path.contains(.together) {
                model.meetingsNavigation.path.removeAll { $0 == .together }
            }
        }
    }
}
