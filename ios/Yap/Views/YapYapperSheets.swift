import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

// The pages and sheets behind My Yapper ID. All of them are taken down when Privacy Lock comes on.

// MARK: - Editing

struct YapYapperEditView: View {
    @ObservedObject var yapper: YapperModel
    /// The saved lock, asked before the camera opens and before a photo is taken in.
    let isLocked: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tagline = ""
    @State private var monogram = ""
    @State private var color = 0
    @State private var photoWork: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    YapYapperPhotoButton(
                        yapper: yapper, isLocked: isLocked, work: $photoWork, hasPhoto: hasPhoto,
                        onPick: { await yapper.draft(photo: $0) }, onRemove: { yapper.draftNoPhoto() }
                    ) { face }
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                } footer: {
                    Text("Your photo goes to your own devices, and is never in your card or its code.")
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                }
                Section {
                    TextField("Name", text: $name).accessibilityIdentifier("yapper_edit_name")
                    TextField("A line about you (optional)", text: $tagline).accessibilityIdentifier("yapper_edit_tagline")
                    TextField("Monogram", text: $monogram).textInputAutocapitalization(.characters)
                } footer: {
                    Text("Contacts see this the next time you give them your card.")
                }
                Section("Colour") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 44)), count: 4), spacing: 8) {
                        ForEach(YapperCard.palette.indices, id: \.self) { index in
                            Button { color = index } label: {
                                Circle()
                                    .fill(YapperCard.tint(index))
                                    .frame(width: 32, height: 32)
                                    .overlay { if color == index { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white) } }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Colour \(index + 1)")
                            .accessibilityAddTraits(color == index ? .isSelected : [])
                        }
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Edit Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { if await yapper.edit(name: name, tagline: tagline, color: color, monogram: monogram) { dismiss() } }
                    }
                    .disabled(yapper.isSaving || YapperName.name(name).isEmpty)
                    .accessibilityIdentifier("yapper_edit_save")
                }
            }
        }
        .onAppear {
            guard let card = yapper.snapshot.card else { return }
            (name, tagline, monogram, color) = (card.name, card.tagline, card.monogram, card.color)
            yapper.dropDraft()
        }
        .onDisappear { photoWork?.cancel() }
    }

    private var hasPhoto: Bool { yapper.draft.map { $0.picture != nil } ?? (yapper.snapshot.avatar?.hash != nil) }

    /// As it will be once it is saved.
    @ViewBuilder private var face: some View {
        if let card = yapper.snapshot.card, yapper.draft == nil, hasPhoto {
            YapYapperAvatarView(yapper: yapper, card: card, avatar: yapper.snapshot.avatar, size: 96)
        } else {
            let typed = YapperName.monogram(monogram)
            YapYapperFace(
                monogram: YapYapperMonogram(text: typed.isEmpty ? YapperName.initials(of: name) : typed, color: color, size: 96),
                picture: yapper.draftPicture)
        }
    }
}

/// A photo to tap: choose one, take one, or remove the one there is.
struct YapYapperPhotoButton<Face: View>: View {
    @ObservedObject var yapper: YapperModel
    /// The saved lock, read every time: before a picker opens, and before what it gives is taken in.
    let isLocked: () -> Bool
    /// What is being taken in. The page has it and ends it when it goes: this is a row of a form, which
    /// also disappears when it is scrolled away, and a photo that is still coming from iCloud must not.
    @Binding var work: Task<Void, Never>?
    let hasPhoto: Bool
    let onPick: (Data) async -> Void
    let onRemove: () -> Void
    @ViewBuilder var face: Face
    @State private var isAsking = false
    @State private var isChoosing = false
    @State private var isTaking = false
    @State private var isCameraDenied = false
    @State private var picked: PhotosPickerItem?

