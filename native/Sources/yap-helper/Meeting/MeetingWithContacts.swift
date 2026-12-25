import SwiftUI

// A meeting with contacts, as on the Meetings tab of the iPhone: everybody's own device writes down its own person,
// and all of them have the one transcript. What goes on underneath is the table (`YapTableSession`).

extension SpacesDesk {
    /// Whom this person can ask right now, and who asks them. The lock and Ghost Mode are asked as they are.
    func circle() -> YapTableCircle {
        YapTableCircle(
            book: mesh.yapper.snapshot.book, linked: mesh.status.linked, invitations: table.session.invitations, isLocked: isLocked || gate.isLocked,
            hasIdentity: mesh.hasIdentity, isGhost: !isOutOfGhostMode, isLooking: mesh.isNearbyOn)
    }

    /// Nobody can tell whether this Mac may be seen counts as that it may not.
    private var isOutOfGhostMode: Bool { !mesh.isGhost && mesh.lock.isGhost == false }

    /// Asks those of the chosen who are still here, and nobody else. Nobody is in it before they have said yes.
    func meet(title: String, with chosen: [String]) {
        let circle = circle(), cards = circle.cards(chosen)
        guard isOutOfGhostMode, !isRecordingAlone(), !cards.isEmpty else { return }
        if table.session.phase == .unheard { table.session.leave() }
        table.start(title: title.trimmingCharacters(in: .whitespacesAndNewlines), group: circle.group(chosen), inviting: cards)
    }

    /// This person said yes.
    func join(_ invitation: YapTableInvitation) {
        guard isOutOfGhostMode, !isRecordingAlone(), circle().invitations.contains(where: { $0.id == invitation.id }) else { return }
        table.join(invitation)
    }
}

/// Under Record on Home: begin one with contacts, the one that goes on, or somebody who asks. Recording alone stays
/// one click above it.
struct MeetingWithContactsBar: View {
    @ObservedObject var store: AppStore

    var body: some View { MeetingWithContactsRow(desk: store.spaces, mesh: store.mesh, isRecording: store.isRecordingMeeting) }
}

struct MeetingWithContactsRow: View {
    /// Says so too when the table does.
    @ObservedObject var desk: SpacesDesk
    @ObservedObject var mesh: MeshDesk
    let isRecording: Bool
    @Environment(\.colorScheme) private var scheme
    @State var isOpen = false

    private var session: YapTableSession { desk.table.session }
    /// As it was said, and as it is.
    private var isLocked: Bool { desk.isLocked || desk.gate.isLocked }

    private struct Words: Equatable {
        var title = "With Contacts", line = "", action = "Choose…"
        var isLive = false
    }

    private var words: Words {
        // Nobody's name, and not that there is somebody.
        if isLocked { return Words(line: "Off while Yap is locked", action: "") }
        if session.isSeated {
            return Words(title: session.title, line: session.isOut ? "Sitting out" : session.seats.count == 1 ? "Waiting for the others" : "\(session.present.count) here", action: "Open", isLive: true)
        }
        let circle = desk.circle()
        if let asking = circle.invitations.first { return Words(title: asking.title, line: "\(asking.from.name) is asking you", action: "Answer…", isLive: true) }
        if circle.obstacle == .ghost { return Words(line: "Ghost Mode") }
        return Words(line: circle.near.isEmpty ? "" : circle.near.count == 1 ? "\(circle.near[0].name) is nearby" : "\(circle.near.count) nearby")
    }

    var body: some View {
        let isLocked = isLocked, words = words, shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Group {
            if !isRecording || session.isSeated {
                Button { if !desk.gate.isLocked { isOpen = true } } label: {
                    HStack(spacing: 7) {
                        if words.isLive {
                            Circle().fill(Palette.accent).frame(width: 6, height: 6).frame(width: 15)
                        } else {
                            Image(systemName: isLocked ? "lock.fill" : "person.2").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary).frame(width: 15)
                        }
                        Text(words.title).font(.system(size: 11, weight: .semibold)).lineLimit(1).layoutPriority(1)
                        Text(words.line).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 4)
                        if !words.action.isEmpty { Text(words.action).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).fixedSize() }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(shape.fill(Surface.card(scheme)))
                    .overlay(shape.strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .disabled(isLocked)
                .help("Record with people here. Everybody’s own device writes down its own person.")
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meeting_with_contacts")
            }
        }
        .sheet(isPresented: $isOpen) { MeetingWithContactsSheet(desk: desk, table: desk.table, session: session, mesh: mesh, isRecording: isRecording) { isOpen = false } }
        .onChange(of: isLocked) { _, isLocked in if isLocked { isOpen = false } }
    }
}

