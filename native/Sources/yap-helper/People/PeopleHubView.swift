import AppKit
import SwiftUI

/// The People & Voices tab: you, what is left to sort, everybody Yap knows, and Quick Sort over it.
struct PeopleHubView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: PeopleVoicesModel
    @ObservedObject private var gate: PeoplePrivacyGate
    @Environment(\.colorScheme) private var scheme
    @Environment(\.yapTabVisibility) private var tab
    /// For a page that is shown by itself, as in a picture of it.
    @StateObject private var alone = TabVisibilityModel(isActive: true, isWindowOnScreen: true)
    @State private var openPersonId: String?
    @State private var search = ""
    @State private var showsSyncHistory = false
    @State private var showsNearbySync = false
    @State private var showsYapper = false
    @State private var isSettingUp = false
    @State private var isNaming = false
    @State private var newName = ""
    @State private var copied = false

    init(store: AppStore) {
        self.store = store
        model = store.peopleVoices
        gate = store.peopleVoices.gate
    }

    private var visibility: TabVisibilityModel { tab ?? alone }

    var body: some View {
        Group {
            if gate.isShut {
                PeopleLockedView(gate: gate)
                    .overlay(alignment: .bottom) { YapperHoldingNote(yapper: store.yapper.model).padding(24) }
            } else if model.batch != nil {
                QuickSortView(model: model)
            } else if showsYapper {
                YapperPage(
                    store: store, desk: store.yapper, yapper: store.yapper.model, phoneSync: store.phoneSync,
                    people: model.contents.people) { showsYapper = false }
            } else if let person = openPerson {
                PersonPage(store: store, model: model, yapper: store.yapper.model, person: person) { openPersonId = nil }
            } else {
                hub
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(PeopleTabWatch(visibility: visibility) { isShown in
            if isShown {
                // Who is which contact may have changed on the iPhone.
                store.reconcileYapperVoices()
                model.reload()
                openWantedPerson()
                if store.wantsQuickSort { startWantedSort() }
            } else {
                // Off the page nothing plays, and the vault is shut again.
                model.stopProposalPlayback()
                model.endSorting()
                model.gate.leave()
            }
        })
        .onChange(of: store.meetingsRevision) { _, _ in if model.hasLoaded, visibility.isActive { model.reload() } }
        .onChange(of: store.speakerProfiles) { _, _ in if model.hasLoaded, visibility.isActive { model.reload() } }
        .onChange(of: store.pendingPersonJump) { _, _ in if visibility.isActive { openWantedPerson() } }
        .onChange(of: store.wantsQuickSort) { _, wanted in if wanted, visibility.isActive { startWantedSort() } }
        .onReceive(store.yapper.$wantsPage) { wanted in
            guard wanted else { return }
            openPersonId = nil
            showsYapper = true
            DispatchQueue.main.async { store.yapper.wantsPage = false }
        }
        .onReceive(store.yapper.$wantsSetup) { wanted in
            guard wanted else { return }
            // Not over the locked page: there is nothing to set up that it may show.
            if !gate.isShut { isSettingUp = true }
            DispatchQueue.main.async { store.yapper.wantsSetup = false }
        }
        .modifier(YapperQuestions(desk: store.yapper, yapper: store.yapper.model))
        .onChange(of: gate.isShut) { _, shut in
            guard shut else { return }
            openPersonId = nil
            search = ""
            // It lists everybody by name.
            showsNearbySync = false
            isSettingUp = false
            isNaming = false
            newName = ""
        }
        .sheet(isPresented: $showsSyncHistory) { SyncHistorySheet(model: store.syncHistory) }
        .sheet(isPresented: $showsNearbySync) { VoiceprintSyncSheet(store: store) { showsNearbySync = false } }
        .sheet(isPresented: $isSettingUp) {
            YapperSetupSheet(store: store, desk: store.yapper, yapper: store.yapper.model, phoneSync: store.phoneSync)
        }
    }

    /// Found with ⌘K. Their page opens as soon as they have been read, and not while the page is locked.
    private func openWantedPerson() {
        guard let id = store.pendingPersonJump else { return }
        store.pendingPersonJump = nil
        if !gate.isShut { openPersonId = id }
    }

    /// Asked for from the reminder or from under a meeting.
    private func startWantedSort() {
        let meeting = store.quickSortMeeting
        store.wantsQuickSort = false
        store.quickSortMeeting = nil
        openPersonId = nil
        Task { @MainActor in
            await model.reloadNow()
            model.startSorting(meeting: meeting)
        }
    }

    private var openPerson: QuickSortDesk.Person? {
        guard let openPersonId else { return nil }
        return ([model.contents.you].compactMap { $0 } + model.contents.people).first { $0.id == openPersonId }
    }

    private var people: [QuickSortDesk.Person] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return model.contents.people }
        return model.contents.people.filter {
            $0.name.lowercased().contains(query) || $0.entry.role?.lowercased().contains(query) == true
        }
    }

    private var hub: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                YouCard(
                    store: store, yapper: store.yapper.model, person: model.contents.you,
                    onOpen: { openPersonId = model.contents.you?.id }, onCard: { showsYapper = true }, onSetUp: { isSettingUp = true })
                if let problem = model.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
                if !model.contents.proposals.isEmpty || model.approved != nil { AgentApprovalCard(store: store, model: model) }
                if !model.contents.cards.isEmpty { SortBanner(model: model) }
                peopleSection
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 24)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .scrollContentBackground(.hidden)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("People & Voices")
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Tell Yap who somebody is once, and it knows their voice in every conversation.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if model.agentPrompt != nil {
                Button {
                    guard let prompt = model.agentPrompt else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(prompt, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy Prompt for Agent", systemImage: copied ? "checkmark" : "terminal")
                }
                .buttonStyle(MatteButtonStyle())
                .help("For a coding agent on this Mac. Copies commands and identifiers, never what was said.")
            }
            Menu {
                Button("Sync History…") { showsSyncHistory = true }
                Button("Share Voices with a Nearby Mac…") { showsNearbySync = true }
                Divider()
                Button("Add Somebody by Name…") { isNaming = true }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .alert("Add Somebody", isPresented: $isNaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { newName = "" }
            Button("Add") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                newName = ""
                if !name.isEmpty { store.onSaveSpeakerProfile?(nil, name, nil, nil, nil) }
            }
        } message: {
            Text("Yap learns their voice when you name them in a conversation or in Quick Sort.")
        }
    }

    @ViewBuilder private var peopleSection: some View {
        HStack(spacing: 8) {
            Text("People").font(.system(size: 12.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if model.contents.people.count > 6 {
                TextField("Search", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 170)
                    .accessibilityLabel("Search people")
            }
        }
        .padding(.top, 2)
        if model.contents.people.isEmpty {
            Text(model.hasLoaded
                ? "Nobody yet. Name somebody in a conversation and they appear here."
                : "Loading…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 72)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 236), spacing: 10, alignment: .top)], spacing: 10) {
                let book = store.yapper.model.snapshot.book
                let suggested = Set(YapperVoiceLinks.suggestions(model.contents.people, in: book).map(\.personID))
                ForEach(people) { person in
                    Button { openPersonId = person.id } label: {
                        PersonTile(
                            person: person, yapper: store.yapper.model, contact: person.entry.linkedYapperID.flatMap { book.contact($0) },
                            isSuggested: suggested.contains(person.id))
                    }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens \(person.name)")
                }
            }
            if people.isEmpty {
                Text("Nobody matches.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        }
    }
}

/// Whether the tab is in front, for a view that is kept while it is not.
private struct PeopleTabWatch: ViewModifier {
    @ObservedObject var visibility: TabVisibilityModel
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        // A window merely covered by another one is still where the user left it.
        content.onChange(of: visibility.isActive, initial: true) { _, shown in onChange(shown) }
    }
}

struct PeopleLockedView: View {
    @ObservedObject var gate: PeoplePrivacyGate

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill").font(.system(size: 22, weight: .light)).foregroundStyle(.secondary)
            Text("People & Voices is locked").font(.system(size: 13.5, weight: .semibold))
            Text(gate.canUnlock
                ? "The Ambient Vault is on, so names, clips and sync details stay hidden until you unlock them here."
                : "Names, clips and sync details are hidden while this Mac is locked.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if gate.canUnlock {
                Button("Unlock") { gate.unlock() }.buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pieces

/// Three dots: how well Yap knows a voice.
struct VoiceStrengthDots: View {
    let strength: YapVoiceStrength
    var showsLabel = true

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...3, id: \.self) { n in
                Circle()
                    .fill(n <= strength.dots ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 5.5, height: 5.5)
            }
            if showsLabel {
                Text(strength.label).font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.leading, 2).onOneLine()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voice: \(strength.label)")
    }
}

struct PersonInitials: View {
    let name: String
    var colorHex: String?
    var isYou = false
    var size: CGFloat = 34
    @Environment(\.colorScheme) private var scheme

    private var initials: String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        let letters = parts.count > 1 ? "\(parts[0].prefix(1))\(parts[1].prefix(1))" : String(name.prefix(2))
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    private var color: Color {
        if isYou { return Palette.accent }
        if let colorHex, let value = UInt32(colorHex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) {
            return Color(
                red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
        }
        // The same for the same name, on every launch.
        let hash = name.lowercased().utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.5, brightness: scheme == .dark ? 0.85 : 0.6)
    }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(scheme == .dark ? 0.28 : 0.18))
            Text(initials).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(color)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct PeopleCard<Content: View>: View {
    var isHighlighted = false
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Surface.card(scheme)))
            .overlay(shape.strokeBorder(isHighlighted ? Palette.accent.opacity(0.4) : Surface.hairline(scheme), lineWidth: 0.5))
    }
}

