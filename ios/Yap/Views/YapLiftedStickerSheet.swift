import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

/// What the sheet was opened with: the sticker that was just lifted, or none to look at the ones
/// there are.
struct YapLiftedSticker: Identifiable {
    let id = UUID()
    var newest: UUID?
    var isOnKeyboard = false
}

/// The stickers lifted out of photos (`YapStickerCutoutVault`): one large, to share or copy, and the
/// rest in a row under it. Nothing of them is here under Privacy Lock.
struct YapLiftedStickerSheet: View {
    let lifted: YapLiftedSticker

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var stickers: [Shown] = []
    /// The one that is shown large. The others are only here as small pictures.
    @State private var large: (id: UUID, image: UIImage)?
    @State private var chosen: UUID?
    @State private var isRead = false
    @State private var didCopy = false
    @State private var isConfirmingDelete = false

    private struct Shown: Identifiable {
        let id: UUID
        let caption: String?
        let thumbnail: UIImage
    }

    /// For the row, at three pixels a point.
    nonisolated private static let thumbnailPixels = 180

    private var isLocked: Bool { model.settings.privacyLockEnabled || visual.isPrivacyLocked }
    /// The same, with the saved settings read again now. Ones that cannot be read count as locked.
    private var isLockedNow: Bool { isLocked || !visual.store.isPrivacyLockConfirmedOff() }
    private var sticker: Shown? { stickers.first { $0.id == chosen } ?? stickers.first }

