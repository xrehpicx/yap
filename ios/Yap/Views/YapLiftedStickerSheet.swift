import SwiftUI
import UIKit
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