    var body: some View {
        Button { if !isLocked() { isAsking = true } } label: {
            VStack(spacing: 8) {
                face
                Text(hasPhoto ? "Change Photo" : "Add Photo").font(.footnote.weight(.medium)).foregroundStyle(YapEditorialPalette.accent)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasPhoto ? "Change Photo" : "Add Photo")
        .accessibilityIdentifier("yapper_photo")
        .confirmationDialog("Photo", isPresented: $isAsking, titleVisibility: .hidden) {
            Button("Choose Photo") { if !isLocked() { isChoosing = true } }
            // The Simulator has no camera.
            if UIImagePickerController.isSourceTypeAvailable(.camera) { Button("Take Photo", action: openCamera) }
            if hasPhoto { Button("Remove Photo", role: .destructive) { if !isLocked() { onRemove() } } }
        }
        // The system's picker runs outside of Yap and hands over the one photo: there is no permission to ask for.
        .photosPicker(isPresented: $isChoosing, selection: $picked, matching: .images, preferredItemEncoding: .current)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            // Empty again, or the same photo could not be picked twice in a row.
            picked = nil
            take { try? await item.loadTransferable(type: YapYapperPickedPhoto.self)?.data }
        }
        .fullScreenCover(isPresented: $isTaking) {
            YapYapperSelfie(isLocked: isLocked) { photo in
                isTaking = false
                if let photo { take { photo } }
            }
        }
        .alert("Camera Access Is Off", isPresented: $isCameraDenied) {
            Button("OK", role: .cancel) {}
        } message: { Text("Allow the camera for Yap in Settings, or choose a photo instead.") }
        .onChange(of: yapper.isLocked) { _, locked in
            guard locked else { return }
            work?.cancel()
            isAsking = false
            isChoosing = false
            isTaking = false
        }
    }

    private func take(_ load: @escaping () async -> Data?) {
        work?.cancel()
        work = Task { @MainActor in
            // Locked, not even a copy of it is made.
            guard !Task.isCancelled, !isLocked() else { return }
            // What cannot be read ends up as nothing, which the page says is not a picture.
            let data = await load() ?? Data()
            guard !Task.isCancelled, !isLocked() else { return }
            await onPick(data)
        }
    }

    private func openCamera() {
        guard !isLocked() else { return }
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video) else { return isCameraDenied = true }
            // The question may have taken a while.
            if !isLocked() { isTaking = true }
        }
    }
}

/// One that is too large is not read.
private struct YapYapperPickedPhoto: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let file = try FileHandle(forReadingFrom: received.file)
            defer { try? file.close() }
            return YapYapperPickedPhoto(data: try file.read(upToCount: YapperPhoto.maxSourceBytes + 1) ?? Data())
        }
    }
}

/// A picture of whoever holds the iPhone. It is handed on in memory, and not put in the photo library.
private struct YapYapperSelfie: View {
    /// Asked before the camera is opened, and once more at the shutter.
    let isLocked: () -> Bool
    /// Nil when it was cancelled.
    let onDone: (Data?) -> Void
    @StateObject private var camera = Camera()

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ZStack {
                if !isLocked() { Preview(camera: camera) }
            }
            // What the camera sees, and in the ring what is kept of it.
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay { Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1.5).padding(8) }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel") { onDone(nil) }.frame(minWidth: 72, minHeight: 44)
                Spacer()
                Button {
                    guard !isLocked() else { return onDone(nil) }
                    camera.shoot(unless: isLocked) { onDone(isLocked() ? nil : $0) }
                } label: {
                    Circle().fill(.white).frame(width: 66, height: 66).padding(5).overlay { Circle().strokeBorder(.white, lineWidth: 3) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Take Photo")
                Spacer()
                Button { camera.flip() } label: { Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title3) }
                    .frame(minWidth: 72, minHeight: 44)
                    .accessibilityLabel("Switch Camera")
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .background(Color.black.ignoresSafeArea())
    }

    /// The system's own, without its buttons: those would take a picture without asking about the lock.
    @MainActor
    final class Camera: NSObject, ObservableObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        fileprivate weak var picker: UIImagePickerController?
        private var onPhoto: ((Data?) -> Void)?
        private var isLocked: () -> Bool = { true }

        func shoot(unless isLocked: @escaping () -> Bool, _ onPhoto: @escaping (Data?) -> Void) {
            guard let picker, self.onPhoto == nil else { return }
            self.isLocked = isLocked
            self.onPhoto = onPhoto
            picker.takePicture()
        }

        func flip() {
            guard let picker else { return }
            let other: UIImagePickerController.CameraDevice = picker.cameraDevice == .front ? .rear : .front
            if UIImagePickerController.isCameraDeviceAvailable(other) { picker.cameraDevice = other }
        }

        func imagePickerController(
            _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            guard let onPhoto else { return }
            self.onPhoto = nil
            // The shutter takes a moment, and the lock may have come on: then nothing is made of it.
            guard !isLocked() else { return onPhoto(nil) }
            onPhoto((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.95) ?? Data())
        }
    }

    private struct Preview: UIViewControllerRepresentable {
        let camera: Camera

        func makeUIViewController(context: Context) -> UIImagePickerController {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.showsCameraControls = false
            if UIImagePickerController.isCameraDeviceAvailable(.front) { picker.cameraDevice = .front }
            picker.delegate = camera
            camera.picker = picker
            return picker
        }

        func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}
    }
}

