import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import YapCore
import YapMesh
import YapSpaces

/// A fully configured pin ready to be placed in live AR or dropped onto a 3D Plan surface.
struct YapSpacePinDraft: Equatable {
    var content: YapSpacePin.Content
    var title: String = ""
    var style: YapSpacePinStyle = YapSpacePinStyle()
    var scale: Float = 1.0
    var keepsInGroup: Bool = false
    var isViewOnly: Bool = true
    var hidesFromSnapshots: Bool = false
}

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

// MARK: - Pin Studio (Create & Setup Before Adding)

/// Full per-type Pin Studio: design a Note, 3D Sticker, Photo, Cut-Out, Video, or 3D Object with live preview before placing.
struct YapSpaceAddPinSheet: View {
    private enum Kind: String, CaseIterable, Identifiable {
        case note, preset, photo, sticker, video, model

        var id: String { rawValue }
        var label: String {
            switch self {
            case .note: return "Note"
            case .preset: return "3D Sticker"
            case .photo: return "Photo"
            case .sticker: return "Cut-Out"
            case .video: return "Video"
            case .model: return "3D File"
            }
        }
        var symbol: String {
            switch self {
            case .note: return "doc.text.fill"
            case .preset: return "sparkles"
            case .photo: return "photo.fill"
            case .sticker: return "face.smiling.inverse"
            case .video: return "play.rectangle.fill"
            case .model: return "cube.fill"
            }
        }
    }

