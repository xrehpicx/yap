import PhotosUI
import SwiftUI
import YapCore
import YapMesh
import YapSpaces

/// The table: begin one, or the one that is going on.
struct YapTableView: View {
    @ObservedObject var spaces: YapSpacesModel
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @ObservedObject var chats: YapChatsModel
    @EnvironmentObject private var model: YapAppModel

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group {
            if isLocked { YapSpacesLockedView() } else if session.isSeated { YapTableSessionView(table: table, session: session) } else {
                YapTableStartView(table: table, session: session, chats: chats, book: model.yapper.snapshot.book)
            }
        }
        .navigationTitle(isLocked ? "" : session.isSeated ? session.title : "Table")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: Binding(get: { !isLocked && table.ending != nil }, set: { if !$0 { table.carryOn() } })) {
            YapTableEndView(table: table, session: session)
        }
    }
}

// MARK: - The table itself

/// Where the table lies in the room it was given, and where each chair stands at its edge.
private struct YapTableLayout {
    /// Kept free over the highest chair and under the lowest one, for their names.
    static let nameRoom: CGFloat = 30

    let center: CGPoint
    /// Half of the table's width and half of its height. The same while there is room for a circle; a long table
    /// with round ends once the page under it needs the room.
    let across: CGFloat, down: CGFloat
    let seat: CGFloat
    let count: Int
    private let width: CGFloat

    init(size: CGSize, count: Int) {
        let full: CGFloat = count <= 5 ? 60 : count <= 8 ? 50 : 40
        // Smaller chairs once the table makes room for what was said.
        seat = size.height < 300 ? min(full, 52) : full
        self.count = max(count, 1)
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        width = size.width
        // The middle of every chair is on the edge, so half a chair is kept free on every side, and a name too.
        let wide = max(min(size.width / 2 - seat / 2 - 14, 170), seat)
        let high = max(size.height / 2 - seat / 2 - Self.nameRoom, seat * 0.6)
        // Never nearly a circle: that only looks dented.
        if high >= wide * 0.8 {
            across = min(wide, high)
            down = across
        } else {
            down = high
            across = min(wide, high * 2.2)
        }
    }

    private var straight: CGFloat { across - down }
    /// All the way along the edge.
    private var around: CGFloat { 2 * .pi * down + 4 * straight }
    /// What the chairs at the two ends leave free between them.
    var middle: CGFloat { across * 2 - seat - 40 }

    /// Whether the name of a chair is on the far side of it from the table, so that none lies across the middle.
    func isAbove(_ place: CGPoint) -> Bool { place.y < center.y - 1 }

    /// How wide a name may be: never into the next chair's, never off the page, and never into what is written in
    /// the middle when it hangs beside that.
    func name(at place: CGPoint) -> CGFloat {
        var most = min(112, around / CGFloat(count) - 8, 2 * min(place.x, width - place.x) + 12)
        let near = place.y - center.y + (isAbove(place) ? -1 : 1) * (seat / 2 + 7), far = near + (isAbove(place) ? -20 : 20)
        if min(near, far) < 62, max(near, far) > -62 { most = min(most, 2 * (abs(place.x - center.x) - middle / 2) - 8) }
        return max(seat, most)
    }

    /// The middle of a chair. They stand evenly along the edge: the first one nearest, the others clockwise from it.
    func chair(_ index: Int) -> CGPoint {
        let turn = CGFloat.pi * down, along = around * CGFloat(index) / CGFloat(count)
        let x: CGFloat, y: CGFloat
        if along < straight {
            (x, y) = (-along, down)
        } else if along < straight + turn {
            let angle = (along - straight) / down
            (x, y) = (-straight - down * sin(angle), down * cos(angle))
        } else if along < 3 * straight + turn {
            (x, y) = (along - turn - 2 * straight, -down)
        } else if along < 3 * straight + 2 * turn {
            let angle = (along - turn - 3 * straight) / down
            (x, y) = (straight + down * sin(angle), -down * cos(angle))
        } else {
            (x, y) = (4 * straight + 2 * turn - along, down)
        }
        return CGPoint(x: center.x + x, y: center.y + y)
    }
}

