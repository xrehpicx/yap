import RealityKit
import SwiftUI
import UniformTypeIdentifiers
import YapCore
import YapMesh
import YapSpaces

/// One Space: its room in three dimensions from edge to edge, with a Dimension of it at a time over it. The room is
/// there whether anything was put into it or not.
struct YapSpaceView: View {
    @ObservedObject var spaces: YapSpacesModel
    let id: String
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var scheme
    @StateObject private var stage = YapSpaceStage()

    private enum Sheet: Identifiable, Equatable {
        case dimension, add(YapSpaceSpot?), pin(UUID), exportSplat(URL)
        var id: String {
            switch self {
            case .dimension: return "dimension"
            case .add: return "add"
            case .pin(let id): return id.uuidString
            case .exportSplat(let url): return "export-\(url.lastPathComponent)"
            }
        }
    }

    /// What has the whole screen, and the camera. The Dimension is in it, so there is never a page with nothing on it.
    private enum Cover: Identifiable, Equatable {
        case camera(UUID), scan, newScan
        var id: String {
            switch self {
            case .camera(let id): return id.uuidString
            case .scan: return "scan"
            case .newScan: return "newScan"
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var cover: Cover?
    @State private var isAskingToRemove = false
    @State private var isImportingSplat = false
    /// Whether the room is shown as its 3D splat scan instead of paper walls.
    @State private var showsScan = true
    /// On the screen, and not only somewhere in the pages of Chats.
    @State private var isShown = false
    /// Opens directly into live camera view once when entering a Space (unless already known to be away).
    @State private var didAutoOpenCamera = false
    /// Instant 0 ms place-token check detected the user is away from this Space; opens straight to 3D.
    @State private var isAwayFromSpace = false
    @State private var topHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0

    private var isLocked: Bool { spaces.isLocked || model.settings.privacyLockEnabled }
    private var room: YapSpaceRoom? { spaces.room(id) }
    private var dimension: YapDimension? { spaces.dimension(spaces.opened).flatMap { $0.space == id ? $0 : nil } }
    private var walk: YapSpaceWalk { .choose(dimension?.look, supportsSplats: YapSpaceScene.supportsSplats) }
    private var mayAdd: Bool { dimension.map { $0.access != .public || $0.owner == spaces.engine.me } ?? false }

    var body: some View {
        observedContent
            .fileImporter(
                isPresented: $isImportingSplat,
                allowedContentTypes: [UTType(filenameExtension: "ply") ?? .data],
                allowsMultipleSelection: false,
                onCompletion: handleSplatImport
            )
            .sheet(item: $sheet, content: sheetContent)
            .fullScreenCover(item: $cover) { coverContent($0) }
    }

    private var baseContent: some View {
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
    }

    private var observedContent: some View {
        baseContent
            .onChange(of: spaces.pins) { _, pins in if cover == nil { stage.scene.show(pins) } }
            .onChange(of: spaces.opened) { _, _ in handleWalkOrRoomChange() }
            .onChange(of: room?.space) { _, _ in drawRoom() }
            .onChange(of: dimension?.look) { _, _ in handleWalkOrRoomChange() }
            // The first one may come later than the room, and the open one may go.
            .onChange(of: room?.dimensions.map(\.id)) { _, _ in openFirst() }
            .onChange(of: showsScan) { _, _ in drawRoom() }
            .onChange(of: scheme) { _, _ in drawRoom() }
            .onChange(of: cover) { _, cover in handleCoverChange(cover) }
            .onChange(of: isLocked) { _, isLocked in handleLockChange(isLocked) }
    }

    private func handleWalkOrRoomChange() {
        if case .splat = walk { showsScan = true }
        drawRoom()
    }

    private func handleCoverChange(_ cover: Cover?) {
        // A camera needs what Metal holds for the room. It is not on the screen now, and comes back afterwards.
        if cover != nil {
            isAwayFromSpace = false
            stage.scene.stop()
            spaces.players.stop()
            stage.rest()
        } else if !isLocked {
            drawRoom()
            stage.scene.show(spaces.pins)
        }
    }

    private func handleLockChange(_ isLocked: Bool) {
        if isLocked {
            (sheet, cover, isAskingToRemove, isImportingSplat, showsScan) = (nil, nil, false, false, false)
            stage.scene.stop()
            stage.rest()
            YapSpaceFurniture.forget()
        } else if isShown {
            enter()
        }
    }

    private func handleSplatImport(_ result: Result<[URL], Error>) {
        guard !isLocked, case .success(let urls) = result, let url = urls.first, let opened = spaces.opened else { return }
        spaces.importSplat(url, to: opened) { ok in
            if ok { showsScan = true }
        }
    }

    private func exportAsset(_ asset: YapSpaceAsset, name: String) {
        guard !isLocked, !spaces.gate.isLocked,
              let data = spaces.data(of: asset),
              let url = try? YapSpaceTemporary.url(asset, data, named: name) else { return }
        sheet = .exportSplat(url)
    }

    @ViewBuilder
    private func sheetContent(_ sheet: Sheet) -> some View {
        switch sheet {
        case .dimension: YapDimensionSheet(spaces: spaces, space: id, book: model.yapper.snapshot.book)
        case .add(let spot): YapSpaceAddPinSheet(spaces: spaces, planes: room?.space.surfaces ?? [], objects: room?.space.objects ?? [], spot: spot)
        case .pin(let pin): YapSpacePinSheet(spaces: spaces, pin: pin) { stage.scene.toggleVideo(pin) }
        case .exportSplat(let url):
            YapActivitySheet(items: [url])
                .onDisappear { YapSpaceTemporary.empty() }
        }
    }

    @ViewBuilder
    private func coverContent(_ shown: Cover) -> some View {
        switch shown {
        case .newScan:
            YapSpaceRoomScannerView(spaces: spaces) { newID in
                if let idx = model.chatsNavigation.path.lastIndex(of: .space(id)) {
                    model.chatsNavigation.path[idx] = .space(newID)
                } else {
                    model.chatsNavigation.path.append(.space(newID))
                }
            }
        case .camera(let opened):
            if let room {
                YapSpaceCameraView(
                    spaces: spaces,
                    room: room,
                    dimension: opened,
                    onSwitchSpace: { targetID in
                        guard targetID != id else { return }
                        spaces.remember(space: targetID)
                        cover = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            if let idx = model.chatsNavigation.path.lastIndex(of: .space(id)) {
                                model.chatsNavigation.path[idx] = .space(targetID)
                            } else {
                                model.chatsNavigation.path.append(.space(targetID))
                            }
                        }
                    },
                    onShowAllSpaces: {
                        cover = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            if let idx = model.chatsNavigation.path.lastIndex(of: .space(id)) {
                                model.chatsNavigation.path[idx] = .spaces
                            } else {
                                model.chatsNavigation.path.append(.spaces)
                            }
                        }
                    },
                    onRescan: {
                        cover = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { cover = .scan }
                    },
                    onNewSpace: {
                        cover = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { cover = .newScan }
                    }
                )
                // One cover right after another keeps the state of the first, and with it the Dimension of another Space.
                .id(opened)
            } else {
                missingCover
            }
        case .scan:
            if let room {
                YapSpaceRoomScannerView(spaces: spaces, room: room)
            } else {
                missingCover
            }
        }
    }

