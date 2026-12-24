import SwiftUI
import YapCore
import YapMesh
import YapSpaces

/// Above the chats: the rooms one is in, and the table one sits at.
struct YapTogetherRow: View {
    static let height: CGFloat = 76
    @ObservedObject var spaces: YapSpacesModel
    @ObservedObject var session: YapTableSession
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        HStack(spacing: 10) {
            tile("Spaces", spaces.isHosting ? "Shared nearby" : "Pins in a room", "cube.transparent", "chats_spaces", isLive: spaces.isHosting) {
                model.chatsNavigation.path.append(.spaces)
            }
            tile(
                session.isSeated ? session.title : "Table", session.isSeated ? "\(session.present.count) here" : "Who said what",
                "person.3", "chats_table", isLive: session.isSeated) { model.chatsNavigation.path.append(.table) }
        }
        .padding(.vertical, 4)
    }

    private func tile(_ title: String, _ detail: String, _ symbol: String, _ id: String, isLive: Bool, _ open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.yap(15, .semibold, relativeTo: .subheadline, limit: 1.5)).lineLimit(1)
                    Text(detail).font(.yap(12, relativeTo: .caption1, limit: 1.4)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
                if isLive { Circle().fill(YapEditorialPalette.accent).frame(width: 7, height: 7).accessibilityHidden(true) }
            }
            .foregroundStyle(YapEditorialPalette.ink)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 60)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }
}

/// The Spaces that are kept here, and those that somebody nearby shows.
struct YapSpacesView: View {
    @ObservedObject var spaces: YapSpacesModel
    @EnvironmentObject private var model: YapAppModel
    @State private var isNaming = false
    @State private var name = ""
    @State private var removing: YapSpaceRoom?
    @State private var reading: YapTableRecord?

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group { if isLocked { YapSpacesLockedView() } else { list } }
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .onAppear { spaces.setShown(true) }
            .onDisappear { if !model.chatsNavigation.path.contains(where: \.isSpace) { spaces.setShown(false) } }
            .onChange(of: isLocked) { _, isLocked in if isLocked { (isNaming, name, removing, reading) = (false, "", nil, nil) } }
    }

    private var list: some View {
        List {
            if let problem = spaces.problem { YapPeopleProblem(text: problem).listRowBackground(Color.clear) }
            Section {
                ForEach(spaces.contents.rooms) { room in
                    Button { model.chatsNavigation.path.append(.space(room.id)) } label: { YapSpaceRow(room: room) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("space_row")
                        .swipeActions { Button("Remove", systemImage: "trash", role: .destructive) { removing = room } }
                }
                Button("New Space…", systemImage: "plus") { isNaming = true }.frame(minHeight: 44).accessibilityIdentifier("space_new")
            } footer: {
                Text("A Space is a room. Anybody nearby can use it. What’s in it is in its Dimensions, and only they decide who sees what.")
            }
            .listRowBackground(YapEditorialPalette.card)
            if !spaces.contents.nearby.isEmpty {
                Section("Nearby") {
                    ForEach(spaces.contents.nearby) { offer in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(offer.space.name).font(.yap(16, .medium, relativeTo: .body, limit: 2))
                                Text(offer.dimensions == 0 ? "Open to anybody" : "\(YapSpaceWords.dimensions(offer.dimensions)) for you")
                                    .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                            }
                            Spacer()
                            Button("Keep") { spaces.attempt { try $0.keepOffer(offer.id) } }.buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize()
                                .accessibilityIdentifier("space_keep")
                        }
                        .frame(minHeight: 52)
                    }
                }
                .listRowBackground(YapEditorialPalette.card)
            }
            Section {
                Toggle("Share While I’m Here", isOn: Binding(get: { spaces.contents.isHostOn }, set: { spaces.setHost($0) }))
                    .accessibilityIdentifier("space_host")
            } footer: {
                Text(spaces.contents.isHostOn && !spaces.isHosting
                    ? "On, and nobody is shown anything while you’re in Ghost Mode."
                    : "People nearby get your Spaces from this iPhone while Yap is open. A Mac with Host on does it all the time.")
            }
            .listRowBackground(YapEditorialPalette.card)
            if !spaces.contents.tables.isEmpty {
                Section("Tables") {
                    ForEach(spaces.contents.tables) { table in
                        Button { reading = table } label: { YapTableRow(table: table) }.buttonStyle(.plain).accessibilityIdentifier("table_row")
                            .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { spaces.attempt { try $0.removeTable(table.id) } } }
                    }
                }
                .listRowBackground(YapEditorialPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .toggleStyle(YapSwitchStyle())
        .accessibilityIdentifier("spaces_list")
        .alert("New Space", isPresented: $isNaming) {
            TextField("Living Room", text: $name)
            Button("Cancel", role: .cancel) { name = "" }
            Button("Make") {
                if let made = spaces.attempt({ try $0.addSpace(name: name) }) { model.chatsNavigation.path.append(.space(made.id)) }
                name = ""
            }
        } message: { Text("People nearby see this name.") }
        .confirmationDialog(
            "Remove “\(removing?.space.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { room in
            Button("Remove from This iPhone", role: .destructive) { spaces.attempt { try $0.removeSpace(room.id) } }
        } message: { _ in Text("With everything you put into it. Others keep what they have.") }
        .sheet(item: $reading) { YapTableRecordView(table: $0, spaces: spaces, player: model.chats.player) }
    }
}

extension YapChatsRoute {
    var isSpace: Bool {
        switch self {
        case .spaces, .space: return true
        default: return false
        }
    }
}

private struct YapSpaceRow: View {
    let room: YapSpaceRoom

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "cube.transparent").font(.system(size: 18, weight: .medium)).frame(width: 40, height: 40)
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(room.space.name).font(.yap(16, .semibold, relativeTo: .body, limit: 2))
                if room.dimensions.isEmpty {
                    Text("Empty").font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                } else {
                    // By their looks: how many there are of each.
                    HStack(spacing: 10) {
                        ForEach(YapDimensionAccess.allCases, id: \.self) { access in
                            let count = room.dimensions.filter { $0.access == access }.count
                            if count > 0 { Label("\(count) \(access.label)", systemImage: access.symbol) }
                        }
                    }
                    .labelStyle(YapSpaceTightLabel())
                    .font(.yap(12, relativeTo: .caption1, limit: 1.6)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct YapSpaceTightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

struct YapTableRow: View {
    let table: YapTableRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(table.title).font(.yap(16, .medium, relativeTo: .body, limit: 2))
            Text("\(table.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(YapSpaceWords.names(table.names.values.sorted()))")
                .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Privacy Lock is on: no name of a room, and not how many there are.
struct YapSpacesLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Privacy Lock Is On", systemImage: "lock.fill",
            description: Text("Spaces and tables are hidden, and nobody nearby gets anything from this iPhone. Turn Privacy Lock off to see them."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .accessibilityIdentifier("spaces_locked")
    }
}
