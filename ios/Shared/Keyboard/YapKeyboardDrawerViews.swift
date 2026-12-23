import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

// The drawers over the keys: emoji, kaomoji, the clipboard and stickers. What they show and
// what may be shown is `YapKeyboardDrawerModel`'s; this draws it in the theme's colors.
//
// A keyboard extension is ended by the system at a few tens of megabytes, so nothing here is
// made before its drawer opens, one tab of emoji is up at a time in cells that are used
// again, and pictures are decoded small, a few at a time, and go with the drawer.

/// What takes the keys' place while a drawer is open.
struct YapKeyboardDrawerPanel: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    /// The drawers to offer, in the user's order.
    let tabs: [YapKeyboardDrawer]
    let thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    /// Landscape on iPhone.
    let isCompact: Bool
    /// Over the letters the panel has a way back and a Delete of its own. The voice-only
    /// keyboard's row of keys stays under it.
    let coversLetters: Bool
    let onInsert: (String) -> Void
    /// Looks for an emoji on the letter keys. Without it there are none to look with.
    var onSearch: (() -> Void)?
    let onDelete: () -> Void
    let onDeleteWord: () -> Void
    /// Opens Silent Lip-Reading in Yap: a keyboard may not use the camera. Without it there
    /// is no tile for it.
    var onLipRead: (() -> Void)?

    private var stripHeight: CGFloat { isCompact ? 34 : 42 }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.open {
                case .emoji:
                    YapEmojiDrawer(
                        model: model, palette: palette, feedback: feedback, isCompact: isCompact, onInsert: onInsert,
                        onSearch: onSearch
                    )
                case .kaomoji:
                    YapKaomojiDrawer(model: model, palette: palette, feedback: feedback, onInsert: onInsert)
                case .clipboard:
                    YapClipboardDrawer(model: model, palette: palette, feedback: feedback, onInsert: onInsert)
                case .stickers:
                    YapStickerDrawer(
                        model: model, thumbnails: thumbnails, palette: palette, feedback: feedback, onInsert: onInsert
                    )
                case nil:
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            strip
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_drawer")
    }

    /// The drawers there are, and over the letters `ABC` and Delete.
    private var strip: some View {
        HStack(spacing: 0) {
            if coversLetters {
                Button {
                    feedback.keyDown(.modifier)
                    model.close()
                } label: {
                    Text("ABC")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.label)
                        .frame(width: 54, height: stripHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Letters")
                .accessibilityIdentifier("yap_keyboard_drawer_abc")
            }
            ForEach(tabs) { drawer in
                YapDrawerTab(
                    symbolName: drawer.symbolName, title: drawer.title, isOn: model.open == drawer,
                    height: stripHeight, palette: palette
                ) {
                    feedback.tap()
                    model.show(drawer)
                }
                .accessibilityIdentifier("yap_keyboard_drawer_\(drawer.rawValue)")
            }
            if let onLipRead {
                YapDrawerTab(
                    symbolName: "mouth", title: "Silent Lip-Read", isOn: false, height: stripHeight, palette: palette
                ) {
                    feedback.tap()
                    model.close()
                    onLipRead()
                }
                .accessibilityHint("Opens Yap to read your lips")
                .accessibilityIdentifier("yap_keyboard_drawer_lip_read")
            }
            if coversLetters {
                YapRepeatingKey(
                    palette: palette, tone: palette.deleteTone,
                    insets: EdgeInsets(top: 4, leading: 3, bottom: 4, trailing: 3),
                    action: onDelete, acceleratedAction: onDeleteWord,
                    haptic: { feedback.keyDown(.delete) }
                ) {
                    Image(systemName: "delete.left").font(.system(size: 19))
                }
                .frame(width: 54)
                .accessibilityLabel("Delete")
                .accessibilityIdentifier("yap_keyboard_drawer_delete")
            }
        }
        .frame(height: stripHeight)
        .padding(.horizontal, 3)
    }
}