    private var missingCover: some View {
        ContentUnavailableView {
            Label("Not on This iPhone Any More", systemImage: "cube.transparent")
        } actions: { Button("Close") { cover = nil }.buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize() }
            .yapEditorialCanvas()
    }

    private func enter() {
        isShown = true
        if spaces.isLocked, !model.settings.privacyLockEnabled { model.setYapperLocked(false) }
        spaces.setShown(true)
        guard !isLocked, room != nil else { return }
        stage.scene.data = { [weak spaces] in spaces?.data(of: $0) }
        stage.scene.makePlayer = { [weak spaces] in spaces?.players.make($0, loops: $1) }
        stage.scene.willPlay = { [weak spaces] in spaces?.players.willPlay($0) == true }
        stage.onTap = { pin in
            stage.scene.select(pin)
            if let pin { sheet = .pin(pin) }
        }
        stage.onSpot = { spot in
            stage.scene.select(nil)
            guard mayAdd else { return }
            YapHaptics.light()
            sheet = .add(spot)
        }
        spaces.setHere(id, true)
        spaces.remember(space: id)
        openFirst()
        // Opening a Space launches straight into the live camera unless instant place check shows we're away.
        if !didAutoOpenCamera, let opened = spaces.opened {
            didAutoOpenCamera = true
            if spaces.instantPresence(for: id) == .away {
                isAwayFromSpace = true
            } else {
                isAwayFromSpace = false
                cover = .camera(opened)
                return
            }
        }
        drawRoom()
        stage.scene.show(spaces.pins)
    }

