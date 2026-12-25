import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import YapCore
import YapMesh
import YapSpaces

/// A new Dimension: what it is called, and who may look into it.
struct YapDimensionSheet: View {
    @ObservedObject var spaces: YapSpacesModel
    let space: String
    let book: YapperBook
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var access = YapDimensionAccess.personal
    @State private var members: Set<String> = []

    private var canMake: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && (access != .group || !members.isEmpty) }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name).accessibilityIdentifier("dimension_name") }
                Section {
                    Picker("Who Can Look In", selection: $access) {
                        ForEach(YapDimensionAccess.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .accessibilityIdentifier("dimension_access")
                } header: { Text("Who Can Look In") } footer: { Text(access.explanation) }
                if access == .group { people }
            }
            .navigationTitle("New Dimension")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Make", action: make).disabled(!canMake).accessibilityIdentifier("dimension_make") }
            }
        }
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    @ViewBuilder private var people: some View {
        if !book.teams.isEmpty {
            Section("Teams") {
                ForEach(book.teams) { team in
                    Button {
                        members = Set(book.members(of: team).map(\.id))
                        if name.isEmpty { name = team.name }
                    } label: { LabeledContent(team.name, value: "\(team.members.count)") }
                }
            }
        }
        Section("Contacts") {
            if book.contacts.isEmpty { Text("Add somebody in Chats first.").foregroundStyle(.secondary) }
            ForEach(book.sorted) { contact in
                Toggle(contact.name, isOn: Binding(
                    get: { members.contains(contact.id) }, set: { if $0 { members.insert(contact.id) } else { members.remove(contact.id) } }))
            }
        }
    }

    private func make() {
        let cards = book.contacts.filter { members.contains($0.id) }.map(\.card)
        if let made = spaces.attempt({ try $0.addDimension(name, access: access, members: access == .group ? cards : [], in: space) }) {
            spaces.open(made.id)
        }
        dismiss()
    }
}

