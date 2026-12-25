import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YapCore

// The drawers over the keys: emoji, kaomoji, the clipboard, notes and stickers. What they show and
// what may be shown is `YapKeyboardDrawerModel`'s; this draws it in the theme's colors.
//
// A keyboard extension is ended by the system at a few tens of megabytes, so nothing here is
// made before its drawer opens, only the emoji on screen have a cell, and those are used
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
    let onDelete: () -> Void
    let onDeleteWord: () -> Void
    /// Opens Silent Lip-Reading in Yap: a keyboard may not use the camera. Without it there
    /// is no tile for it.
    var onLipRead: (() -> Void)?
    /// Opens Yap's iOS Stickers importer so users can import Apple's sandboxed stickers/Memoji/Genmoji.
    var onImportStickers: (() -> Void)?
    /// Writes in the open note on the letter keys. Without it there are none to write with.
    var onJot: (() -> Void)?
    /// Speaks into a note. Without it there is no microphone on the card.
    var onDictateNote: ((UUID) -> Void)?
    /// Types a Scratchpad draft into the field, which then says so on the bar.
    var onPasteDraft: ((_ id: UUID, _ text: String, _ state: YapNoteDraft.State) -> Void)?
    var onCopyDraft: ((String) -> Void)?
    /// Heard so far, while it is spoken into.
    var liveText = ""

    private var stripHeight: CGFloat { isCompact ? 34 : 42 }
    /// The emoji have the room of the strip too: their tabs are between `ABC` and Delete, and the
    /// other drawers are on the bar, `YapEmojiTopBar`.
    private var isEmojiOverLetters: Bool { coversLetters && model.open == .emoji }

    private static let endWidth: CGFloat = 46
    private static let margin: CGFloat = 3

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.open {
                case .emoji:
                    let showsStickersTab = !model.isPrivacyLocked && tabs.contains(.stickers)
                    let isStickersInline = showsStickersTab && model.showsStickersInEmoji
                    let recentStickers = (showsStickersTab && model.hasStorage) ? model.recentStickers : []
                    let barHeight = coversLetters ? YapEmojiPickerView.barHeight(isCompact: isCompact) : 30
                    ZStack {
                        YapEmojiDrawer(
                            model: model, thumbnails: thumbnails, palette: palette, feedback: feedback,
                            isCompact: isCompact, showsStickersTab: showsStickersTab,
                            isStickersSelected: isStickersInline, recentStickers: recentStickers,
                            barEnds: coversLetters ? Self.endWidth + Self.margin : nil,
                            onInsert: onInsert
                        )
                        if !isStickersInline, let note = model.note {
                            VStack {
                                HStack {
                                    Spacer(minLength: 0)
                                    Text(note)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.secondaryLabel)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(palette.backdrop.opacity(0.92)))
                                        .accessibilityIdentifier("yap_keyboard_drawer_note")
                                }
                                .padding(.horizontal, 10)
                                .padding(.top, coversLetters ? 2 : barHeight + 2)
                                Spacer(minLength: 0)
                            }
                            .allowsHitTesting(false)
                        }
                        if isStickersInline {
                            YapEmojiInlineStickersView(
                                model: model, thumbnails: thumbnails, palette: palette, feedback: feedback,
                                isCompact: isCompact, onInsert: onInsert, onImportStickers: onImportStickers
                            )
                            .padding(.top, coversLetters ? 0 : barHeight)
                            .padding(.bottom, coversLetters ? barHeight : 0)
                        }
                    }
                    .overlay(alignment: .bottom) { if coversLetters { emojiEnds } }
                case .kaomoji:
                    YapKaomojiDrawer(model: model, palette: palette, feedback: feedback, onInsert: onInsert)
                case .clipboard:
                    YapClipboardDrawer(model: model, palette: palette, feedback: feedback, onInsert: onInsert)
                case .notes:
                    YapNoteCardView(
                        model: model.notes, palette: palette, feedback: feedback, liveText: liveText,
                        actions: .init(
                            onInsert: onInsert, onJot: onJot, onDictate: onDictateNote, onPasteDraft: onPasteDraft,
                            onCopyDraft: onCopyDraft, hasMicOnBar: coversLetters)
                    )
                case .stickers:
                    YapStickerDrawer(
                        model: model, thumbnails: thumbnails, palette: palette, feedback: feedback,
                        onInsert: onInsert, onImportStickers: onImportStickers
                    )
                case nil:
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !isEmojiOverLetters { strip }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_drawer")
    }

    /// Symmetrical native iOS corners on either side of the emoji's tabs: `ABC` and borderless Delete.
    private var emojiEnds: some View {
        let height = YapEmojiPickerView.barHeight(isCompact: isCompact)
        return HStack(spacing: 0) {
            lettersKey(width: Self.endWidth, height: height, fontSize: 15, weight: .medium)
            Spacer(minLength: 0)
            deleteKey(width: Self.endWidth, drawsKeycap: false)
        }
        .frame(height: height)
        .padding(.horizontal, Self.margin)
    }

    /// The drawers there are, and over the letters `ABC` and Delete.
    private var strip: some View {
        HStack(spacing: 0) {
            if coversLetters { lettersKey(width: 54, height: stripHeight) }
            YapDrawerTabs(
                model: model, tabs: tabs, height: stripHeight, palette: palette, feedback: feedback, onLipRead: onLipRead
            )
            if coversLetters { deleteKey(width: 54) }
        }
        .frame(height: stripHeight)
        .padding(.horizontal, Self.margin)
    }

    private func lettersKey(
        width: CGFloat, height: CGFloat, fontSize: CGFloat = 16, weight: Font.Weight = .regular
    ) -> some View {
        Button {
            feedback.keyDown(.modifier)
            model.close()
        } label: {
            Text("ABC")
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(palette.label)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Letters")
        .accessibilityIdentifier("yap_keyboard_drawer_abc")
    }

    private func deleteKey(width: CGFloat, drawsKeycap: Bool = true) -> some View {
        YapRepeatingKey(
            palette: palette, tone: palette.deleteTone, drawsKeycap: drawsKeycap,
            insets: drawsKeycap ? EdgeInsets(top: 4, leading: 3, bottom: 4, trailing: 3) : EdgeInsets(),
            action: onDelete, acceleratedAction: onDeleteWord,
            haptic: { feedback.keyDown(.delete) }
        ) {
            Image(systemName: "delete.left").font(.system(size: 19, weight: drawsKeycap ? .regular : .medium))
        }
        .frame(width: width)
        .accessibilityLabel("Delete")
        .accessibilityIdentifier("yap_keyboard_drawer_delete")
    }
}

