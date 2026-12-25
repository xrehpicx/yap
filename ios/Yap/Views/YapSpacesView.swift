import SwiftUI
import YapCore
import YapMesh
import YapSpaces

/// Above the chats: the rooms with something pinned in them.
struct YapSpacesCard: View {
    @ObservedObject var spaces: YapSpacesModel
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Button {
            if let room = spaces.preferredRoom() {
                model.chatsNavigation.path.append(.space(room.id))
            } else {
                model.chatsNavigation.path.append(.spaces)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cube.transparent").font(.system(size: 17, weight: .medium)).frame(width: 40, height: 40)
                    .background(YapEditorialPalette.control, in: Circle()).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Spaces").font(.yap(16, .semibold, relativeTo: .body, limit: 1.8))
                    Text(line).font(.yap(13, relativeTo: .footnote, limit: 1.8)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1)
                }
                Spacer(minLength: 0)
                if spaces.isHosting { Circle().fill(YapEditorialPalette.accent).frame(width: 8, height: 8).accessibilityHidden(true) }
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .foregroundStyle(YapEditorialPalette.ink)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 60)
            .yapEditorialCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chats_spaces")
        .onAppear {
            if spaces.isLocked, !model.settings.privacyLockEnabled { model.setYapperLocked(false) }
        }
    }

    private var line: String {
        if spaces.isHosting { return "Shared nearby" }
        if let room = spaces.preferredRoom() {
            if let dim = spaces.preferredDimension(in: room) {
                return "\(room.space.name) · \(dim.name)"
            }
            return room.space.name
        }
        return "Pin things in a room you scan"
    }
}

/// The Spaces that are kept here, and those that somebody nearby shows.
struct YapSpacesView: View {
    @ObservedObject var spaces: YapSpacesModel
    @EnvironmentObject private var model: YapAppModel
    @State private var isScanning = false
    @State private var removing: YapSpaceRoom?

    /// Asked of both: whichever hears of the lock first hides the page.
    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group { if isLocked { YapSpacesLockedView() } else { list } }
            .navigationTitle("Spaces")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .onAppear {
                if spaces.isLocked, !model.settings.privacyLockEnabled { model.setYapperLocked(false) }
                spaces.setShown(true)
            }
            .onDisappear { if !model.chatsNavigation.path.contains(where: \.isSpace) { spaces.setShown(false) } }
            .onChange(of: isLocked) { _, isLocked in if isLocked { (isScanning, removing) = (false, nil) } }
    }

    private var list: some View {
        List {
            if let problem = spaces.problem { YapPeopleProblem(text: problem).listRowBackground(Color.clear) }
            Section {
                ForEach(spaces.contents.rooms) { room in
                    Button { model.chatsNavigation.path.append(.space(room.id)) } label: { YapSpaceRow(room: room) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("space_row")
                        .swipeActions {
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = room }
                                .tint(.red)
                        }
                }
                Button("New Space…", systemImage: "plus") { isScanning = true }.frame(minHeight: 44).accessibilityIdentifier("space_new")
            } footer: {
                Text("A Space is a room you scan with the camera, with its walls and furniture. What you put into it is in its Dimensions, and only they decide who sees what.")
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
        }
        .scrollContentBackground(.hidden)
        .yapEditorialCanvas()
        .toggleStyle(YapSwitchStyle())
        .accessibilityIdentifier("spaces_list")
        // There is no Space without a scan.
        .fullScreenCover(isPresented: $isScanning) {
            YapSpaceRoomScannerView(spaces: spaces) { model.chatsNavigation.path.append(.space($0)) }
        }
        .alert(
            "Remove “\(removing?.space.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { room in
            Button("Remove from This iPhone", role: .destructive) { spaces.attempt { try $0.removeSpace(room.id) } }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: { _ in Text("With everything you put into it. Others keep what they have.") }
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

/// Privacy Lock is on: no name of a room, and not how many there are.
struct YapSpacesLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Privacy Lock Is On", systemImage: "lock.fill",
            description: Text("Spaces are hidden, and nobody nearby gets anything from this iPhone. Turn Privacy Lock off to see them."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .yapEditorialCanvas()
            .accessibilityIdentifier("spaces_locked")
    }
}
