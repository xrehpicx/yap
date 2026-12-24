import SwiftUI
import YapCore

/// People & Voices, pushed from Contacts: your own voice, what is left to sort, and everybody Yap
/// has heard.
struct YapPeopleView: View {
    @ObservedObject var people: YapPeopleModel
    @EnvironmentObject private var model: YapAppModel
    @State private var search = ""
    @State private var isTurningOff = false

    private var book: YapperBook { model.yapper.snapshot.book }
    /// Who may be which contact, by the person.
    private var suggested: Set<String> { Set(people.suggestions(in: book).map(\.personID)) }

    private var shown: [YapPersonSummary] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return query.isEmpty ? people.contents.people : people.contents.people.filter { $0.name.lowercased().contains(query) }
    }

    var body: some View {
        Group {
            if people.isLocked {
                YapPeopleLockedView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        YapYouCard(people: people, yapper: model.yapper, isLocked: model.settings.privacyLockEnabled) { model.isSettingUpYapperID = true }
                        if let problem = people.problem { YapPeopleProblem(text: problem) }
                        if !people.contents.cards.isEmpty { YapSortBanner(people: people) }
                        list
                        footer
                    }
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.vertical, 14)
                }
                .scrollDismissesKeyboard(.interactively)
                .yapFloatingBarClearance()
            }
        }
        .yapEditorialCanvas()
        .navigationTitle("People & Voices")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            people.opened()
            people.reconcileLinks(with: model.yapper)
        }
        .onChange(of: model.turns.count) { _, _ in people.reload() }
        .onDisappear { people.cancelBoost() }
        .confirmationDialog("Forget Every Voice?", isPresented: $isTurningOff, titleVisibility: .visible) {
            Button("Forget Every Voice", role: .destructive) { people.setRemembersVoices(false) }
        } message: {
            Text("What people sound like is deleted from this iPhone. Voices on your Mac and names in your transcripts stay.")
        }
    }

    @ViewBuilder private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            YapSoftHeader(title: "People", count: people.contents.people.isEmpty ? nil : people.contents.people.count)
                .padding(.bottom, 6)
            if people.contents.people.count > 8 {
                TextField("Search", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .padding(.bottom, 6)
                    .accessibilityIdentifier("people_search")
            }
            if people.contents.people.isEmpty {
                Text("Nobody yet. Name a speaker in a meeting and they appear here.")
                    .font(.yap(14, relativeTo: .subheadline))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 18)
            }
            let suggested = suggested
            ForEach(shown) { person in
                NavigationLink(value: YapMeetingsRoute.person(person.id)) {
                    YapPersonRow(
                        person: person, yapper: model.yapper, contact: person.linkedYapperID.flatMap { book.contact($0) },
                        isSuggested: suggested.contains(person.id))
                }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("people_row")
                YapHairline(faint: true).padding(.leading, 54)
            }
        }
        .padding(.top, 8)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: YapMeetingsRoute.syncHistory) {
                HStack {
                    Label("Sync History", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                }
                .font(.yap(15, relativeTo: .subheadline))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("people_sync_history")
            YapHairline(faint: true)
            Toggle("Remember Voices", isOn: Binding(
                get: { people.contents.remembersVoices },
                set: { $0 ? people.setRemembersVoices(true) : (isTurningOff = true) }
            ))
            .font(.yap(15, relativeTo: .subheadline))
            .accessibilityIdentifier("people_remember_voices")
            Text(people.canBoost
                ? "Keeps what people sound like, as numbers, on your own devices, and names them in your next meetings. Voices sync with your paired Mac, end-to-end encrypted. Turning it off deletes every voice from this iPhone."
                : "Knowing a voice from one meeting to the next needs the Speaker Separation pack. Get it in Settings → Model Storage.")
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 14)
    }
}

/// With Privacy Lock on there is nothing here: not how many, and not who.
struct YapPeopleLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Privacy Lock Is On", systemImage: "lock.fill",
            description: Text("Names, voices and sync details are hidden. Turn Privacy Lock off in Settings to see them.")
        )
        .accessibilityIdentifier("people_locked")
    }
}

