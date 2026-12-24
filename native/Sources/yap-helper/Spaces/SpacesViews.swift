import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Spaces" in Settings ▸ iPhone & Nearby: Host, and what is hosted.
struct SpacesSettingsSection: View {
    @ObservedObject var desk: SpacesDesk
    @ObservedObject var mesh: MeshDesk
    @State private var isOpen = false
    @State private var isAtTable = false

    init(store: AppStore) {
        desk = store.spaces
        mesh = store.mesh
    }

    private var status: String {
        if desk.isLocked { return "Paused while this Mac is locked or Privacy Mute is on." }
        if !desk.contents.isHostOn { return "Off. Nobody nearby gets anything from this Mac." }
        if mesh.isGhost { return "Paused while you’re in Ghost Mode." }
        guard desk.isHosting else { return "Waiting for the network." }
        return desk.contents.rooms.isEmpty ? "On. There’s no Space on this Mac yet." : "Sharing \(desk.contents.rooms.filter(\.isShared).count) nearby."
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { desk.contents.isHostOn }, set: { desk.setHost($0) })) {
                Text("Host")
                Text("People nearby get your Spaces from this Mac, with the Dimensions they may look into. What they received stays on their devices.")
            }
            .disabled(desk.isLocked)
            .accessibilityIdentifier("spaces_host")
            LabeledContent {
                Button("Open…") { isOpen = true }.buttonStyle(MatteButtonStyle()).disabled(desk.isLocked).accessibilityIdentifier("spaces_open")
            } label: {
                Text("Your Spaces")
                Text(status)
            }
            LabeledContent {
                Button(desk.table.session.isSeated ? "Show…" : "Sit Down…") { isAtTable = true }.buttonStyle(MatteButtonStyle()).disabled(desk.isLocked)
            } label: {
                Text("Table")
                Text("Write down together who says what, with people here. Everybody’s own device takes down its own person.")
            }
            if let choice = desk.contents.splatPhotos {
                Picker(selection: Binding(get: { choice }, set: { next in desk.attempt { try $0.setSplatPhotos(next) } })) {
                    ForEach(YapSplatPhotoChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                } label: {
                    Text("Photos of 3D scans")
                    Text(choice.explanation)
                }
                .disabled(desk.isLocked)
            }
        } header: { Text("Spaces") } footer: {
            if let problem = desk.problem { Text(problem).foregroundStyle(.orange) }
        }
        .onAppear { desk.reload() }
        .sheet(isPresented: $isOpen) { SpacesSheet(desk: desk, mesh: mesh) { isOpen = false } }
        .sheet(isPresented: $isAtTable) { TableSheet(desk: desk, table: desk.table, session: desk.table.session, mesh: mesh) { isAtTable = false } }
    }
}