struct PeopleNote: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .medium)).foregroundStyle(tint)
            Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum PeopleFormat {
    /// "Heard Tue · 14 conversations".
    static func heard(_ person: QuickSortDesk.Person, now: Date = Date()) -> String {
        guard !person.conversations.isEmpty else { return "Not heard yet" }
        let count = person.conversations.count == 1 ? "1 conversation" : "\(person.conversations.count) conversations"
        return person.lastHeard.map { "Heard \(day($0, now: now)) · \(count)" } ?? count
    }

    static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday"
        }
        let isRecent = now.timeIntervalSince(date) < 6 * 86_400 && now > date
        return isRecent ? date.formatted(.dateTime.weekday(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated))
    }
}

private struct PersonTile: View {
    let person: QuickSortDesk.Person
    let yapper: YapperModel
    /// The contact they are, when the user said so.
    let contact: YapperContact?
    /// A contact has their name: the page asks whether it is them.
    let isSuggested: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            PersonAvatar(yapper: yapper, person: person, contact: contact)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(person.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    if isSuggested {
                        Text("Link?").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.16)))
                            .fixedSize()
                            .accessibilityLabel("May be one of your contacts")
                    }
                }
                VoiceStrengthDots(strength: person.strength)
                Text(PeopleFormat.heard(person)).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                if let record = person.record.line {
                    Text(record).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, minHeight: 88, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(hovering ? Surface.wash(scheme) : Surface.card(scheme)))
        .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
        .contentShape(shape)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// You: who you are to others, how well Yap knows your voice, and what that is good for. The one card for both:
/// there is no other place on the Mac that says who the user is.
private struct YouCard: View {
    @ObservedObject var store: AppStore
    @ObservedObject var yapper: YapperModel
    let person: QuickSortDesk.Person?
    let onOpen: () -> Void
    /// My Yapper ID, contacts and teams.
    let onCard: () -> Void
    let onSetUp: () -> Void

    private var hasVoice: Bool { (person?.strength ?? .none) > .none }
    private var face: MeAvatar.Face { MeAvatar.face(isLocked: yapper.isLocked, isRead: yapper.isRead, hasCard: yapper.snapshot.card != nil) }

    private var contacts: String {
        let count = yapper.snapshot.book.contacts.count
        return count == 0 ? "No contacts yet" : count == 1 ? "1 contact" : "\(count) contacts"
    }

    var body: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 11) {
                    MeAvatar(yapper: yapper, size: 44, glyph: "person.fill")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(face == .card ? yapper.snapshot.card?.name ?? "You" : person?.name ?? "You")
                            .font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                        HStack(spacing: 7) {
                            if face == .card || person != nil { Text("You").font(.system(size: 11)).foregroundStyle(.secondary) }
                            VoiceStrengthDots(strength: person?.strength ?? .none)
                        }
                    }
                    Spacer(minLength: 6)
                    if person != nil { Button("Details", action: onOpen).buttonStyle(QuietButtonStyle()).font(.system(size: 11.5)) }
                    if !store.selfVoiceEnrollment.isBusy {
                        Button(hasVoice ? "Boost 10 s" : "Record 10 s") { store.onEnrollSelfVoiceID?() }
                            .buttonStyle(MatteButtonStyle(prominent: !hasVoice))
                            .disabled(store.isRecordingMeeting || store.isRecordingVoiceSample)
                            .help(store.isRecordingMeeting ? "Stop the meeting first" : "Read one sentence aloud. Best in another room, or on another microphone.")
                    }
                }
                Button(action: face == .nobody ? onSetUp : onCard) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.text.rectangle").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 18)
                        Text(face == .nobody ? "Set Up Your Yapper ID" : "My Yapper ID & Contacts").font(.system(size: 12.5, weight: .medium))
                        Spacer(minLength: 6)
                        if face == .card { Text(contacts).font(.system(size: 11)).foregroundStyle(.secondary) }
                        Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 9).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.05)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onAppear { yapper.reload() }
                SelfVoiceEnrollmentStatus(store: store)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), alignment: .leading)], alignment: .leading, spacing: 5) {
                    ForEach(["“Only me” commands", "Private search", "“Not me” filter", "Your name in shared rooms"], id: \.self) { text in
                        Label {
                            Text(text).font(.system(size: 11.5)).foregroundStyle(hasVoice ? .primary : .secondary)
                        } icon: {
                            Image(systemName: hasVoice ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11)).foregroundStyle(hasVoice ? Color.green : Color.secondary)
                        }
                        .accessibilityLabel("\(text), \(hasVoice ? "ready" : "needs your voice")")
                    }
                }
            }
        }
    }
}