struct YapPeopleProblem: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.yap(13, relativeTo: .footnote))
            .foregroundStyle(YapEditorialPalette.ochre)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("people_problem")
    }
}

/// Three dots: how well Yap knows a voice.
struct YapVoiceStrengthDots: View {
    let strength: YapVoiceStrength

    var body: some View {
        HStack(spacing: 4) {
            ForEach(1...3, id: \.self) { dot in
                Circle()
                    .fill(dot <= strength.dots ? Color.green : YapEditorialPalette.control)
                    .frame(width: 7, height: 7)
            }
            Text(strength.label)
                .font(.yap(12, relativeTo: .caption1))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voice: \(strength.label)")
    }
}

struct YapPersonInitials: View {
    let name: String
    var size: CGFloat = 40
    @Environment(\.colorScheme) private var scheme

    private var initials: String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        return (parts.count > 1 ? "\(parts[0].prefix(1))\(parts[1].prefix(1))" : String(name.prefix(2))).uppercased()
    }

    var body: some View {
        let tint = YapSpeakerPalette.tint(for: name)
        ZStack {
            Circle().fill(tint.fillColor.opacity(0.2))
            Text(initials)
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundStyle(tint.textColor(scheme))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

enum YapPeopleFormat {
    static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "yesterday" }
        return now > date && now.timeIntervalSince(date) < 6 * 86_400
            ? date.formatted(.dateTime.weekday(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// "Heard Tue · 14 conversations".
    static func heard(_ person: YapPersonSummary) -> String {
        guard let last = person.lastHeard else { return "Not heard yet" }
        return "Heard \(day(last)) · \(YapEditorialFormat.count(person.conversations.count, "conversation"))"
    }
}

private struct YapPersonRow: View {
    let person: YapPersonSummary
    let yapper: YapperModel
    /// The contact they are, when the user said so.
    let contact: YapperContact?
    /// A contact has their name: the page asks whether it is them.
    let isSuggested: Bool

    var body: some View {
        HStack(spacing: 14) {
            YapPersonAvatar(yapper: yapper, name: person.name, contact: contact)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(person.name)
                        .font(.yap(16, .semibold, relativeTo: .body))
                        .lineLimit(1)
                    if isSuggested { YapLinkChip() }
                }
                YapVoiceStrengthDots(strength: person.strength)
                Text([YapPeopleFormat.heard(person), person.record.line].compactMap { $0 }.joined(separator: "\n"))
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.quaternary)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// You: who you are to others, how well Yap knows your voice, ten more seconds of it, and what that is good for.
private struct YapYouCard: View {
    @ObservedObject var people: YapPeopleModel
    @ObservedObject var yapper: YapperModel
    let isLocked: Bool
    let onSetUp: () -> Void

    private var strength: YapVoiceStrength { people.contents.you?.strength ?? .none }
    private var face: YapMeAvatar.Face {
        YapMeAvatar.face(isLocked: isLocked || yapper.isLocked, isRead: yapper.isRead, hasCard: yapper.snapshot.card != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                YapMeAvatar(yapper: yapper, size: 44, isLocked: isLocked, glyph: "person.fill")
                VStack(alignment: .leading, spacing: 4) {
                    Text(face == .card ? yapper.snapshot.card?.name ?? "You" : "You")
                        .font(.yap(17, .semibold, relativeTo: .headline)).lineLimit(1)
                        .accessibilityIdentifier("people_you_name")
                    // Beside each other where both fit whole, and under each other where they do not.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { whose }
                        VStack(alignment: .leading, spacing: 3) { whose }
                    }
                }
                Spacer(minLength: 6)
                if !people.boost.isBusy {
                    Button(strength == .none ? "Record 10 s" : "Boost 10 s") { people.startBoost() }
                        .buttonStyle(YapPillStyle())
                        .disabled(!people.canBoost)
                        .accessibilityIdentifier("people_boost")
                }
            }
            if face == .nobody {
                Button(action: onSetUp) {
                    HStack(spacing: 8) {
                        Text("Set Up Your Yapper ID").font(.yap(15, .medium, relativeTo: .subheadline))
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("people_set_up_id")
            }
            status
            if !people.contents.remembersVoices, people.canBoost, !people.boost.isBusy {
                Text("Keeping your voice turns on Remember Voices. Until it is saved, nothing changes.")
                    .font(.yap(12, relativeTo: .caption1))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                // The Mac listens for commands and searches by voice. The iPhone names you.
                ForEach([
                    ("Your name on what you say", true), ("“Only me” commands", false), ("Private search", false), ("“Not me” filter", false),
                    ("Your name in shared rooms", false),
                ], id: \.0) { text, isHere in
                    let isReady = isHere && strength > .none
                    Label {
                        Text(isHere ? text : "\(text), on your Mac")
                    } icon: {
                        Image(systemName: isReady ? "checkmark.circle.fill" : isHere ? "circle" : "desktopcomputer")
                            .foregroundStyle(isReady ? Color.green : Color.secondary)
                            .frame(width: 20)
                    }
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(isReady ? .primary : .secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapEditorialCard()
    }

    @ViewBuilder private var whose: some View {
        if face == .card { Text("You").font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary).fixedSize() }
        YapVoiceStrengthDots(strength: strength).fixedSize()
    }

    @ViewBuilder private var status: some View {
        switch people.boost {
        case .idle: EmptyView()
        case .recording(let since):
            VStack(alignment: .leading, spacing: 10) {
                Text("Read this aloud").font(.yap(12, .semibold, relativeTo: .caption1)).foregroundStyle(.secondary)
                Text(YapPeopleModel.sentence)
                    .font(.yap(17, relativeTo: .body))
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: since, by: 0.2)) { context in
                    ProgressView(
                        value: min(max(context.date.timeIntervalSince(since), 0), YapVoiceBoostRecorder.seconds), total: YapVoiceBoostRecorder.seconds
                    )
                    .tint(YapEditorialPalette.accent)
                }
                Button("Cancel") { people.cancelBoost() }.buttonStyle(YapMatteButtonStyle())
            }
            .accessibilityIdentifier("people_boost_recording")
        case .working:
            HStack(spacing: 8) {
                ProgressView()
                Text("One moment…").font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
            }
        case .done:
            Label("Saved. Ten more seconds in another room make it steadier.", systemImage: "checkmark.circle")
                .font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
        case .failed(let message): YapPeopleProblem(text: message)
        }
    }
}

private struct YapSortBanner: View {
    @ObservedObject var people: YapPeopleModel

    var body: some View {
        HStack(spacing: 10) {
            Text(YapQuickSort.bannerTitle(cards: people.contents.cards.count))
                .font(.yap(15, .medium, relativeTo: .subheadline))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("people_sort_banner")
            Spacer(minLength: 4)
            Menu {
                if people.contents.reminder.isOff {
                    Button("Remind Me Again") { people.setRemindersOff(false) }
                } else {
                    Button("Not Now") { people.dismissReminder() }
                    Button("Don’t Remind Me") { people.setRemindersOff(true) }
                }
            } label: {
                Image(systemName: "bell").frame(width: 36, height: 36).contentShape(Rectangle())
            }
            .tint(.secondary)
            .accessibilityLabel("Reminders")
            Button("Sort") { people.startSorting() }
                .buttonStyle(YapAccentButtonStyle())
                .accessibilityIdentifier("people_sort")
        }
        .padding(14)
        .yapEditorialCard()
    }
}

/// The one thing to do on a card, on the caret orange.
struct YapAccentButtonStyle: ButtonStyle {
    var isWide = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.yap(isWide ? 17 : 14, .semibold, relativeTo: .subheadline, limit: 1.3))
            .foregroundStyle(YapEditorialPalette.accentInk)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 16)
            .frame(maxWidth: isWide ? .infinity : nil, minHeight: isWide ? 50 : 36)
            .background(YapEditorialPalette.accent, in: RoundedRectangle(cornerRadius: isWide ? 13 : 9, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
    }
}

// MARK: - One Person

struct YapPersonView: View {
    @ObservedObject var people: YapPeopleModel
    let personID: String
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var merging: YapPersonSummary?
    @State private var isForgetting = false
    @State private var isSplitting = false
    @State private var picked = Set<UUID>()

    private var person: YapPersonSummary? { people.contents.people.first { $0.id == personID } }
    @State private var isLinking = false

    var body: some View {
        Group {
            if people.isLocked {
                YapPeopleLockedView()
            } else if let person {
                page(person)
            } else {
                ContentUnavailableView("Not Here Any More", systemImage: "person.slash")
            }
        }
        .yapEditorialCanvas()
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Before the people, whose change draws the page again.
            model.yapper.reload()
            people.reload()
        }
        .onChange(of: people.isLocked) { _, locked in
            if locked {
                merging = nil
                isLinking = false
                isForgetting = false
                isSplitting = false
                picked = []
            }
        }
    }

    private func page(_ person: YapPersonSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let contact = person.linkedYapperID.flatMap { model.yapper.snapshot.book.contact($0) }
                HStack(spacing: 14) {
                    YapPersonAvatar(yapper: model.yapper, name: person.name, contact: contact, size: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(person.name).font(.yap(22, .bold, relativeTo: .title2, limit: 1.3)).lineLimit(2)
                        YapVoiceStrengthDots(strength: person.strength)
                    }
                }
                if let problem = people.problem { YapPeopleProblem(text: problem) }
                if contact == nil { suggestion(for: person) }
                VStack(alignment: .leading, spacing: 10) {
                    YapEditorialSectionHeader(title: "Voice")
                    line("Last heard", person.lastHeard.map { YapPeopleFormat.day($0).capitalized } ?? "Not yet")
                    // One that came from the Mac may never have been heard here.
                    if person.lastHeard != nil { line("Heard on", "This iPhone") }
                    line("Recognition", person.record.line ?? "Not checked yet")
                }
                .padding(16)
                .yapEditorialCard()
                yapperContact(person, contact)
                if !person.conversations.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        YapEditorialSectionHeader(title: "How They Talk")
                        let share = person.conversations.reduce(0) { $0 + $1.talkShare } / Double(person.conversations.count)
                        line("Share of the talk", "\(Int((share * 100).rounded()))%")
                        if !person.topics.isEmpty { line("Talks about", person.topics.joined(separator: ", ")) }
                    }
                    .padding(16)
                    .yapEditorialCard()
                    conversations(person)
                }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.vertical, 14)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Menu("Merge with…") {
                        ForEach(people.contents.people.filter { $0.id != person.id }) { other in
                            Button(other.name) { merging = other }
                        }
                    }
                    .disabled(people.contents.people.count < 2)
                    Button("Split…") {
                        picked = []
                        isSplitting = true
                    }
                    .disabled(person.conversations.isEmpty)
                    if person.profileID != nil {
                        Button("Forget…", role: .destructive) { isForgetting = true }
                    }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("person_menu")
            }
        }
        .confirmationDialog(
            "Merge \(person.name) with \(merging?.name ?? "")?",
            isPresented: Binding(get: { merging != nil }, set: { if !$0 { merging = nil } }), titleVisibility: .visible, presenting: merging
        ) { other in
            Button("Merge into \(other.name)") {
                people.merge(person, into: other)
                dismiss()
            }
        } message: { other in
            Text("Every conversation of \(person.name) is \(other.name)’s from now on.")
        }
        .sheet(isPresented: $isLinking) {
            YapPersonContactPicker(people: people, yapper: model.yapper, person: person)
        }
        .confirmationDialog("Forget \(person.name)’s Voice?", isPresented: $isForgetting, titleVisibility: .visible) {
            Button("Forget Voice", role: .destructive) {
                // A contact is not the voice of somebody who is forgotten.
                if let contact = person.linkedYapperID.flatMap({ model.yapper.snapshot.book.contact($0) }) {
                    people.unlink(contact, in: model.yapper)
                }
                people.forget(person)
                dismiss()
            }
        } message: {
            Text("Yap forgets what they sound like, here and on your paired Mac if you have one. Names already in your transcripts stay. This can’t be undone.")
        }
    }

    /// A contact has this person's name: is it them? Nothing is linked until the user says so.
    @ViewBuilder private func suggestion(for person: YapPersonSummary) -> some View {
        let book = model.yapper.snapshot.book
        if let suggestion = people.suggestions(in: book).first(where: { $0.personID == person.id }),
           let contact = book.contact(suggestion.contactID) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    YapYapperAvatarView(yapper: model.yapper, card: contact.card, avatar: contact.avatar, size: 36)
                    Text("Is this \(contact.name) from your contacts?")
                        .font(.yap(15, .medium, relativeTo: .subheadline, limit: 2)).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button("Link") { people.link(person, to: contact, in: model.yapper) }
                        .buttonStyle(YapAccentButtonStyle()).frame(minHeight: 44)
                        .accessibilityIdentifier("person_suggestion_link")
                    Button("Not Them") { people.dismiss(suggestion) }
                        .buttonStyle(YapMatteButtonStyle()).frame(minHeight: 44)
                        .accessibilityIdentifier("person_suggestion_no")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("person_suggestion")
        }
    }

    /// Which contact they are, and the way to say so. Only for somebody whose voice is known, and only once
    /// there are contacts to be.
    @ViewBuilder private func yapperContact(_ person: YapPersonSummary, _ contact: YapperContact?) -> some View {
        if person.profileID != nil, model.yapper.snapshot.card != nil {
            VStack(alignment: .leading, spacing: 12) {
                YapEditorialSectionHeader(title: "Yapper Contact")
                if let contact {
                    HStack(spacing: 12) {
                        YapYapperAvatarView(yapper: model.yapper, card: contact.card, avatar: contact.avatar, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(contact.name).font(.yap(16, .semibold, relativeTo: .body)).lineLimit(1)
                            Text(contact.trust.label).font(.yap(13, relativeTo: .footnote)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityElement(children: .combine)
                    HStack(spacing: 10) {
                        Button { model.chats.show(contact.id) } label: { Label("Message", systemImage: "bubble.left") }
                            .buttonStyle(YapMatteButtonStyle(height: 44))
                            .accessibilityIdentifier("person_message")
                        Button("Unlink") { people.unlink(contact, in: model.yapper) }
                            .buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
                            .accessibilityIdentifier("person_unlink")
                    }
                } else {
                    Button { isLinking = true } label: {
                        HStack {
                            Label("Link to a Contact…", systemImage: "link")
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                        }
                        .font(.yap(15, relativeTo: .subheadline))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("person_link")
                    Text("Their photo and name from your contacts show here. It syncs to your own devices, sealed, and to nobody else.")
                        .font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard()
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.yap(14, relativeTo: .subheadline))
        .accessibilityElement(children: .combine)
    }

    private func conversations(_ person: YapPersonSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            YapEditorialSectionHeader(title: isSplitting ? "Which Weren’t \(person.name)?" : "Recent Conversations")
            ForEach(isSplitting ? person.conversations : Array(person.conversations.prefix(12))) { conversation in
                if isSplitting {
                    Button {
                        if picked.remove(conversation.id) == nil { picked.insert(conversation.id) }
                    } label: { row(conversation, isPicked: picked.contains(conversation.id)) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(picked.contains(conversation.id) ? .isSelected : [])
                } else {
                    NavigationLink(value: YapMeetingsRoute.meeting(YapMeetingLibrary.localID(conversation.id))) { row(conversation, isPicked: nil) }
                        .buttonStyle(.plain)
                }
            }
            if isSplitting {
                Text("Their voices go back to Quick Sort.").font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel") { isSplitting = false }.buttonStyle(YapMatteButtonStyle())
                    Button("Split Off \(picked.count)") {
                        people.split(person, conversations: picked)
                        isSplitting = false
                    }
                    .buttonStyle(YapAccentButtonStyle())
                    .disabled(picked.isEmpty)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapEditorialCard()
    }

    private func row(_ conversation: YapPersonSummary.Conversation, isPicked: Bool?) -> some View {
        HStack(spacing: 10) {
            if let isPicked {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isPicked ? YapEditorialPalette.accent : Color.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title).font(.yap(15, .medium, relativeTo: .subheadline)).lineLimit(1)
                Text("\(YapPeopleFormat.day(conversation.at).capitalized) · \(YapEditorialFormat.count(conversation.turnCount, "turn"))")
                    .font(.yap(12, relativeTo: .caption1)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// The contacts, to say which of them a person is. One that is somebody already says so, and choosing them
/// moves the link.
struct YapPersonContactPicker: View {
    @ObservedObject var people: YapPeopleModel
    @ObservedObject var yapper: YapperModel
    let person: YapPersonSummary
    @Environment(\.dismiss) private var dismiss

    private func linked(to contact: YapperContact) -> YapPersonSummary? {
        people.contents.people.first { $0.id != person.id && $0.linkedYapperID.map(contact.allIDs.contains) == true }
    }

    var body: some View {
        NavigationStack {
            Group {
                if yapper.isLocked || people.isLocked {
                    YapPeopleLockedView()
                } else if yapper.snapshot.book.contacts.isEmpty {
                    ContentUnavailableView(
                        "No Contacts Yet", systemImage: "person.crop.circle.badge.plus",
                        description: Text("Add somebody in My Yapper ID, then link them here."))
                } else {
                    List(yapper.snapshot.book.sorted) { contact in
                        Button {
                            people.link(person, to: contact, in: yapper)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(contact.name).foregroundStyle(YapEditorialPalette.ink).lineLimit(1)
                                    Text(linked(to: contact).map { "Linked to \($0.name)" } ?? contact.trust.label)
                                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(YapEditorialPalette.card)
                        .accessibilityIdentifier("person_link_contact")
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .yapEditorialCanvas()
            // No name over a locked page.
            .navigationTitle(yapper.isLocked || people.isLocked ? "" : "Link \(person.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: people.isLocked) { _, locked in if locked { dismiss() } }
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
    }
}

// MARK: - On Other Pages

/// Under a meeting that has just ended: "3 new voices in this meeting · name them".
struct YapMeetingNewVoicesLine: View {
    @ObservedObject var people: YapPeopleModel
    let session: YapMeetingSession
    @State private var isDismissed = false

    var body: some View {
        Group {
            if !isDismissed, let ended = session.endedAt, abs(Date().timeIntervalSince(ended)) < 24 * 3600,
               let line = YapSortReminder.meetingLine(newVoices: people.newVoices(in: session.id)) {
                HStack(spacing: 8) {
                    Button { people.startSorting(meeting: session.id) } label: {
                        Label(line, systemImage: "person.wave.2")
                            .font(.yap(14, .medium, relativeTo: .subheadline))
                            .foregroundStyle(YapEditorialPalette.ink)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("meeting_new_voices")
                    Spacer(minLength: 4)
                    Button { isDismissed = true } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 6)
                .yapEditorialCard()
            }
        }
        .onAppear { people.reload() }
    }
}

/// On the Meetings page, at most once a day, and only when there is enough to sort.
struct YapSortReminderCard: View {
    @ObservedObject var people: YapPeopleModel

    var body: some View {
        if people.isReminding, !people.contents.cards.isEmpty {
            HStack(spacing: 10) {
                Text(YapQuickSort.bannerTitle(cards: people.contents.cards.count))
                    .font(.yap(14, .medium, relativeTo: .subheadline))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Not Now") { people.dismissReminder() }.buttonStyle(YapQuietActionStyle())
                Button("Sort") { people.startSorting() }.buttonStyle(YapAccentButtonStyle())
            }
            .padding(12)
            .yapEditorialCard()
            .padding(.top, 14)
            .accessibilityIdentifier("meetings_sort_reminder")
        }
    }
}
