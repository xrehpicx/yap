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
    @State private var chosen: UUID?
    @State private var isRead = false
    @State private var didCopy = false
    @State private var isConfirmingDelete = false

    private struct Shown: Identifiable {
        let id: UUID
        let caption: String?
        let png: Data
        let image: UIImage
    }

    private var isLocked: Bool { model.settings.privacyLockEnabled || visual.isPrivacyLocked }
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
        .onChange(of: isLocked) { _, locked in
            guard locked else { return }
            stickers = []
            dismiss()
        }
        .accessibilityIdentifier("lifted_sticker_sheet")
    }

    private func page(_ sticker: Shown) -> some View {
        VStack(spacing: 16) {
            Image(uiImage: sticker.image)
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
                ShareLink(
                    item: Image(uiImage: sticker.image),
                    preview: SharePreview(sticker.caption ?? "Sticker", image: Image(uiImage: sticker.image))
                ) {
                    Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("lifted_sticker_share")
                Button {
                    // As the file itself, so that what is clear stays clear.
                    UIPasteboard.general.setData(sticker.png, forPasteboardType: "public.png")
                    didCopy = true
                    YapHaptics.light()
                } label: {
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
                        Image(uiImage: item.image)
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

    private func read() async {
        guard !isLocked else { return }
        let store = visual.store
        let found = await Task.detached(priority: .userInitiated) { () -> [Shown] in
            let vault = YapStickerCutoutVault(containerURL: store.containerURL)
            return vault.stickers(privacyLockEnabled: store.loadPrivacyLockEnabled()).prefix(40).compactMap { sticker in
                guard let png = vault.pngData(for: sticker.id, privacyLockEnabled: store.loadPrivacyLockEnabled()),
                      let image = UIImage(data: png) else { return nil }
                return Shown(id: sticker.id, caption: sticker.caption, png: png, image: image)
            }
        }.value
        guard !isLocked else { return }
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
        chosen = nil
        didCopy = false
    }
}