    @ObservedObject var spaces: YapSpacesModel
    let planes: [YapSpacePlane]
    var objects: [YapSpaceObject] = []
    /// Where the finger was, if it was on something.
    var spot: YapSpaceSpot?
    /// When set (from live AR camera), hands the configured draft straight to visual AR placement.
    var onPickDraft: ((YapSpacePinDraft) -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var kind: Kind = .note
    @State private var surface = YapSpaceSurface.wall

    // Shared pin settings
    @State private var title = ""
    @State private var style = YapSpacePinStyle()
    @State private var scale: Float = 1.0
    @State private var keepsInGroup = false
    @State private var isViewOnly = true
    @State private var hidesFromSnapshots = false

    // Note state
    @State private var note = ""

    // 3D Sticker state
    @State private var preset: YapSpacePreset = .star

    // Media staged before commit (so cancelling never leaves orphan encrypted assets)
    @State private var photoPicker: PhotosPickerItem?
    @State private var stagedPhotoData: Data?
    @State private var stagedPhotoImage: UIImage?

    @State private var stickerPicker: PhotosPickerItem?
    @State private var stagedStickerData: Data?
    @State private var stagedStickerImage: UIImage?

    @State private var videoPicker: PhotosPickerItem?
    @State private var stagedVideoData: Data?
    @State private var stagedVideoThumb: UIImage?
    @State private var videoLoops = true

    @State private var isChoosingModel = false
    @State private var stagedModelData: Data?
    @State private var stagedModelFormat: YapSpaceAsset.Format?
    @State private var stagedModelName: String?

    @State private var isBusy = false

    private var access: YapDimensionAccess { spaces.dimension(spaces.opened)?.access ?? .personal }

    private var canCommit: Bool {
        guard !isBusy else { return false }
        switch kind {
        case .note: return !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .preset: return true
        case .photo: return stagedPhotoData != nil
        case .sticker: return stagedStickerData != nil
        case .video: return stagedVideoData != nil
        case .model: return stagedModelData != nil && stagedModelFormat != nil
        }
    }

    private var primaryButtonTitle: String {
        if onPickDraft != nil {
            switch kind {
            case .note: return "Place Note"
            case .preset: return "Place 3D Sticker"
            case .photo: return "Place Photo"
            case .sticker: return "Place Cut-Out"
            case .video: return "Place Video"
            case .model: return "Place 3D Object"
            }
        }
        return "Put It Up"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let problem = spaces.problem {
                        YapPeopleProblem(text: problem)
                            .padding(.horizontal, 16)
                    }
                    kindPicker
                    studioContent
                        .padding(.horizontal, 16)
                    commonOptionsCard
                        .padding(.horizontal, 16)
                }
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(YapEditorialPalette.canvas.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Button(action: commit) {
                        HStack(spacing: 8) {
                            Image(systemName: onPickDraft != nil ? "viewfinder" : "plus.circle.fill")
                            Text(primaryButtonTitle)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(YapSpaceMainStyle())
                    .disabled(!canCommit)
                    .accessibilityIdentifier("pin_note_add")
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                }
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) { Divider().opacity(0.4) }
            }
            .disabled(isBusy)
            .overlay {
                if isBusy {
                    ZStack {
                        Color.black.opacity(0.28).ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView().controlSize(.large)
                            Text("Preparing…")
                                .font(.yap(14, .medium, relativeTo: .subheadline, limit: 1.5))
                        }
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                }
            }
            .navigationTitle("Add to Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(onPickDraft != nil ? "Place" : "Add", action: commit)
                        .disabled(!canCommit)
                        .accessibilityIdentifier("pin_studio_confirm")
                }
            }
        }
        .toggleStyle(YapSwitchStyle())
        .onAppear { if let spot { surface = spot.surface } }
        .onChange(of: photoPicker) { _, item in loadPhoto(item) }
        .onChange(of: stickerPicker) { _, item in loadSticker(item) }
        .onChange(of: videoPicker) { _, item in loadVideo(item) }
        .fileImporter(isPresented: $isChoosingModel, allowedContentTypes: [.usdz, .realityFile]) { loadModel($0) }
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    // MARK: Type Selector

    private var kindPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Kind.allCases) { item in
                    let isSelected = kind == item
                    Button {
                        YapHaptics.light()
                        kind = item
                    } label: {
                        Label(item.label, systemImage: item.symbol)
                            .labelStyle(YapSpaceTightLabel())
                            .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.4))
                            .foregroundStyle(isSelected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                            .padding(.horizontal, 13)
                            .frame(minHeight: 38)
                            .background(
                                isSelected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.stage),
                                in: Capsule()
                            )
                            .overlay {
                                if !isSelected {
                                    Capsule().strokeBorder(YapEditorialPalette.ink.opacity(0.12), lineWidth: 0.75)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pin_kind_\(item.rawValue)")
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Per-Type Studio

    @ViewBuilder
    private var studioContent: some View {
        switch kind {
        case .note: noteStudio
        case .preset: presetStudio
        case .photo: photoStudio
        case .sticker: stickerStudio
        case .video: videoStudio
        case .model: modelStudio
        }
    }

    private var noteStudio: some View {
        VStack(spacing: 14) {
            YapSpaceNotePreviewCard(
                text: note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "The Wi-Fi password, a reminder…" : note,
                title: title,
                style: style
            )

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Header (optional)", text: $title)
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .accessibilityIdentifier("pin_note_title")

                    TextField("Write your note…", text: $note, axis: .vertical)
                        .font(.yap(16, .regular, relativeTo: .body, limit: 1.8))
                        .lineLimit(3...7)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .accessibilityIdentifier("pin_note")

                    HStack {
                        Spacer()
                        Text("\(min(note.count, YapSpacePin.noteLimit))/\(YapSpacePin.noteLimit)")
                            .font(.yap(11, .medium, relativeTo: .caption2, limit: 1.4))
                            .monospacedDigit()
                            .foregroundStyle(note.count > YapSpacePin.noteLimit ? .red : YapEditorialPalette.ink2)
                    }
                }
            }

            YapSpaceNoteStyleControls(style: $style)
        }
    }

    private var presetStudio: some View {
        VStack(spacing: 14) {
            YapSpacePresetPreviewCard(preset: preset, title: title, style: style)

            YapSpacePresetStyleControls(preset: $preset, style: $style)

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Label (Optional)")
                    TextField("e.g. Spare keys, Coffee spot…", text: $title)
                        .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
    }

    private var photoStudio: some View {
        VStack(spacing: 14) {
            if let image = stagedPhotoImage {
                YapSpaceMediaFramePreview(image: image, title: title, style: style, isVideo: false)
                HStack {
                    PhotosPicker(selection: $photoPicker, matching: .images) {
                        Label("Change Photo", systemImage: "photo.on.rectangle")
                            .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
            } else {
                PhotosPicker(selection: $photoPicker, matching: .images) {
                    YapSpaceEmptyMediaPickerCard(
                        symbol: "photo.badge.plus",
                        title: "Choose a Photo",
                        subtitle: "GPS location and date metadata are stripped before saving."
                    )
                }
                .buttonStyle(.plain)
            }

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Caption (Optional)")
                    TextField("Shown below Polaroid frame…", text: $title)
                        .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }

            YapSpaceMediaFrameControls(style: $style)
        }
    }

    private var stickerStudio: some View {
        VStack(spacing: 14) {
            if let image = stagedStickerImage {
                YapSpaceStickerPreview(image: image, outlined: style.stickerBorder)
                HStack {
                    PhotosPicker(selection: $stickerPicker, matching: .images) {
                        Label("Change Image", systemImage: "face.smiling")
                            .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
            } else {
                PhotosPicker(selection: $stickerPicker, matching: .images) {
                    YapSpaceEmptyMediaPickerCard(
                        symbol: "face.smiling.inverse",
                        title: "Choose Image for Cut-Out",
                        subtitle: "Yap automatically lifts the subject off its background."
                    )
                }
                .buttonStyle(.plain)
            }

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("White Die-Cut Outline", isOn: $style.stickerBorder)
                    Divider().opacity(0.35)
                    YapSpaceSectionHeader("Label (Optional)")
                    TextField("Give your sticker a name…", text: $title)
                        .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
    }

    private var videoStudio: some View {
        VStack(spacing: 14) {
            if stagedVideoData != nil {
                YapSpaceMediaFramePreview(image: stagedVideoThumb, title: title, style: style, isVideo: true)
                HStack {
                    PhotosPicker(selection: $videoPicker, matching: .videos) {
                        Label("Change Video", systemImage: "play.rectangle")
                            .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
            } else {
                PhotosPicker(selection: $videoPicker, matching: .videos) {
                    YapSpaceEmptyMediaPickerCard(
                        symbol: "video.badge.plus",
                        title: "Choose a Video",
                        subtitle: "Strips location & capture metadata and optimizes for spatial playback."
                    )
                }
                .buttonStyle(.plain)
            }

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Loop Silently in Room", isOn: $videoLoops)
                    Divider().opacity(0.35)
                    YapSpaceSectionHeader("Title (Optional)")
                    TextField("e.g. Demo loop, Fireplace…", text: $title)
                        .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }

            YapSpaceMediaFrameControls(style: $style)
        }
    }

    private var modelStudio: some View {
        VStack(spacing: 14) {
            if let modelName = stagedModelName, let data = stagedModelData {
                YapSpaceStudioCard {
                    HStack(spacing: 14) {
                        Image(systemName: "cube.transparent.fill")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(Color(uiColor: UIColor(rgb: style.resolvedAccent)))
                            .frame(width: 56, height: 56)
                            .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(modelName)
                                .font(.yap(15, .semibold, relativeTo: .body, limit: 1.6))
                                .lineLimit(2)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
                                .font(.yap(13, .regular, relativeTo: .footnote, limit: 1.4))
                                .foregroundStyle(YapEditorialPalette.ink2)
                        }
                        Spacer()
                        Button("Change") { isChoosingModel = true }
                            .buttonStyle(.bordered)
                    }
                }
            } else {
                Button { isChoosingModel = true } label: {
                    YapSpaceEmptyMediaPickerCard(
                        symbol: "cube.fill",
                        title: "Choose a 3D Object",
                        subtitle: "Supports .usdz and .reality files."
                    )
                }
                .buttonStyle(.plain)
            }

            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Label (Optional)")
                    TextField("Name this 3D object…", text: $title)
                        .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
    }

    // MARK: Common Size, Surface & Privacy

    private var commonOptionsCard: some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 14) {
                YapSpaceSizeSelector(scale: $scale)

                if onPickDraft == nil {
                    Divider().opacity(0.35)
                    VStack(alignment: .leading, spacing: 8) {
                        YapSpaceSectionHeader("Place On")
                        Picker("Where", selection: $surface) {
                            ForEach(YapSpaceSurface.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("pin_surface")
                    }
                }

                Divider().opacity(0.35)

                DisclosureGroup("Privacy & Snapshots") {
                    VStack(alignment: .leading, spacing: 10) {
                        if access == .group {
                            Toggle("Keep in group when I leave", isOn: $keepsInGroup)
                        }
                        Toggle("View only", isOn: $isViewOnly)
                        Toggle("Hide from snapshots", isOn: $hidesFromSnapshots)
                        Text(access == .group
                            ? "Without “Keep in group” it disappears for others while you’re away. View-only pins appear as an outline in snapshots."
                            : "View-only pins appear as an outline in snapshots.")
                            .font(.yap(12, .regular, relativeTo: .caption1, limit: 2))
                            .foregroundStyle(YapEditorialPalette.ink2)
                    }
                    .padding(.top, 8)
                }
                .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.5))
                .tint(YapEditorialPalette.ink)
            }
        }
    }

    // MARK: Media Staging & Commit

    private func loadPhoto(_ item: PhotosPickerItem?) {
        guard let item else { return }
        isBusy = true
        Task {
            let raw = try? await item.loadTransferable(type: Data.self)
            let shaped = await Task.detached(priority: .userInitiated) { raw.flatMap { YapSpacePicture.forPin($0) } }.value
            isBusy = false
            guard !spaces.isLocked else { return }
            guard let shaped, let uiImage = UIImage(data: shaped) else {
                spaces.problem = "That photo can’t be used here."
                return
            }
            stagedPhotoData = shaped
            stagedPhotoImage = uiImage
        }
    }

    private func loadSticker(_ item: PhotosPickerItem?) {
        guard let item else { return }
        isBusy = true
        Task {
            let raw = try? await item.loadTransferable(type: Data.self)
            let shaped = await Task.detached(priority: .userInitiated) { raw.flatMap { YapSpacePicture.forSticker($0) } }.value
            isBusy = false
            guard !spaces.isLocked else { return }
            guard let shaped, let uiImage = UIImage(data: shaped) else {
                spaces.problem = "That image can’t be cut out here."
                return
            }
            stagedStickerData = shaped
            stagedStickerImage = uiImage
        }
    }

    private func loadVideo(_ item: PhotosPickerItem?) {
        guard let item else { return }
        isBusy = true
        Task {
            let file = try? await item.loadTransferable(type: YapSpaceVideoFile.self)
            let result = await file?.strippedWithThumbnail()
            isBusy = false
            guard !spaces.isLocked else { return }
            guard let result else {
                spaces.problem = "That video can’t be used here."
                return
            }
            stagedVideoData = result.data
            stagedVideoThumb = result.thumbnail
        }
    }

    private func loadModel(_ result: Result<URL, Error>) {
        guard case .success(let url) = result, let format = YapSpaceAsset.Format(fileExtension: url.pathExtension), format.isModel else { return }
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
        guard size <= format.maxBytes else { return spaces.problem = YapSpaceWords.problem(YapSpaces.Failure.tooLarge) }
        guard let data = try? Data(contentsOf: url) else {
            spaces.problem = "That 3D file couldn’t be read."
            return
        }
        stagedModelData = data
        stagedModelFormat = format
        stagedModelName = url.lastPathComponent
    }

    private func commit() {
        guard !spaces.isLocked, canCommit else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let content: YapSpacePin.Content?
        switch kind {
        case .note:
            let trimmed = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(YapSpacePin.noteLimit))
            guard !trimmed.isEmpty else { return }
            content = .note(trimmed)
        case .preset:
            content = .preset(preset)
        case .photo:
            guard let data = stagedPhotoData, let asset = spaces.attempt({ try $0.keep(data, .jpeg) }) else { return }
            content = .image(asset)
        case .sticker:
            guard let data = stagedStickerData, let asset = spaces.attempt({ try $0.keep(data, .png) }) else { return }
            content = .sticker(asset)
        case .video:
            guard let data = stagedVideoData, let asset = spaces.attempt({ try $0.keep(data, .mp4) }) else { return }
            content = .video(asset, loops: videoLoops)
        case .model:
            guard let data = stagedModelData, let format = stagedModelFormat, let asset = spaces.attempt({ try $0.keep(data, format) }) else { return }
            content = .model(asset)
        }
        guard let content else { return }

        let draft = YapSpacePinDraft(
            content: content,
            title: cleanTitle,
            style: style,
            scale: scale,
            keepsInGroup: keepsInGroup,
            isViewOnly: isViewOnly,
            hidesFromSnapshots: hidesFromSnapshots
        )

        if let onPickDraft {
            YapHaptics.light()
            dismiss()
            onPickDraft(draft)
            return
        }

        guard let opened = spaces.opened else { return }
        let basePlace = spot.flatMap { $0.surface == surface ? $0.place(for: content) : nil }
            ?? YapSpacePlacement.next(content, on: surface, in: planes, beside: spaces.pins.filter { $0.surface == surface }.count, around: objects)
        let place = basePlace.scaled(to: scale)
        if spaces.attempt({
            try $0.addPin(content, title: cleanTitle, surface: surface, place: place, in: opened) { pin in
                pin.style = style.isDefault ? nil : style
                pin.keepsInGroup = keepsInGroup
                pin.isViewOnly = isViewOnly
                pin.hidesFromSnapshots = hidesFromSnapshots
            }
        }) != nil {
            YapHaptics.light()
            dismiss()
        }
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
        await strippedWithThumbnail()?.data
    }

    func strippedWithThumbnail() async -> (data: Data, thumbnail: UIImage?)? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("yap-space-\(UUID().uuidString).mp4")
        defer { for file in [url, out] { try? FileManager.default.removeItem(at: file) } }
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720) else { return nil }
        (export.outputURL, export.outputFileType, export.shouldOptimizeForNetworkUse) = (out, .mp4, true)
        export.metadataItemFilter = .forSharing()
        await export.export()
        guard export.status == .completed, let data = try? Data(contentsOf: out) else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        let thumb: UIImage? = (try? await generator.image(at: .zero).image).map { UIImage(cgImage: $0) }
        return (data, thumb)
    }
}