    var body: some View {
        NavigationStack {
            Group {
                if isLocked {
                    ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                } else if let sticker {
                    page(sticker)
                } else if isRead {
                    ContentUnavailableView(
                        "No Stickers Yet", systemImage: "face.smiling",
                        description: Text("Open a photo, tap More, then Lift Sticker.")
                    )
                } else {
                    Color.clear
                }
            }
            .navigationTitle("Lifted Stickers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("lifted_sticker_done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        // Paper, and not glass over the photo it was opened from.
        .presentationBackground(YapEditorialPalette.canvas)
        .task { await read() }
        .task(id: sticker?.id) { await enlarge(sticker?.id) }
        .onChange(of: isLocked) { _, locked in
            if locked { hide() }
        }
        .accessibilityIdentifier("lifted_sticker_sheet")
    }

    private func page(_ sticker: Shown) -> some View {
        let full = large?.id == sticker.id ? large?.image : nil
        let image = Image(uiImage: full ?? sticker.thumbnail)
        return VStack(spacing: 16) {
            image
                .resizable()
                .scaledToFit()
                .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(sticker.caption.map { "Sticker, \($0)" } ?? "Sticker")
                .accessibilityIdentifier("lifted_sticker_image")
            if sticker.id == lifted.newest {
                Text(lifted.isOnKeyboard ? "Also in Yap Keyboard, under stickers." : "Yap Keyboard’s stickers are full. Copy it, or make room there.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                ShareLink(item: image, preview: SharePreview(sticker.caption ?? "Sticker", image: image)) {
                    Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                // Not the small one.
                .disabled(full == nil)
                .accessibilityIdentifier("lifted_sticker_share")
                Button { copy(sticker) } label: {
                    Label(didCopy ? "Copied" : "Copy", systemImage: didCopy ? "checkmark" : "doc.on.doc").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("lifted_sticker_copy")
                Button(role: .destructive) { isConfirmingDelete = true } label: {
                    Label("Delete", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("lifted_sticker_delete")
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            if stickers.count > 1 { row }
        }
        .padding(16)
        .confirmationDialog("Delete Sticker?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Sticker", role: .destructive) { delete(sticker) }
        } message: {
            Text("A copy in Yap Keyboard stays until you delete it there.")
        }
    }

    private var row: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(stickers) { item in
                    Button {
                        chosen = item.id
                        didCopy = false
                    } label: {
                        Image(uiImage: item.thumbnail)
                            .resizable()
                            .scaledToFit()
                            .padding(6)
                            .frame(width: 60, height: 60)
                            .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(item.id == sticker?.id ? YapEditorialPalette.accent : .clear, lineWidth: 1.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.caption.map { "Sticker, \($0)" } ?? "Sticker")
                    .accessibilityAddTraits(item.id == sticker?.id ? .isSelected : [])
                }
            }
        }
        .frame(height: 60)
    }

    /// Privacy Lock is on: nothing of them stays, and the sheet goes.
    private func hide() {
        stickers = []
        large = nil
        dismiss()
    }

    /// The file itself, so that what is clear stays clear. Read when it is asked for, and not kept.
    private func copy(_ sticker: Shown) {
        guard !isLocked && visual.store.isPrivacyLockConfirmedOff() else {
            hide()
            return
        }
        guard let png = Self.png(sticker.id, in: visual.store) else {
            YapHaptics.warning()
            return
        }
        UIPasteboard.general.setData(png, forPasteboardType: "public.png")
        didCopy = true
        YapHaptics.light()
    }

    /// `nil` under Privacy Lock, and when there is no telling.
    nonisolated private static func png(_ id: UUID, in store: YapSharedStore) -> Data? {
        YapStickerCutoutVault(containerURL: store.containerURL)
            .pngData(for: id, privacyLockEnabled: !store.isPrivacyLockConfirmedOff())
    }

    private func enlarge(_ id: UUID?) async {
        guard let id, large?.id != id, !isLockedNow else { return }
        let store = visual.store
        let image = await Task.detached(priority: .userInitiated) { Self.png(id, in: store).flatMap(UIImage.init(data:)) }.value
        guard !Task.isCancelled, !isLockedNow, let image else { return }
        large = (id, image)
    }

    private func read() async {
        guard !isLockedNow else {
            hide()
            return
        }
        let store = visual.store
        let found = await Task.detached(priority: .userInitiated) { () -> [Shown] in
            let vault = YapStickerCutoutVault(containerURL: store.containerURL)
            return vault.stickers(privacyLockEnabled: !store.isPrivacyLockConfirmedOff()).prefix(40).compactMap { sticker in
                guard let png = Self.png(sticker.id, in: store),
                      let small = YapVisualImageProcessor.decode(png, maxPixel: Self.thumbnailPixels) else { return nil }
                return Shown(id: sticker.id, caption: sticker.caption, thumbnail: UIImage(cgImage: small))
            }
        }.value
        guard !isLockedNow else {
            hide()
            return
        }
        stickers = found
        chosen = lifted.newest
        isRead = true
    }

    private func delete(_ sticker: Shown) {
        guard YapStickerCutoutVault(containerURL: visual.store.containerURL).delete(sticker.id) else {
            YapHaptics.warning()
            return
        }
        stickers.removeAll { $0.id == sticker.id }
        large = nil
        chosen = nil
        didCopy = false
    }
}

// MARK: - Saved iOS Stickers Importer

/// Lets the user bring Apple's sandboxed iOS stickers, Memoji, and Genmoji into Yap Keyboard's
/// shared `YapCustomStickerStore` via a `UITextView` configured with `supportsAdaptiveImageGlyph`
/// (iOS 18+), plus pasteboard import on all supported iOS versions. Strictly fail-closed under
/// Privacy Lock.
struct YapIOSStickerImportView: View {
    var isModal = false

    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var stickers: [YapCustomSticker] = []
    @State private var thumbnails: [UUID: UIImage] = [:]
    @State private var statusMessage: String?
    @State private var isEditing = false

    private var isLocked: Bool { model.settings.privacyLockEnabled }
    private var isLockedNow: Bool { isLocked || !model.store.isPrivacyLockConfirmedOff() }

    var body: some View {
        Group {
            if isLockedNow {
                ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
            } else {
                List {
                    captureSection
                    savedSection
                }
                .listStyle(.insetGrouped)
                .yapSettingsPage()
            }
        }
        .navigationTitle("Saved Stickers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isModal {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("ios_sticker_import_done")
                }
            } else if !isLockedNow && !stickers.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isEditing ? "Done" : "Edit") {
                        isEditing.toggle()
                    }
                    .accessibilityIdentifier("ios_sticker_import_edit")
                }
            }
        }
        .task { await reload() }
        .onChange(of: isLocked) { _, locked in
            if locked { purgeForLock() }
        }
        .accessibilityIdentifier("ios_sticker_import_view")
    }

    private var captureSection: some View {
        Section {
            if #available(iOS 18.0, *) {
                VStack(alignment: .leading, spacing: 8) {
                    YapAdaptiveStickerPad { data, label in
                        importAdaptiveGlyph(data: data, label: label)
                    }
                    .frame(height: 68)
                    .background(
                        Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
                    }
                    .accessibilityIdentifier("ios_sticker_capture_pad")
                }
                .padding(.vertical, 2)
            }

            Button {
                pasteCopiedSticker()
            } label: {
                Label("Paste Copied Sticker or Image", systemImage: "doc.on.clipboard")
            }
            .accessibilityIdentifier("ios_sticker_import_paste")

            if let statusMessage {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("ios_sticker_import_status")
            }
        } header: {
            Text("Import Saved iOS Stickers")
        } footer: {
            if #available(iOS 18.0, *) {
                Text("Tap the box above, switch to Apple’s Emoji keyboard, and tap any of your saved iOS stickers, Memoji, or Genmoji. Each one is saved straight to Yap Keyboard’s Stickers tab.")
            } else {
                Text("Copy any sticker or image, then tap Paste Copied Sticker to save it to Yap Keyboard.")
            }
        }
    }

    private var savedSection: some View {
        Section {
            if stickers.isEmpty {
                Text("No saved keyboard stickers yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                    ForEach(stickers) { sticker in
                        stickerTile(sticker)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            HStack {
                Text("In Yap Keyboard (\(stickers.count)/\(YapCustomStickerStore.maximumCount))")
                Spacer()
                if isModal && !stickers.isEmpty {
                    Button(isEditing ? "Done" : "Edit") {
                        isEditing.toggle()
                    }
                    .font(.footnote.weight(.medium))
                }
            }
        } footer: {
            if !stickers.isEmpty {
                Text("Open Yap Keyboard’s Emoji drawer and tap the star tab on the bottom left to use these stickers in any app.")
            }
        }
    }

    private func stickerTile(_ sticker: YapCustomSticker) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let text = sticker.text {
                    Text(text)
                        .font(.footnote)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .padding(6)
                } else if let image = thumbnails[sticker.id] {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 74)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if isEditing {
                Button {
                    deleteSticker(sticker)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, YapTheme.danger)
                }
                .buttonStyle(.plain)
                .padding(4)
                .accessibilityLabel("Delete sticker")
            }
        }
        .accessibilityLabel(sticker.label.isEmpty ? (sticker.text ?? "Saved sticker") : sticker.label)
    }

    private func purgeForLock() {
        stickers = []
        thumbnails = [:]
        statusMessage = nil
        isEditing = false
        if isModal { dismiss() }
    }

    private func reload() async {
        guard !isLockedNow else {
            purgeForLock()
            return
        }
        let store = model.store
        let loaded = await Task.detached(priority: .userInitiated) { () -> ([YapCustomSticker], [UUID: UIImage]) in
            guard store.isPrivacyLockConfirmedOff() else { return ([], [:]) }
            let stickerStore = YapCustomStickerStore(store: store)
            let list = stickerStore.stickers()
            var thumbs: [UUID: UIImage] = [:]
            for item in list where item.isImage {
                guard store.isPrivacyLockConfirmedOff() else { return ([], [:]) }
                if let data = stickerStore.imageData(for: item),
                   let thumb = YapStickerImages.thumbnail(of: data, maximumPixels: 160) {
                    thumbs[item.id] = thumb
                }
            }
            return (list, thumbs)
        }.value
        guard !Task.isCancelled, !isLockedNow else {
            purgeForLock()
            return
        }
        stickers = loaded.0
        thumbnails = loaded.1
    }

    private func importAdaptiveGlyph(data: Data, label: String) {
        guard !isLockedNow else {
            purgeForLock()
            return
        }
        let store = model.store
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<YapCustomSticker, YapCustomStickerError> in
                guard store.isPrivacyLockConfirmedOff() else { return .failure(.privacyLocked) }
                guard let converted = YapStickerImages.sticker(from: data) else {
                    return .failure(.unsupportedImage)
                }
                let pngData: Data
                switch converted {
                case .image(let bytes):
                    pngData = bytes
                case .tooLarge:
                    return .failure(.imageTooLarge(bytes: YapCustomStickerStore.maximumImageBytes + 1))
                case .text:
                    return .failure(.unsupportedImage)
                }
                let stickerStore = YapCustomStickerStore(store: store)
                do {
                    let saved = try stickerStore.addImage(pngData, label: label)
                    return .success(saved)
                } catch let error as YapCustomStickerError {
                    return .failure(error)
                } catch {
                    return .failure(.unsupportedImage)
                }
            }.value
            guard !isLockedNow else {
                purgeForLock()
                return
            }
            switch outcome {
            case .success:
                YapHaptics.success()
                statusMessage = "Saved to Yap Keyboard."
                await reload()
            case .failure(let error):
                YapHaptics.warning()
                statusMessage = Self.errorMessage(for: error)
            }
        }
    }

    private func pasteCopiedSticker() {
        guard !isLockedNow else {
            purgeForLock()
            return
        }
        let types = YapKeyboardPasteboard.types
        guard !types.contains(where: YapClipboardSafety.isConcealed) else {
            YapHaptics.warning()
            statusMessage = "Skipped sensitive clipboard item."
            return
        }
        enum PasteOutcome {
            case saved
            case sensitiveSkipped
            case failed(YapCustomStickerError)
        }
        let store = model.store
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> PasteOutcome in
                guard store.isPrivacyLockConfirmedOff() else { return .failed(.privacyLocked) }
                guard let copied = YapKeyboardPasteboard.sticker() else { return .failed(.unsupportedImage) }
                let stickerStore = YapCustomStickerStore(store: store)
                do {
                    switch copied {
                    case .image(let data):
                        _ = try stickerStore.addImage(data)
                        return .saved
                    case .text(let text):
                        if YapClipboardSafety.skipReason(text: text, pasteboardTypes: types) != nil {
                            return .sensitiveSkipped
                        }
                        _ = try stickerStore.addText(text)
                        return .saved
                    case .tooLarge:
                        return .failed(.imageTooLarge(bytes: YapCustomStickerStore.maximumImageBytes + 1))
                    }
                } catch let error as YapCustomStickerError {
                    return .failed(error)
                } catch {
                    return .failed(.unsupportedImage)
                }
            }.value
            guard !isLockedNow else {
                purgeForLock()
                return
            }
            switch outcome {
            case .saved:
                YapHaptics.success()
                statusMessage = "Saved to Yap Keyboard."
                await reload()
            case .sensitiveSkipped:
                YapHaptics.warning()
                statusMessage = "Skipped sensitive clipboard text."
            case .failed(let error):
                YapHaptics.warning()
                statusMessage = Self.errorMessage(for: error)
            }
        }
    }

    private func deleteSticker(_ sticker: YapCustomSticker) {
        guard !isLockedNow else {
            purgeForLock()
            return
        }
        let stickerStore = YapCustomStickerStore(store: model.store)
        guard (try? stickerStore.delete(id: sticker.id)) != nil else {
            YapHaptics.warning()
            return
        }
        YapHaptics.light()
        stickers.removeAll { $0.id == sticker.id }
        thumbnails.removeValue(forKey: sticker.id)
    }

    private static func errorMessage(for error: YapCustomStickerError) -> String {
        switch error {
        case .privacyLocked: return "Turn off Privacy Lock to save stickers."
        case .full: return "Sticker limit reached (\(YapCustomStickerStore.maximumCount)). Delete one first."
        case .storageFull: return "Sticker storage is full. Delete an older sticker first."
        case .imageTooLarge, .imageDimensionsTooLarge: return "That sticker image is too large."
        case .emptyText: return "Nothing copied to add."
        case .textTooLong: return "Copied text is too long for a sticker."
        case .unsupportedImage, .storage: return "Copy a sticker or image first."
        }
    }
}