// MARK: - Recovery

struct YapYapperKitView: View {
    @ObservedObject var yapper: YapperModel
    /// "Restore from a Recovery Kit…": the same row holds both. Nil where there is nothing to restore over.
    var onRestore: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var kit: Data?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if kit == nil {
                        TextField("Passphrase", text: $passphrase)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .accessibilityIdentifier("yapper_kit_passphrase")
                        Button("Suggest Another") { passphrase = YapperRecovery.suggestedPassphrase() }
                            .accessibilityIdentifier("yapper_kit_suggest")
                    } else {
                        Text(passphrase).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                    }
                } header: {
                    Text("1 Passphrase")
                } footer: {
                    Text(kit == nil
                        ? "Write it down, or type your own: \(YapperRecovery.minPassphraseLength) characters or more. Nobody can open the kit without it, and that includes you."
                        : "Keep it somewhere else.")
                }
                Section {
                    if let kit {
                        ShareLink(
                            item: YapYapperKitPage(kit: kit, name: yapper.snapshot.card?.name ?? ""),
                            preview: SharePreview("Yapper ID Recovery Kit", image: Image(systemName: "doc.text"))
                        ) { Label("Save or Print the Kit", systemImage: "printer") }
                            .accessibilityIdentifier("yapper_kit_share")
                        ShareLink(item: YapperRecovery.text(kit)) { Label("Send the Kit as Text", systemImage: "text.alignleft") }
                    } else {
                        Button(isWorking ? "Making It…" : "Make the Kit") { make() }
                            .disabled(isWorking || !YapperRecovery.isStrong(passphrase))
                            .accessibilityIdentifier("yapper_kit_make")
                    }
                } header: {
                    Text("2 Save the kit")
                } footer: {
                    Text(kit == nil
                        ? "A page with a code on it. It brings your Yapper ID back when every device is gone."
                        : "Keep it somewhere that isn’t this iPhone.")
                }
                if let onRestore, kit == nil {
                    Section {
                        Button("Restore from a Recovery Kit…") {
                            onRestore()
                            dismiss()
                        }
                        .accessibilityIdentifier("yapper_restore")
                    } footer: {
                        Text("Have a kit already? This replaces the ID on this iPhone. Your contacts stay.")
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Recovery Kit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // One is there to start with: most people keep it.
        .onAppear { if passphrase.isEmpty, !yapper.isLocked { passphrase = YapperRecovery.suggestedPassphrase() } }
        .onChange(of: yapper.isLocked) { _, locked in if locked { forget() } }
        .onDisappear(perform: forget)
    }

    private func forget() {
        passphrase = ""
        kit = nil
    }

    private func make() {
        isWorking = true
        let passphrase = passphrase
        Task {
            kit = await yapper.attemptSlowly { try $0.recoveryKit(passphrase: passphrase) }
            isWorking = false
        }
    }
}

struct YapYapperRestoreView: View {
    @ObservedObject var yapper: YapperModel
    let isLocked: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var kit: Data?
    @State private var passphrase = ""
    @State private var isScanning = false
    @State private var isImporting = false
    @State private var isWorking = false
    @State private var isNotAKit = false