struct SpacesLockedView: View {
    var body: some View {
        ContentUnavailableView(
            "Spaces Are Locked", systemImage: "lock.fill",
            description: Text("Nothing is shown or hosted while this Mac is locked or Privacy Mute is on."))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The Spaces on this Mac, and a look into each of their Dimensions.
struct SpacesSheet: View {
    @ObservedObject var desk: SpacesDesk
    @ObservedObject var mesh: MeshDesk
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme
    @StateObject private var stage = YapSpaceStage()
    @State private var openRoom: String?
    @State private var isNaming = false
    @State private var isMaking = false
    @State private var isAskingAboutPhotos = false
    @State private var isChoosingScan = false
    @State private var showsScan = false
    @State private var name = ""
    @State private var selected: UUID?

    private var room: YapSpaceRoom? { openRoom.flatMap { desk.room($0) } ?? desk.contents.rooms.first }
    private var dimension: YapDimension? { desk.dimension(desk.opened) }
    private var walk: YapSpaceWalk { .choose(dimension?.look, supportsSplats: YapSpaceScene.supportsSplats) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Spaces").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Done", action: onClose).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            if desk.isLocked { SpacesLockedView() } else {
                HStack(spacing: 0) {
                    rooms.frame(width: 210)
                    Divider()
                    if let room { page(room) } else { empty }
                }
            }
        }
        .frame(width: 860, height: 600)
        .background(Surface.windowTint(scheme))
        .onAppear(perform: enter)
        .onDisappear {
            desk.setShown(false)
            desk.close()
            desk.stopPlayers()
            stage.leave()
        }
        .onChange(of: desk.pins) { _, pins in stage.scene.show(pins) }
        .onChange(of: desk.opened) { _, _ in draw() }
        .onChange(of: room?.space) { _, _ in draw() }
        .onChange(of: showsScan) { _, _ in draw() }
        .onChange(of: scheme) { _, _ in draw() }
        .onChange(of: desk.isLocked) { _, isLocked in
            guard isLocked else { return }
            stage.scene.stop()
            stage.rest()
            YapSpaceFurniture.forget()
            (isNaming, isMaking, isAskingAboutPhotos, isChoosingScan, name, selected, openRoom) = (false, false, false, false, "", nil, nil)
        }
        .alert("New Space", isPresented: $isNaming) {
            TextField("Living Room", text: $name)
            Button("Cancel", role: .cancel) { name = "" }
            Button("Make") {
                if let made = desk.attempt({ try $0.addSpace(name: name, personal: SpacesDesk.firstName) }) { open(made.id) }
                name = ""
            }
        } message: { Text("People nearby see this name.") }
        .sheet(isPresented: $isMaking) { DimensionSheet(desk: desk, book: mesh.yapper.snapshot.book, space: room?.id ?? "") { isMaking = false } }
        .sheet(isPresented: $isAskingAboutPhotos) {
            SplatPhotosQuestion { choice in
                isAskingAboutPhotos = false
                guard let choice else { return }
                desk.attempt { try $0.setSplatPhotos(choice) }
                DispatchQueue.main.async { isChoosingScan = true }
            }
        }
        .fileImporter(isPresented: $isChoosingScan, allowedContentTypes: [UTType(filenameExtension: "ply") ?? .data, .image], allowsMultipleSelection: true) {
            if case .success(let urls) = $0, let opened = desk.opened { desk.addScan(urls, to: opened) }
        }
    }

    private func enter() {
        desk.setShown(true)
        stage.scene.data = { [weak desk] in desk?.data(of: $0) }
        stage.scene.makePlayer = { [weak desk] in desk?.makePlayer($0, $1) }
        stage.scene.willPlay = { [weak desk] in desk?.willPlay($0) == true }
        stage.onTap = {
            stage.scene.select($0)
            selected = $0
            if let id = $0 { stage.scene.toggleVideo(id) }
        }
        if let room { open(room.id) }
    }

    private func open(_ id: String) {
        openRoom = id
        guard let room = desk.room(id) else { return }
        if desk.dimension(desk.opened)?.space != id { desk.open(room.dimensions.first { $0.access == .group }?.id ?? room.dimensions.first?.id) }
        draw()
        stage.scene.show(desk.pins)
    }

    private func draw() {
        guard !desk.isLocked, let room else { return }
        stage.setDark(scheme == .dark)
        if showsScan, case .splat(let asset) = walk, let data = desk.data(of: asset), let cloud = try? YapSplatCloud(ply: data),
           stage.show(splat: cloud) { return }
        stage.show(planes: room.space.planes, objects: room.space.objects, isDark: scheme == .dark)
    }

    // MARK: Pieces