/// Whom to ask, and then the meeting itself.
struct MeetingWithContactsSheet: View {
    @ObservedObject var desk: SpacesDesk
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @ObservedObject var mesh: MeshDesk
    /// This Mac records on its own.
    let isRecording: Bool
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var title = ""
    @State private var chosen: [String] = []

    private var isLocked: Bool { desk.isLocked || desk.gate.isLocked }

    var body: some View {
        let isLocked = isLocked
        return VStack(spacing: 0) {
            HStack {
                Text(isLocked || !session.isSeated ? "With Contacts" : session.title).font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Close", action: onClose).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            if isLocked { Color.clear } else if !session.isSeated { start } else if let ending = table.ending { end(ending) } else { going }
        }
        .frame(width: 560, height: 560)
        .background(Surface.windowTint(scheme))
        .onAppear {
            guard !desk.gate.isLocked else { return onClose() }
            mesh.wake()
        }
        // One microphone. The row that opened this goes too, and must not have it open when it is back.
        .onChange(of: isRecording, initial: true) { _, isRecording in if isRecording, !session.isSeated { onClose() } }
        .onDisappear(perform: onClose)
        .onChange(of: isLocked, initial: true) { _, isLocked in
            guard isLocked else { return }
            (title, chosen) = ("", [])
            onClose()
        }
    }

    @ViewBuilder private var start: some View {
        let circle = desk.circle()
        switch circle.obstacle {
        case .locked: Color.clear
        case .noIdentity:
            nobody("person.crop.circle.badge.plus", "Make Your Yapper ID First", "It tells the others who’s asking them.", "Make My Yapper ID") {
                onClose()
                mesh.onSetUpIdentity()
            }
        case .ghost:
            nobody("eye.slash", "You’re in Ghost Mode", "Nobody can find you, so you can’t ask anybody. You can still record on your own.", "Be Visible") {
                MainActor.assumeIsolated { mesh.beVisible() }
            }
        case .noContacts:
            nobody("person.2", "No Contacts Yet", "Add the people you meet. You both need Yap.", "My Yapper ID…") {
                onClose()
                mesh.onOpenIdentity()
            }
        case .notLooking, nil: people(circle)
        }
    }

    private func nobody(_ symbol: String, _ title: String, _ text: String, _ action: String, act: @escaping () -> Void) -> some View {
        ContentUnavailableView { Label(title, systemImage: symbol) } description: { Text(text) } actions: {
            Button(action, action: act).buttonStyle(MatteButtonStyle(prominent: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func people(_ circle: YapTableCircle) -> some View {
        let cards = circle.cards(chosen)
        return VStack(spacing: 0) {
            Form {
                if let problem = table.problem { Text(problem).foregroundStyle(.orange) }
                ForEach(circle.invitations) { invitation in
                    Section {
                        LabeledContent {
                            Button("Not Now") { session.decline(invitation) }.buttonStyle(MatteButtonStyle())
                            Button(session.phase == .unheard ? "Try Again" : "Join") { desk.join(invitation) }.buttonStyle(MatteButtonStyle(prominent: true))
                                .disabled(session.phase == .knocking || isRecording)
                        } label: {
                            Text(invitation.title)
                            Text(session.phase == .knocking ? "Listening for the chime…" : session.phase == .unheard
                                ? "The chime wasn’t made out. \(invitation.from.name) can let you in." : "\(invitation.from.name) is asking you to join")
                        }
                    }
                }
                Section { TextField("Meeting title", text: $title, prompt: Text("Meeting title").foregroundStyle(.tertiary)).labelsHidden() }
                Section("Nearby") {
                    if circle.obstacle == .notLooking {
                        LabeledContent {
                            Button("Be Visible") { mesh.startChatting() }.buttonStyle(MatteButtonStyle())
                        } label: { Text("Yap isn’t looking for people nearby.") }
                    } else if circle.near.isEmpty {
                        Text("Nobody you know is nearby yet. They need Yap open.").foregroundStyle(.secondary)
                    }
                    ForEach(circle.teams) { team in
                        let members = circle.members(of: team).map(\.id)
                        Toggle(isOn: Binding(get: { Set(chosen) == Set(members) }, set: { chosen = $0 ? members : [] })) {
                            Label(team.name, systemImage: "person.3")
                        }
                    }
                    ForEach(circle.near) { contact in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(contact.id) },
                            set: { isOn in if isOn { chosen.append(contact.id) } else { chosen.removeAll { $0 == contact.id } } }
                        )) { person(contact) }
                    }
                }
                if !circle.away.isEmpty { Section("Not Nearby") { ForEach(circle.away) { person($0).opacity(0.5) } } }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            Divider()
            HStack(spacing: 12) {
                YapperHint("They’re asked on their own device. Nobody is recorded unless they join, and only words are shared.")
                Spacer(minLength: 0)
                Button("Start") { desk.meet(title: title, with: chosen) }.buttonStyle(MatteButtonStyle(prominent: true))
                    .disabled(cards.isEmpty || session.phase == .knocking || isRecording).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private func person(_ contact: YapperContact) -> some View {
        HStack(spacing: 8) {
            YapperMonogram(text: contact.card.monogram, color: contact.card.color, size: 24)
            Text(contact.name)
        }
    }

    private var going: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                ForEach(session.present) { seat in
                    VStack(spacing: 4) {
                        Text(seat.card.monogram).font(.system(size: 13, weight: .bold)).frame(width: 36, height: 36).background(Surface.control(scheme), in: Circle())
                            .overlay(Circle().strokeBorder(Palette.accent, lineWidth: 2).opacity(min(1, (session.levels[seat.id] ?? 0) * 1.4)))
                        Text(seat.id == session.myID ? "You" : seat.name).font(.system(size: 11)).lineLimit(1)
                    }
                    .frame(width: 64)
                    .accessibilityElement(children: .combine)
                }
            }
            if let problem = table.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
            if session.isOut { PeopleNote(symbol: "moon.zzz", text: "You’re sitting out while Ghost Mode is on. What you said is taken back.") }
            else if session.absent > 0 { PeopleNote(symbol: "moon.zzz", text: "\(YapSpaceWords.absent(session.absent)). The meeting goes on.") }
            ForEach(session.guests.filter(\.isUnheard)) { guest in
                HStack {
                    Text("\(guest.card.name)’s device didn’t hear the chime.").font(.system(size: 12))
                    Button("Let In") { session.letIn(guest) }.buttonStyle(MatteButtonStyle())
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(session.turns) { turn in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.seats.first { $0.id == turn.author }?.name ?? "").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            Text(turn.text).font(.system(size: 13)).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Toggle("Let the others here use this Mac to turn their voice into words", isOn: Binding(get: { session.offersMac }, set: { session.setOffersMac($0) }))
                .help("Only for this meeting, only for those who choose it, and nothing of it is kept.")
            HStack {
                Picker("My voice", selection: Binding(get: { session.audio }, set: { session.setAudio($0) })) {
                    ForEach(YapTableAudio.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .frame(width: 210).help(session.audio.explanation)
                Spacer()
                Button(table.isMuted ? "Unmute" : "Mute") { table.setMuted(!table.isMuted) }.buttonStyle(MatteButtonStyle()).disabled(session.isOut)
                Button("End…") { table.askToEnd() }.buttonStyle(MatteButtonStyle())
            }
        }
        .padding(16)
    }

    private func end(_ ending: YapTableDesk.Ending) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(session.wasEnded ? "The Meeting Is Over" : "End the meeting?").font(.system(size: 17, weight: .semibold))
            Text(session.turns.count == 1 ? "1 line" : "\(session.turns.count) lines").foregroundStyle(.secondary)
            if ending.canShare, !session.turns.isEmpty, let label = table.shareLabel {
                Toggle(label, isOn: Binding(get: { ending.isShared }, set: { table.setShared($0) })).toggleStyle(.switch)
                Text(YapSpaceWords.shareNote).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
            HStack {
                if !session.wasEnded { Button("Go On") { table.carryOn() }.buttonStyle(MatteButtonStyle()) }
                Spacer()
                Button(session.wasEnded ? "Don’t Keep It" : "Leave Without Keeping") { if session.wasEnded { table.discard() } else { table.leave() } }.buttonStyle(MatteButtonStyle())
                Button(session.wasEnded ? "Keep" : "End for Everybody") { table.finish() }.buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
        .padding(20)
    }
}