    private func openFirst() {
        guard !isLocked, let room, dimension == nil else { return }
        spaces.openPreferredDimension(in: room)
    }

    private func leave() {
        isShown = false
        // Under a sheet or the camera the page is still this one.
        guard !model.chatsNavigation.path.contains(.space(id)) else { return }
        spaces.setHere(id, false)
        spaces.close()
        spaces.players.stop()
        stage.leave()
        if !model.chatsNavigation.path.contains(where: \.isSpace) { spaces.setShown(false) }
    }

    private func drawRoom() {
        guard !isLocked, cover == nil, let room else { return }
        stage.setDark(scheme == .dark)
        if showsScan, case .splat(let asset) = walk, let data = spaces.data(of: asset), let cloud = try? YapSplatCloud(ply: data),
           stage.show(splat: cloud) { return }
        stage.show(planes: room.space.planes, objects: room.space.objects, isDark: scheme == .dark)
    }

    private func clear() { stage.covered = (topHeight, panelHeight) }

    // MARK: The page

    private func page(_ room: YapSpaceRoom) -> some View {
        ZStack {
            YapEditorialPalette.canvas.ignoresSafeArea()
            GeometryReader { place in
                Group {
                    if cover != nil { Color.clear } else if showsScan, case .photos(let photos) = walk {
                        YapSpacePhotoWalk(photos: photos, spaces: spaces)
                    } else {
                        YapSpaceStageView(stage: stage)
                            .accessibilityElement()
                            .accessibilityLabel("The room in 3D. \(YapSpaceScan(planes: room.space.planes, objects: room.space.objects).summary). The pins are listed below.")
                            .accessibilityIdentifier("space_room")
                    }
                }
                .ignoresSafeArea()
                .onChange(of: place.safeAreaInsets, initial: true) { _, insets in
                    (topHeight, panelHeight) = (insets.top, insets.bottom)
                    clear()
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { if !room.dimensions.isEmpty { chooser(room) } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if isAwayFromSpace {
                    Label("Away from \(room.space.name) · Viewing 3D", systemImage: "location.slash")
                        .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.5))
                        .foregroundStyle(YapEditorialPalette.ink2)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(YapEditorialPalette.card.opacity(0.92), in: Capsule())
                        .overlay { Capsule().strokeBorder(YapEditorialPalette.hairline) }
                        .accessibilityIdentifier("space_away_badge")
                }
                if walk != .plain { scanSwitch }
                Group { if let dimension { panel(dimension, room) } else { empty(room) } }
                    .frame(maxWidth: 560)
                    .yapChatGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), isInteractive: false)
            }
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space_page")
    }