    var body: some View {
        NavigationStack {
            Form {
                if kit == nil {
                    Section {
                        if isScanning {
                            YapYapperScanner(isLocked: isLocked) { take($0) }
                                .aspectRatio(1, contentMode: .fit)
                                .listRowInsets(EdgeInsets())
                        } else {
                            Button { isScanning = true } label: { Label("Scan the Code", systemImage: "qrcode.viewfinder") }
                        }
                        Button { isImporting = true } label: { Label("Choose a Text File", systemImage: "folder") }
                        PasteButton(payloadType: String.self) { texts in
                            let text = texts.first ?? ""
                            DispatchQueue.main.async { if !take(text) { isNotAKit = true } }
                        }
                        .accessibilityIdentifier("yapper_restore_paste")
                    } footer: {
                        Text(isNotAKit ? "That isn’t a recovery kit." : "Scan the code on the page you printed, or paste the kit’s text.")
                    }
                } else {
                    Section {
                        SecureField("Passphrase", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("yapper_restore_passphrase")
                        Button(isWorking ? "Opening It…" : "Restore") { restore() }
                            .disabled(isWorking || passphrase.isEmpty)
                            .accessibilityIdentifier("yapper_restore_go")
                    } footer: {
                        Text(yapper.snapshot.card == nil
                            ? "The passphrase you wrote down when you made the kit."
                            : "This replaces the ID on this iPhone. Your contacts stay.")
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Restore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.plainText, .text]) { result in
            guard case .success(let url) = result else { return }
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            let data = (try? FileHandle(forReadingFrom: url)).flatMap { file -> Data? in
                defer { try? file.close() }
                return try? file.read(upToCount: 16_384)
            } ?? Data()
            isNotAKit = !take(String(decoding: data, as: UTF8.self))
        }
        .onDisappear {
            passphrase = ""
            kit = nil
        }
    }

    private func take(_ text: String) -> Bool {
        guard let found = YapperRecovery.kit(inText: text) else { return false }
        kit = found
        isScanning = false
        isNotAKit = false
        return true
    }

    private func restore() {
        guard let kit else { return }
        isWorking = true
        let passphrase = passphrase
        Task {
            let done: Void? = await yapper.attemptSlowly { try $0.restore(kit: kit, passphrase: passphrase) }
            isWorking = false
            if done != nil { dismiss() }
        }
    }
}

// MARK: - The paired Mac

/// One ID on both. Asked for here, and approved at the Mac, with the same four digits on each.
struct YapYapperHandoffView: View {
    @ObservedObject var yapper: YapperModel
    let macs: [YapPairedMac]
    let isLocked: YapYapperLock
    /// "Create My Yapper ID", where neither has one. Nil where the setup is what opened this.
    var onCreate: (() -> Void)?
    /// The two are the same person now.
    let onSettled: (YapPairedMac) -> Void
    @Environment(\.dismiss) private var dismiss

    enum Step {
        case choosing
        case asking
        /// The Mac's card, or nil when it has none.
        case found(YapperCard?)
        case waiting(code: String)
        /// Another ID came than the one that was picked: nothing is taken in without a yes to this one.
        case received(YapperHandoffClient.Received, from: YapPairedMac)
        case done
    }

    @State private var step = Step.choosing
    @State private var mac: YapPairedMac?
    @State private var task: Task<Void, Never>?
    /// Of two IDs, the one to keep is this iPhone's.
    @State private var keepsMine = true
    /// The ID that was picked on the Mac, by its key. The very same one coming in was said yes to already.
    @State private var picked: Data?

    private var client: YapperHandoffClient {
        let lock = isLocked
        return YapperHandoffClient(vault: yapper.vault, isPrivacyLocked: { lock.isLocked })
    }

    private var macName: String {
        #if DEBUG && targetEnvironment(simulator)
        if mac == nil, YapYapperSamples.conflict != nil { return "Raj’s MacBook Pro" }
        #endif
        return mac?.macName ?? "your Mac"
    }

    private var isOver: Bool {
        if case .done = step { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch step {
                    case .choosing: choosing
                    case .asking: asking
                    case .found(let theirs): choices(theirs)
                    case .waiting(let code): waiting(code)
                    case .received(let received, let mac): confirming(received, mac)
                    case .done: over
                    }
                    if let problem = yapper.problem {
                        YapPeopleProblem(text: problem)
                        Button("Try Again") { restart() }.buttonStyle(YapMatteButtonStyle(height: 44))
                    }
                }
                .padding(.horizontal, YapEditorialPalette.margin)
                .padding(.vertical, 16)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .yapEditorialCanvas()
            .navigationTitle("One ID on Both Devices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: isOver ? .confirmationAction : .cancellationAction) {
                    Button(isOver ? "Done" : "Cancel") { dismiss() }.accessibilityIdentifier("yapper_handoff_close")
                }
            }
        }
        .onAppear(perform: restart)
        // The Mac takes its question back when the connection goes.
        .onDisappear { task?.cancel() }
        .onChange(of: yapper.isLocked) { _, locked in if locked { dismiss() } }
    }

    private func restart() {
        task?.cancel()
        yapper.problem = nil
        picked = nil
        step = .choosing
        #if DEBUG && targetEnvironment(simulator)
        if let sample = YapYapperSamples.conflict { return step = .found(sample) }
        #endif
        if macs.count == 1 { look(at: macs[0]) }
    }

    // MARK: What it says

    private func words(_ text: String) -> some View {
        Text(text).font(.yap(17, relativeTo: .body, limit: 2)).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var choosing: some View {
        if macs.isEmpty {
            words("Pair a Mac first. Then your Yapper ID is the same on both by itself.")
        } else {
            words("Which Mac?")
            VStack(spacing: 8) {
                ForEach(macs) { mac in
                    Button { look(at: mac) } label: { Text(mac.macName).frame(maxWidth: .infinity) }
                        .buttonStyle(YapMatteButtonStyle(height: 50))
                }
            }
        }
    }

    private var asking: some View {
        HStack(spacing: 12) {
            ProgressView()
            Text("Checking \(macName)…").font(.yap(17, relativeTo: .body, limit: 2))
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("yapper_handoff_asking")
    }

    /// One of the two, to look at and, where there are two, to pick.
    private func one(_ card: YapperCard, _ avatar: YapperAvatar?, _ place: String, isPicked: Bool?) -> some View {
        HStack(spacing: 12) {
            YapYapperAvatarView(yapper: yapper, card: card, avatar: avatar, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name).font(.yap(17, .semibold, relativeTo: .headline, limit: 1.6)).lineLimit(2)
                Text(place).font(.yap(13, relativeTo: .footnote, limit: 1.6)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            YapYapperBadgeView(badge: card.badge, size: 28)
            if let isPicked {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isPicked ? YapEditorialPalette.accent : Color.secondary.opacity(0.5))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .yapEditorialCard()
        .overlay {
            if isPicked == true {
                RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous)
                    .strokeBorder(YapEditorialPalette.accent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked == true ? .isSelected : [])
    }

    @ViewBuilder private func choices(_ theirs: YapperCard?) -> some View {
        let mine = yapper.snapshot.card
        if let mine, let theirs, mine.identityKey == theirs.identityKey {
            words("This iPhone and \(macName) already share your Yapper ID.")
            one(mine, yapper.snapshot.avatar, "On both", isPicked: nil)
            Button("Sync Contacts & Photos Now") { run { try await $0.merge(with: $1) } }
                .buttonStyle(YapCardActionStyle(isAccent: true))
                .accessibilityIdentifier("yapper_handoff_sync")
        } else if let mine, let theirs {
            words("You have two Yapper IDs. Pick the one to keep on both.")
            VStack(spacing: 10) {
                Button { keepsMine = true } label: { one(mine, yapper.snapshot.avatar, "On this iPhone", isPicked: keepsMine) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("yapper_handoff_mine")
                Button { keepsMine = false } label: { one(theirs, nil, "On \(macName)", isPicked: !keepsMine) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("yapper_handoff_theirs")
            }
            note("Your contacts stay. People who have the other card follow you when they next get your card.")
            Button("Keep \(keepsMine ? mine.name : theirs.name)") { keepsMine ? send() : fetch(theirs) }
                .buttonStyle(YapCardActionStyle(isAccent: true))
                .accessibilityIdentifier(keepsMine ? "yapper_handoff_send" : "yapper_handoff_fetch")
        } else if let mine {
            words("\(macName.prefix(1).uppercased() + macName.dropFirst()) has no Yapper ID yet.")
            one(mine, yapper.snapshot.avatar, "On this iPhone", isPicked: nil)
            Button("Put Mine on \(macName)") { send() }
                .buttonStyle(YapCardActionStyle(isAccent: true))
                .accessibilityIdentifier("yapper_handoff_send")
        } else if let theirs {
            words("\(macName.prefix(1).uppercased() + macName.dropFirst()) has a Yapper ID. This iPhone has none yet.")
            one(theirs, nil, "On \(macName)", isPicked: nil)
            Button("Use \(theirs.name) on This iPhone") { fetch(theirs) }
                .buttonStyle(YapCardActionStyle(isAccent: true))
                .accessibilityIdentifier("yapper_handoff_fetch")
        } else {
            words("Neither has a Yapper ID yet.")
            Button("Create My Yapper ID") {
                dismiss()
                onCreate?()
            }
            .buttonStyle(YapCardActionStyle(isAccent: true))
            .accessibilityIdentifier("yapper_handoff_create")
        }
    }

    private func waiting(_ code: String) -> some View {
        VStack(spacing: 14) {
            Text(code).font(.system(size: 64, weight: .semibold, design: .monospaced)).tracking(6)
                .minimumScaleFactor(0.6).lineLimit(1)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("yapper_handoff_code")
            Text("On \(macName), click Allow if it shows this number. Yap must be open there.")
                .font(.yap(16, relativeTo: .callout, limit: 2)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            ProgressView().padding(.top, 2)
            Button("Cancel") { restart() }.buttonStyle(YapMatteButtonStyle(height: 44)).padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    @ViewBuilder private func confirming(_ received: YapperHandoffClient.Received, _ mac: YapPairedMac) -> some View {
        words("\(mac.macName) sent another Yapper ID than the one you picked.")
        one(received.card, nil, "On \(mac.macName)", isPicked: nil)
        note(yapper.snapshot.card == nil ? "The same ID as on your Mac, and its contacts."
            : "This replaces the ID on this iPhone. Your contacts stay.")
        Button("Use \(received.card.name) on This iPhone") { accept(received, mac) }
            .buttonStyle(YapCardActionStyle(isAccent: true))
            .accessibilityIdentifier("yapper_handoff_accept")
    }

    private var over: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green).accessibilityHidden(true)
            Text("\(macName.prefix(1).uppercased() + macName.dropFirst()) and this iPhone now share one Yapper ID.")
                .font(.yap(17, .medium, relativeTo: .body, limit: 2)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("yapper_handoff_done")
    }

    // MARK: Doing it

    private func look(at mac: YapPairedMac) {
        self.mac = mac
        step = .asking
        let client = client
        task?.cancel()
        task = Task {
            // Two optionals: it could not be asked, or it has none.
            let found: YapperCard?? = await yapper.attemptSlowly { _ in try await client.status(of: mac) }
            guard !Task.isCancelled else { return }
            // The one that is here is the one that is kept, unless the other is picked.
            keepsMine = true
            step = found.map(Step.found) ?? .choosing
        }
    }

    private func run(_ work: @escaping @Sendable (YapperHandoffClient, YapPairedMac) async throws -> Void) {
        guard let mac else { return }
        step = .asking
        let client = client
        task?.cancel()
        task = Task {
            let done: Void? = await yapper.attemptSlowly { _ in try await work(client, mac) }
            // Also when the page was closed meanwhile: it was done.
            if done != nil { onSettled(mac) }
            guard !Task.isCancelled else { return }
            step = done == nil ? .choosing : .done
        }
    }

    private func send() {
        #if DEBUG && targetEnvironment(simulator)
        // There is no Mac to ask in a rehearsal: the page that waits for one is shown, and nothing is sent.
        if YapYapperSamples.conflict != nil { return step = .waiting(code: "4821") }
        #endif
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        run { client, _ in try await client.send(exchange) }
        step = .waiting(code: exchange.matchCode)
    }

    /// - Parameter theirs: the card that was picked. What comes is held against it.
    private func fetch(_ theirs: YapperCard) {
        #if DEBUG && targetEnvironment(simulator)
        if YapYapperSamples.conflict != nil { return step = .waiting(code: "4821") }
        #endif
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        picked = theirs.identityKey
        step = .waiting(code: exchange.matchCode)
        let client = client
        task?.cancel()
        task = Task {
            let received = await yapper.attemptSlowly { _ in try await client.fetch(exchange) }
            guard !Task.isCancelled else { return }
            guard let received else { return step = .choosing }
            // The one that was picked, approved at the Mac under the same four digits: there is nothing left
            // to ask. Any other is somebody the user has not seen yet.
            if Self.isPicked(received.card, picked) { accept(received, mac) } else { step = .received(received, from: mac) }
        }
    }

    /// Whether what came is the very ID that was picked, by its key and nothing else: a name can be anybody's.
    static func isPicked(_ card: YapperCard, _ picked: Data?) -> Bool { picked != nil && card.identityKey == picked }

    private func accept(_ received: YapperHandoffClient.Received, _ mac: YapPairedMac) {
        let client = client
        self.mac = mac
        guard yapper.attempt({ _ in try client.accept(received) }) != nil else { return step = .choosing }
        // So that the Mac knows who this iPhone was, and its contacts.
        run { try await $0.merge(with: $1) }
    }
}

struct YapYapperContactLine: View {
    let yapper: YapperModel
    let card: YapperCard
    /// Nil for one that is not on this iPhone.
    let avatar: YapperAvatar?

    var body: some View {
        HStack(spacing: 12) {
            YapYapperAvatarView(yapper: yapper, card: card, avatar: avatar)
            Text(card.name)
            Spacer()
            YapYapperBadgeView(badge: card.badge, size: 26)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - One contact

struct YapYapperContactView: View {
    @ObservedObject var yapper: YapperModel
    @ObservedObject var people: YapPeopleModel
    let contactID: String
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isRemoving = false
    @State private var photoWork: Task<Void, Never>?

    private var contact: YapperContact? { yapper.snapshot.book.contact(contactID) }
    /// By what is saved too, and by the voices: this page names a person in People & Voices.
    private var isLocked: Bool { yapper.isLocked || people.isLocked || model.settings.privacyLockEnabled }

    var body: some View {
        Group {
            if isLocked {
                YapYapperLockedView(isHolding: yapper.isHolding)
            } else if let contact {
                page(contact)
            } else {
                ContentUnavailableView("Not a Contact Any More", systemImage: "person.slash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { people.reload() }
    }

    private func page(_ contact: YapperContact) -> some View {
        form(contact).onDisappear { photoWork?.cancel() }
    }

    private func form(_ contact: YapperContact) -> some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    YapYapperPhotoButton(
                        yapper: yapper, isLocked: { model.yapperLock.isLocked }, work: $photoWork, hasPhoto: contact.avatar?.hash != nil,
                        onPick: { await yapper.setPhoto($0, ofContact: contact.id) },
                        onRemove: { Task { await yapper.setPhoto(nil, ofContact: contact.id) } }
                    ) { YapYapperAvatarView(yapper: yapper, card: contact.card, avatar: contact.avatar, size: 64) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(contact.name).font(.title3.bold())
                        if !contact.card.tagline.isEmpty { Text(contact.card.tagline).font(.subheadline).foregroundStyle(.secondary) }
                        Text(contact.trust.label).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("yapper_contact_trust")
                    }
                    Spacer(minLength: 0)
                    YapYapperBadgeView(badge: contact.card.badge, size: 38)
                }
                if let problem = yapper.problem { YapPeopleProblem(text: problem) }
            } footer: {
                Text("The photo is your own for them. They aren’t told, and it stays on your devices.")
            }
            Section {
                Button { model.chats.show(contact.id) } label: { Label("Message", systemImage: "bubble.left") }
                    .accessibilityIdentifier("yapper_message")
            }
            if let code = try? yapper.vault.safetyCode(with: contact) {
                Section {
                    Text(code).font(.title3.monospaced()).frame(maxWidth: .infinity).textSelection(.enabled)
                        .accessibilityIdentifier("yapper_safety_code")
                    if contact.trust == .verifiedInPerson {
                        Button("It Doesn’t Match Any More", role: .destructive) { verify(contact, false) }
                    } else {
                        Button("It’s the Same on Their Screen") { verify(contact, true) }.accessibilityIdentifier("yapper_verify")
                    }
                } header: {
                    Text("Safety Code")
                } footer: {
                    Text("Open each other’s contact side by side. The same numbers on both mean that nobody is in between.")
                }
            }
            Section {
                let linked = people.contents.people.first { $0.linkedYapperID.map(contact.allIDs.contains) == true }
                let suggested = linked == nil ? suggested(for: contact) : nil
                // Nobody until the user says who: the one that is suggested is offered below, and can be chosen here.
                Picker("Person", selection: Binding(get: { linked?.id }, set: { id in link(contact, to: id) })) {
                    Text("Nobody").tag(String?.none)
                    ForEach(people.contents.people.filter { $0.profileID != nil }) { Text($0.name).tag(String?.some($0.id)) }
                }
                .accessibilityIdentifier("yapper_link_person")
                if let suggested {
                    HStack {
                        Text("Suggested: \(suggested.name)").foregroundStyle(.secondary)
                        Spacer()
                        Button("Link") { link(contact, to: suggested.id) }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("yapper_link_suggested")
                        Button("Not Them") { dismissSuggestion(suggested, contact) }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("People & Voices")
            } footer: {
                Text("Says whose voice in your meetings this is. It syncs to your own devices, sealed, and to nobody else.")
            }
            Section {
                Button("Remove \(contact.name)", role: .destructive) { isRemoving = true }
                    .confirmationDialog("Remove \(contact.name)?", isPresented: $isRemoving, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) {
                            people.unlink(contact, in: yapper)
                            yapper.attempt { try $0.changeBook { $0.remove(contact.id) } }
                            dismiss()
                        }
                    } message: {
                        Text("They aren’t told.")
                    }
            }
        }
        .navigationTitle(contact.name)
    }

    /// `contact` as it was drawn: the page may have been opened with an ID they no longer have.
    private func verify(_ contact: YapperContact, _ isSame: Bool) {
        yapper.attempt { try $0.changeBook { try $0.setVerified(isSame, contact.id) } }
    }

    private func link(_ contact: YapperContact, to id: String?) {
        if let id, let person = people.contents.people.first(where: { $0.id == id }) {
            people.link(person, to: contact, in: yapper)
        } else {
            people.unlink(contact, in: yapper)
        }
    }

    /// Somebody with their name, whom the user has not said no to.
    private func suggested(for contact: YapperContact) -> YapPersonSummary? {
        guard let id = people.suggestions(in: yapper.snapshot.book).first(where: { $0.contactID == contact.id })?.personID else { return nil }
        return people.contents.people.first { $0.id == id }
    }

    private func dismissSuggestion(_ person: YapPersonSummary, _ contact: YapperContact) {
        people.dismiss(YapPeopleContactMatch.Suggestion(personID: person.id, contactID: contact.id))
    }
}

// MARK: - A team

struct YapYapperTeamView: View {
    @ObservedObject var yapper: YapperModel
    /// Nil makes a new one.
    let team: YapperTeam?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members = Set<String>()

    var body: some View {
        if yapper.isLocked {
            YapYapperLockedView(isHolding: yapper.isHolding)
        } else if team == nil {
            NavigationStack {
                form.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            }
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section { TextField("Name", text: $name).accessibilityIdentifier("yapper_team_name") }
            Section("Who’s in It") {
                ForEach(yapper.snapshot.book.sorted) { contact in
                    Button {
                        if members.remove(contact.id) == nil { members.insert(contact.id) }
                    } label: {
                        HStack {
                            YapYapperContactLine(yapper: yapper, card: contact.card, avatar: contact.avatar)
                            Image(systemName: members.contains(contact.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(members.contains(contact.id) ? YapEditorialPalette.accent : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(members.contains(contact.id) ? .isSelected : [])
                }
            }
            if let team {
                Section {
                    Button("Delete Team", role: .destructive) {
                        yapper.attempt { try $0.changeBook { $0.removeTeam(team.id) } }
                        dismiss()
                    }
                }
            }
            if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
        }
        .navigationTitle(team?.name ?? "New Team")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let saved = yapper.attempt { try $0.changeBook { try $0.saveTeam(team?.id, name: name, members: Array(members)) } }
                    if saved != nil { dismiss() }
                }
                .disabled(YapperName.name(name).isEmpty)
                .accessibilityIdentifier("yapper_team_save")
            }
        }
        .onAppear {
            guard name.isEmpty, let team else { return }
            name = team.name
            members = Set(team.members)
        }
    }
}