/// One tab: a symbol, and a plate behind the one that is open.
private struct YapDrawerTab: View {
    let symbolName: String
    let title: String
    let isOn: Bool
    let height: CGFloat
    let palette: YapKeyboardPalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(.system(size: height > 32 ? 17 : 14, weight: isOn ? .semibold : .regular))
                .foregroundStyle(isOn ? palette.activeCandidateLabel : palette.secondaryLabel)
                .frame(maxWidth: 44, maxHeight: height - 8)
                .background {
                    if isOn { Capsule().fill(palette.activeCandidateFill) }
                }
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A line of text where a drawer has nothing to show.
private struct YapDrawerMessage: View {
    let text: String
    let palette: YapKeyboardPalette

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(palette.secondaryLabel)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Emoji

private struct YapEmojiDrawer: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let isCompact: Bool
    let onInsert: (String) -> Void
    let onSearch: (() -> Void)?

    /// Held down: its skin tones are offered.
    @State private var toning: YapEmoji?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if let onSearch {
                    YapDrawerTab(symbolName: "magnifyingglass", title: "Search Emoji", isOn: false, height: 28, palette: palette) {
                        feedback.tap()
                        toning = nil
                        onSearch()
                    }
                    .accessibilityIdentifier("yap_keyboard_emoji_search_begin")
                }
                ForEach(model.emojiCategories) { category in
                    YapDrawerTab(
                        symbolName: category.symbolName, title: category.title, isOn: model.emojiCategory == category,
                        height: 28, palette: palette
                    ) {
                        feedback.tap()
                        toning = nil
                        model.select(category)
                    }
                }
            }
            .padding(.horizontal, 6)
            YapEmojiGrid(
                emoji: model.shownEmoji,
                tone: model.recents.preferredSkinTone,
                scrollKey: model.emojiCategory.rawValue,
                side: isCompact ? 38 : 44
            ) { emoji in
                toning = nil
                feedback.keyDown(.character)
                let text = model.text(for: emoji)
                onInsert(text)
                model.picked(text)
            } onHold: { emoji in
                guard emoji.supportsSkinTones else { return }
                feedback.holdBegan()
                toning = emoji
            }
        }
        .overlay(alignment: .top) {
            if let toning { tones(of: toning) }
        }
    }

    private func tones(of emoji: YapEmoji) -> some View {
        HStack(spacing: 2) {
            ForEach(YapEmojiSkinTone.allCases) { tone in
                Button {
                    feedback.keyDown(.character)
                    let text = emoji.applying(tone)
                    onInsert(text)
                    model.picked(text, tone: tone)
                    toning = nil
                } label: {
                    Text(emoji.applying(tone))
                        .font(.system(size: 28))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(emoji.name), \(tone.title)")
            }
        }
        .padding(.horizontal, 6)
        .background {
            // Solid whatever the theme: the emoji under it must not show through.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.backdrop)
                .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        }
        .padding(.top, 30)
        .accessibilityIdentifier("yap_keyboard_skin_tones")
    }
}

/// One tab of emoji. A `UICollectionView`: its cells are used again as it scrolls, where a
/// SwiftUI grid keeps a view, and the glyph drawn for it, for every emoji it has passed.
private struct YapEmojiGrid: UIViewRepresentable {
    let emoji: [YapEmoji]
    let tone: YapEmojiSkinTone
    /// Changes with the tab: the grid starts at its top again.
    let scrollKey: String
    let side: CGFloat
    let onPick: (YapEmoji) -> Void
    let onHold: (YapEmoji) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 0
        layout.minimumLineSpacing = 0
        layout.sectionInset = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.showsVerticalScrollIndicator = false
        view.isPrefetchingEnabled = false
        view.register(YapEmojiCell.self, forCellWithReuseIdentifier: YapEmojiCell.reuseID)
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.35
        view.addGestureRecognizer(hold)
        view.accessibilityIdentifier = "yap_keyboard_emoji_grid"
        return view
    }

    func updateUIView(_ view: UICollectionView, context: Context) {
        let old = context.coordinator.parent
        context.coordinator.parent = self
        guard old.emoji != emoji || old.tone != tone || old.side != side || old.scrollKey != scrollKey else { return }
        view.collectionViewLayout.invalidateLayout()
        view.reloadData()
        if old.scrollKey != scrollKey { view.setContentOffset(.zero, animated: false) }
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
        var parent: YapEmojiGrid

        init(_ parent: YapEmojiGrid) { self.parent = parent }

        func collectionView(_ view: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            parent.emoji.count
        }

        func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
            let cell = view.dequeueReusableCell(withReuseIdentifier: YapEmojiCell.reuseID, for: path)
            if let cell = cell as? YapEmojiCell, parent.emoji.indices.contains(path.item) {
                cell.show(parent.emoji[path.item], tone: parent.tone, pointSize: parent.side * 0.68)
            }
            return cell
        }

        func collectionView(
            _ view: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt path: IndexPath
        ) -> CGSize {
            // As many as fit at about this size, and the row filled to both ends.
            let width = max(view.bounds.width - 12, parent.side)
            let columns = max((width / parent.side).rounded(.down), 1)
            return CGSize(width: (width / columns * 100).rounded(.down) / 100, height: parent.side)
        }

        func collectionView(_ view: UICollectionView, didSelectItemAt path: IndexPath) {
            view.deselectItem(at: path, animated: false)
            guard parent.emoji.indices.contains(path.item) else { return }
            parent.onPick(parent.emoji[path.item])
        }

        @objc func held(_ press: UILongPressGestureRecognizer) {
            guard press.state == .began, let view = press.view as? UICollectionView,
                  let path = view.indexPathForItem(at: press.location(in: view)),
                  parent.emoji.indices.contains(path.item) else { return }
            parent.onHold(parent.emoji[path.item])
        }
    }
}