/// Seen from above, with everybody around it and this person nearest. Whoever speaks lights up, and a chair without
/// a face is somebody who sits out, or nobody yet.
struct YapTableTop<Middle: View>: View {
    struct Person: Identifiable, Equatable {
        let id: String
        /// Nil for a chair that nobody sits on.
        let card: YapperCard?
        let name: String
        var level: Double = 0
        var sharesVoice = false

        var isSpeaking: Bool { card != nil && level >= 0.15 }
    }

    /// This person first.
    let people: [Person]
    @ViewBuilder var middle: Middle
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let plan = YapTableLayout(size: geometry.size, count: people.count)
            ZStack {
                surface(plan).frame(width: plan.across * 2, height: plan.down * 2).position(plan.center)
                middle.frame(width: plan.middle).position(plan.center)
                ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                    let place = plan.chair(index)
                    chair(person, plan, name: plan.name(at: place), isAbove: plan.isAbove(place)).position(place)
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.8), value: people.map(\.id))
        }
    }

    private func surface(_ plan: YapTableLayout) -> some View {
        let isDark = scheme == .dark
        return Capsule()
            .fill(YapEditorialPalette.card)
            // Lit from above: a little brighter at the far edge, a little deeper at the near one.
            .overlay {
                Capsule().fill(LinearGradient(
                    colors: [.white.opacity(isDark ? 0.045 : 0.5), .clear, .black.opacity(isDark ? 0.14 : 0.022)], startPoint: .top, endPoint: .bottom))
            }
            // Whoever speaks throws a warm light across the table from where they sit.
            .overlay {
                ZStack {
                    ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                        if person.card != nil {
                            let place = plan.chair(index), reach = max(96, plan.down * 0.85)
                            Circle()
                                .fill(RadialGradient(
                                    colors: [YapEditorialPalette.accent.opacity(isDark ? 0.22 : 0.18), .clear], center: .center, startRadius: 0, endRadius: reach))
                                .frame(width: reach * 2, height: reach * 2)
                                .position(x: place.x - plan.center.x + plan.across, y: place.y - plan.center.y + plan.down)
                                .opacity(person.isSpeaking ? 0.5 + min(person.level, 1) * 0.5 : 0)
                        }
                    }
                }
                .clipShape(Capsule())
                .animation(.easeOut(duration: 0.25), value: people.map(\.level))
            }
            .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline, lineWidth: 1) }
            .overlay {
                Capsule().strokeBorder(
                    LinearGradient(colors: [.white.opacity(isDark ? 0.20 : 0.7), .clear], startPoint: .top, endPoint: .center), lineWidth: 1)
            }
            .background {
                Capsule().fill(YapEditorialPalette.card)
                    .shadow(color: .black.opacity(isDark ? 0.55 : 0.09), radius: 26, y: 14)
                    .shadow(color: .black.opacity(isDark ? 0.40 : 0.05), radius: 3, y: 1.5)
            }
            .accessibilityHidden(true)
    }

    private func chair(_ person: Person, _ plan: YapTableLayout, name: CGFloat, isAbove: Bool) -> some View {
        // The chair and the gap that keeps it off the table's edge.
        let seat = plan.seat, whole = seat + 8
        return ZStack {
            if let card = person.card {
                YapTableVoiceRings(isOn: person.isSpeaking, size: whole)
                Circle().fill(YapEditorialPalette.canvas)
                YapChatAvatar(card: card, size: seat)
                Circle().strokeBorder(YapEditorialPalette.accent, lineWidth: 2).opacity(person.isSpeaking ? 1 : 0)
            } else {
                // A place let into the edge: dashed while nobody was asked to it, and somebody's outline while they sit out.
                Group {
                    Circle().fill(YapEditorialPalette.canvas)
                    Circle().fill(YapEditorialPalette.stage)
                    Circle().strokeBorder(
                        YapEditorialPalette.ink.opacity(person.name.isEmpty ? 0.24 : 0.16),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: person.name.isEmpty ? [1.5, 4.5] : []))
                    if !person.name.isEmpty {
                        Image(systemName: "person.fill").font(.system(size: seat * 0.3, weight: .medium))
                            .foregroundStyle(YapEditorialPalette.ink.opacity(0.26)).accessibilityHidden(true)
                    }
                }
                .frame(width: seat - 4, height: seat - 4)
            }
        }
        .frame(width: whole, height: whole)
        .overlay(alignment: .bottomTrailing) {
            if person.sharesVoice {
                Image(systemName: "waveform").font(.system(size: seat / 6, weight: .bold)).foregroundStyle(YapEditorialPalette.canvas)
                    .frame(width: seat / 3, height: seat / 3).background(YapEditorialPalette.ink, in: Circle())
                    .padding(1.5).background(YapEditorialPalette.canvas, in: Circle()).accessibilityLabel("Shares their voice")
            }
        }
        // Hung on the chair, which alone is placed: its middle is on the edge whatever the name is.
        .overlay(alignment: isAbove ? .top : .bottom) {
            if !person.name.isEmpty {
                Text(person.name).font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3)).lineLimit(1)
                    .foregroundStyle(person.card == nil ? YapEditorialPalette.ink2 : YapEditorialPalette.ink)
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .background(YapEditorialPalette.canvas, in: Capsule())
                    // No height of its own, so that it hangs outside the chair rather than over the face.
                    .frame(width: name).frame(height: 0, alignment: isAbove ? .bottom : .top).offset(y: isAbove ? -3 : 3)
            }
        }
        .animation(.easeOut(duration: 0.15), value: person.isSpeaking)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(person.name.isEmpty)
    }
}

