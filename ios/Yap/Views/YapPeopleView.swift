import SwiftUI
import YapCore

/// People & Voices, pushed on the Meetings tab: you, what is left to sort, and everybody Yap
/// knows.
struct YapPeopleView: View {
    @ObservedObject var people: YapPeopleModel
    @EnvironmentObject private var model: YapAppModel
    @State private var search = ""
    @State private var isTurningOff = false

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
                        YapYouCard(people: people)
                        if let problem = people.problem { YapPeopleProblem(text: problem) }
                        if !people.contents.cards.isEmpty { YapSortBanner(people: people) }
                        list
                        footer
                    }
                    .padding(.horizontal, YapEditorialPalette.margin)
                    .padding(.vertical, 14)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .yapEditorialCanvas()
        .navigationTitle("People & Voices")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { people.opened() }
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
            YapEditorialSectionHeader(title: "People", count: people.contents.people.isEmpty ? nil : people.contents.people.count)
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
            ForEach(shown) { person in
                NavigationLink(value: YapMeetingsRoute.person(person.id)) { YapPersonRow(person: person) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("people_row")
                YapHairline(faint: true).padding(.leading, 54)
            }
        }
        .padding(.top, 8)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { model.openSettings(.yapperID) } label: {
                HStack {
                    Label("My Yapper ID & Contacts", systemImage: "person.text.rectangle")
                    Spacer()
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                }
                .font(.yap(15, relativeTo: .subheadline))
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("people_yapper_id")
            YapHairline(faint: true)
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

    var body: some View {
        HStack(spacing: 14) {
            YapPersonInitials(name: person.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(person.name)
                    .font(.yap(16, .semibold, relativeTo: .body))
                    .lineLimit(1)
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

/// You: how well Yap knows your voice, ten more seconds of it, and what that is good for.
private struct YapYouCard: View {
    @ObservedObject var people: YapPeopleModel

    private var strength: YapVoiceStrength { people.contents.you?.strength ?? .none }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                YapPersonInitials(name: YapPeopleLibrary.selfName, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("You").font(.yap(17, .semibold, relativeTo: .headline))
                    YapVoiceStrengthDots(strength: strength)
                }
                Spacer(minLength: 6)
                if !people.boost.isBusy {
                    Button(strength == .none ? "Record 10 s" : "Boost 10 s") { people.startBoost() }
                        .buttonStyle(YapMatteButtonStyle())
                        .disabled(!people.canBoost)
                        .accessibilityIdentifier("people_boost")
                }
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
                isForgetting = false
                isSplitting = false
                picked = []
            }
        }
    }

    private func page(_ person: YapPersonSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    YapPersonInitials(name: person.name, size: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(person.name).font(.yap(22, .bold, relativeTo: .title2, limit: 1.3)).lineLimit(2)
                        YapVoiceStrengthDots(strength: person.strength)
                    }
                }
                if let problem = people.problem { YapPeopleProblem(text: problem) }
                VStack(alignment: .leading, spacing: 10) {
                    YapEditorialSectionHeader(title: "Voice")
                    line("Last heard", person.lastHeard.map { YapPeopleFormat.day($0).capitalized } ?? "Not yet")
                    // One that came from the Mac may never have been heard here.
                    if person.lastHeard != nil { line("Heard on", "This iPhone") }
                    line("Recognition", person.record.line ?? "Not checked yet")
                    if let contact = person.linkedYapperID.flatMap({ model.yapper.snapshot.book.contact($0) }) {
                        line("Yapper ID", "\(contact.name) · \(contact.trust.label)")
                    }
                }
                .padding(16)
                .yapEditorialCard()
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
        .confirmationDialog("Forget \(person.name)’s Voice?", isPresented: $isForgetting, titleVisibility: .visible) {
            Button("Forget Voice", role: .destructive) {
                people.forget(person)
                dismiss()
            }
        } message: {
            Text("Yap forgets what they sound like, here and on your paired Mac if you have one. Names already in your transcripts stay. This can’t be undone.")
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