/// The bar while an emoji is looked for.
struct YapEmojiSearchBar: UIViewRepresentable {
    @ObservedObject var model: YapKeyboardDrawerModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onPick: (YapEmoji) -> Void

    func makeUIView(context: Context) -> YapEmojiSearchBarView { YapEmojiSearchBarView() }

    func updateUIView(_ view: YapEmojiSearchBarView, context: Context) {
        view.onBack = { [model, feedback] in
            feedback.tap()
            model.show(.emoji)
        }
        view.onPick = { [feedback, onPick] emoji in
            feedback.keyDown(.character)
            onPick(emoji)
        }
        view.show(
            query: model.searchQuery ?? "", results: model.searchResults, tone: model.recents.preferredSkinTone,
            look: YapEmojiSearchBarView.Look(
                pill: UIColor(palette.functionKey), label: UIColor(palette.functionKeyLabel),
                secondaryLabel: UIColor(palette.secondaryLabel), caret: UIColor(YapTheme.accent)
            )
        )
    }
}

// MARK: - Kaomoji

private struct YapKaomojiDrawer: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onInsert: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(YapTextGlyphGroup.allCases) { group in
                        let isOn = model.glyphGroup == group
                        Button {
                            feedback.tap()
                            model.select(group)
                        } label: {
                            Text(group.title)
                                .font(.system(size: 13, weight: isOn ? .semibold : .regular))
                                .foregroundStyle(isOn ? palette.activeCandidateLabel : palette.secondaryLabel)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background { if isOn { Capsule().fill(palette.activeCandidateFill) } }
                                .frame(height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 8)
            }
            .yapWithoutScrollEdgeEffect()
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: model.glyphGroup.isKaomoji ? 104 : 48), spacing: 6)], spacing: 6
                ) {
                    ForEach(YapKaomojiCatalog.shared.glyphs(in: model.glyphGroup)) { glyph in
                        Button {
                            feedback.keyDown(.character)
                            onInsert(glyph.text)
                        } label: {
                            Text(glyph.text)
                                .font(.system(size: model.glyphGroup.isKaomoji ? 15 : 20))
                                .foregroundStyle(palette.keyLabel)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .padding(.horizontal, 6)
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                                .background(YapKeycapShape(palette: palette, cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(glyph.name)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            }
            .id(model.glyphGroup)
        }
    }
}

// MARK: - The Line Over A List

/// What can be done with what was copied, or for a moment what came of it.
private struct YapDrawerHeader<Trailing: View>: View {
    let button: String
    let symbolName: String
    let note: String?
    let palette: YapKeyboardPalette
    let action: () -> Void
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            Button(action: action) {
                Label(button, systemImage: symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.keyLabel)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(YapKeycapShape(palette: palette, cornerRadius: 8))
                    .frame(height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            Text(note ?? "")
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryLabel)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("yap_keyboard_drawer_note")
            trailing
        }
        .padding(.horizontal, 10)
    }
}

// MARK: - Clipboard