// MARK: - Pin Inspector & Full Post-Edit Studio

/// One pin: inspect or edit every detail — text, style, shape, frame, media, privacy, and 3D transform.
struct YapSpacePinSheet: View {
    @ObservedObject var spaces: YapSpacesModel
    let pin: UUID
    let play: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var noteText = ""
    @State private var style = YapSpacePinStyle()
    @State private var preset: YapSpacePreset = .star
    @State private var videoLoops = true
    @State private var scale: Double = 1
    @State private var turn: Double = 0
    @State private var offset = SIMD3<Double>()
    @State private var start: YapSpaceTransform?
    @State private var didLoad = false

    @State private var replacePhoto: PhotosPickerItem?
    @State private var replaceSticker: PhotosPickerItem?
    @State private var isReplacingModel = false
    @State private var isBusy = false

    private var shown: YapSpacePin? { spaces.pins.first { $0.id == pin } }
    private var access: YapDimensionAccess { spaces.dimension(spaces.opened)?.access ?? .personal }
    private var isMine: Bool { shown?.author == spaces.engine.me }

    var body: some View {
        NavigationStack {
            Group {
                if let shown {
                    ScrollView {
                        VStack(spacing: 16) {
                            if let problem = spaces.problem { YapPeopleProblem(text: problem) }
                            if isMine {
                                editableContent(shown)
                                privacyCard(shown)
                                positionCard(shown)
                                metadataCard(shown)
                                Button(role: .destructive, action: remove) {
                                    Label("Take It Down", systemImage: "trash")
                                        .font(.yap(15, .semibold, relativeTo: .body, limit: 1.5))
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 46)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .accessibilityIdentifier("pin_remove")
                            } else {
                                readOnlyContent(shown)
                                metadataCard(shown)
                            }
                        }
                        .padding(16)
                    }
                    .background(YapEditorialPalette.canvas.ignoresSafeArea())
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    ContentUnavailableView("Pin Removed", systemImage: "pin.slash", description: Text("It isn’t here any more."))
                }
            }
            .disabled(isBusy)
            .overlay { if isBusy { ProgressView().controlSize(.large) } }
            .navigationTitle(shown?.name ?? "Pin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { finish() }
                        .accessibilityIdentifier("pin_done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .toggleStyle(YapSwitchStyle())
        .onAppear(perform: read)
        .onChange(of: style) { _, next in
            guard didLoad, isMine else { return }
            change { $0.style = next.isDefault ? nil : next }
        }
        .onChange(of: preset) { _, next in
            guard didLoad, isMine, case .preset = shown?.content else { return }
            change { $0.content = .preset(next) }
        }
        .onChange(of: videoLoops) { _, next in
            guard didLoad, isMine, case .video(let asset, let old) = shown?.content, old != next else { return }
            change { $0.content = .video(asset, loops: next) }
        }
        .onChange(of: replacePhoto) { _, item in swapPhoto(item) }
        .onChange(of: replaceSticker) { _, item in swapSticker(item) }
        .fileImporter(isPresented: $isReplacingModel, allowedContentTypes: [.usdz, .realityFile]) { swapModel($0) }
        .onChange(of: spaces.isLocked) { _, isLocked in if isLocked { dismiss() } }
    }

    private func read() {
        guard let shown else { return }
        didLoad = false
        title = shown.title
        style = shown.style ?? YapSpacePinStyle()
        start = shown.place
        scale = Double(shown.place.scale)
        switch shown.content {
        case .note(let text): noteText = text
        case .preset(let p): preset = p
        case .video(_, let loops): videoLoops = loops
        default: break
        }
        didLoad = true
    }

    private func change(_ body: @escaping (inout YapSpacePin) -> Void) {
        guard let opened = spaces.opened else { return }
        spaces.attempt { try $0.changePin(pin, in: opened, body) }
    }

    // MARK: Editable Per-Type Content

    @ViewBuilder
    private func editableContent(_ pin: YapSpacePin) -> some View {
        switch pin.content {
        case .note:
            YapSpaceNotePreviewCard(
                text: noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? " " : noteText,
                title: title,
                style: style
            )
            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    YapSpaceSectionHeader("Header & Text")
                    TextField("Header (optional)", text: $title)
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.6))
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .accessibilityIdentifier("pin_title")
                        .onSubmit { commitTextChanges() }

                    TextField("Note text", text: $noteText, axis: .vertical)
                        .font(.yap(16, .regular, relativeTo: .body, limit: 1.8))
                        .lineLimit(3...8)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .accessibilityIdentifier("pin_edit_note")

                    HStack {
                        Button("Apply Text") { commitTextChanges(); YapHaptics.light() }
                            .font(.yap(13, .semibold, relativeTo: .footnote, limit: 1.4))
                            .buttonStyle(.bordered)
                            .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("pin_apply_text")
                        Spacer()
                        Text("\(min(noteText.count, YapSpacePin.noteLimit))/\(YapSpacePin.noteLimit)")
                            .font(.yap(11, .medium, relativeTo: .caption2, limit: 1.4))
                            .monospacedDigit()
                            .foregroundStyle(noteText.count > YapSpacePin.noteLimit ? .red : YapEditorialPalette.ink2)
                    }
                }
            }
            YapSpaceNoteStyleControls(style: $style)

        case .preset:
            YapSpacePresetPreviewCard(preset: preset, title: title, style: style)
            YapSpacePresetStyleControls(preset: $preset, style: $style)
            titleEditorCard("Label")

        case .image(let asset):
            let uiImage = spaces.data(of: asset).flatMap { UIImage(data: $0) }
            YapSpaceMediaFramePreview(image: uiImage, title: title, style: style, isVideo: false)
            HStack {
                PhotosPicker(selection: $replacePhoto, matching: .images) {
                    Label("Replace Photo", systemImage: "photo.on.rectangle")
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                }
                .buttonStyle(.bordered)
                Spacer()
            }
            titleEditorCard("Caption")
            YapSpaceMediaFrameControls(style: $style)

        case .sticker(let asset):
            if let uiImage = spaces.data(of: asset).flatMap({ UIImage(data: $0) }) {
                YapSpaceStickerPreview(image: uiImage, outlined: style.stickerBorder)
            }
            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("White Die-Cut Outline", isOn: $style.stickerBorder)
                    Divider().opacity(0.35)
                    PhotosPicker(selection: $replaceSticker, matching: .images) {
                        Label("Replace Cut-Out Image", systemImage: "face.smiling")
                            .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                    }
                    .buttonStyle(.bordered)
                }
            }
            titleEditorCard("Label")

        case .video(_, let loops):
            YapSpaceMediaFramePreview(image: nil, title: title, style: style, isVideo: true)
            YapSpaceStudioCard {
                VStack(alignment: .leading, spacing: 12) {
                    if !loops {
                        Button(action: play) {
                            Label("Play Video", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Toggle("Loop Silently in Room", isOn: $videoLoops)
                }
            }
            titleEditorCard("Title")
            YapSpaceMediaFrameControls(style: $style)

        case .model:
            YapSpaceStudioCard {
                HStack(spacing: 12) {
                    Image(systemName: "cube.transparent.fill")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color(uiColor: UIColor(rgb: style.resolvedAccent)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pin.name).font(.yap(15, .semibold, relativeTo: .body, limit: 1.5))
                        Text("3D Object").font(.yap(12, .regular, relativeTo: .caption1, limit: 1.4)).foregroundStyle(YapEditorialPalette.ink2)
                    }
                    Spacer()
                    Button("Replace File") { isReplacingModel = true }
                        .buttonStyle(.bordered)
                }
            }
            titleEditorCard("Label")
        }
    }

    private func titleEditorCard(_ label: String) -> some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 8) {
                YapSpaceSectionHeader(label)
                TextField("None", text: $title)
                    .font(.yap(15, .regular, relativeTo: .body, limit: 1.6))
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityIdentifier("pin_title")
                    .onSubmit { commitTextChanges() }
            }
        }
    }

    @ViewBuilder
    private func readOnlyContent(_ pin: YapSpacePin) -> some View {
        switch pin.content {
        case .note(let text):
            YapSpaceNotePreviewCard(text: text, title: pin.title, style: pin.style ?? YapSpacePinStyle())
            YapSpaceStudioCard {
                Text(text)
                    .font(.yap(15, .regular, relativeTo: .body, limit: 2))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .video(_, let loops):
            if !loops {
                Button(action: play) {
                    Label("Play Video", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(YapSpaceMainStyle())
            }
        default:
            EmptyView()
        }
        if pin.isViewOnly {
            YapSpaceStudioCard {
                Text("To look at only. In a snapshot there’s just its outline.")
                    .font(.yap(13, .regular, relativeTo: .footnote, limit: 2))
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func privacyCard(_ pin: YapSpacePin) -> some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 10) {
                YapSpaceSectionHeader("Privacy & Snapshots")
                if access == .group {
                    Toggle("Keep in group", isOn: Binding(get: { pin.keepsInGroup }, set: { on in change { $0.keepsInGroup = on } }))
                        .accessibilityIdentifier("pin_keep")
                }
                Toggle("View only", isOn: Binding(get: { pin.isViewOnly }, set: { on in change { $0.isViewOnly = on } }))
                    .accessibilityIdentifier("pin_view_only")
                Toggle("Hide from snapshots", isOn: Binding(get: { pin.hidesFromSnapshots }, set: { on in change { $0.hidesFromSnapshots = on } }))
                    .accessibilityIdentifier("pin_hide")
                Text(access == .group
                    ? "Without “Keep in group” it’s gone for the others while you’re away. What’s view only is just an outline in a snapshot."
                    : "What’s view only is just an outline in a snapshot.")
                    .font(.yap(12, .regular, relativeTo: .caption1, limit: 2))
                    .foregroundStyle(YapEditorialPalette.ink2)
            }
        }
    }

    private func positionCard(_ pin: YapSpacePin) -> some View {
        YapSpaceStudioCard {
            DisclosureGroup("Fine-Tune Position") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Snap To", selection: Binding(get: { pin.surface }, set: { surface in
                        let space = spaces.contents.rooms.first { $0.dimensions.contains { $0.id == spaces.opened } }?.space
                        let place = YapSpacePlacement.next(
                            pin.content, on: surface, in: space?.surfaces ?? [], beside: spaces.pins.filter { $0.surface == surface }.count, around: space?.objects ?? [])
                        (start, turn, offset) = (place, 0, .init())
                        change { ($0.surface, $0.place) = (surface, place.scaled(to: $0.place.scale)) }
                    })) { ForEach(YapSpaceSurface.allCases, id: \.self) { Text($0.label).tag($0) } }
                    .pickerStyle(.segmented)

                    slider("Size", $scale, 0.3...3)
                    slider("Turn", $turn, -180...180)
                    slider("Left and Right", $offset.x, -1.5...1.5)
                    slider("Up and Down", $offset.y, -1...1)
                    slider("Near and Far", $offset.z, -1.5...1.5)
                }
                .padding(.top, 10)
            }
            .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.5))
            .tint(YapEditorialPalette.ink)
        }
    }

    private func metadataCard(_ pin: YapSpacePin) -> some View {
        YapSpaceStudioCard {
            VStack(spacing: 8) {
                LabeledContent("Put up by", value: spaces.authorName(of: pin))
                Divider().opacity(0.3)
                LabeledContent("When", value: pin.createdAt.formatted(date: .abbreviated, time: .shortened))
            }
            .font(.yap(14, .regular, relativeTo: .subheadline, limit: 1.5))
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

    private func swapPhoto(_ item: PhotosPickerItem?) {
        guard let item, isMine else { return }
        isBusy = true
        Task {
            let raw = try? await item.loadTransferable(type: Data.self)
            let shaped = await Task.detached(priority: .userInitiated) { raw.flatMap { YapSpacePicture.forPin($0) } }.value
            isBusy = false
            guard !spaces.isLocked, let shaped, let asset = spaces.attempt({ try $0.keep(shaped, .jpeg) }) else { return }
            change { $0.content = .image(asset) }
        }
    }

    private func swapSticker(_ item: PhotosPickerItem?) {
        guard let item, isMine else { return }
        isBusy = true
        Task {
            let raw = try? await item.loadTransferable(type: Data.self)
            let shaped = await Task.detached(priority: .userInitiated) { raw.flatMap { YapSpacePicture.forSticker($0) } }.value
            isBusy = false
            guard !spaces.isLocked, let shaped, let asset = spaces.attempt({ try $0.keep(shaped, .png) }) else { return }
            change { $0.content = .sticker(asset) }
        }
    }

    private func swapModel(_ result: Result<URL, Error>) {
        guard isMine, case .success(let url) = result, let format = YapSpaceAsset.Format(fileExtension: url.pathExtension), format.isModel else { return }
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
        guard size <= format.maxBytes else { return spaces.problem = YapSpaceWords.problem(YapSpaces.Failure.tooLarge) }
        guard let data = try? Data(contentsOf: url), let asset = spaces.attempt({ try $0.keep(data, format) }) else { return }
        change { $0.content = .model(asset) }
    }

    private func commitTextChanges() {
        guard let shown, isMine else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var nextContent = shown.content
        if case .note(let oldText) = shown.content {
            let cleanNote = String(noteText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(YapSpacePin.noteLimit))
            if !cleanNote.isEmpty, cleanNote != oldText {
                nextContent = .note(cleanNote)
            }
        }
        let nextStyle: YapSpacePinStyle? = style.isDefault ? nil : style
        if cleanTitle != shown.title || nextContent != shown.content || nextStyle != shown.style {
            change {
                $0.title = cleanTitle
                $0.content = nextContent
                $0.style = nextStyle
            }
        }
    }

    private func remove() {
        guard let opened = spaces.opened else { return }
        spaces.attempt { try $0.removePin(pin, in: opened) }
        dismiss()
    }

    private func finish() {
        commitTextChanges()
        dismiss()
    }
}

// MARK: - Shared Studio Previews & Style Controls

private struct YapSpaceStudioCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(YapEditorialPalette.ink.opacity(0.08), lineWidth: 0.75)
            }
    }
}

