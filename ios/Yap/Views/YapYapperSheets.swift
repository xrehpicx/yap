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
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var kit: Data?
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                if let kit {
                    Section {
                        ShareLink(
                            item: YapYapperKitPage(kit: kit, name: yapper.snapshot.card?.name ?? ""),
                            preview: SharePreview("Yapper ID Recovery Kit", image: Image(systemName: "doc.text"))
                        ) { Label("Print or Save the Kit", systemImage: "printer") }
                            .accessibilityIdentifier("yapper_kit_share")
                        ShareLink(item: YapperRecovery.text(kit)) { Label("Send the Kit as Text", systemImage: "text.alignleft") }
                    } header: {
                        Text("Your Kit Is Ready")
                    } footer: {
                        Text("Keep it somewhere that isn’t this iPhone, and the passphrase somewhere else again.")
                    }
                    Section("Passphrase") {
                        Text(passphrase).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                    }
                } else {
                    Section {
                        TextField("Passphrase", text: $passphrase)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .accessibilityIdentifier("yapper_kit_passphrase")
                        Button("Suggest One") { passphrase = YapperRecovery.suggestedPassphrase() }
                            .accessibilityIdentifier("yapper_kit_suggest")
                    } footer: {
                        Text("Write it down. Nobody can open the kit without it, and that includes you. \(YapperRecovery.minPassphraseLength) characters or more.")
                    }
                    Section {
                        Button(isWorking ? "Making It…" : "Make the Kit") { make() }
                            .disabled(isWorking || !YapperRecovery.isStrong(passphrase))
                            .accessibilityIdentifier("yapper_kit_make")
                    }
                }
                if let problem = yapper.problem { Section { YapPeopleProblem(text: problem) } }
            }
            .navigationTitle("Recovery Kit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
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
                            : "This replaces the ID on this iPhone. Your contacts stay, and people who have your current card follow you to the restored one.")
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
    /// The two are the same person now.
    let onSettled: (YapPairedMac) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Step {
        case choosing
        case asking
        /// The Mac's card, or nil when it has none.
        case found(YapperCard?)
        case waiting(code: String)
        case received(YapperHandoffClient.Received, from: YapPairedMac)
        case done
    }

    @State private var step = Step.choosing
    @State private var mac: YapPairedMac?
    @State private var task: Task<Void, Never>?

    private var client: YapperHandoffClient {
        let lock = isLocked
        return YapperHandoffClient(vault: yapper.vault, isPrivacyLocked: { lock.isLocked })
    }

    private var macName: String { mac?.macName ?? "Your Mac" }

    var body: some View {
        NavigationStack {
            Form {
                switch step {
                case .choosing:
                    Section("Which Mac?") {
                        ForEach(macs) { mac in Button(mac.macName) { look(at: mac) } }
                    }
                case .asking:
                    Section { HStack { ProgressView(); Text("Asking \(macName)…").padding(.leading, 6) } }
                case .found(let theirs): choices(theirs)
                case .waiting(let code):
                    Section {
                        VStack(spacing: 10) {
                            Text(code).font(.system(size: 44, weight: .semibold, design: .monospaced))
                                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                            Text("Approve it on \(macName) if it shows this number.").multilineTextAlignment(.center)
                            ProgressView()
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                case .received(let received, let mac):
                    Section {
                        YapYapperContactLine(yapper: yapper, card: received.card, avatar: nil)
                        Button("Be \(received.card.name) on This iPhone") { accept(received, mac) }
                    } footer: {
                        Text(yapper.snapshot.card == nil ? "The same ID as on your Mac, and its contacts."
                            : "This replaces the ID on this iPhone. Your contacts stay, and people who have your current card follow you.")
                    }
                case .done:
                    Section {
                        Label("The same Yapper ID on both, with keys of its own on each.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                if let problem = yapper.problem {
                    Section {
                        YapPeopleProblem(text: problem)
                        Button("Try Again") { restart() }
                    }
                }
            }
            .navigationTitle("Your Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear(perform: restart)
        // The Mac takes its question back when the connection goes.
        .onDisappear { task?.cancel() }
    }

    private func restart() {
        task?.cancel()
        yapper.problem = nil
        step = .choosing
        if macs.count == 1 { look(at: macs[0]) }
    }

    @ViewBuilder private func choices(_ theirs: YapperCard?) -> some View {
        let mine = yapper.snapshot.card
        if let mine, mine.identityKey == theirs?.identityKey {
            Section {
                Text("You’re the same on both.")
                Button("Bring Contacts and Photos in Step") { run { try await $0.merge(with: $1) } }
            }
        } else {
            if let mine {
                Section {
                    YapYapperContactLine(yapper: yapper, card: mine, avatar: yapper.snapshot.avatar)
                    Button("Use This One on \(macName)") { send() }.accessibilityIdentifier("yapper_handoff_send")
                } header: {
                    Text("On This iPhone")
                }
            }
            if let theirs {
                Section {
                    YapYapperContactLine(yapper: yapper, card: theirs, avatar: nil)
                    Button("Use This One on This iPhone") { fetch() }.accessibilityIdentifier("yapper_handoff_fetch")
                } header: {
                    Text("On \(macName)")
                }
            }
            if mine == nil, theirs == nil {
                Section { Text("There’s no Yapper ID on \(macName) either. Make one here first.") }
            } else if mine != nil, theirs != nil {
                Section { Text("You keep one. The other signs that it moved, so people who have it follow you.").font(.footnote).foregroundStyle(.secondary) }
            }
        }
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
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        run { client, _ in try await client.send(exchange) }
        step = .waiting(code: exchange.matchCode)
    }

    private func fetch() {
        guard let mac, let exchange = try? client.begin(with: mac) else { return }
        step = .waiting(code: exchange.matchCode)
        let client = client
        task?.cancel()
        task = Task {
            let received = await yapper.attemptSlowly { _ in try await client.fetch(exchange) }
            guard !Task.isCancelled else { return }
            step = received.map { .received($0, from: mac) } ?? .choosing
        }
    }

    private func accept(_ received: YapperHandoffClient.Received, _ mac: YapPairedMac) {
        let client = client
        guard yapper.attempt({ _ in try client.accept(received) }) != nil else { return }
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

    var body: some View {
        Group {
            if yapper.isLocked {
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
            if let mesh = model.mesh {
                Section {
                    NavigationLink("Chat (Rehearsal)") { YapMeshRehearsalView(mesh: mesh, yapper: yapper, contactID: contact.id) }
                        .accessibilityIdentifier("mesh_open")
                }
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
                Picker("Person", selection: Binding(
                    get: { people.contents.people.first { $0.linkedYapperID.map(contact.allIDs.contains) == true }?.id },
                    set: { id in link(contact, to: id) }
                )) {
                    Text("Nobody").tag(String?.none)
                    ForEach(people.contents.people.filter { $0.profileID != nil }) { Text($0.name).tag(String?.some($0.id)) }
                }
                .accessibilityIdentifier("yapper_link_person")
            } header: {
                Text("People & Voices")
            } footer: {
                Text("Says whose voice in your meetings this is. Only this iPhone knows.")
            }
            Section {
                Button("Remove \(contact.name)", role: .destructive) { isRemoving = true }
                    .confirmationDialog("Remove \(contact.name)?", isPresented: $isRemoving, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) {
                            link(contact, to: nil)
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
            people.link(person, toYapperID: contact.id, known: contact.allIDs)
        } else if let person = people.contents.people.first(where: { $0.linkedYapperID.map(contact.allIDs.contains) == true }) {
            people.link(person, toYapperID: nil, known: contact.allIDs)
        }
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