    private var rooms: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(desk.contents.rooms) { one in
                        Button { open(one.id) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(one.space.name).font(.system(size: 12.5, weight: .medium))
                                Text("\(YapSpaceWords.dimensions(one.dimensions.count))\(one.isShared ? "" : " · not shared")").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(one.id == room?.id ? Surface.control(scheme) : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(one.isShared ? "Don’t Share" : "Share") { desk.attempt { try $0.setShared(one.id, !one.isShared) } }
                            Button("Remove from This Mac", role: .destructive) { desk.attempt { try $0.removeSpace(one.id) } }
                        }
                    }
                    if !desk.contents.nearby.isEmpty {
                        Text("Nearby").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 10)
                        ForEach(desk.contents.nearby) { offer in
                            HStack {
                                Text(offer.space.name).font(.system(size: 12.5))
                                Spacer(minLength: 4)
                                Button("Keep") { desk.attempt { try $0.keepOffer(offer.id) } }.buttonStyle(MatteButtonStyle())
                            }
                            .padding(.leading, 10)
                        }
                    }
                }
            }
            Button { isNaming = true } label: { Label("New Space…", systemImage: "plus") }.buttonStyle(QuietButtonStyle())
        }
        .padding(8)
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Spaces Yet", systemImage: "cube.transparent")
        } description: { Text("Make one here, or keep one that somebody nearby shares.") } actions: {
            Button("New Space…") { isNaming = true }.buttonStyle(MatteButtonStyle(prominent: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func page(_ room: YapSpaceRoom) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(room.dimensions) { one in
                    Button { desk.open(one.id) } label: { Label(one.name, systemImage: one.access.symbol) }
                        .buttonStyle(MatteButtonStyle(prominent: one.id == desk.opened))
                        .accessibilityLabel("\(one.name), \(one.access.label)")
                }
                if !room.dimensions.isEmpty {
                    Button { isMaking = true } label: { Image(systemName: "plus") }.buttonStyle(MatteButtonStyle()).help("New Dimension")
                        .accessibilityLabel("New Dimension")
                }
                Spacer(minLength: 0)
                if walk != .plain { Button(showsScan ? "Plan" : "Walk Through") { showsScan.toggle() }.buttonStyle(MatteButtonStyle()) }
                if let dimension, dimension.owner == desk.engine.me {
                    Button("Add 3D Scan…") {
                        if desk.contents.splatPhotos == nil { isAskingAboutPhotos = true } else { isChoosingScan = true }
                    }
                    .buttonStyle(MatteButtonStyle())
                }
            }
            if let problem = desk.problem { PeopleNote(symbol: "exclamationmark.circle", text: problem, tint: .orange) }
            // The room is there also when nobody has put anything into it.
            Group {
                if showsScan, case .photos(let photos) = walk { SpacePhotoWalk(photos: photos, desk: desk) } else { YapSpaceStageView(stage: stage) }
            }
            .frame(maxWidth: .infinity, minHeight: 280)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Surface.hairline(scheme), lineWidth: 0.5))
            if let dimension {
                Text(dimension.access.explanation).font(.system(size: 11.5)).foregroundStyle(.secondary)
                ScrollView { VStack(spacing: 0) { ForEach(desk.pins) { row($0, dimension) } } }.frame(height: 150)
            } else {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Add a Dimension").font(.system(size: 13, weight: .semibold))
                        Text("For yourself, for a group, or for anybody who comes by.").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("New Dimension…") { isMaking = true }.buttonStyle(MatteButtonStyle(prominent: true))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ pin: YapSpacePin, _ dimension: YapDimension) -> some View {
        HStack(spacing: 9) {
            Image(systemName: pin.content.symbol).font(.system(size: 12)).frame(width: 20)
            Text(pin.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            Text(desk.authorName(of: pin)).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 6)
            if dimension.access == .group { Text(pin.keepsInGroup ? "Stays" : pin.author == desk.engine.me ? "Leaves with you" : "Leaves with them").font(.system(size: 11)).foregroundStyle(.secondary) }
            if pin.author == desk.engine.me {
                Menu {
                    if dimension.access == .group { toggle("Keep in group", pin, \.keepsInGroup) }
                    toggle("View only", pin, \.isViewOnly)
                    toggle("Hide from snapshots", pin, \.hidesFromSnapshots)
                    Divider()
                    Button("Take It Down", role: .destructive) { desk.attempt { try $0.removePin(pin.id, in: dimension.id) } }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Options of \(pin.name)")
            }
        }
        .padding(.horizontal, 8).frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected == pin.id ? Surface.wash(scheme) : .clear))
        .contentShape(Rectangle())
        .onTapGesture {
            selected = pin.id
            stage.scene.select(pin.id)
        }
    }

    private func toggle(_ title: String, _ pin: YapSpacePin, _ path: WritableKeyPath<YapSpacePin, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { pin[keyPath: path] }, set: { isOn in
            guard let opened = desk.opened else { return }
            desk.attempt { try $0.changePin(pin.id, in: opened) { $0[keyPath: path] = isOn } }
        }))
    }
}