private struct YapSpaceSectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.4))
            .foregroundStyle(YapEditorialPalette.ink2)
            .textCase(.uppercase)
            .tracking(0.5)
    }
}

private struct YapSpaceEmptyMediaPickerCard: View {
    let symbol: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(YapEditorialPalette.ink)
            Text(title)
                .font(.yap(16, .semibold, relativeTo: .headline, limit: 1.5))
                .foregroundStyle(YapEditorialPalette.ink)
            Text(subtitle)
                .font(.yap(13, .regular, relativeTo: .footnote, limit: 2))
                .foregroundStyle(YapEditorialPalette.ink2)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity)
        .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(YapEditorialPalette.ink.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
        }
    }
}

/// Live WYSIWYG preview rendered with the exact same CoreGraphics `YapSpacePaper.note` engine used in 3D AR.
private struct YapSpaceNotePreviewCard: View {
    let text: String
    let title: String
    let style: YapSpacePinStyle

    var body: some View {
        let ratio = CGFloat(style.aspect.noteSize.x / max(style.aspect.noteSize.y, 0.01))
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.13, blue: 0.16), Color(red: 0.08, green: 0.085, blue: 0.11)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            if let cg = YapSpacePaper.note(text, title: title, style: style) {
                Image(decorative: cg, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(ratio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.38), radius: 14, y: 8)
                    .padding(18)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 204)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.75)
        }
        .accessibilityElement()
        .accessibilityLabel("Note preview, \(style.paper.label) paper, \(style.font.label) font")
    }
}