/// Rings going out from whoever speaks. One that stays where it is for whoever asked for less motion.
private struct YapTableVoiceRings: View {
    let isOn: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                ring.scaleEffect(1.16).opacity(0.4)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isOn)) { context in
                    let beat = context.date.timeIntervalSinceReferenceDate / 1.8
                    ZStack {
                        ForEach(0..<2, id: \.self) { index in
                            let phase = (beat + Double(index) / 2).truncatingRemainder(dividingBy: 1)
                            ring.scaleEffect(1 + 0.36 * phase).opacity(0.6 * (1 - phase) * (1 - phase))
                        }
                    }
                }
            }
        }
        .opacity(isOn ? 1 : 0)
        .accessibilityHidden(true)
    }

    private var ring: some View {
        Circle().strokeBorder(YapEditorialPalette.accent, lineWidth: 1.5).frame(width: size, height: size)
    }
}

private struct YapTableStartView: View {
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @ObservedObject var chats: YapChatsModel
    let book: YapperBook
    @EnvironmentObject private var model: YapAppModel
    @State private var title = ""
    @State private var chosen: [String] = []

    private var near: [YapperContact] { book.sorted.filter { chats.status.linked.contains($0.id) || isSample } }
    private var isSample: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return YapSpaceSamples.isAsked
        #else
        return false
        #endif
    }

    /// A team, when exactly its people were chosen.
    private var team: YapperTeam? { book.teams.first { Set($0.members) == Set(chosen) } }

    private var people: [YapTableTop<AnyView>.Person] {
        var people = [YapTableTop<AnyView>.Person(id: "me", card: model.yapper.snapshot.card, name: "You")]
        people += chosen.compactMap { book.contact($0) }.map { .init(id: $0.id, card: $0.card, name: $0.name) }
        // Always somewhere left to sit.
        while people.count < 4 { people.append(.init(id: "chair-\(people.count)", card: nil, name: "")) }
        return people
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if let problem = table.problem { YapPeopleProblem(text: problem) }
                ForEach(session.invitations) { YapTableInvitationRow(invitation: $0, table: table, session: session) }
                YapTableTop(people: people) {
                    AnyView(VStack(spacing: 4) {
                        TextField("", text: $title, prompt: Text("Name this table").foregroundStyle(YapEditorialPalette.ink2)).font(.yap(20, .bold, relativeTo: .title3, limit: 1.4)).multilineTextAlignment(.center)
                            .submitLabel(.done).frame(minHeight: 44).padding(.vertical, -7).accessibilityLabel("Name this table").accessibilityIdentifier("table_title")
                        Text(chosen.isEmpty ? "Who’s sitting with you?" : "\(chosen.count + 1) at the table").font(.yap(14, relativeTo: .subheadline, limit: 1.4))
                            .foregroundStyle(YapEditorialPalette.ink2)
                    })
                }
                // As high as it is wide, with the chairs and their names: a circle.
                .frame(height: 386)
                nearby
            }
            .padding(YapEditorialPalette.margin)
        }
        .scrollDismissesKeyboard(.interactively)
        .yapEditorialCanvas()
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button("Start") { table.start(title: title, group: team?.name ?? "", inviting: chosen.compactMap { book.contact($0)?.card }) }
                    .buttonStyle(YapPrimaryButtonStyle()).disabled(chosen.isEmpty).accessibilityIdentifier("table_start")
                Text("A chime invites the devices in this room. They share words, not sound.")
                    .font(.yap(12, relativeTo: .caption1, limit: 1.6)).foregroundStyle(YapEditorialPalette.ink2).multilineTextAlignment(.center)
            }
            .padding(.horizontal, YapEditorialPalette.margin).padding(.vertical, 10)
            .background(YapEditorialPalette.canvas)
        }
    }

    @ViewBuilder private var nearby: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Nearby").font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.6))
            if chats.isGhost {
                Text("Nobody can find you in Ghost Mode.").foregroundStyle(YapEditorialPalette.ink2)
            } else if !chats.isNearbyOn {
                Button("Turn On Nearby") { chats.setNearby(true) }.buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize()
            } else if near.isEmpty { Text("Nobody you know is here yet.").foregroundStyle(YapEditorialPalette.ink2) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(book.teams.filter { team in team.members.contains { id in near.contains { $0.id == id } } }) { team in
                    choice(team.name, isOn: Set(team.members) == Set(chosen)) {
                        Image(systemName: "person.3.fill").font(.system(size: 13)).frame(width: 36, height: 36).background(YapEditorialPalette.control, in: Circle())
                    } act: { chosen = team.members.filter { book.contact($0) != nil } }
                }
                ForEach(near) { contact in
                    choice(contact.name, isOn: chosen.contains(contact.id)) { YapChatAvatar(card: contact.card, size: 36) } act: {
                        if let place = chosen.firstIndex(of: contact.id) { chosen.remove(at: place) } else { chosen.append(contact.id) }
                    }
                    .accessibilityIdentifier("table_person")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choice(_ name: String, isOn: Bool, @ViewBuilder _ picture: () -> some View, act: @escaping () -> Void) -> some View {
        Button {
            YapHaptics.selection()
            act()
        } label: {
            HStack(spacing: 10) {
                picture()
                Text(name).font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.6)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: isOn ? "checkmark.circle.fill" : "plus.circle").foregroundStyle(isOn ? YapEditorialPalette.accent : YapEditorialPalette.ink2)
            }
            .foregroundStyle(YapEditorialPalette.ink)
            .padding(.horizontal, 12).frame(minHeight: 56)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct YapTableInvitationRow: View {
    let invitation: YapTableInvitation
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                YapChatAvatar(card: invitation.from, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(invitation.title).font(.headline)
                    Text("\(invitation.from.name) is asking you").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            switch session.phase {
            case .knocking: Label("Listening for the chime…", systemImage: "ear").foregroundStyle(.secondary)
            case .unheard:
                Text("The chime wasn’t made out. Come closer and try again, or have \(invitation.from.name) let you in.").foregroundStyle(.secondary)
                Button("Try Again") { table.join(invitation) }.buttonStyle(YapPrimaryButtonStyle()).accessibilityIdentifier("table_join_again")
            default: Button("Sit Down") { table.join(invitation) }.buttonStyle(YapPrimaryButtonStyle()).accessibilityIdentifier("table_join")
            }
            Button("Not Now") { table.session.decline(invitation) }.buttonStyle(YapQuietActionStyle()).frame(minHeight: 44)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapEditorialCard()
    }
}

/// Over whichever page is open: somebody nearby asks this person to their table.
struct YapTableInvitationHost: ViewModifier {
    @ObservedObject var session: YapTableSession
    let spaces: YapSpacesModel
    @EnvironmentObject private var model: YapAppModel
    @State private var seen: Set<UUID> = []

    private var invitation: YapTableInvitation? {
        guard !model.settings.privacyLockEnabled, session.phase == .idle, !model.chatsNavigation.path.contains(.table) else { return nil }
        return session.invitations.first { !seen.contains($0.id) }
    }

    func body(content: Content) -> some View {
        content.alert(
            invitation?.title ?? "", isPresented: Binding(get: { invitation != nil }, set: { if !$0, let id = invitation?.id { seen.insert(id) } }),
            presenting: invitation
        ) { invitation in
            Button("Sit Down") {
                seen.insert(invitation.id)
                model.selectedTab = .chats
                model.chatsNavigation.show(.table)
                spaces.table.join(invitation)
            }
            Button("Not Now", role: .cancel) { seen.insert(invitation.id) }
        } message: { Text("\($0.from.name) is asking you to the table. Your iPhone writes down what you say, and nobody gets any sound.") }
    }
}

// MARK: - At the table

private struct YapTableSessionView: View {
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var showsChoices = false
    @State private var photo: PhotosPickerItem?

    private var people: [YapTableTop<AnyView>.Person] {
        let here = session.seats.filter { $0.state == .here || ($0.id == session.myID && $0.state == .out) }.map { seat in
            YapTableTop<AnyView>.Person(
                id: seat.id, card: seat.state == .out ? nil : seat.card, name: seat.id == session.myID ? "You" : seat.name,
                // One light: every device hears whoever speaks, and only theirs is the loudest.
                level: seat.id == loudest ? session.levels[seat.id] ?? 0 : 0, sharesVoice: seat.audio != .off)
        }
        let absent = session.absent - (session.isOut ? 1 : 0)
        return here + (0..<max(0, absent)).map { .init(id: "out-\($0)", card: nil, name: "Sitting out") }
    }

    private var loudest: String? { session.levels.max { $0.value < $1.value }.flatMap { $0.value > 0.2 ? $0.key : nil } }

    private var speaker: String? {
        guard let loudest else { return nil }
        return loudest == session.myID ? "You" : session.seats.first { $0.id == loudest && $0.state == .here }?.name
    }

    private var status: String {
        if session.isOut { return "Sitting out" }
        if table.isMuted { return "You’re muted" }
        return speaker.map { $0 == "You" ? "You’re speaking" : "\($0) is speaking" } ?? "Listening"
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // The whole page while it is quiet, and less of it once there is something to read.
                if lines.isEmpty { Spacer(minLength: 0) }
                YapTableTop(people: people) { AnyView(middle) }
                    .frame(height: lines.isEmpty ? min(geometry.size.height * 0.78, geometry.size.width + 16) : min(geometry.size.height * 0.42, 270))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                notices
                if lines.isEmpty { Spacer(minLength: 0) } else { transcript }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.86), value: lines.isEmpty)
        }
        .yapEditorialCanvas()
        .safeAreaInset(edge: .bottom) { controls }
        .sheet(isPresented: $showsChoices) { YapTableChoicesView(table: table, session: session) }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task { if let data = try? await item.loadTransferable(type: Data.self) { table.add(photo: data) } }
        }
    }

    private var middle: some View {
        VStack(spacing: 6) {
            TimelineView(.periodic(from: session.startedAt, by: 1)) { context in
                Text(Self.clock(context.date.timeIntervalSince(session.startedAt)))
                    .font(.yap(lines.isEmpty ? 40 : 26, .semibold, relativeTo: .title1, limit: 1.2)).monospacedDigit().contentTransition(.numericText())
            }
            HStack(spacing: 6) {
                Circle().fill(session.isOut || table.isMuted ? YapEditorialPalette.ink2 : YapEditorialPalette.accent).frame(width: 7, height: 7)
                Text(status).font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.3)).lineLimit(1).minimumScaleFactor(0.8)
            }
            if lines.isEmpty, !session.isOut {
                Text("Just talk. What each of you says is written down here.").font(.yap(14, relativeTo: .subheadline, limit: 1.3))
                    .foregroundStyle(YapEditorialPalette.ink2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
        }
        .foregroundStyle(YapEditorialPalette.ink)
        .accessibilityElement(children: .combine)
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total < 3_600 ? String(format: "%d:%02d", total / 60, total % 60) : String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }

    @ViewBuilder private var notices: some View {
        VStack(spacing: 8) {
            if let problem = table.problem { YapPeopleProblem(text: problem) }
            ForEach(session.guests) { door($0) }
            if session.isOut {
                Text("Ghost Mode is on. What you said here is taken back, and the others go on.").font(.yap(14, relativeTo: .subheadline, limit: 1.8))
                    .foregroundStyle(YapEditorialPalette.ink2).multilineTextAlignment(.center).accessibilityIdentifier("table_out")
            }
        }
        .padding(.horizontal, YapEditorialPalette.margin)
    }

    private func door(_ guest: YapTableSession.Guest) -> some View {
        HStack {
            YapChatAvatar(card: guest.card, size: 32)
            Text(guest.isUnheard ? "\(guest.card.name)’s device didn’t hear the chime" : "\(guest.card.name) is sitting down…")
                .font(.yap(14, relativeTo: .subheadline, limit: 1.8))
            Spacer()
            if guest.isUnheard { Button("Let In") { session.letIn(guest) }.buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize() }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .yapEditorialCard()
    }

    // MARK: What was said

    private struct Line: Identifiable {
        enum Kind { case turn(YapTableTurn), photo(YapTablePhoto) }
        let id: UUID
        let at: Date
        let author: String
        let kind: Kind
    }

    /// What one person said or showed until somebody else did.
    private struct Passage: Identifiable {
        let author: String
        var lines: [Line]
        var id: UUID { lines[0].id }
    }

    private var lines: [Line] {
        (session.turns.map { Line(id: $0.id, at: $0.start, author: $0.author, kind: .turn($0)) }
            + session.photos.map { Line(id: $0.id, at: $0.takenAt, author: $0.author, kind: .photo($0)) }).sorted { $0.at < $1.at }
    }

    private var passages: [Passage] {
        lines.reduce(into: []) { all, line in
            if all.last?.author == line.author { all[all.count - 1].lines.append(line) } else { all.append(Passage(author: line.author, lines: [line])) }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(passages) { passage($0) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, YapEditorialPalette.margin).padding(.top, 26).padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            // Gone before it reaches the name under the nearest chair.
            .mask { VStack(spacing: 0) { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 28); Color.black } }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: lines.count) { _, _ in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { proxy.scrollTo("end", anchor: .bottom) } }
        }
        .accessibilityIdentifier("table_transcript")
    }

    private func passage(_ passage: Passage) -> some View {
        let seat = session.seats.first { $0.id == passage.author }
        return HStack(alignment: .top, spacing: 12) {
            if let seat { YapChatAvatar(card: seat.card, size: 34).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(passage.author == session.myID ? "You" : seat?.name ?? "").font(.yap(14, .semibold, relativeTo: .subheadline, limit: 2))
                    Text(passage.lines[0].at.formatted(date: .omitted, time: .shortened)).font(.yap(12, relativeTo: .caption1, limit: 2))
                        .foregroundStyle(YapEditorialPalette.ink2)
                }
                ForEach(passage.lines) { line in
                    switch line.kind {
                    case .turn(let turn):
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(turn.text).font(.yap(18, relativeTo: .body, limit: 3)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                            if session.sound(of: turn.id) != nil { YapTablePlayButton(turn: turn.id, player: model.chats.player) { session.sound(of: turn.id) } }
                        }
                    case .photo(let photo):
                        if let image = YapSpacePicture.decode(photo.jpeg, side: 900) {
                            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .frame(maxWidth: 260, maxHeight: 200, alignment: .leading)
                                .accessibilityElement().accessibilityLabel("Photo")
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(YapEditorialPalette.ink)
    }

    // MARK: The keys

    private var controls: some View {
        HStack(alignment: .top, spacing: 0) {
            Button { table.setMuted(!table.isMuted) } label: { key(table.isMuted ? "Unmute" : "Mute", table.isMuted ? "mic.slash.fill" : "mic.fill", isOn: table.isMuted) }
                .disabled(session.isOut).accessibilityIdentifier("table_mute")
            PhotosPicker(selection: $photo, matching: .images) { key("Photo", "photo") }
                .disabled(session.isOut).accessibilityHint("The others get a small copy. Yours stays with you.")
            Button { showsChoices = true } label: { key("My Voice", "slider.horizontal.3") }.accessibilityIdentifier("table_choices")
            Button { table.askToEnd() } label: { key("End", "stop.fill", isStop: true) }.accessibilityIdentifier("table_end")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
        .background(YapEditorialPalette.canvas)
        // What was said goes out under the keys, rather than being cut off at a line.
        .overlay(alignment: .top) {
            LinearGradient(colors: [YapEditorialPalette.canvas.opacity(0), YapEditorialPalette.canvas], startPoint: .top, endPoint: .bottom)
                .frame(height: 22).offset(y: -22).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func key(_ title: String, _ symbol: String, isOn: Bool = false, isStop: Bool = false) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 20, weight: .medium))
                .foregroundStyle(isStop ? Color.white : isOn ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                .frame(width: 58, height: 58)
                // A key that lies on the page, like the table does: no grey disc.
                .background {
                    if isStop || isOn {
                        Circle().fill(isStop ? YapEditorialPalette.stop : YapEditorialPalette.ink)
                    } else {
                        Circle().fill(YapEditorialPalette.card).shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.07), radius: 8, y: 3)
                        Circle().strokeBorder(YapEditorialPalette.hairline, lineWidth: 1)
                    }
                }
            Text(title).font(.yap(12, .medium, relativeTo: .caption1, limit: 1.3)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct YapTablePlayButton: View {
    let turn: UUID
    @ObservedObject var player: YapChatPlayer
    let sound: () -> Data?

    private var id: Data { withUnsafeBytes(of: turn.uuid) { Data($0) } }

    var body: some View {
        Button {
            player.toggle(id, duration: 0, file: {
                guard let sound = sound() else { throw YapMesh.Failure.notHere }
                return sound
            }, failed: { _ in })
        } label: {
            Image(systemName: player.current == id && player.isPlaying ? "stop.fill" : "play.fill").font(.system(size: 11, weight: .bold))
                .frame(width: 44, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play")
    }
}

/// For this table, and forgotten with it.
private struct YapTableChoicesView: View {
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @Environment(\.dismiss) private var dismiss

    private var macs: [YapTableSeat] { session.seats.dropFirst().filter { $0.offersMac && $0.state == .here } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("My Voice", selection: Binding(get: { session.audio }, set: { session.setAudio($0) })) {
                        ForEach(YapTableAudio.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden().accessibilityIdentifier("table_audio")
                } header: { Text("My Voice") } footer: {
                    Text(session.audio == .wholeTable && session.mayRecordWholeTable ? "Everybody agreed. The table is being recorded." : session.audio.explanation)
                }
                Section {
                    Picker("Who Reads It", selection: Binding(get: { session.reader }, set: { session.setReader($0) })) {
                        Text("My Own Mac or iPhone").tag(String?.none)
                        ForEach(macs) { Text("\($0.name)’s Mac").tag(String?.some($0.id)) }
                    }
                    .pickerStyle(.inline).labelsHidden().accessibilityIdentifier("table_reader")
                } header: { Text("Who Turns My Voice into Words") } footer: {
                    Text(macs.isEmpty
                        ? "Your own Mac when it’s nearby, and this iPhone otherwise. If somebody here offers theirs, you can choose it for this table."
                        : "Somebody else’s Mac hears what you say, and keeps none of it. Only for this table.")
                }
            }
            .navigationTitle("My Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: session.isSeated) { _, isSeated in if !isSeated { dismiss() } }
    }
}

// MARK: - The end

private struct YapTableEndView: View {
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession

    private var names: [String] {
        let authors = Set(session.turns.map(\.author) + session.photos.map(\.author))
        return session.seats.filter { authors.contains($0.id) }.map { $0.id == session.myID ? "You" : $0.name }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(session.title).font(.yap(22, .bold, relativeTo: .title2, limit: 2))
                        Text("\(Self.minutes(Date().timeIntervalSince(session.startedAt))) · \(session.turns.count == 1 ? "1 line" : "\(session.turns.count) lines")\(session.photos.isEmpty ? "" : " · \(session.photos.count == 1 ? "1 photo" : "\(session.photos.count) photos")")")
                            .font(.yap(14, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                        if !names.isEmpty { Text(YapSpaceWords.names(names)).font(.yap(15, relativeTo: .subheadline, limit: 2)) }
                        if let last = session.turns.last {
                            YapHairline(faint: true)
                            Text("“\(last.text)”").font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .yapEditorialCard()
                    if table.ending?.canShare == true, !session.turns.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("Share to \(session.group)", isOn: Binding(get: { table.ending?.isShared ?? false }, set: { table.setShared($0) }))
                                .font(.yap(16, .medium, relativeTo: .body, limit: 2)).frame(minHeight: 44)
                                .accessibilityIdentifier("table_share")
                            Text("As a card in the chat, with what everybody said. No sound.").font(.yap(13, relativeTo: .footnote, limit: 2))
                                .foregroundStyle(YapEditorialPalette.ink2)
                        }
                        .padding(16)
                        .yapEditorialCard()
                    }
                    if session.absent > 0 {
                        Text("Nothing of whoever is sitting out is in here.").font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                    }
                    Button(session.wasEnded ? "Keep" : "End for Everybody") { table.finish() }.buttonStyle(YapPrimaryButtonStyle())
                        .accessibilityIdentifier("table_finish")
                    Button(session.wasEnded ? "Don’t Keep It" : "Just Leave") { if session.wasEnded { table.discard() } else { table.leave() } }
                        .buttonStyle(YapSecondaryButtonStyle())
                        .accessibilityIdentifier("table_leave")
                }
                .padding(YapEditorialPalette.margin)
            }
            .toggleStyle(YapSwitchStyle())
            .yapEditorialCanvas()
            .navigationTitle(session.wasEnded ? "The Table Is Over" : "End the Table?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if !session.wasEnded { ToolbarItem(placement: .cancellationAction) { Button("Go On") { table.carryOn() } } } }
        }
        .interactiveDismissDisabled(session.wasEnded)
        .accessibilityIdentifier("table_end_sheet")
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) hr \(minutes % 60) min"
    }
}

/// A table that is over, as it was kept.
struct YapTableRecordView: View {
    let table: YapTableRecord
    @ObservedObject var spaces: YapSpacesModel
    let player: YapChatPlayer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text("\(table.startedAt.formatted(date: .long, time: .shortened)) · \(YapTableEndView.minutes(table.duration))")
                        .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                    ForEach(table.photos, id: \.id) { photo in
                        if let image = spaces.data(of: photo.asset).flatMap({ YapSpacePicture.decode($0, side: 900) }) {
                            Image(decorative: image, scale: 1).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .accessibilityElement().accessibilityLabel("Photo by \(table.names[photo.author] ?? "somebody")")
                        }
                    }
                    ForEach(table.turns) { turn in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(table.name(of: turn)).font(.yap(13, .semibold, relativeTo: .footnote, limit: 2))
                                if let sound = table.sound(of: turn.id) { YapTablePlayButton(turn: turn.id, player: player) { spaces.data(of: sound) } }
                            }
                            Text(turn.text).font(.yap(16, relativeTo: .body, limit: 3)).textSelection(.enabled)
                        }
                    }
                    if table.hasGaps {
                        Text("Some of it was taken back, or is of somebody who sat out.").font(.yap(13, relativeTo: .footnote, limit: 2))
                            .foregroundStyle(YapEditorialPalette.ink2)
                    }
                }
                .padding(YapEditorialPalette.margin)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .yapEditorialCanvas()
            .navigationTitle(table.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }
}
