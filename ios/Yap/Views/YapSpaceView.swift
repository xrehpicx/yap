import RealityKit
import SwiftUI
import YapCore
import YapMesh
import YapSpaces

/// One Space: a Dimension of it at a time, in three dimensions above and as a list below.
struct YapSpaceView: View {
    @ObservedObject var spaces: YapSpacesModel
    let id: String
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var scheme
    @StateObject private var stage = YapSpaceStage()

    private enum Sheet: Identifiable, Equatable {
        case dimension, add, pin(UUID)
        var id: String {
            switch self {
            case .dimension: return "dimension"
            case .add: return "add"
            case .pin(let id): return id.uuidString
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var isInCamera = false
    @State private var isAskingToRemove = false
    /// Whether the room is shown as it was scanned.
    @State private var showsScan = false

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }
    private var room: YapSpaceRoom? { spaces.room(id) }
    private var dimension: YapDimension? { spaces.dimension(spaces.opened) }
    private var walk: YapSpaceWalk { .choose(dimension?.look, supportsSplats: YapSpaceScene.supportsSplats) }

    var body: some View {
        Group {
            if isLocked { YapSpacesLockedView() } else if let room { page(room) } else {
                ContentUnavailableView("Not on This iPhone Any More", systemImage: "cube.transparent").yapEditorialCanvas()
            }
        }
        .navigationTitle(isLocked ? "" : room?.space.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar { if !isLocked, let room { bar(room) } }
        .onAppear(perform: enter)
        .onDisappear(perform: leave)
        .onChange(of: spaces.pins) { _, pins in stage.scene.show(pins) }
        .onChange(of: spaces.opened) { _, _ in drawRoom() }
        .onChange(of: showsScan) { _, _ in drawRoom() }
        .onChange(of: scheme) { _, _ in drawRoom() }
        .onChange(of: isLocked) { _, isLocked in
            guard isLocked else { return }
            (sheet, isInCamera, isAskingToRemove, showsScan) = (nil, false, false, false)
            stage.scene.stop()
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .dimension: YapDimensionSheet(spaces: spaces, space: id, book: model.yapper.snapshot.book)
            case .add: YapSpaceAddPinSheet(spaces: spaces, planes: room?.space.planes ?? [])
            case .pin(let pin): YapSpacePinSheet(spaces: spaces, pin: pin) { stage.scene.toggleVideo(pin) }
            }
        }
        .fullScreenCover(isPresented: $isInCamera) {
            if let room, let opened = spaces.opened { YapSpaceCameraView(spaces: spaces, room: room, dimension: opened) }
        }
    }

    private func enter() {
        spaces.setShown(true)
        guard !isLocked, let room else { return }
        stage.scene.data = { [weak spaces] in spaces?.data(of: $0) }
        stage.scene.makePlayer = { [weak spaces] in spaces?.players.make($0, loops: $1) }
        stage.scene.willPlay = { [weak spaces] in spaces?.players.willPlay($0) == true }
        stage.onTap = { pin in
            stage.scene.select(pin)
            if let pin { sheet = .pin(pin) }
        }
        spaces.setHere(id, true)
        if spaces.dimension(spaces.opened)?.space != id { spaces.open(room.dimensions.first { $0.access == .group }?.id ?? room.dimensions.first?.id) }
        drawRoom()
        stage.scene.show(spaces.pins)
    }

    private func leave() {
        // Under a sheet or the camera the page is still this one.
        guard !model.chatsNavigation.path.contains(.space(id)) else { return }
        spaces.setHere(id, false)
        spaces.close()
        spaces.players.stop()
        stage.scene.stop()
        if !model.chatsNavigation.path.contains(where: \.isSpace) { spaces.setShown(false) }
    }

    private func drawRoom() {
        guard !isLocked, let room else { return }
        stage.setDark(scheme == .dark)
        if showsScan, case .splat(let asset) = walk, let data = spaces.data(of: asset), let cloud = try? YapSplatCloud(ply: data),
           stage.scene.show(splat: cloud) { return }
        stage.scene.show(planes: room.space.planes, isDark: scheme == .dark)
    }

    // MARK: The page

    private func page(_ room: YapSpaceRoom) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                if let problem = spaces.problem { YapPeopleProblem(text: problem).frame(maxWidth: .infinity, alignment: .leading) }
                chooser(room)
                if let dimension {
                    view(dimension)
                    pins(dimension)
                } else { empty }
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.vertical, 12)
        }
        .yapEditorialCanvas()
        .accessibilityIdentifier("space_page")
    }

    private func chooser(_ room: YapSpaceRoom) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(room.dimensions) { one in
                    let isOpen = one.id == spaces.opened
                    Button { spaces.open(one.id) } label: {
                        Label(one.name, systemImage: one.access.symbol).labelStyle(YapSpaceTightLabel())
                            .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6)).lineLimit(1)
                            .foregroundStyle(isOpen ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                            .padding(.horizontal, 14).frame(minHeight: 36)
                            .background(isOpen ? YapEditorialPalette.ink : YapEditorialPalette.control, in: Capsule())
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(one.name), \(one.access.label)")
                    .accessibilityAddTraits(isOpen ? .isSelected : [])
                    .accessibilityIdentifier("dimension_chip")
                }
                Button { sheet = .dimension } label: {
                    Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).foregroundStyle(YapEditorialPalette.ink)
                        .frame(width: 36, height: 36).background(YapEditorialPalette.control, in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Dimension")
                .accessibilityIdentifier("dimension_new")
            }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }

    private func view(_ dimension: YapDimension) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if showsScan, case .photos(let photos) = walk { YapSpacePhotoWalk(photos: photos, spaces: spaces) } else { YapSpaceStageView(stage: stage) }
            }
            .frame(height: 340)
            .clipShape(RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous).strokeBorder(YapEditorialPalette.hairline) }
            .overlay(alignment: .topTrailing) { if walk != .plain { scanSwitch } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("The room in 3D. The pins are listed below.")
            HStack(spacing: 10) {
                Button { isInCamera = true } label: { Label("Open in Camera", systemImage: "arkit") }
                    .accessibilityIdentifier("space_camera")
                Button(action: snapshot) { Label("Snapshot", systemImage: "camera.viewfinder") }
                    .accessibilityIdentifier("space_snapshot")
                    .accessibilityHint("Keeps a picture in your Timeline. View-only pins are outlines in it.")
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            Label(summary(dimension), systemImage: dimension.access.symbol).labelStyle(YapSpaceTightLabel())
                .font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scanSwitch: some View {
        Button(showsScan ? "Plan" : "Walk Through") { showsScan.toggle() }
            .buttonStyle(YapMatteButtonStyle(height: 36)).fixedSize()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .frame(minHeight: 44).padding(6)
            .accessibilityIdentifier("space_walk")
    }

    private func summary(_ dimension: YapDimension) -> String {
        switch dimension.access {
        case .personal, .public: return dimension.access.explanation
        case .group:
            let me = spaces.engine.me
            let names = dimension.members.filter { $0 != me }.compactMap { model.yapper.snapshot.book.contact($0)?.name }
            return "\(names.isEmpty ? "A group" : "You, \(YapSpaceWords.names(names))"). Encrypted for you and nobody else. Pins leave with whoever put them up."
        }
    }

    private func snapshot() {
        // A look at the photos is not a look at the pins.
        guard !isLocked else { return }
        stage.view.yapSnapshot(of: stage.scene) { [weak spaces] image in
            guard let image else { return }
            spaces?.keepSnapshot(image)
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            YapEditorialCoverSleeve(seed: id, style: .heroMedium, glyph: "square.3.layers.3d")
            Text("No Dimensions Yet").font(.yap(20, .bold, relativeTo: .title3, limit: 2))
            Text("Make one for yourself, for a group of contacts, or for anybody who comes by.")
                .font(.yap(15, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).multilineTextAlignment(.center)
            Button("New Dimension…") { sheet = .dimension }.buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize()
        }
        .padding(.vertical, 40)
    }

    private func pins(_ dimension: YapDimension) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(YapSpaceWords.pins(spaces.pins.count)).font(.yap(15, .semibold, relativeTo: .subheadline, limit: 2))
                Spacer()
                if dimension.access != .public || dimension.owner == spaces.engine.me {
                    Button { sheet = .add } label: { Label("Add Pin", systemImage: "plus") }.buttonStyle(YapQuietActionStyle(emphasized: true))
                        .frame(minHeight: 44).accessibilityIdentifier("pin_add")
                }
            }
            ForEach(spaces.pins) { pin in
                Button { sheet = .pin(pin.id) } label: { YapSpacePinRow(pin: pin, author: spaces.authorName(of: pin), access: dimension.access) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pin_row")
                if pin.id != spaces.pins.last?.id { YapHairline(faint: true).padding(.leading, 52) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .yapEditorialCard()
    }

    @ToolbarContentBuilder private func bar(_ room: YapSpaceRoom) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Toggle("Pass On to People Nearby", isOn: Binding(
                    get: { room.isShared }, set: { isShared in spaces.attempt { try $0.setShared(id, isShared) } }))
                if let dimension {
                    Button("Remove “\(dimension.name)”…", systemImage: "trash", role: .destructive) { isAskingToRemove = true }
                }
            } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("space_more")
                .confirmationDialog("Remove This Dimension?", isPresented: $isAskingToRemove, titleVisibility: .visible) {
                    Button("Remove from This iPhone", role: .destructive) {
                        guard let opened = spaces.opened else { return }
                        spaces.attempt { try $0.removeDimension(opened) }
                        spaces.open(self.room?.dimensions.first?.id)
                    }
                } message: { Text("With everything in it. Others keep what they have.") }
        }
    }
}