/// Something new for the wall, the table or the air.
struct YapSpaceAddPinSheet: View {
    @ObservedObject var spaces: YapSpacesModel
    let planes: [YapSpacePlane]
    var objects: [YapSpaceObject] = []
    /// Where the finger was, if it was on something.
    var spot: YapSpaceSpot?
    /// When set (from live AR camera), skips abstract surface selection and hands content straight to visual placement.
    var onPickContent: ((YapSpacePin.Content) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var surface = YapSpaceSurface.wall
    @State private var photo: PhotosPickerItem?
    @State private var sticker: PhotosPickerItem?
    @State private var video: PhotosPickerItem?
    @State private var loops = true
    @State private var isChoosingModel = false
    @State private var isBusy = false

    var body: some View {
        NavigationStack {
            Form {
                if let problem = spaces.problem { YapPeopleProblem(text: problem) }
                if onPickContent == nil {
                    Section {
                        Picker("Where", selection: $surface) {
                            ForEach(YapSpaceSurface.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        .accessibilityIdentifier("pin_surface")
                    }
                }
                Section("Note") {
                    TextField("The Wi-Fi password, a reminder…", text: $note, axis: .vertical).lineLimit(1...5).accessibilityIdentifier("pin_note")
                    Button(onPickContent == nil ? "Put It Up" : "Place Note") { add(.note(String(note.prefix(YapSpacePin.noteLimit)))) }
                        .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("pin_note_add")
                }
                Section("3D Stickers") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                        ForEach(YapSpacePreset.allCases) { preset in
                            Button { add(.preset(preset)) } label: {
                                Image(systemName: preset.symbol).font(.system(size: 22, weight: .medium)).foregroundStyle(Color(uiColor: UIColor(rgb: preset.rgb)))
                                    .frame(maxWidth: .infinity, minHeight: 56)
                                    .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(preset.label)
                            .accessibilityIdentifier("pin_preset_\(preset.rawValue)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    PhotosPicker(selection: $photo, matching: .images) { Label("Photo…", systemImage: "photo") }
                    PhotosPicker(selection: $sticker, matching: .images) { Label("Cut-Out Sticker…", systemImage: "face.smiling") }
                    PhotosPicker(selection: $video, matching: .videos) { Label("Video…", systemImage: "play.rectangle") }
                    Toggle("Loop the Video", isOn: $loops)
                    Button { isChoosingModel = true } label: { Label("3D Object…", systemImage: "cube") }
                } footer: { Text("Photos lose where and when they were taken. 3D objects are .usdz or .reality files.") }
            }
            .disabled(isBusy)
            .overlay { if isBusy { ProgressView() } }
            .navigationTitle(onPickContent == nil ? "Add Pin" : "Choose Pin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .toggleStyle(YapSwitchStyle())
        .onAppear { if let spot { surface = spot.surface } }
        .onChange(of: photo) { _, item in take(item) { data in YapSpacePicture.forPin(data).map { ($0, .jpeg) } } made: { .image($0) } }
        .onChange(of: sticker) { _, item in take(item) { data in YapSpacePicture.forSticker(data).map { ($0, .png) } } made: { .sticker($0) } }
        .onChange(of: video) { _, item in takeVideo(item) }
        .fileImporter(isPresented: $isChoosingModel, allowedContentTypes: [.usdz, .realityFile]) { takeModel($0) }
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    private func add(_ content: YapSpacePin.Content) {
        if let onPickContent {
            YapHaptics.light()
            dismiss()
            onPickContent(content)
            return
        }
        guard let opened = spaces.opened else { return }
        let place = spot.flatMap { $0.surface == surface ? $0.place(for: content) : nil }
            ?? YapSpacePlacement.next(content, on: surface, in: planes, beside: spaces.pins.filter { $0.surface == surface }.count, around: objects)
        if spaces.attempt({ try $0.addPin(content, surface: surface, place: place, in: opened) }) != nil {
            YapHaptics.light()
            dismiss()
        }
    }

    private func keep(_ data: Data?, _ format: YapSpaceAsset.Format, _ made: (YapSpaceAsset) -> YapSpacePin.Content) {
        isBusy = false
        // The lock may have come on while it was being read.
        guard !spaces.isLocked, let data else { return spaces.isLocked ? () : (spaces.problem = "That can’t be used here.") }
        if let asset = spaces.attempt({ try $0.keep(data, format) }) { add(made(asset)) }
    }

    private func take(
        _ item: PhotosPickerItem?, _ shape: @escaping @Sendable (Data) -> (Data, YapSpaceAsset.Format)?, made: @escaping (YapSpaceAsset) -> YapSpacePin.Content
    ) {
        guard let item else { return }
        isBusy = true
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            let shaped = await Task.detached(priority: .userInitiated) { data.flatMap(shape) }.value
            keep(shaped?.0, shaped?.1 ?? .jpeg, made)
        }
    }

    private func takeVideo(_ item: PhotosPickerItem?) {
        guard let item else { return }
        isBusy = true
        let loops = loops
        Task {
            let file = try? await item.loadTransferable(type: YapSpaceVideoFile.self)
            let data = await file?.stripped()
            keep(data, .mp4) { .video($0, loops: loops) }
        }
    }

    private func takeModel(_ result: Result<URL, Error>) {
        guard case .success(let url) = result, let format = YapSpaceAsset.Format(fileExtension: url.pathExtension), format.isModel else { return }
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
        guard size <= format.maxBytes else { return spaces.problem = YapSpaceWords.problem(YapSpaces.Failure.tooLarge) }
        keep(try? Data(contentsOf: url), format) { .model($0) }
    }
}

/// A video from the library, without where and when it was taken.
struct YapSpaceVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("yap-space-\(UUID().uuidString).mov")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return YapSpaceVideoFile(url: copy)
        }
    }

    func stripped() async -> Data? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("yap-space-\(UUID().uuidString).mp4")
        defer { for file in [url, out] { try? FileManager.default.removeItem(at: file) } }
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPreset1280x720) else { return nil }
        (export.outputURL, export.outputFileType, export.shouldOptimizeForNetworkUse) = (out, .mp4, true)
        export.metadataItemFilter = .forSharing()
        await export.export()
        guard export.status == .completed else { return nil }
        return try? Data(contentsOf: out)
    }
}

/// One pin: where it is, how large, and who gets to see how much of it.
struct YapSpacePinSheet: View {
    @ObservedObject var spaces: YapSpacesModel
    let pin: UUID
    let play: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var scale: Double = 1
    @State private var turn: Double = 0
    @State private var offset = SIMD3<Double>()
    @State private var start: YapSpaceTransform?

    private var shown: YapSpacePin? { spaces.pins.first { $0.id == pin } }
    private var access: YapDimensionAccess { spaces.dimension(spaces.opened)?.access ?? .personal }

    var body: some View {
        NavigationStack {
            Form {
                if let shown {
                    if let problem = spaces.problem { YapPeopleProblem(text: problem) }
                    head(shown)
                    if shown.author == spaces.engine.me {
                        choices(shown)
                        place(shown)
                        Section { Button("Take It Down", role: .destructive, action: remove).accessibilityIdentifier("pin_remove") }
                    } else if shown.isViewOnly {
                        Section { Text("To look at only. In a snapshot there’s just its outline.").foregroundStyle(.secondary) }
                    }
                } else { Text("It isn’t here any more.").foregroundStyle(.secondary) }
            }
            .navigationTitle(shown?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { finish() }.accessibilityIdentifier("pin_done") } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .toggleStyle(YapSwitchStyle())
        .onAppear(perform: read)
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    private func read() {
        guard let shown else { return }
        title = shown.title
        start = shown.place
        scale = Double(shown.place.scale)
    }

    private func change(_ body: @escaping (inout YapSpacePin) -> Void) {
        guard let opened = spaces.opened else { return }
        spaces.attempt { try $0.changePin(pin, in: opened, body) }
    }

    private func head(_ pin: YapSpacePin) -> some View {
        Section {
            if case .note(let text) = pin.content { Text(text).textSelection(.enabled) }
            if case .video(_, let loops) = pin.content, !loops { Button("Play", systemImage: "play.fill", action: play) }
            LabeledContent("Put up by", value: spaces.authorName(of: pin))
            LabeledContent("When", value: pin.createdAt.formatted(date: .abbreviated, time: .shortened))
            if pin.author == spaces.engine.me {
                LabeledContent("Title") { TextField("None", text: $title).multilineTextAlignment(.trailing).accessibilityIdentifier("pin_title") }
            }
        }
    }

    private func choices(_ pin: YapSpacePin) -> some View {
        Section {
            if access == .group {
                Toggle("Keep in group", isOn: Binding(get: { pin.keepsInGroup }, set: { on in change { $0.keepsInGroup = on } }))
                    .accessibilityIdentifier("pin_keep")
            }
            Toggle("View only", isOn: Binding(get: { pin.isViewOnly }, set: { on in change { $0.isViewOnly = on } }))
                .accessibilityIdentifier("pin_view_only")
            Toggle("Hide from snapshots", isOn: Binding(get: { pin.hidesFromSnapshots }, set: { on in change { $0.hidesFromSnapshots = on } }))
                .accessibilityIdentifier("pin_hide")
        } footer: {
            Text(access == .group
                ? "Without “Keep in group” it’s gone for the others while you’re away. What’s view only is just an outline in a snapshot."
                : "What’s view only is just an outline in a snapshot.")
        }
    }

    private func place(_ pin: YapSpacePin) -> some View {
        Section {
            DisclosureGroup("Fine-Tune Position") {
                Picker("Snap To", selection: Binding(get: { pin.surface }, set: { surface in
                    let space = spaces.contents.rooms.first { $0.dimensions.contains { $0.id == spaces.opened } }?.space
                    let place = YapSpacePlacement.next(
                        pin.content, on: surface, in: space?.surfaces ?? [], beside: spaces.pins.filter { $0.surface == surface }.count, around: space?.objects ?? [])
                    (start, turn, offset) = (place, 0, .init())
                    change { ($0.surface, $0.place) = (surface, place.scaled(to: $0.place.scale)) }
                })) { ForEach(YapSpaceSurface.allCases, id: \.self) { Text($0.label).tag($0) } }
                slider("Size", $scale, 0.3...3)
                slider("Turn", $turn, -180...180)
                slider("Left and Right", $offset.x, -1.5...1.5)
                slider("Up and Down", $offset.y, -1...1)
                slider("Near and Far", $offset.z, -1.5...1.5)
            }
        }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.footnote).foregroundStyle(.secondary).accessibilityHidden(true)
            Slider(value: value, in: range) { isMoving in if !isMoving { move() } }.accessibilityLabel(name)
        }
    }

    private func move() {
        guard let start else { return }
        let place = start.moved(by: SIMD3<Float>(offset)).turned(by: Float(turn) * .pi / 180).scaled(to: Float(scale))
        change { $0.place = place }
    }

    private func remove() {
        guard let opened = spaces.opened else { return }
        spaces.attempt { try $0.removePin(pin, in: opened) }
        dismiss()
    }

    private func finish() {
        if let shown, shown.author == spaces.engine.me, title != shown.title { change { [title] in $0.title = title } }
        dismiss()
    }
}