private struct SortBanner: View {
    @ObservedObject var model: PeopleVoicesModel

    var body: some View {
        PeopleCard(isHighlighted: true) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.badge.magnifyingglass").font(.system(size: 14)).foregroundStyle(Palette.accent)
                Text(YapQuickSort.bannerTitle(cards: model.contents.cards.count)).font(.system(size: 12.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Menu {
                    if model.contents.reminder.isOff {
                        Button("Remind Me Again") { model.setRemindersOff(false) }
                    } else {
                        Button("Not Now") { model.dismissReminder() }
                        Button("Don’t Remind Me") { model.setRemindersOff(true) }
                    }
                } label: {
                    Image(systemName: "bell").font(.system(size: 11)).frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Reminders")
                Button("Sort") { model.startSorting() }.buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
    }
}

/// What agents did, waiting for the user. Nothing of it has taught Yap a voice.
private struct AgentApprovalCard: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: PeopleVoicesModel
    @State private var selectedName: String? = nil
    @State private var visibleLimit = 8
    @State private var expandedIds: Set<String> = []

    private var allProposals: [QuickSortDesk.Proposal] { model.contents.proposals }

    private var nameBuckets: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for p in allProposals { counts[p.name, default: 0] += 1 }
        return counts.map { (name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var activeFilter: String? {
        guard let selectedName, allProposals.contains(where: { $0.name == selectedName }) else { return nil }
        return selectedName
    }

    private var filteredProposals: [QuickSortDesk.Proposal] {
        guard let filter = activeFilter else { return allProposals }
        return allProposals.filter { $0.name == filter }
    }

    var body: some View {
        let proposals = allProposals
        let filtered = filteredProposals
        let shown = Array(filtered.prefix(visibleLimit))
        let mismatchCount = filtered.filter(\.hasVoiceMismatch).count
        PeopleCard {
            VStack(alignment: .leading, spacing: 10) {
                if let approved = model.approved {
                    HStack(spacing: 8) {
                        PeopleNote(symbol: "checkmark.circle.fill", text: "Saved \(approved.count) change\(approved.count == 1 ? "" : "s").", tint: .green)
                        Spacer()
                        Button("Undo") { model.undoApproval() }.buttonStyle(MatteButtonStyle()).disabled(model.isWorking)
                    }
                }
                if !proposals.isEmpty {
                    header(total: proposals.count, filtered: filtered, mismatchCount: mismatchCount)
                    if nameBuckets.count > 1 {
                        personFilterBar(total: proposals.count)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(shown) { proposal in
                            AgentProposalRow(
                                store: store,
                                model: model,
                                proposal: proposal,
                                isExpanded: expandedIds.contains(proposal.id),
                                onToggleExpand: {
                                    if expandedIds.contains(proposal.id) {
                                        expandedIds.remove(proposal.id)
                                    } else {
                                        expandedIds.insert(proposal.id)
                                    }
                                }
                            )
                        }
                    }
                    if filtered.count > visibleLimit {
                        HStack(spacing: 10) {
                            Button("Show 20 more") { visibleLimit += 20 }
                                .buttonStyle(QuietButtonStyle()).font(.system(size: 11))
                            Button("Show all \(filtered.count)") { visibleLimit = filtered.count }
                                .buttonStyle(QuietButtonStyle()).font(.system(size: 11))
                        }
                    }
                }
            }
        }
    }

    private func header(total: Int, filtered: [QuickSortDesk.Proposal], mismatchCount: Int) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("An agent sorted \(total) voice\(total == 1 ? "" : "s")")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(mismatchCount > 0
                    ? "Play any clip or check quotes before approving. \(mismatchCount) voice\(mismatchCount == 1 ? "" : "s") look different from Yap’s Voice ID."
                    : "Play clips, check quotes, and approve, reassign, or undo each one. Yap learns nothing until you approve.")
                    .font(.system(size: 11)).foregroundStyle(mismatchCount > 0 ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button(activeFilter == nil ? "Undo All" : "Undo \(filtered.count)") {
                model.reject(filtered)
            }
            .buttonStyle(MatteButtonStyle())
            Button(activeFilter == nil ? "Approve \(filtered.count)" : "Approve \(filtered.count) \(activeFilter ?? "")") {
                model.approve(filtered)
            }
            .buttonStyle(MatteButtonStyle(prominent: true))
        }
        .disabled(model.isWorking)
    }

    private func personFilterBar(total: Int) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button("All · \(total)") {
                    selectedName = nil
                    visibleLimit = 8
                }
                .buttonStyle(ChipButtonStyle(selected: activeFilter == nil))
                ForEach(nameBuckets, id: \.name) { bucket in
                    Button("\(bucket.name) · \(bucket.count)") {
                        selectedName = bucket.name
                        visibleLimit = 8
                    }
                    .buttonStyle(ChipButtonStyle(selected: activeFilter == bucket.name))
                }
            }
        }
    }
}