struct YapSpacePinRow: View {
    let pin: YapSpacePin
    let author: String
    let access: YapDimensionAccess

    private var detail: String {
        var parts = [author, pin.surface.label.lowercased()]
        if access == .group { parts.append(pin.keepsInGroup ? "stays" : "leaves with \(author == "You" ? "you" : author)") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: pin.content.symbol).font(.system(size: 16, weight: .medium)).frame(width: 40, height: 40)
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(pin.name).font(.yap(16, .medium, relativeTo: .body, limit: 2)).lineLimit(2)
                Text(detail).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(2)
            }
            Spacer(minLength: 0)
            if pin.hidesFromSnapshots { Image(systemName: "camera.badge.ellipsis").foregroundStyle(.tertiary).accessibilityLabel("Hidden from snapshots") }
        }
        .frame(minHeight: 60)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// From one photo of the room to the next, where there is no splat or no way to draw one.
struct YapSpacePhotoWalk: View {
    let photos: [YapSpaceAsset]
    @ObservedObject var spaces: YapSpacesModel

    var body: some View {
        TabView {
            ForEach(Array(photos.enumerated()), id: \.element) { index, asset in
                Group {
                    if let image = spaces.data(of: asset).flatMap({ YapSpacePicture.decode($0, side: 1_600) }) {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else { ProgressView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .accessibilityElement()
                .accessibilityLabel("Photo \(index + 1) of \(photos.count) of this room")
            }
        }
        .tabViewStyle(.page)
        .background(YapEditorialPalette.stage)
        .accessibilityIdentifier("space_photo_walk")
    }
}