    /// Not there without a Dimension: a lone plus in a corner says nothing.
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
                            .background(isOpen ? YapEditorialPalette.ink : YapEditorialPalette.card, in: Capsule())
                            .overlay { if !isOpen { Capsule().strokeBorder(YapEditorialPalette.hairline) } }
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(one.name), \(one.access.label)")
                    .accessibilityAddTraits(isOpen ? .isSelected : [])
                    .accessibilityIdentifier("dimension_chip")
                }
                Button { sheet = .dimension } label: {
                    Label("Dimension", systemImage: "plus").labelStyle(YapSpaceTightLabel())
                        .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.6)).lineLimit(1)
                        .foregroundStyle(YapEditorialPalette.ink2)
                        .padding(.horizontal, 12).frame(minHeight: 36)
                        .overlay { Capsule().strokeBorder(YapEditorialPalette.ink2.opacity(0.5), style: .init(lineWidth: 1, dash: [4, 3])) }
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Dimension")
                .accessibilityIdentifier("dimension_new")
            }
            .padding(.horizontal, YapEditorialPalette.margin)
        }
        .scrollIndicators(.hidden)
        .modifier(YapSpaceNoEdge())
    }

    private func panel(_ dimension: YapDimension, _ room: YapSpaceRoom) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = spaces.problem { YapPeopleProblem(text: problem).padding(.horizontal, 16) }
            VStack(alignment: .leading, spacing: 2) {
                Text(spaces.pins.isEmpty ? "Tap a wall or a table to pin something" : YapSpaceWords.pins(spaces.pins.count))
                    .font(.yap(16, .semibold, relativeTo: .body, limit: 2))
                Text(summary(dimension)).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(2)
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
            if !spaces.pins.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(spaces.pins) { pin in
                            Button { sheet = .pin(pin.id) } label: { YapSpacePinCard(pin: pin, author: spaces.authorName(of: pin), access: dimension.access) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("pin_row")
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            }
            actions(room).padding(.horizontal, 12)
        }
        .padding(.top, 16).padding(.bottom, 12)
    }

    private func actions(_ room: YapSpaceRoom) -> some View {
        HStack(spacing: 8) {
            if mayAdd {
                Button { sheet = .add(nil) } label: { Label("Add Pin", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(YapSpaceMainStyle()).accessibilityIdentifier("pin_add")
            }
            Button { if let opened = spaces.opened { cover = .camera(opened) } } label: {
                Label("Camera", systemImage: "arkit").labelStyle(YapSpaceTightLabel()).frame(maxWidth: .infinity)
            }
            .buttonStyle(YapSpaceSideStyle()).accessibilityLabel("Open in Camera").accessibilityIdentifier("space_camera")
            if room.isMine {
                Button { cover = .scan } label: { Label("Re-scan", systemImage: "viewfinder").labelStyle(YapSpaceTightLabel()).frame(maxWidth: .infinity) }
                    .buttonStyle(YapSpaceSideStyle()).accessibilityLabel("Re-scan Room").accessibilityIdentifier("space_rescan")
            }
        }
    }

    private var scanSwitch: some View {
        Button(showsScan ? "Plan" : "3D Scan") { showsScan.toggle() }
            .buttonStyle(YapMatteButtonStyle(height: 44)).fixedSize()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityIdentifier("space_walk")
    }

    private func summary(_ dimension: YapDimension) -> String {
        switch dimension.access {
        case .personal, .public: return dimension.access.explanation
        case .group:
            let me = spaces.engine.me
            let names = dimension.members.filter { $0 != me }.compactMap { model.yapper.snapshot.book.contact($0)?.name }
            return "\(names.isEmpty ? "A group" : "You, \(YapSpaceWords.names(names))"). Encrypted for you and nobody else."
        }
    }

    private func snapshot() {
        // A look at the photos is not a look at the pins.
        guard !isLocked, cover == nil else { return }
        stage.snapshot { [weak spaces] image in
            guard let image else { return }
            spaces?.keepSnapshot(image)
        }
    }

    /// Nothing is in the room, and the room is there.
    private func empty(_ room: YapSpaceRoom) -> some View {
        let hasIdentity = spaces.contents.hasIdentity
        return VStack(alignment: .leading, spacing: 14) {
            if let problem = spaces.problem { YapPeopleProblem(text: problem) }
            VStack(alignment: .leading, spacing: 3) {
                Text(hasIdentity ? "Add a Dimension" : "Set Up My Yapper ID").font(.yap(20, .bold, relativeTo: .title3, limit: 2))
                Text(hasIdentity
                    ? "It holds what you put into this room: for yourself, for a group, or for anybody who comes by."
                    : "It says whose pins are whose. Then you can put things into this room.")
                    .font(.yap(14, relativeTo: .subheadline, limit: 2)).foregroundStyle(YapEditorialPalette.ink2).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) {
                Button { if hasIdentity { sheet = .dimension } else { model.openSettings(.yapperID) } } label: {
                    Text(hasIdentity ? "New Dimension…" : "Set Up…").frame(maxWidth: .infinity)
                }
                .buttonStyle(YapSpaceMainStyle()).accessibilityIdentifier("space_first_dimension")
                if room.isMine {
                    Button { cover = .scan } label: { Label("Re-scan", systemImage: "viewfinder").labelStyle(YapSpaceTightLabel()) }
                        .buttonStyle(YapSpaceSideStyle()).accessibilityLabel("Re-scan Room").accessibilityIdentifier("space_rescan")
                }
            }
        }
        .padding(18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space_empty")
    }

    @ToolbarContentBuilder private func bar(_ room: YapSpaceRoom) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Snapshot", systemImage: "camera.viewfinder", action: snapshot).accessibilityIdentifier("space_snapshot")
                    .accessibilityHint("Keeps a picture in your Timeline. View-only pins are outlines in it.")
                if room.isMine { Button("Re-scan Room…", systemImage: "viewfinder") { cover = .scan }.accessibilityIdentifier("space_rescan_menu") }
                if let dimension, dimension.owner == spaces.engine.me {
                    if let asset = dimension.look?.splat {
                        Button("Export 3D Scan (.ply)…", systemImage: "square.and.arrow.up") {
                            exportAsset(asset, name: room.space.name)
                        }
                        .accessibilityIdentifier("space_export_splat")
                    }
                    if let bundle = spaces.scanBundle(for: room.id) {
                        Button("Export Scan Data (.yapscan)…", systemImage: "shippingbox") {
                            exportAsset(bundle, name: "\(room.space.name)-raw")
                        }
                        .accessibilityIdentifier("space_export_scan_data")
                    }
                    Button("Import 3D Scan (.ply)…", systemImage: "cube.transparent") { isImportingSplat = true }
                        .accessibilityIdentifier("space_import_splat")
                }
                Button("All Spaces", systemImage: "square.grid.2x2") {
                    if let idx = model.chatsNavigation.path.lastIndex(of: .space(id)) {
                        model.chatsNavigation.path[idx] = .spaces
                    } else {
                        model.chatsNavigation.path.append(.spaces)
                    }
                }
                .accessibilityIdentifier("space_all_spaces")
                Toggle("Pass On to People Nearby", isOn: Binding(
                    get: { room.isShared }, set: { isShared in spaces.attempt { try $0.setShared(id, isShared) } }))
                if let dimension {
                    Button("Remove “\(dimension.name)”…", systemImage: "trash", role: .destructive) { isAskingToRemove = true }
                }
            } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("space_more")
                .alert("Remove This Dimension?", isPresented: $isAskingToRemove) {
                    Button("Remove from This iPhone", role: .destructive) {
                        guard let opened = spaces.opened else { return }
                        spaces.attempt { try $0.removeDimension(opened) }
                        openFirst()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("With everything in it. Others keep what they have, and the room stays.") }
        }
    }
}