/// From one photo of the room to the next, before macOS 27.
struct SpacePhotoWalk: View {
    let photos: [YapSpaceAsset]
    @ObservedObject var desk: SpacesDesk
    @State private var place = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.06)
            if photos.indices.contains(place), let image = desk.data(of: photos[place]).flatMap({ YapSpacePicture.decode($0, side: 1_800) }) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
        }
        .overlay(alignment: .bottom) {
            HStack {
                Button { place = max(0, place - 1) } label: { Image(systemName: "chevron.left") }.disabled(place == 0).accessibilityLabel("Photo before")
                Text("\(place + 1) of \(photos.count)").font(.system(size: 11.5)).monospacedDigit()
                Button { place = min(photos.count - 1, place + 1) } label: { Image(systemName: "chevron.right") }.disabled(place >= photos.count - 1)
                    .accessibilityLabel("Next photo")
            }
            .buttonStyle(MatteButtonStyle())
            .padding(10)
        }
    }
}

/// Asked once, before the first scan. The answer can be changed in Settings.
struct SplatPhotosQuestion: View {
    let answer: (YapSplatPhotoChoice?) -> Void
    @State private var choice = YapSplatPhotoChoice.preselected

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keep the photos of your scans?").font(.system(size: 15, weight: .semibold))
            Picker("", selection: $choice) {
                ForEach(YapSplatPhotoChoice.allCases, id: \.self) { one in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(one.label).font(.system(size: 13, weight: .medium))
                        Text(one.explanation).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 3)
                    .tag(one)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            HStack {
                Text("Yap asks this once.").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { answer(nil) }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Continue") { answer(choice) }.buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct DimensionSheet: View {
    @ObservedObject var desk: SpacesDesk
    let book: YapperBook
    let space: String
    let onClose: () -> Void
    @State private var name = ""
    @State private var access = YapDimensionAccess.group
    @State private var members: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Dimension").font(.system(size: 15, weight: .semibold))
            TextField("Name", text: $name)
            Picker("Who can look in", selection: $access) { ForEach(YapDimensionAccess.allCases, id: \.self) { Text($0.label).tag($0) } }.pickerStyle(.segmented)
            Text(access.explanation).font(.system(size: 11.5)).foregroundStyle(.secondary)
            if access == .group {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(book.teams) { team in Button(team.name) { members = Set(team.members) }.buttonStyle(QuietButtonStyle()) }
                        ForEach(book.sorted) { contact in
                            Toggle(contact.name, isOn: Binding(
                                get: { members.contains(contact.id) }, set: { if $0 { members.insert(contact.id) } else { members.remove(contact.id) } }))
                        }
                        if book.contacts.isEmpty { Text("Add somebody in My Yapper ID first.").foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 150)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Make") {
                    let cards = book.contacts.filter { members.contains($0.id) }.map(\.card)
                    if let made = desk.attempt({ try $0.addDimension(name, access: access, members: access == .group ? cards : [], in: space) }) { desk.open(made.id) }
                    onClose()
                }
                .buttonStyle(MatteButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || (access == .group && members.isEmpty))
            }
        }
        .padding(18)
        .frame(width: 380)
        .onChange(of: desk.isLocked) { _, isLocked in if isLocked { onClose() } }
    }
}