/// A tab for each drawer, and the tile for Silent Lip-Reading after them.
private struct YapDrawerTabs: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    let tabs: [YapKeyboardDrawer]
    let height: CGFloat
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onLipRead: (() -> Void)?

    var body: some View {
        ForEach(tabs) { drawer in
            YapDrawerTab(
                symbolName: drawer.symbolName, title: drawer.title, isOn: model.open == drawer,
                height: height, palette: palette
            ) {
                feedback.tap()
                model.show(drawer)
            }
            .accessibilityIdentifier("yap_keyboard_drawer_\(drawer.rawValue)")
        }
        if let onLipRead {
            YapDrawerTab(
                symbolName: "mouth", title: "Silent Lip-Read", isOn: false, height: height, palette: palette
            ) {
                feedback.tap()
                model.close()
                onLipRead()
            }
            .accessibilityHint("Opens Yap to read your lips")
            .accessibilityIdentifier("yap_keyboard_drawer_lip_read")
        }
    }
}

/// The keyboard's bar over the emoji, where the suggestions are over the letters: the way to look
/// for one, and the other drawers.
struct YapEmojiTopBar: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    /// The drawers to offer, in the user's order.
    let tabs: [YapKeyboardDrawer]
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let height: CGFloat
    /// Looks for an emoji on the letter keys. Without it there are none to look with.
    let onSearch: (() -> Void)?
    let onLipRead: (() -> Void)?

    private static let tabWidth: CGFloat = 34

    var body: some View {
        let others = tabs.filter { $0 != .emoji }
        HStack(spacing: 0) {
            if let onSearch {
                pill(onSearch)
                    .padding(.leading, 8)
                    .padding(.trailing, 4)
                    .frame(minWidth: 112, maxWidth: .infinity)
                    // The tabs have their width first, but for what it needs to say what it is.
                    .layoutPriority(-1)
            }
            HStack(spacing: 0) {
                YapDrawerTabs(
                    model: model, tabs: others, height: height, palette: palette, feedback: feedback, onLipRead: onLipRead
                )
            }
            .frame(maxWidth: onSearch == nil ? .infinity : Self.tabWidth * CGFloat(others.count + (onLipRead == nil ? 0 : 1)))
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_emoji_bar")
    }

    private func pill(_ search: @escaping () -> Void) -> some View {
        Button {
            feedback.tap()
            search()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13.5, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    Text("Search Emoji").fixedSize()
                    Text("Search").fixedSize()
                }
                .font(.system(size: 15))
                Spacer(minLength: 0)
            }
            .foregroundStyle(palette.secondaryLabel)
            .padding(.horizontal, 11)
            .frame(height: min(34, max(height - 8, 24)))
            .background(Capsule().fill(palette.functionKey.opacity(0.88)))
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search Emoji")
        .accessibilityIdentifier("yap_keyboard_emoji_search_begin")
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
struct YapDrawerMessage: View {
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

/// Every emoji there is. `YapEmojiPickerView` draws all of it; this hands it what the model has.
private struct YapEmojiDrawer: UIViewRepresentable {
    @ObservedObject var model: YapKeyboardDrawerModel
    let thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let isCompact: Bool
    let showsStickersTab: Bool
    let isStickersSelected: Bool
    let recentStickers: [YapCustomSticker]
    let barEnds: CGFloat?
    let onInsert: (String) -> Void

    func makeUIView(context: Context) -> YapEmojiPickerView { YapEmojiPickerView() }

    func updateUIView(_ view: YapEmojiPickerView, context: Context) {
        view.onPick = { [model, onInsert] emoji, tone in
            let text = tone.map(emoji.applying) ?? model.text(for: emoji)
            onInsert(text)
            model.picked(text, tone: tone)
        }
        view.onPickSticker = { [model, feedback, onInsert] sticker in
            YapStickerAction.use(sticker, model: model, feedback: feedback, playFeedback: false, onInsert: onInsert)
        }
        view.loadStickerThumbnail = { [model, thumbnails] sticker, onReady in
            if let cached = thumbnails.image(for: sticker.id) { return cached }
            thumbnails.load(sticker, from: model, onReady: onReady)
            return nil
        }
        view.onCategory = { [model] category in
            model.showStickersInEmoji(false)
            model.nowShowing(category)
        }
        view.onStickers = { [model] in model.showStickersInEmoji(true) }
        view.onPin = { [model] emoji, isPinned in model.setPinned(isPinned, emoji) }
        view.onFeel = { [feedback] feel in
            switch feel {
            case .key: feedback.keyDown(.character)
            case .tap: feedback.tap()
            case .tick: feedback.selectionChanged(now: YapKeyboardTypingSession.now())
            case .hold: feedback.holdBegan()
            case .pin(let isPinned): feedback.pinChanged(isPinned)
            }
        }
        view.show(YapEmojiPickerView.Content(
            shelf: model.emojiShelf, recentStickers: recentStickers, tones: model.skinTones,
            pinned: Set(model.favourites.pinned), canPin: model.canPinEmoji,
            isPrivacyLocked: model.isPrivacyLocked, category: model.emojiCategory,
            jump: model.emojiJump, isJumpAnimated: model.hasChosenCategory, isCompact: isCompact,
            showsStickersTab: showsStickersTab, isStickersSelected: isStickersSelected, barEnds: barEnds,
            look: YapEmojiPickerLook(
                label: UIColor(palette.label), secondaryLabel: UIColor(palette.secondaryLabel),
                plate: UIColor(palette.activeCandidateFill), plateLabel: UIColor(palette.activeCandidateLabel),
                panel: UIColor(palette.backdrop), accent: UIColor(YapTheme.accent)
            )
        ))
    }
}

/// Inline Stickers pane shown directly inside the Emoji Picker when its leading Stickers tab is
/// selected, styled to match Apple's iOS Stickers drawer: minimal `STICKERS` header, leading
/// circular `+` add tile, and borderless stickers floating directly on the keyboard tray.
private struct YapEmojiInlineStickersView: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    @ObservedObject var thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let isCompact: Bool
    let onInsert: (String) -> Void
    let onImportStickers: (() -> Void)?

    @State private var isEditing = false

    private var tileSize: CGFloat { isCompact ? 56 : 70 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("STICKERS")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.secondaryLabel)
                    .lineLimit(1)
                if let note = model.note {
                    Text(note)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondaryLabel)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityIdentifier("yap_keyboard_drawer_note")
                }
                Spacer(minLength: 4)
                if model.hasStorage {
                    if onImportStickers != nil {
                        Button {
                            feedback.tap()
                            model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.secondaryLabel)
                                .frame(width: 24, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Copied Sticker")
                        .accessibilityIdentifier("yap_keyboard_emoji_stickers_add_copied")
                    }
                    if !model.stickers.isEmpty {
                        Button(isEditing ? "Done" : "Edit") {
                            feedback.tap()
                            isEditing.toggle()
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.secondaryLabel)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("yap_keyboard_emoji_stickers_edit")
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: YapEmojiGrid.headerHeight)

            if !model.hasStorage {
                YapDrawerMessage(text: "Stickers need Full Access: Settings → Keyboards → Yap Keyboard.", palette: palette)
            } else if model.stickers.isEmpty {
                YapAppleStickersEmptyState(
                    palette: palette,
                    isCompact: isCompact,
                    primaryIdentifier: onImportStickers != nil
                        ? "yap_keyboard_emoji_stickers_import_empty"
                        : "yap_keyboard_emoji_stickers_add_copied",
                    onPrimary: {
                        feedback.tap()
                        if let onImportStickers {
                            onImportStickers()
                        } else {
                            model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                        }
                    },
                    onAddCopied: onImportStickers != nil ? {
                        feedback.tap()
                        model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                    } : nil
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(
                        rows: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 10
                    ) {
                        YapAppleAddStickerTile(
                            palette: palette,
                            diameter: isCompact ? 46 : 56,
                            tileWidth: tileSize,
                            tileHeight: nil,
                            accessibilityLabel: onImportStickers != nil ? "Add iOS Stickers" : "Add Copied Sticker",
                            accessibilityIdentifier: onImportStickers != nil
                                ? "yap_keyboard_emoji_stickers_import"
                                : "yap_keyboard_emoji_stickers_add_copied"
                        ) {
                            feedback.tap()
                            if let onImportStickers {
                                onImportStickers()
                            } else {
                                model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                            }
                        }
                        ForEach(model.stickers) { sticker in
                            YapStickerTileButton(
                                sticker: sticker, model: model, thumbnails: thumbnails, palette: palette,
                                feedback: feedback, isEditing: isEditing, tileWidth: tileSize, tileHeight: nil,
                                onInsert: onInsert
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }
                .yapWithoutScrollEdgeEffect()
            }
        }
        .onChange(of: model.stickers.isEmpty) { _, isEmpty in
            if isEmpty { isEditing = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_keyboard_emoji_stickers")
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
            query: model.searchQuery ?? "", results: model.searchResults, tones: model.skinTones,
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
            .yapWithoutScrollEdgeEffect()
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
                    .yapWithoutScrollEdgeEffect()
                }
            }
            .onChange(of: model.stickers.isEmpty) { _, isEmpty in
                if isEmpty { isEditing = false }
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

private enum YapStickerAction {
    @MainActor
    static func use(
        _ sticker: YapCustomSticker,
        model: YapKeyboardDrawerModel,
        feedback: YapKeyboardFeedbackController,
        playFeedback: Bool = true,
        onInsert: @escaping (String) -> Void
    ) {
        guard !model.isPrivacyLocked, model.stickers.contains(where: { $0.id == sticker.id }) else { return }
        if playFeedback { feedback.keyDown(.character) }
        model.used(sticker)
        if let text = model.textToInsert(sticker) {
            onInsert(text)
            return
        }
        // A keyboard can only type text. A picture is copied, for the user to paste.
        guard case .image(let format, _, _, _) = sticker.content else { return }
        model.loadImage(sticker, decode: { $0 }) { data in
            guard let data, !model.isPrivacyLocked, model.stickers.contains(where: { $0.id == sticker.id }) else { return }
            UIPasteboard.general.setData(data, forPasteboardType: format.uniformTypeIdentifier)
            model.say("Copied. Paste it in the message.")
        }
    }
}

private struct YapStickerPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.9 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Apple-style circular `+` tile placed at the leading slot of the Stickers grid.
private struct YapAppleAddStickerTile: View {
    let palette: YapKeyboardPalette
    let diameter: CGFloat
    let tileWidth: CGFloat?
    let tileHeight: CGFloat?
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(palette.functionKey)
                    .frame(width: diameter, height: diameter)
                Image(systemName: "plus")
                    .font(.system(size: diameter * 0.42, weight: .medium))
                    .foregroundStyle(palette.secondaryLabel)
            }
            .frame(maxWidth: tileWidth == nil ? .infinity : tileWidth, maxHeight: tileHeight == nil ? .infinity : tileHeight)
            .frame(width: tileWidth, height: tileHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(YapStickerPressButtonStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// Clean Apple-style empty state with a prominent circular `+` action.
private struct YapAppleStickersEmptyState: View {
    let palette: YapKeyboardPalette
    let isCompact: Bool
    let primaryIdentifier: String
    let onPrimary: () -> Void
    let onAddCopied: (() -> Void)?

    var body: some View {
        VStack(spacing: isCompact ? 6 : 10) {
            Button(action: onPrimary) {
                ZStack {
                    Circle()
                        .fill(palette.functionKey)
                        .frame(width: isCompact ? 42 : 52, height: isCompact ? 42 : 52)
                    Image(systemName: "plus")
                        .font(.system(size: isCompact ? 19 : 23, weight: .medium))
                        .foregroundStyle(palette.secondaryLabel)
                }
            }
            .buttonStyle(YapStickerPressButtonStyle())
            .accessibilityLabel("Add Stickers")
            .accessibilityIdentifier(primaryIdentifier)

            VStack(spacing: 3) {
                Text("Add Stickers")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.label)
                Text("Import your saved iOS stickers, Memoji, or copied images.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.secondaryLabel)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 24)
            }

            if let onAddCopied {
                Button(action: onAddCopied) {
                    Text("Add Copied from Clipboard")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.secondaryLabel)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(palette.functionKey.opacity(0.75)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct YapStickerDrawer: View {
    @ObservedObject var model: YapKeyboardDrawerModel
    /// The session's, which empties it when the drawer goes.
    @ObservedObject var thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let onInsert: (String) -> Void
    let onImportStickers: (() -> Void)?

    @State private var isEditing = false

    var body: some View {
        if model.hasStorage {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("STICKERS")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.secondaryLabel)
                        .lineLimit(1)
                    if let note = model.note {
                        Text(note)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.secondaryLabel)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .accessibilityIdentifier("yap_keyboard_drawer_note")
                    }
                    Spacer(minLength: 4)
                    if onImportStickers != nil {
                        Button {
                            feedback.tap()
                            model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.secondaryLabel)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Copied Sticker")
                    }
                    if !model.stickers.isEmpty {
                        Button(isEditing ? "Done" : "Edit") {
                            feedback.tap()
                            isEditing.toggle()
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.secondaryLabel)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 26)

                if model.stickers.isEmpty {
                    YapAppleStickersEmptyState(
                        palette: palette,
                        isCompact: false,
                        primaryIdentifier: "yap_keyboard_stickers_import",
                        onPrimary: {
                            feedback.tap()
                            if let onImportStickers {
                                onImportStickers()
                            } else {
                                model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                            }
                        },
                        onAddCopied: onImportStickers != nil ? {
                            feedback.tap()
                            model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                        } : nil
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 10)], spacing: 10) {
                            YapAppleAddStickerTile(
                                palette: palette,
                                diameter: 54,
                                tileWidth: nil,
                                tileHeight: 68,
                                accessibilityLabel: onImportStickers != nil ? "Import iOS Stickers" : "Add Copied Sticker",
                                accessibilityIdentifier: "yap_keyboard_stickers_import"
                            ) {
                                feedback.tap()
                                if let onImportStickers {
                                    onImportStickers()
                                } else {
                                    model.addSticker(types: YapKeyboardPasteboard.types, read: YapKeyboardPasteboard.sticker)
                                }
                            }
                            ForEach(model.stickers) { sticker in
                                YapStickerTileButton(
                                    sticker: sticker, model: model, thumbnails: thumbnails, palette: palette,
                                    feedback: feedback, isEditing: isEditing, tileWidth: nil, tileHeight: 68,
                                    onInsert: onInsert
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .yapWithoutScrollEdgeEffect()
                }
            }
            .onChange(of: model.stickers.isEmpty) { _, isEmpty in
                if isEmpty { isEditing = false }
            }
        } else {
            YapDrawerMessage(text: "Stickers need Full Access: Settings → Keyboards → Yap Keyboard.", palette: palette)
        }
    }
}

private struct YapStickerTileButton: View {
    let sticker: YapCustomSticker
    @ObservedObject var model: YapKeyboardDrawerModel
    @ObservedObject var thumbnails: YapStickerThumbnails
    let palette: YapKeyboardPalette
    let feedback: YapKeyboardFeedbackController
    let isEditing: Bool
    let tileWidth: CGFloat?
    let tileHeight: CGFloat?
    let onInsert: (String) -> Void

    var body: some View {
        Button {
            if isEditing {
                feedback.tap()
                model.delete(sticker)
            } else {
                YapStickerAction.use(sticker, model: model, feedback: feedback, onInsert: onInsert)
            }
        } label: {
            Group {
                if let text = sticker.text {
                    Text(text)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.keyLabel)
                        .lineLimit(3)
                        .minimumScaleFactor(0.7)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(palette.activeCandidateFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(palette.secondaryLabel.opacity(0.18), lineWidth: 0.75)
                                )
                                .shadow(color: Color.black.opacity(0.1), radius: 2, x: 0, y: 1)
                        )
                        .padding(3)
                } else if let image = thumbnails.image(for: sticker.id) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                        .shadow(color: Color.black.opacity(0.16), radius: 2.5, x: 0, y: 1.5)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: tileWidth == nil ? .infinity : tileWidth, maxHeight: tileHeight == nil ? .infinity : tileHeight)
            .frame(width: tileWidth, height: tileHeight)
            .scaleEffect(isEditing ? 0.94 : 1)
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if isEditing {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, YapTheme.danger)
                        .padding(2)
                }
            }
        }
        .buttonStyle(YapStickerPressButtonStyle())
        .onAppear {
            if sticker.isImage { thumbnails.load(sticker, from: model) }
        }
        .accessibilityLabel(sticker.label.isEmpty ? (sticker.text ?? "Picture sticker") : sticker.label)
        .accessibilityHint(isEditing ? "Deletes it" : (sticker.isImage ? "Copies it, to paste in the message" : "Types it"))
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
    /// Callbacks waiting for an in-flight decode (used by UIKit recent sticker cells).
    private var waiters: [UUID: [@MainActor (UIImage?) -> Void]] = [:]
    /// Goes up with every purge: a picture that was asked for before it is not kept.
    private var generation = 0

    init() {
        cache.countLimit = Self.maximumCount
        cache.totalCostLimit = Self.maximumBytes
    }

    func image(for id: UUID) -> UIImage? { cache.object(forKey: id as NSUUID) }

    func load(
        _ sticker: YapCustomSticker,
        from model: YapKeyboardDrawerModel,
        onReady: (@MainActor (UIImage?) -> Void)? = nil
    ) {
        if let existing = image(for: sticker.id) {
            onReady?(existing)
            return
        }
        if let onReady { waiters[sticker.id, default: []].append(onReady) }
        guard loading.insert(sticker.id).inserted else { return }
        let asked = generation
        model.loadImage(sticker, decode: { YapStickerImages.thumbnail(of: $0, maximumPixels: Self.maximumPixels) }) { [weak self] image in
            guard let self, self.generation == asked else { return }
            self.loading.remove(sticker.id)
            let callbacks = self.waiters.removeValue(forKey: sticker.id) ?? []
            guard let image else {
                callbacks.forEach { $0(nil) }
                return
            }
            self.objectWillChange.send()
            let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
            self.cache.setObject(image, forKey: sticker.id as NSUUID, cost: cost)
            callbacks.forEach { $0(image) }
        }
    }

    /// Cancels in-flight decodes (e.g. when switching between `.stickers` and `.emoji`) without
    /// evicting already-decoded thumbnails.
    func cancelPending() {
        generation += 1
        loading = []
        waiters = [:]
    }

    /// Lets every picture go, and those still on their way. When the drawer closes, when
    /// Privacy Lock goes on and when memory is short.
    func purge() {
        cancelPending()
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
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return sticker(from: source)
    }

    /// Transcodes in-memory image/HEIC/adaptive-glyph data into a PNG sticker within store limits.
    static func sticker(from data: Data) -> YapKeyboardDrawerModel.CopiedSticker? {
        if data.count <= YapCustomStickerStore.maximumImageBytes,
           (try? YapCustomStickerStore.validate(image: data)) != nil {
            return .image(data)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return sticker(from: source)
    }

    private static func sticker(from source: CGImageSource) -> YapKeyboardDrawerModel.CopiedSticker? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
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

    /// Apple's adaptive image glyph (iOS 18+ saved stickers / Memoji / Genmoji).
    private static let adaptiveGlyphTypeIdentifier = "com.apple.adaptive-image-glyph"

    /// A picture or saved iOS sticker where there is one, and otherwise the text. Off the main thread.
    @Sendable static func sticker() -> YapKeyboardDrawerModel.CopiedSticker? {
        let pasteboard = UIPasteboard.general
        let match: (NSItemProvider, String)? = pasteboard.itemProviders.compactMap { provider in
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                return (provider, UTType.image.identifier)
            }
            if provider.hasItemConformingToTypeIdentifier(adaptiveGlyphTypeIdentifier) {
                return (provider, adaptiveGlyphTypeIdentifier)
            }
            return nil
        }.first
        guard let (provider, typeIdentifier) = match else { return pasteboard.string.map { .text($0) } }
        // Handed over as a file, so that a large one is never in memory whole.
        let done = DispatchSemaphore(value: 0)
        let result = Box()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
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