/// A `UITextView` configured with `supportsAdaptiveImageGlyph = true` so users can insert any of
/// their saved iOS stickers, Memoji, or Genmoji from Apple's built-in Emoji keyboard.
@available(iOS 18.0, *)
private struct YapAdaptiveStickerPad: UIViewRepresentable {
    var onCapture: (_ imageData: Data, _ label: String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture) }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.supportsAdaptiveImageGlyph = true
        textView.backgroundColor = .clear
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 14, right: 12)
        textView.isScrollEnabled = false
        textView.returnKeyType = .done

        let placeholder = UILabel()
        placeholder.text = "Tap here and insert an iOS sticker…"
        placeholder.font = .preferredFont(forTextStyle: .subheadline)
        placeholder.textColor = .tertiaryLabel
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        textView.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 16),
            placeholder.centerYAnchor.constraint(equalTo: textView.centerYAnchor)
        ])
        context.coordinator.placeholder = placeholder
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onCapture = onCapture
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onCapture: (_ imageData: Data, _ label: String) -> Void
        weak var placeholder: UILabel?

        init(onCapture: @escaping (_ imageData: Data, _ label: String) -> Void) {
            self.onCapture = onCapture
        }

        func textViewDidChange(_ textView: UITextView) {
            let attr = textView.attributedText ?? NSAttributedString()
            var captured: [(Data, String)] = []
            if attr.length > 0 {
                attr.enumerateAttribute(
                    .adaptiveImageGlyph,
                    in: NSRange(location: 0, length: attr.length),
                    options: []
                ) { value, _, _ in
                    if let glyph = value as? NSAdaptiveImageGlyph {
                        captured.append((glyph.imageContent, glyph.contentDescription))
                    }
                }
            }
            if !captured.isEmpty {
                textView.attributedText = NSAttributedString()
                placeholder?.isHidden = false
                for (data, description) in captured {
                    onCapture(data, description)
                }
            } else {
                placeholder?.isHidden = !textView.text.isEmpty
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n" {
                textView.resignFirstResponder()
                return false
            }
            return true
        }
    }
}