private struct YapSpaceNoteStyleControls: View {
    @Binding var style: YapSpacePinStyle

    private let sizeSteps: [(label: String, value: Float)] = [
        ("S", 0.78), ("M", 1.0), ("L", 1.24), ("XL", 1.48)
    ]

    var body: some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 16) {
                // Paper palette
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Paper")
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(YapSpacePinStyle.Paper.allCases) { paper in
                                let selected = style.paper == paper
                                Button {
                                    YapHaptics.light()
                                    style.paper = paper
                                } label: {
                                    VStack(spacing: 5) {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color(uiColor: UIColor(rgb: paper.backgroundRGB, alpha: paper.isTranslucent ? 0.65 : 1)))
                                            .frame(width: 52, height: 36)
                                            .overlay {
                                                Text("Aa")
                                                    .font(.system(size: 13, weight: .bold))
                                                    .foregroundStyle(Color(uiColor: UIColor(rgb: paper.inkRGB)))
                                            }
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .strokeBorder(
                                                        selected ? Color(uiColor: UIColor(rgb: style.resolvedAccent)) : YapEditorialPalette.ink.opacity(0.18),
                                                        lineWidth: selected ? 2.5 : 0.75
                                                    )
                                            }
                                        Text(paper.label)
                                            .font(.yap(11, selected ? .semibold : .regular, relativeTo: .caption2, limit: 1.3))
                                            .foregroundStyle(selected ? YapEditorialPalette.ink : YapEditorialPalette.ink2)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("pin_paper_\(paper.rawValue)")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .scrollIndicators(.hidden)
                }

                // Font style
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Font")
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(YapSpacePinStyle.FontStyle.allCases) { font in
                                let selected = style.font == font
                                Button {
                                    YapHaptics.light()
                                    style.font = font
                                } label: {
                                    Text(font.label)
                                        .font(previewFont(for: font))
                                        .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                        .padding(.horizontal, 13)
                                        .frame(minHeight: 34)
                                        .background(
                                            selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("pin_font_\(font.rawValue)")
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                // Decoration / layout
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Style")
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(YapSpacePinStyle.Decoration.allCases) { dec in
                                let selected = style.decoration == dec
                                Button {
                                    YapHaptics.light()
                                    style.decoration = dec
                                } label: {
                                    Label(dec.label, systemImage: dec.symbol)
                                        .labelStyle(YapSpaceTightLabel())
                                        .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                                        .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                        .padding(.horizontal, 11)
                                        .frame(minHeight: 34)
                                        .background(
                                            selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("pin_decoration_\(dec.rawValue)")
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                // Card shape / aspect
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Shape")
                    HStack(spacing: 8) {
                        ForEach(YapSpacePinStyle.Aspect.allCases) { aspect in
                            let selected = style.aspect == aspect
                            Button {
                                YapHaptics.light()
                                style.aspect = aspect
                            } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: aspect.symbol).font(.system(size: 14, weight: .semibold))
                                    Text(aspect.label).font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.3))
                                }
                                .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 46)
                                .background(
                                    selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("pin_aspect_\(aspect.rawValue)")
                        }
                    }
                }

                // Alignment + Text Size
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        YapSpaceSectionHeader("Align")
                        HStack(spacing: 6) {
                            ForEach(YapSpacePinStyle.Alignment.allCases) { align in
                                let selected = style.alignment == align
                                Button {
                                    YapHaptics.light()
                                    style.alignment = align
                                } label: {
                                    Image(systemName: align.symbol)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                        .frame(width: 34, height: 34)
                                        .background(
                                            selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(align.label)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        YapSpaceSectionHeader("Text Size")
                        HStack(spacing: 6) {
                            ForEach(sizeSteps, id: \.label) { step in
                                let selected = abs(style.textScale - step.value) < 0.09
                                Button {
                                    YapHaptics.light()
                                    style.textScale = step.value
                                } label: {
                                    Text(step.label)
                                        .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                                        .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 34)
                                        .background(
                                            selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // Accent swatches
                YapSpaceAccentSwatchPicker(accent: $style.accent, title: "Accent Color")
            }
        }
    }

    private func previewFont(for style: YapSpacePinStyle.FontStyle) -> Font {
        switch style {
        case .sans: return .system(size: 13, weight: .semibold, design: .default)
        case .serif: return .system(size: 13, weight: .semibold, design: .serif)
        case .mono: return .system(size: 12, weight: .semibold, design: .monospaced)
        case .handwritten: return .custom("MarkerFelt-Wide", size: 13)
        case .rounded: return .system(size: 13, weight: .semibold, design: .rounded)
        }
    }
}

private struct YapSpacePresetPreviewCard: View {
    let preset: YapSpacePreset
    let title: String
    let style: YapSpacePinStyle

    var body: some View {
        let rgb = style.accent ?? preset.rgb
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.13, blue: 0.16), Color(red: 0.08, green: 0.085, blue: 0.11)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            VStack(spacing: 10) {
                Image(systemName: preset.symbol)
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(Color(uiColor: UIColor(rgb: rgb)))
                    .shadow(
                        color: style.finish == .glow ? Color(uiColor: UIColor(rgb: rgb)).opacity(0.85) : .black.opacity(0.4),
                        radius: style.finish == .glow ? 20 : 10,
                        y: style.finish == .glow ? 0 : 6
                    )
                HStack(spacing: 6) {
                    Text(title.isEmpty ? preset.label : title)
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.4))
                        .foregroundStyle(.white)
                    Text("· \(style.finish.label)")
                        .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.4))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(.white.opacity(0.1), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct YapSpacePresetStyleControls: View {
    @Binding var preset: YapSpacePreset
    @Binding var style: YapSpacePinStyle

    var body: some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Shape")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                        ForEach(YapSpacePreset.allCases) { item in
                            let selected = preset == item
                            Button {
                                YapHaptics.light()
                                preset = item
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: item.symbol)
                                        .font(.system(size: 20, weight: .medium))
                                        .foregroundStyle(Color(uiColor: UIColor(rgb: selected ? (style.accent ?? item.rgb) : item.rgb)))
                                    Text(item.label)
                                        .font(.yap(11, selected ? .semibold : .regular, relativeTo: .caption2, limit: 1.3))
                                        .foregroundStyle(YapEditorialPalette.ink)
                                }
                                .frame(maxWidth: .infinity, minHeight: 58)
                                .background(YapEditorialPalette.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(selected ? YapEditorialPalette.ink : .clear, lineWidth: 2)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.label)
                            .accessibilityIdentifier("pin_preset_\(item.rawValue)")
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Finish")
                    HStack(spacing: 8) {
                        ForEach(YapSpacePinStyle.ObjectFinish.allCases) { finish in
                            let selected = style.finish == finish
                            Button {
                                YapHaptics.light()
                                style.finish = finish
                            } label: {
                                Text(finish.label)
                                    .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                                    .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 34)
                                    .background(
                                        selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                YapSpaceAccentSwatchPicker(accent: $style.accent, title: "Color", allowReset: true)
            }
        }
    }
}

private struct YapSpaceMediaFramePreview: View {
    let image: UIImage?
    let title: String
    let style: YapSpacePinStyle
    let isVideo: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.13, blue: 0.16), Color(red: 0.08, green: 0.085, blue: 0.11)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            framedMedia
                .padding(18)
                .shadow(color: .black.opacity(0.45), radius: 14, y: 8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 204)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private var mediaContent: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(red: 0.18, green: 0.2, blue: 0.25))
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        Image(systemName: isVideo ? "film" : "photo")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.white.opacity(0.5))
                    }
            }
            if isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 6)
            }
        }
    }

    @ViewBuilder
    private var framedMedia: some View {
        switch style.frame {
        case .none:
            mediaContent
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .polaroid:
            VStack(spacing: 8) {
                mediaContent
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                Text(title.isEmpty ? " " : title)
                    .font(.custom("MarkerFelt-Wide", size: 13))
                    .foregroundStyle(Color(uiColor: UIColor(rgb: style.accent ?? 0x262629)))
                    .lineLimit(1)
                    .frame(minHeight: 18)
            }
            .padding(.top, 10)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .background(Color(uiColor: UIColor(rgb: 0xFAF8F3)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        case .gallery:
            mediaContent
                .padding(10)
                .background(Color(uiColor: UIColor(rgb: 0xF7F5F0)), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        case .darkFrame:
            mediaContent
                .padding(8)
                .background(Color(uiColor: UIColor(rgb: 0x18191D)), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1) }
        case .glass:
            mediaContent
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(uiColor: UIColor(rgb: style.accent ?? 0xFFFFFF)).opacity(0.45), lineWidth: 1)
                }
        }
    }
}