/// The room goes on behind the bar. A row that scrolls sideways has iOS draw a band there.
private struct YapSpaceNoEdge: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { content.scrollEdgeEffectHidden(true, for: .all) } else { content }
        #else
        content
        #endif
    }
}

/// Beside the main one: the same height, and quieter.
struct YapSpaceSideStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        configuration.label
            .font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.4)).lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(YapEditorialPalette.ink)
            .padding(.horizontal, 12).frame(minHeight: 50)
            .background(YapEditorialPalette.control, in: shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .contentShape(shape)
    }
}

/// One pin in the row under the room.
struct YapSpacePinCard: View {
    let pin: YapSpacePin
    let author: String
    let access: YapDimensionAccess

    private var detail: String {
        var parts = [author, pin.surface.label.lowercased()]
        if access == .group { parts.append(pin.keepsInGroup ? "stays" : "leaves with \(author == "You" ? "you" : author)") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: pin.content.symbol).font(.system(size: 15, weight: .medium)).frame(width: 34, height: 34)
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 9, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(pin.name).font(.yap(15, .medium, relativeTo: .subheadline, limit: 1.8)).lineLimit(1)
                Text(detail).font(.yap(12, relativeTo: .caption1, limit: 1.8)).foregroundStyle(YapEditorialPalette.ink2).lineLimit(1)
            }
            if pin.hidesFromSnapshots { Image(systemName: "camera.badge.ellipsis").foregroundStyle(.secondary).accessibilityLabel("Hidden from snapshots") }
        }
        .foregroundStyle(YapEditorialPalette.ink)
        .padding(.leading, 9).padding(.trailing, 14).padding(.vertical, 9)
        .frame(maxWidth: 260, minHeight: 52)
        .background(YapEditorialPalette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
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