private struct YapClipboardDrawer: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onInsert: (String) -> Void

    var body: some View {
        if model.hasStorage {
            VStack(spacing: 0) {
                YapDrawerHeader(
                    button: "Save Copied Text", symbolName: "plus", note: model.note, palette: palette
                ) {
                    feedback.tap()
                    model.saveCopied(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.text)
                } trailing: {}
                if model.clipboard.isEmpty {
                    YapDrawerMessage(text: "Copy something, then tap Save Copied Text to keep it here.", palette: palette)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(model.clipboard) { item in row(item) }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    }
                }
            }
        } else {
            YapDrawerMessage(text: "The clipboard needs Full Access: Settings → Keyboards → Yap Keyboard.", palette: palette)
        }
    }

    private func row(_ item: YapClipboardItem) -> some View {
        HStack(spacing: 0) {
            Button {
                guard let text = model.textToInsert(item) else { return }
                feedback.keyDown(.character)
                onInsert(text)
            } label: {
                Text(item.preview)
                    .font(.system(size: 15))
                    .foregroundStyle(palette.keyLabel)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Types it")
            small(item.isPinned ? "pin.fill" : "pin", item.isPinned ? "Unpin" : "Pin") {
                model.setPinned(!item.isPinned, item)
            }
            small("xmark", "Delete") { model.delete(item) }
        }
        .frame(height: 38)
        .background(YapKeycapShape(palette: palette, cornerRadius: 8))
    }

    private func small(_ symbolName: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button {
            feedback.tap()
            action()
        } label: {
            Image(systemName: symbolName)
                .font(.system(size: 13))
                .foregroundStyle(palette.keySecondaryLabel)
                .frame(width: 38)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

// MARK: - Stickers

private struct YapStickerDrawer: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    /// The session's, which empties it when the drawer goes.
    @ObservedObject var thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onInsert: (String) -> Void

    @State private var isEditing = false

    var body: some View {
        if model.hasStorage {
            VStack(spacing: 0) {
                YapDrawerHeader(
                    button: "Add Copied", symbolName: "plus", note: model.note, palette: palette
                ) {
                    feedback.tap()
                    model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                } trailing: {
                    if !model.stickers.isEmpty {
                        Button(isEditing ? "Done" : "Edit") {
                            feedback.tap()
                            isEditing.toggle()
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondaryLabel)
                        .buttonStyle(.plain)
                        .frame(height: 36)
                    }
                }
                if model.stickers.isEmpty {
                    YapDrawerMessage(
                        text: "Copy a picture or a line of text, then tap Add Copied to make it a sticker.", palette: palette
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 6) {
                            ForEach(model.stickers) { sticker in tile(sticker) }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    }
                }
            }
        } else {
            YapDrawerMessage(text: "Stickers need Full Access: Settings → Keyboards → Yap Keyboard.", palette: palette)
        }
    }

    private func tile(_ sticker: YapCustomSticker) -> some View {
        Button {
            if isEditing {
                feedback.tap()
                model.delete(sticker)
            } else {
                use(sticker)
            }
        } label: {
            Group {
                if let text = sticker.text {
                    Text(text)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.keyLabel)
                        .lineLimit(3)
                        .minimumScaleFactor(0.7)
                        .multilineTextAlignment(.center)
                        .padding(6)
                } else if let image = thumbnails.image(for: sticker.id) {
                    Image(uiImage: image).resizable().scaledToFit().padding(4)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(YapKeycapShape(palette: palette, cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if isEditing {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 17))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, YapTheme.danger)
                        .padding(3)
                }
            }
        }
        .buttonStyle(.plain)
        .onAppear {
            if sticker.isImage { thumbnails.load(sticker, from: model) }
        }
        .accessibilityLabel(sticker.label.isEmpty ? (sticker.text ?? "Picture sticker") : sticker.label)
        .accessibilityHint(isEditing ? "Deletes it" : (sticker.isImage ? "Copies it, to paste in the message" : "Types it"))
    }

    private func use(_ sticker: YapCustomSticker) {
        feedback.keyDown(.character)
        if let text = model.textToInsert(sticker) {
            onInsert(text)
            return
        }
        // A keyboard can only type text. A picture is copied, for the user to paste.
        guard case .image(let format, _, _, _) = sticker.content else { return }
        model.loadImage(sticker, decode: { $0 }) { data in
            guard let data else { return }
            UIPasteboard.general.setData(data, forPasteboardType: format.uniformTypeIdentifier)
            model.say("Copied. Paste it in the message.")
        }
    }
}

/// The pictures of the stickers on screen, small. `NSCache` lets the oldest go at its limits,
/// and `purge` all of them.
@MainActor
final class YapStickerThumbnails: ObservableObject {
    static let maximumCount = 24
    static let maximumBytes = 3 * 1_024 * 1_024
    nonisolated static let maximumPixels = 160

    private let cache = NSCache<NSUUID, UIImage>()
    /// Being read and decoded.
    private(set) var loading: Set<UUID> = []
    /// Goes up with every purge: a picture that was asked for before it is not kept.
    private var generation = 0

    init() {
        cache.countLimit = Self.maximumCount
        cache.totalCostLimit = Self.maximumBytes
    }

    func image(for id: UUID) -> UIImage? { cache.object(forKey: id as NSUUID) }

    func load(_ sticker: YapCustomSticker, from model: YapKeyboardDrawerModel) {
        guard image(for: sticker.id) == nil, loading.insert(sticker.id).inserted else { return }
        let asked = generation
        model.loadImage(sticker, decode: { YapStickerImages.thumbnail(of: $0, maximumPixels: Self.maximumPixels) }) { [weak self] image in
            guard let self, self.generation == asked else { return }
            self.loading.remove(sticker.id)
            guard let image else { return }
            self.objectWillChange.send()
            let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
            self.cache.setObject(image, forKey: sticker.id as NSUUID, cost: cost)
        }
    }

    /// Lets every picture go, and those still on their way. When the drawer closes, when
    /// Privacy Lock goes on and when memory is short.
    func purge() {
        generation += 1
        loading = []
        cache.removeAllObjects()
    }
}

/// Pictures, only ever decoded at the size that is asked for.
enum YapStickerImages {
    /// The most pixels a picture may have for it to be made smaller here. An app has the
    /// memory for a photo, a keyboard extension has not.
    static let maximumSourcePixels = YapKeyboardHost.isAppExtension ? 3_000_000 : 60_000_000

    static func thumbnail(of data: Data, maximumPixels: Int) -> UIImage? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { reduced($0, to: maximumPixels) }
            .map { UIImage(cgImage: $0) }
    }

    /// A picture in a file as a sticker: as it is where it is small enough, and otherwise made
    /// so. Its file is not read before its size is known.
    static func sticker(at url: URL) -> YapKeyboardDrawerModel.CopiedSticker? {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
        if bytes <= YapCustomStickerStore.maximumImageBytes, let data = try? Data(contentsOf: url),
           (try? YapCustomStickerStore.validate(image: data)) != nil {
            return .image(data)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        guard width > 0, height > 0, width <= maximumSourcePixels / height else { return .tooLarge }
        for side in [512, 320] {
            guard let image = reduced(source, to: side), let data = png(image) else { return nil }
            if data.count <= YapCustomStickerStore.maximumImageBytes { return .image(data) }
        }
        return .tooLarge
    }

    private static func reduced(_ source: CGImageSource, to side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: side
        ] as CFDictionary)
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - The Pasteboard

/// The system's pasteboard, read only when the user asks for what is on it. Its types can be
/// read without iOS asking the user; what it holds cannot.
enum YapKeyboardPasteboard {
    /// Of every item on it: a mark that says "password" counts wherever it is.
    static var types: [String] { types(on: .general) }

    static func types(on pasteboard: UIPasteboard) -> [String] {
        (pasteboard.types(forItemSet: nil) ?? []).flatMap { $0 }
    }

    /// Off the main thread: iOS may ask the user first.
    @Sendable static func text() -> String? { UIPasteboard.general.string }

    /// A picture where there is one, and otherwise the text. Off the main thread.
    @Sendable static func sticker() -> YapKeyboardDrawerModel.CopiedSticker? {
        let pasteboard = UIPasteboard.general
        let provider = pasteboard.itemProviders.first { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard let provider else { return pasteboard.string.map { .text($0) } }
        // Handed over as a file, so that a large one is never in memory whole.
        let done = DispatchSemaphore(value: 0)
        let result = Box()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
            result.value = url.flatMap(YapStickerImages.sticker(at:))
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { return nil }
        return result.value
    }

    /// Written before the semaphore is signaled and read after.
    private final class Box: @unchecked Sendable {
        var value: YapKeyboardDrawerModel.CopiedSticker?
    }
}