private struct AgentProposalRow: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: PeopleVoicesModel
    let proposal: QuickSortDesk.Proposal
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var isPlaying: Bool { model.isPlayingProposal(proposal.id) }
    private var hasAudio: Bool { !proposal.clips.isEmpty }
    private var hasExtraDetail: Bool { proposal.quotes.count > 1 || proposal.clips.count > 1 || proposal.reason != nil }

    private var metaLine: String {
        var parts: [String] = []
        if let heardAt = proposal.heardAt {
            parts.append(PeopleFormat.day(heardAt))
        }
        parts.append("\(proposal.turnCount) turn\(proposal.turnCount == 1 ? "" : "s")")
        if !proposal.clips.isEmpty {
            let secs = max(1, Int((proposal.clips[0].sample.audioEnd - proposal.clips[0].sample.audioStart).rounded()))
            parts.append(proposal.clips.count > 1 ? "\(proposal.clips.count) clips · \(secs)s" : "\(secs)s clip")
        }
        if !proposal.isClean {
            parts.append("Name only")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                playButton
                VStack(alignment: .leading, spacing: 3) {
                    topLine
                    if let firstQuote = proposal.quotes.first {
                        Text("“\(firstQuote)”")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(isExpanded ? 4 : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if isExpanded, proposal.quotes.count > 1 {
                        ForEach(Array(proposal.quotes.dropFirst().enumerated()), id: \.offset) { _, quote in
                            Text("“\(quote)”")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let reason = proposal.reason {
                        Text("Agent note: \(reason)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(isExpanded ? 4 : 1)
                    }
                    bottomLine
                }
                Spacer(minLength: 6)
                actionButtons
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(shape.fill(Surface.wash(scheme).opacity(isPlaying ? 0.95 : 0.55)))
        .overlay(shape.strokeBorder(
            proposal.hasVoiceMismatch ? Color.orange.opacity(0.45) : (isPlaying ? Palette.accent.opacity(0.5) : Surface.faintHairline(scheme)),
            lineWidth: 0.5
        ))
    }

    @ViewBuilder private var playButton: some View {
        if hasAudio {
            Button {
                model.toggleProposalClip(proposal)
            } label: {
                Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(isPlaying ? Palette.accent : Color.primary.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "Stop audio clip" : (proposal.clips.count > 1 ? "Play voice clip (click again for next clip)" : "Play voice clip"))
            .accessibilityLabel(isPlaying ? "Stop clip for \(proposal.name)" : "Play clip for \(proposal.name)")
        } else {
            Image(systemName: "speaker.slash")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .frame(width: 20, height: 20)
                .help("No audio clip saved for this conversation")
        }
    }

    private var topLine: some View {
        HStack(spacing: 6) {
            Text(proposal.kind == .merge ? "Joined as \(proposal.name)" : proposal.name)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            if proposal.hasVoiceMismatch, let top = proposal.topVoiceMatch {
                Text("Voice ID: \(top.isSelf ? "You" : top.name) · \(top.percent)%")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                    .lineLimit(1)
            } else if let pct = proposal.proposedMatchPercent, pct >= 65 {
                Text("Voice ID · \(pct)%")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.green.opacity(0.14)))
                    .lineLimit(1)
            }
        }
    }

    private var bottomLine: some View {
        HStack(spacing: 6) {
            Button {
                if proposal.isAmbient {
                    store.openAmbientMoment(id: proposal.sessionId)
                } else {
                    store.openMeetingDetail(id: proposal.sessionId)
                }
            } label: {
                HStack(spacing: 3) {
                    Text(proposal.conversationTitle)
                        .lineLimit(1)
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9))
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Palette.accent)
            }
            .buttonStyle(.plain)
            .help("Open conversation transcript")
            Text("· \(metaLine)")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if hasExtraDetail {
                Button(isExpanded ? "Less" : "More") { onToggleExpand() }
                    .buttonStyle(QuietButtonStyle())
                    .font(.system(size: 10))
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 4) {
            Button {
                model.approve(proposal)
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(MatteButtonStyle())
            .help("Approve as \(proposal.name)")
            .accessibilityLabel("Approve \(proposal.name)")

            Menu {
                Button("Reassign to Me") { model.reassignProposal(proposal, to: "me") }
                if !model.contents.people.isEmpty {
                    Divider()
                    ForEach(model.contents.people.filter { $0.name.caseInsensitiveCompare(proposal.name) != .orderedSame }) { person in
                        Button("Reassign to \(person.name)") { model.reassignProposal(proposal, to: person.name) }
                    }
                }
                Divider()
                Button("Not a Person") { model.markProposalNotAPerson(proposal) }
                Button("Open Conversation") {
                    if proposal.isAmbient {
                        store.openAmbientMoment(id: proposal.sessionId)
                    } else {
                        store.openMeetingDetail(id: proposal.sessionId)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Reassign or open conversation")
            .accessibilityLabel("More actions for \(proposal.name)")

            Button {
                model.reject(proposal)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(QuietButtonStyle())
            .help("Undo agent’s edit")
            .accessibilityLabel("Undo \(proposal.name)")
        }
        .disabled(model.isWorking)
    }
}

// MARK: - One person

private struct PersonPage: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: PeopleVoicesModel
    @ObservedObject var yapper: YapperModel
    let person: QuickSortDesk.Person
    let onBack: () -> Void
    @State private var merging: QuickSortDesk.Person?
    @State private var isSplitting = false
    @State private var picked = Set<String>()
    @State private var isForgetting = false

    private var isYou: Bool { person.entry.isSelfProfile }
    private var contact: YapperContact? { person.entry.linkedYapperID.flatMap { yapper.snapshot.book.contact($0) } }
    private func linked(to contact: YapperContact) -> QuickSortDesk.Person? {
        model.contents.people.first { $0.id != person.id && $0.entry.linkedYapperID.map(contact.allIDs.contains) == true }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button(action: onBack) {
                    Label("People", systemImage: "chevron.left").font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(QuietButtonStyle())
                .keyboardShortcut(.cancelAction)
                heading
                if let problem = model.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
                if contact == nil { suggestion }
                voice
                yapperContact
                if !person.habits.isEmpty { habits }
                if !person.conversations.isEmpty { conversations }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .confirmationDialog(
            "Merge \(person.name) with \(merging?.name ?? "")?",
            isPresented: Binding(get: { merging != nil }, set: { if !$0 { merging = nil } }), presenting: merging
        ) { other in
            Button("Merge into \(other.name)") {
                store.onSaveSpeakerProfile?(
                    person.name, other.name, person.entry.role ?? other.entry.role, person.entry.notes ?? other.entry.notes,
                    other.entry.colorHex ?? person.entry.colorHex)
                onBack()
            }
        } message: { other in
            Text("Every conversation of \(person.name) is \(other.name)’s from now on, and Yap knows both voices as one.")
        }
        .confirmationDialog("Forget \(person.name)?", isPresented: $isForgetting) {
            Button("Forget \(person.name)", role: .destructive) {
                // A contact is not the voice of somebody who is forgotten.
                if let contact { try? YapperVoiceLinks.unlink(contact, from: person.id, in: yapper) }
                store.onDeleteSpeakerProfile?(person.name)
                onBack()
            }
        } message: {
            Text("Yap no longer knows this voice or how they talk. Names already in your transcripts stay. This can’t be undone.")
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            PersonAvatar(yapper: yapper, person: person, contact: contact, size: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(person.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text(person.entry.role ?? (isYou ? "You" : PeopleFormat.heard(person)))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if !isYou {
                Menu("Merge with…") {
                    ForEach(model.contents.people.filter { $0.id != person.id }) { other in
                        Button(other.name) { merging = other }
                    }
                }
                .fixedSize()
                .disabled(model.contents.people.count < 2)
                Menu {
                    Button("Split…") { isSplitting = true; picked = [] }.disabled(person.conversations.isEmpty)
                    Button("Edit Name, Role & Color…") { store.openSpeakerEditor(named: person.name) }
                    Divider()
                    Button("Forget…", role: .destructive) { isForgetting = true }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11.5))
        .accessibilityElement(children: .combine)
    }

    private var voice: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Voice").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    VoiceStrengthDots(strength: person.strength)
                }
                if let last = person.lastHeard { line("Last heard", PeopleFormat.day(last).prefix(1).uppercased() + PeopleFormat.day(last).dropFirst()) }
                if !person.habits.places.isEmpty { line("Heard", person.habits.places.joined(separator: ", ")) }
                line("Recognition", person.record.line ?? "Not checked yet")
                if person.strength < .strong {
                    PeopleNote(symbol: "info.circle", text: isYou
                        ? "Another ten seconds in a different room makes your voice easier to recognise."
                        : "Confirm this voice in Quick Sort after hearing a clip, and Yap knows it better.")
                }
            }
        }
    }

    /// A contact has this person's name: is it them? Nothing is linked until the user says so.
    @ViewBuilder private var suggestion: some View {
        let book = yapper.snapshot.book
        if !isYou, let found = YapperVoiceLinks.suggestions(model.contents.people, in: book).first(where: { $0.personID == person.id }),
           let contact = book.contact(found.contactID) {
            PeopleCard(isHighlighted: true) {
                HStack(spacing: 10) {
                    YapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 30)
                    Text("Is this \(contact.name) from your contacts?").font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("Not Them") {
                        YapperVoiceLinks.dismiss(found)
                        model.reload()
                    }
                    .buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                    Button("Link") { link(contact) }.buttonStyle(MatteButtonStyle(prominent: true))
                }
            }
        }
    }

    /// Which contact they are, and the way to say so. Only for somebody whose voice is known, and only once
    /// there are contacts to be.
    @ViewBuilder private var yapperContact: some View {
        if !isYou, person.entry.hasVoiceprint, yapper.snapshot.card != nil {
            PeopleCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Yapper Contact").font(.system(size: 12.5, weight: .semibold))
                    if let contact {
                        HStack(spacing: 10) {
                            YapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(contact.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                                Text(contact.trust.label).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            Button {
                                store.selectedTab = .chats
                                store.mesh.wake()
                                store.chats.open(contact.id)
                            } label: { Label("Message", systemImage: "bubble.left") }
                                .buttonStyle(MatteButtonStyle())
                            Button("Unlink") { unlink(contact) }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                        }
                    } else {
                        HStack(spacing: 8) {
                            Menu("Link to a Contact…") {
                                ForEach(yapper.snapshot.book.sorted) { other in
                                    Button(linked(to: other).map { "\(other.name) · Linked to \($0.name)" } ?? other.name) { link(other) }
                                }
                            }
                            .fixedSize()
                            .disabled(yapper.snapshot.book.contacts.isEmpty)
                            if yapper.snapshot.book.contacts.isEmpty { YapperHint("Add somebody in My Yapper ID first.") }
                        }
                        YapperHint("Their photo and name from your contacts show here. It syncs to your own devices, sealed, and to nobody else.")
                    }
                }
            }
        }
    }

    private func link(_ contact: YapperContact) {
        do {
            try YapperVoiceLinks.link(person.id, to: contact, in: yapper)
            model.reload()
        } catch { model.problem = "That couldn’t be saved. Try again." }
    }

    private func unlink(_ contact: YapperContact) {
        do {
            try YapperVoiceLinks.unlink(contact, from: person.id, in: yapper)
            model.reload()
        } catch { model.problem = "That couldn’t be saved. Try again." }
    }

    private var habits: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("How \(isYou ? "you" : "they") talk").font(.system(size: 12.5, weight: .semibold))
                if !person.habits.words.isEmpty { line("Words Yap learned", person.habits.words.joined(separator: ", ")) }
                if person.habits.languages.count > 1 { line("Languages", person.habits.languages.joined(separator: ", ")) }
                if let pace = person.habits.pace { line("Pace", pace) }
                if let tone = person.habits.tone { line("Often sounds", tone) }
                if let filler = person.habits.filler { line("Says a lot", "“\(filler)”") }
            }
        }
    }

    private var conversations: some View {
        PeopleCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(isSplitting ? "Which of these weren’t \(person.name)?" : "Recent conversations").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    if isSplitting {
                        Button("Cancel") { isSplitting = false }.buttonStyle(QuietButtonStyle()).font(.system(size: 11.5))
                        Button("Split Off \(picked.count)") {
                            model.split(person, conversations: person.conversations.filter { picked.contains($0.id) })
                            isSplitting = false
                        }
                        .buttonStyle(MatteButtonStyle(prominent: true))
                        .disabled(picked.isEmpty || model.isWorking)
                    }
                }
                if isSplitting {
                    Text("Their voices leave \(person.name) and go back to Quick Sort.").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                ForEach(isSplitting ? person.conversations : Array(person.conversations.prefix(12))) { conversation in
                    if isSplitting {
                        Toggle(isOn: Binding(
                            get: { picked.contains(conversation.id) },
                            set: { if $0 { picked.insert(conversation.id) } else { picked.remove(conversation.id) } }
                        )) { row(conversation) }
                        .toggleStyle(.checkbox)
                    } else {
                        Button {
                            if conversation.isAmbient { store.openAmbientMoment(id: conversation.id) } else { store.openMeetingDetail(id: conversation.id) }
                        } label: { row(conversation).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func row(_ conversation: QuickSortDesk.Conversation) -> some View {
        HStack(spacing: 8) {
            Text(conversation.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            Spacer(minLength: 8)
            Text([conversation.at.map { PeopleFormat.day($0) }, conversation.talkShare > 0.005 ? "\(Int((conversation.talkShare * 100).rounded()))% of the talk" : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).onOneLine()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Elsewhere in Yap

/// Under a meeting that has just ended: new voices, and the way to name them.
struct MeetingNewVoicesLine: View {
    let store: AppStore
    let meetingId: String
    let endedAt: Date?
    @State private var count = 0
    @State private var isDismissed = false

    static let recent: TimeInterval = 24 * 3600

    var body: some View {
        Group {
            if !isDismissed, let line = YapSortReminder.meetingLine(newVoices: count) {
                HStack(spacing: 6) {
                    Button { store.openQuickSort(meeting: meetingId) } label: {
                        Label(line, systemImage: "person.wave.2").font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(QuietButtonStyle())
                    .foregroundStyle(Palette.accent)
                    Button { isDismissed = true } label: { Image(systemName: "xmark").font(.system(size: 8.5, weight: .semibold)) }
                        .buttonStyle(QuietButtonStyle())
                        .accessibilityLabel("Dismiss")
                }
            }
        }
        .task(id: "\(meetingId)|\(store.meetingsRevision)") {
            guard let endedAt, abs(Date().timeIntervalSince(endedAt)) < Self.recent else { return count = 0 }
            count = await store.peopleVoices.newVoices(inMeeting: meetingId)
        }
    }
}

/// Inside Yap's window, at most once a day, and only when there is enough to sort.
struct SortReminderBar: View {
    @ObservedObject var model: PeopleVoicesModel
    @ObservedObject var tabSelection: AppStore.TabSelectionModel
    let onSort: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // The page itself has the banner.
        if model.isReminding, tabSelection.selectedTab != .people, !model.contents.cards.isEmpty {
            HStack(spacing: 9) {
                Image(systemName: "person.wave.2").font(.system(size: 11.5)).foregroundStyle(Palette.accent)
                Text(YapQuickSort.bannerTitle(cards: model.contents.cards.count)).font(.system(size: 11.5)).lineLimit(1)
                Spacer(minLength: 6)
                Button("Sort", action: onSort).buttonStyle(ChipButtonStyle(selected: true))
                Button { model.dismissReminder() } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                    .buttonStyle(QuietButtonStyle())
                    .accessibilityLabel("Not now")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Surface.wash(scheme))
        }
    }
}