// MARK: - The table

struct TableSheet: View {
    @ObservedObject var desk: SpacesDesk
    @ObservedObject var table: YapTableDesk
    @ObservedObject var session: YapTableSession
    @ObservedObject var mesh: MeshDesk
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var title = ""
    @State private var chosen: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(session.isSeated ? session.title : "Table").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Close", action: onClose).buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            if desk.isLocked { SpacesLockedView() } else if !session.isSeated { start } else if let ending = table.ending { end(ending) } else { going }
        }
        .frame(width: 560, height: 560)
        .background(Surface.windowTint(scheme))
        .onAppear { mesh.wake() }
    }

    private var start: some View {
        let book = mesh.yapper.snapshot.book, near = book.sorted.filter { mesh.status.linked.contains($0.id) }
        return Form {
            if let problem = table.problem { Text(problem).foregroundStyle(.orange) }
            ForEach(session.invitations) { invitation in
                Section {
                    LabeledContent {
                        Button(session.phase == .unheard ? "Try Again" : "Sit Down") { table.join(invitation) }.buttonStyle(MatteButtonStyle(prominent: true))
                            .disabled(session.phase == .knocking)
                    } label: {
                        Text(invitation.title)
                        Text(session.phase == .knocking ? "Listening for the chime…" : session.phase == .unheard
                            ? "The chime wasn’t made out. \(invitation.from.name) can let you in." : "\(invitation.from.name) is asking you")
                    }
                }
            }
            Section {
                TextField("Name", text: $title, prompt: Text("Friday Dinner"))
                if near.isEmpty {
                    Text(mesh.isNearbyOn ? "Nobody you know is nearby." : "Turn on Nearby in Chats to find people.").foregroundStyle(.secondary)
                }
                ForEach(near) { contact in
                    Toggle(contact.name, isOn: Binding(
                        get: { chosen.contains(contact.id) }, set: { if $0 { chosen.insert(contact.id) } else { chosen.remove(contact.id) } }))
                }
                Button("Start") {
                    let team = book.teams.first { Set($0.members) == chosen }
                    table.start(title: title, group: team?.name ?? "", inviting: near.filter { chosen.contains($0.id) }.map(\.card))
                }
                .buttonStyle(MatteButtonStyle(prominent: true)).disabled(chosen.isEmpty)
            } header: { Text("New Table") } footer: { Text("They hear a chime from this Mac. Whoever’s device hears it sits down.") }
        }
        .formStyle(.grouped)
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
            else if session.absent > 0 { PeopleNote(symbol: "moon.zzz", text: "\(YapSpaceWords.absent(session.absent)). The table goes on.") }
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
            Toggle("Let people at this table use this Mac to turn their voice into words", isOn: Binding(get: { session.offersMac }, set: { session.setOffersMac($0) }))
                .help("Only for this table, only for those who choose it, and nothing of it is kept.")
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
            Text(session.wasEnded ? "The Table Is Over" : "End the table?").font(.system(size: 17, weight: .semibold))
            Text(session.turns.count == 1 ? "1 line" : "\(session.turns.count) lines").foregroundStyle(.secondary)
            if ending.canShare, !session.turns.isEmpty {
                Toggle("Share to \(session.group)", isOn: Binding(get: { ending.isShared }, set: { table.setShared($0) })).toggleStyle(.switch)
                Text("As a card in the chat, with what everybody said. No sound.").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
            HStack {
                if !session.wasEnded { Button("Go On") { table.carryOn() }.buttonStyle(MatteButtonStyle()) }
                Spacer()
                Button(session.wasEnded ? "Don’t Keep It" : "Just Leave") { if session.wasEnded { table.discard() } else { table.leave() } }.buttonStyle(MatteButtonStyle())
                Button(session.wasEnded ? "Keep" : "End for Everybody") { table.finish() }.buttonStyle(MatteButtonStyle(prominent: true))
            }
        }
        .padding(20)
    }
}