private struct YapSpaceMediaFrameControls: View {
    @Binding var style: YapSpacePinStyle

    var body: some View {
        YapSpaceStudioCard {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    YapSpaceSectionHeader("Frame")
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(YapSpacePinStyle.MediaFrame.allCases) { frame in
                                let selected = style.frame == frame
                                Button {
                                    YapHaptics.light()
                                    style.frame = frame
                                } label: {
                                    Label(frame.label, systemImage: frame.symbol)
                                        .labelStyle(YapSpaceTightLabel())
                                        .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                                        .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 36)
                                        .background(
                                            selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                if style.frame == .polaroid || style.frame == .glass {
                    YapSpaceAccentSwatchPicker(
                        accent: $style.accent,
                        title: style.frame == .polaroid ? "Caption Ink" : "Glass Tint",
                        allowReset: true
                    )
                }
            }
        }
    }
}

private struct YapSpaceStickerPreview: View {
    let image: UIImage
    let outlined: Bool

    var body: some View {
        let rendered: UIImage = {
            if outlined, let cg = image.cgImage, let out = YapSpacePaper.outlinedSticker(cg) {
                return UIImage(cgImage: out)
            }
            return image
        }()
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.14, green: 0.15, blue: 0.18), Color(red: 0.09, green: 0.10, blue: 0.12)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Image(uiImage: rendered)
                .resizable()
                .scaledToFit()
                .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
                .padding(20)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 184)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct YapSpaceAccentSwatchPicker: View {
    @Binding var accent: UInt32?
    let title: String
    var allowReset: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            YapSpaceSectionHeader(title)
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    if allowReset {
                        let isDefault = accent == nil
                        Button {
                            YapHaptics.light()
                            accent = nil
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(YapEditorialPalette.ink)
                                .frame(width: 28, height: 28)
                                .background(YapEditorialPalette.control, in: Circle())
                                .overlay {
                                    Circle().strokeBorder(isDefault ? YapEditorialPalette.ink : .clear, lineWidth: 2)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Default color")
                    }
                    ForEach(YapSpacePinStyle.swatches) { swatch in
                        let selected = (accent ?? (allowReset ? nil : 0xFF5A1F)) == swatch.rgb
                        Button {
                            YapHaptics.light()
                            accent = swatch.rgb
                        } label: {
                            Circle()
                                .fill(Color(uiColor: UIColor(rgb: swatch.rgb)))
                                .frame(width: 28, height: 28)
                                .overlay {
                                    Circle().strokeBorder(YapEditorialPalette.ink.opacity(0.18), lineWidth: 0.75)
                                }
                                .overlay {
                                    if selected {
                                        Circle()
                                            .strokeBorder(YapEditorialPalette.ink, lineWidth: 2.5)
                                            .padding(-3)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                        .accessibilityLabel(swatch.name)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
        }
    }
}

private struct YapSpaceSizeSelector: View {
    @Binding var scale: Float

    private let presets: [(label: String, value: Float)] = [
        ("Small", 0.72), ("Normal", 1.0), ("Large", 1.38), ("XL", 1.8)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            YapSpaceSectionHeader("Initial Size")
            HStack(spacing: 8) {
                ForEach(presets, id: \.label) { item in
                    let selected = abs(scale - item.value) < 0.1
                    Button {
                        YapHaptics.light()
                        scale = item.value
                    } label: {
                        Text(item.label)
                            .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.3))
                            .foregroundStyle(selected ? YapEditorialPalette.canvas : YapEditorialPalette.ink)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 34)
                            .background(
                                selected ? AnyShapeStyle(YapEditorialPalette.ink) : AnyShapeStyle(YapEditorialPalette.control),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
