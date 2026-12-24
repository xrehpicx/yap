import AVKit
import SwiftUI
import UIKit
import YapCore

// How a photo taken in Yap is drawn outside the camera: its thumbnail, the page that shows it
// at full size, and the strip of a day's photos in Vibes. Its row in the Ambient timeline is
// `AmbientRailRow`'s.
//
// Privacy Lock hides summaries, and a photo follows the turn next to it: its text stays out
// of Catch-Up and its day's photos out of Vibes, while the Ambient timeline, which shows
// every turn in full, shows the photo and what was read from it too. A moment that is locked by
// itself shows its colours and a lock everywhere.

// MARK: - Pieces

/// A decoded picture and the file it was decoded from. A moment whose photo is another one now, or
/// is behind a lock, has another file name, and what was decoded before is not its picture.
///
/// It is drawn in the moment's look, when it has one that is on.
@MainActor
struct YapDecodedPicture {
    let filename: String
    let image: UIImage

    static func ready(for moment: YapVisualMoment, maxPixel: Int) -> YapDecodedPicture? {
        guard !moment.isLocked else { return nil }
        return YapVisualImageLoader.shared
            .memoryImage(filename: moment.imageFilename, maxPixel: maxPixel, look: look(of: moment))
            .map { YapDecodedPicture(filename: moment.imageFilename, image: $0) }
    }

    static func load(for moment: YapVisualMoment, maxPixel: Int) async -> YapDecodedPicture? {
        guard !moment.isLocked else { return nil }
        return await YapVisualImageLoader.shared
            .image(filename: moment.imageFilename, maxPixel: maxPixel, look: look(of: moment))
            .map { YapDecodedPicture(filename: moment.imageFilename, image: $0) }
    }

    private static func look(of moment: YapVisualMoment) -> YapLookRecipe? {
        moment.drawnLook(YapLookSwitches.shared.rules)
    }

    /// Changes whenever another picture is to be drawn.
    static func key(of moment: YapVisualMoment, _ rules: YapLookRules) -> String {
        "\(moment.imageFilename)|\(moment.drawnLook(rules)?.drawingKey ?? "")"
    }

    func shows(_ moment: YapVisualMoment) -> Bool {
        !moment.isLocked && filename == moment.imageFilename
    }
}

/// All there is to see of a moment behind a lock: its colours, and the lock.
struct YapLockedMomentFace: View {
    let moment: YapVisualMoment
    /// The size of the lock.
    let glyph: CGFloat

    var body: some View {
        VibePaletteGradient(palette: moment.displayPalette)
            .overlay {
                Image(systemName: "lock.fill")
                    .font(.system(size: glyph, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
            }
    }
}

/// The decoded photo, or its own colors until it is. Of a locked moment its colours and a lock,
/// from the same update of the screen on that the lock is in: the photo does not fade out.
struct YapVisualThumbnail: View {
    let moment: YapVisualMoment
    var side: CGFloat = 64
    var cornerRadius: CGFloat = 12

    /// Thumbnails share one decoded size, so a photo is decoded once for every place it is small.
    static let pixelSize = 320

    @State private var picture: YapDecodedPicture?
    @ObservedObject private var looks = YapLookSwitches.shared

    init(moment: YapVisualMoment, side: CGFloat = 64, cornerRadius: CGFloat = 12) {
        self.moment = moment
        self.side = side
        self.cornerRadius = cornerRadius
        _picture = State(initialValue: .ready(for: moment, maxPixel: Self.pixelSize))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if moment.isLocked {
                YapLockedMomentFace(moment: moment, glyph: max(10, side * 0.26))
                    .transition(.identity)
            } else {
                VibePaletteGradient(palette: moment.displayPalette)
                    .overlay {
                        if let picture, picture.shows(moment) {
                            Image(uiImage: picture.image)
                                .resizable()
                                .scaledToFill()
                                .transition(.identity)
                        }
                    }
                    .transition(.identity)
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
        .task(id: YapDecodedPicture.key(of: moment, looks.rules)) {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: Self.pixelSize)
            guard !Task.isCancelled else { return }
            picture = loaded
        }
    }
}

extension YapVisualMoment {
    /// The photo's colors, or a quiet gray for one that has none.
    var displayPalette: YapVibesPalette {
        dominantPalette ?? YapLocalVibesBuilder.palette(for: nil, seed: imageFilename)
    }

    /// "Meeting · 2:14 PM", as a turn says where and when it was heard.
    var timelineLabel: String {
        "\(meetingId != nil ? "Meeting" : "Ambient") · \(capturedAt.formatted(date: .omitted, time: .shortened))"
    }
}

/// Marks the photo that is its day's Vibes cover. The one place a photo shows Yap's orange:
/// it marks a selection, as it does on the tab bar.
///
/// With "Real-Photo Day Covers" off the photo is chosen but Vibes does not show it: the
/// mark says so, and is not orange.
struct YapVibesCoverMark: View {
    var isShownInVibes = true

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isShownInVibes ? "sparkles" : "eye.slash")
                .imageScale(.small)
                .foregroundStyle(isShownInVibes ? AnyShapeStyle(YapTheme.accent) : AnyShapeStyle(.secondary))
            Text(YapPhotoCoverCopy.mark(useRealPhotoDayCovers: isShownInVibes))
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(YapPhotoCoverCopy.markAccessibilityLabel(useRealPhotoDayCovers: isShownInVibes))
        .accessibilityIdentifier("visual_cover_mark")
    }
}

/// The corner badge on a day's album art when the art is a real photo.
struct YapRealPhotoBadge: View {
    var body: some View {
        Image(systemName: "camera.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(.black.opacity(0.45), in: Circle())
            .padding(7)
            .accessibilityHidden(true)
    }
}

/// `Whiteboard`, `Slide`, `Photo` or `Cover`: the same quiet capsule a turn's mood gets.
struct YapVisualKindPill: View {
    let kind: YapVisualMomentKind

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: kind.symbolName)
                .imageScale(.small)
            Text(kind.displayLabel)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.displayLabel)
        .accessibilityIdentifier("visual_kind_pill")
    }
}

// MARK: - Timeline Row

/// A photo in the Ambient timeline: thumbnail, kind, what was read or said, and its actions.
struct YapVisualMomentRow: View {
    let moment: YapVisualMoment

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var viewing: YapVisualMoment?
    @State private var deleteFailed = false
    @Namespace private var zoom

    /// What Copy puts on the clipboard: the caption and the text in the photo.
    private var copyableText: String? {
        let parts = [moment.trimmedCaption, moment.trimmedOCRText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            YapVisualThumbnail(moment: moment)
                .yapMomentZoomSource(moment.id, in: zoom)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    YapVisualKindPill(kind: moment.kind)
                    // A photo taken as a cover says so in its kind. With "Real-Photo Day
                    // Covers" off it is marked as well, as any cover is: hidden.
                    if moment.useAsDayCover, moment.kind != .dayCover || !showsPhotoCovers {
                        YapVibesCoverMark(isShownInVibes: showsPhotoCovers)
                    }
                    Spacer(minLength: 4)
                    Text(moment.timelineLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                text
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            viewing = moment
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows the photo")
        .accessibilityIdentifier("ambient_visual_row")
        .yapMomentViewer($viewing, in: zoom, model: model)
        .yapDeleteFailure($deleteFailed) { visual.delete(moment) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleteFailed = !visual.delete(moment)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading) {
            // A swipe has room for a title and nothing else, so it is not offered where
            // the title alone would promise a cover that Vibes is not going to show.
            if YapPhotoCoverCopy.offersSwipe(isCover: moment.useAsDayCover, useRealPhotoDayCovers: showsPhotoCovers) {
                coverButton
                    .tint(Color(uiColor: .systemGray))
            }
        }
        .contextMenu {
            coverButton
            if let copyableText {
                Button {
                    model.copyToClipboard(copyableText)
                } label: {
                    Label("Copy Text", systemImage: "doc.on.doc")
                }
            }
            Button(role: .destructive) {
                deleteFailed = !visual.delete(moment)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// "Real-Photo Day Covers": off, Vibes shows no photo as a cover.
    private var showsPhotoCovers: Bool {
        model.settings.useRealPhotoDayCovers
    }

    private var coverButton: some View {
        Button {
            YapHaptics.light()
            visual.setDayCover(moment, !moment.useAsDayCover)
        } label: {
            Label {
                Text(moment.useAsDayCover ? "Remove as Vibes Cover" : "Set as Vibes Cover")
                // In the menu, the line under the title: the choice is kept, and Vibes
                // does not show it while the switch is off.
                if !showsPhotoCovers, !moment.useAsDayCover {
                    Text(YapPhotoCoverCopy.offNote)
                }
            } icon: {
                Image(systemName: moment.useAsDayCover ? "minus.circle" : "sparkles")
            }
        }
        .accessibilityHint(showsPhotoCovers || moment.useAsDayCover ? "" : YapPhotoCoverCopy.offExplanation)
        .accessibilityIdentifier("ambient_visual_cover_action")
    }

    @ViewBuilder
    private var text: some View {
        if moment.isLocked {
            Text(YapMomentAuthenticator.lockedLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        if let caption = moment.trimmedCaption {
            Text(caption)
                .font(.body)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ambient_visual_caption")
        }
        if let ocr = moment.trimmedOCRText {
            Text(YapVisualOCRText.preview(ocr))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ambient_visual_ocr")
        } else if visual.readingIDs.contains(moment.id) {
            Text("Reading text…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// The photo is still there: that it is to go could not be written down. `retry` deletes it, and
    /// returns whether it is gone.
    func yapDeleteFailure(_ isShown: Binding<Bool>, retry: @escaping () -> Bool) -> some View {
        alert("Couldn't delete. Try again.", isPresented: isShown) {
            Button("Try Again", role: .destructive) {
                // Once this alert is gone, which takes its state with it.
                Task { @MainActor in
                    if !retry() { isShown.wrappedValue = true }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The photo is still here. This iPhone's storage may be full.")
        }
    }
}

// MARK: - A Moment, Full Size

/// A photo or a clip on the whole screen, with nothing on it that a tap does not take away. The
/// rest of what there is to know about it is in a drawer that is pulled up: what was said around
/// it, its caption, all of its text, its page and its place in Vibes.
///
/// A swipe goes through the day in the order it was taken. The words in the photo can be selected
/// where they are. A locked moment shows its colours and a lock until Face ID opens it, and what
/// was decoded, copied or being played is let go of the moment it is locked again.
struct YapVisualMomentDetailView: View {
    let momentID: UUID

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// The moment that was swiped to. `nil` is still the one it was opened on.
    @State private var swipedTo: UUID?
    /// The picture of the moment shown, and of no other.
    @State private var image: UIImage?
    @State private var words = YapSealedWords()
    /// Where its lines of text are, for the double tap.
    @State private var lines: [YapRedactionRect] = []
    @State private var transcript: YapMomentTranscript?
    @State private var isChromeVisible = true
    @State private var isDrawerOpen = false
    /// The words selected on the photo.
    @State private var selection = ""
    /// The photo without blocks, while they are being placed.
    @State private var redacting: UIImage?
    /// The photo that goes nowhere for as long as that takes.
    @State private var heldForBlocks: UUID?
    @State private var notice: String?
    @State private var copied = false
    @State private var isSplittingReceipt = false
    @State private var isConfirmingDelete = false
    @State private var isEditingCaption = false
    @State private var captionDraft = ""
    /// Plays the clip, when this is one.
    @State private var player: AVPlayer?
    /// What is played and shared: a copy, and never the file Yap keeps. It is deleted with
    /// this page.
    @State private var staged: YapStagedMoment?
    /// The picture in its look. `image` stays as it was taken: that is what is read, and what is
    /// shown while it is held.
    @State private var graded: UIImage?
    /// The same, as a copy to share. Deleted with `staged`.
    @State private var stagedInLook: YapStagedMoment?
    /// The clip is played in its look by this, and as it was filmed without.
    @State private var clipLook: AVVideoComposition?
    /// The picture is held, to see the original.
    @State private var isPeeking = false
    /// The sticker that was just lifted out of the photo, to look at and share.
    @State private var lifted: YapLiftedSticker?
    @State private var lifting: Task<Void, Never>?
    @ObservedObject private var looks = YapLookSwitches.shared

    /// Wherever it was opened from, nothing of the photo or the clip is here under the lock.
    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled || visual.isPrivacyLocked
    }

    private var shownID: UUID { swipedTo ?? momentID }

    /// The moment shown is one whose content may be: it is not locked, or Face ID has opened it.
    private var isOpen: Bool {
        !isPrivacyLocked && visual.moment(shownID).map(visual.access.allows) ?? false
    }

    /// Yap is on its way off the screen, with something on it that took Face ID to see: a locked
    /// moment, or a photo without the blocks it has.
    private var hidesFromSwitcher: Bool {
        guard scenePhase != .active, !isPrivacyLocked, let moment = visual.moment(shownID) else { return false }
        return moment.isLocked || (redacting != nil && moment.isRedacted)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                if isPrivacyLocked {
                    ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                        .accessibilityIdentifier("visual_detail_locked")
                    closeOnly
                } else if let redacting, let moment = visual.moment(shownID) {
                    YapRedactionEditor(image: redacting, recipe: moment.redaction, onCancel: endRedacting) { recipe in
                        guard await visual.redact(moment, with: recipe) else { return false }
                        // The picture and the copy to share from before the blocks go here and now.
                        evict()
                        say(recipe.isEmpty ? "Blocks removed" : "Covered")
                        return true
                    }
                } else if let moment = visual.moment(shownID) {
                    content(moment, size: geo.size, insets: geo.safeAreaInsets)
                } else {
                    ContentUnavailableView(
                        "Photo Deleted",
                        systemImage: "photo",
                        description: Text("This photo is no longer on this iPhone.")
                    )
                    closeOnly
                }
                // The app switcher keeps a picture of the screen. Not of what a lock is on.
                if hidesFromSwitcher, let moment = visual.moment(shownID) {
                    VibePaletteGradient(palette: moment.displayPalette).ignoresSafeArea()
                }
            }
        }
        // A photo is looked at in the dark, whatever the rest of the app is set to.
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .toggleStyle(YapSwitchStyle())
        .statusBarHidden(!isChromeVisible)
        .presentationBackground(.black)
        .presentationDragIndicator(.hidden)
        .onChange(of: isPrivacyLocked, initial: true) { _, locked in
            guard locked else { return }
            // A clip being played stops, and neither it nor the picture is held on to.
            player?.pause()
            player = nil
            dropStagedCopy()
            image = nil
            dropLook()
            letGoOfWords()
            isEditingCaption = false
            captionDraft = ""
            isSplittingReceipt = false
            letGoOfSticker()
        }
        // Locked again, by its button or because Yap left the screen: at once, and not when the
        // next picture has been read.
        .onChange(of: isOpen) { _, isOpen in
            if !isOpen { evict() }
        }
        // Yap left the screen while blocks were being moved: the photo without them goes.
        .onChange(of: visual.access) { _, access in
            if redacting != nil, visual.moment(shownID)?.isRedacted == true, !access.open.contains(shownID) { redacting = nil }
        }
        // The blocks are on, or were given up: nothing keeps the photo here any longer.
        .onChange(of: redacting == nil) { _, isOver in
            if isOver { endHoldForBlocks() }
        }
        .onDisappear {
            endHoldForBlocks()
            letGoOfSticker()
            // A caption still being dictated for this photo ends with what was said.
            if visual.captioningID == shownID {
                visual.finishVoiceCaption()
            }
            player?.pause()
            player = nil
            dropStagedCopy()
            image = nil
            dropLook()
            letGoOfWords()
            visual.closeLockedMoments()
        }
        .sheet(item: $lifted) { YapLiftedStickerSheet(lifted: $0).environmentObject(model) }
        .accessibilityIdentifier("visual_detail_view")
    }

    // MARK: Holding On and Letting Go

    /// What a picture was read for. Another one of any of these is another picture.
    private struct Shown: Equatable {
        var id: UUID
        var filename: String
        var isOpen: Bool
    }

    /// Everything that was read, copied or decoded of the moment shown.
    private func evict() {
        player?.pause()
        player = nil
        dropStagedCopy()
        image = nil
        dropLook()
        letGoOfWords()
        letGoOfSticker()
    }

    private func dropLook() {
        graded = nil
        clipLook = nil
        isPeeking = false
    }

    private func letGoOfWords() {
        words = YapSealedWords()
        lines = []
        transcript = nil
        selection = ""
        redacting = nil
        copied = false
    }

    /// Reads the moment shown. Under its lock there is nothing to read.
    private func load(_ moment: YapVisualMoment) async {
        guard isOpen else {
            evict()
            return
        }
        words = visual.words(of: moment)
        updateTranscript(moment)
        let loaded: UIImage?
        if moment.isLocked {
            // Not through the loader, which keeps what it has decoded.
            let data = visual.store.visualMomentImageData(for: moment, access: visual.access)
            loaded = await Task.detached(priority: .userInitiated) {
                data.flatMap { YapVisualImageProcessor.decode($0) }.map { UIImage(cgImage: $0) }
            }.value
        } else {
            loaded = await YapVisualImageLoader.shared.image(
                filename: moment.imageFilename, maxPixel: YapVisualImageProcessor.maxLongEdge
            )
        }
        // Drawn before it is shown, so that it is not seen changing.
        let look = drawnLook(moment)
        let inLook = moment.isVideo ? nil : await Self.drawn(loaded, in: look)
        guard !Task.isCancelled, isOpen, shownID == moment.id else { return }
        image = loaded
        graded = inLook
        await stage(moment)
        await stageLook(moment, look)
        // It was changed while it was being drawn.
        if let current = visual.moment(moment.id), drawnLook(current) != look { await drawLook(current) }
        // Where the lines are, once there is nothing more urgent. Not of a clip: it has no words
        // to zoom to.
        guard !moment.isVideo, !Task.isCancelled, let picture = loaded?.cgImage else { return }
        let found = await Task.detached(priority: .utility) {
            YapPageVision.targets(in: picture, faces: false).map(\.rect)
        }.value
        guard !Task.isCancelled, isOpen, shownID == moment.id else { return }
        lines = found
    }

    /// Copies the clip or the photo for as long as this page is shown.
    private func stage(_ moment: YapVisualMoment) async {
        let store = visual.store
        let access = visual.access
        let copy = await Task.detached(priority: .userInitiated) { store.stageVisualMoment(moment, access: access) }.value
        // Closed or locked in the meantime: the copy goes as it is let go of here.
        guard !Task.isCancelled, isOpen, shownID == moment.id else { return }
        dropStagedCopy()
        staged = copy
        player = moment.isVideo ? copy.map { AVPlayer(url: $0.url) } : nil
        if let player {
            YapAudiblePlayback.shared.register(player) { [weak player] in
                player.map { $0.timeControlStatus != .paused } ?? false
            }
        }
    }

    private func dropStagedCopy() {
        staged?.remove()
        staged = nil
        stagedInLook?.remove()
        stagedInLook = nil
    }

    // MARK: Look

    /// The look the moment is shown in, or `nil` when it is shown as it was taken.
    private func drawnLook(_ moment: YapVisualMoment) -> YapLookRecipe? {
        moment.drawnLook(looks.rules, words: words)
    }

    private static func drawn(_ image: UIImage?, in look: YapLookRecipe?) async -> UIImage? {
        guard let look, let picture = image?.cgImage else { return nil }
        return await Task.detached(priority: .userInitiated) {
            UIImage(cgImage: YapLookRenderer.image(picture, in: look))
        }.value
    }

    /// Draws the picture that is open again: its look was turned on or off, or text was found in it.
    private func drawLook(_ moment: YapVisualMoment) async {
        let look = drawnLook(moment)
        let inLook = moment.isVideo ? nil : await Self.drawn(image, in: look)
        guard isDrawn(moment.id, in: look), image != nil else { return }
        graded = inLook
        await stageLook(moment, look)
    }

    /// Whether a picture that was being drawn in `look` is still the one to show: not when the page
    /// was turned, locked, or given another look meanwhile.
    private func isDrawn(_ id: UUID, in look: YapLookRecipe?) -> Bool {
        guard !Task.isCancelled, isOpen, shownID == id, let current = visual.moment(id) else { return false }
        return drawnLook(current) == look
    }

    /// What is shared of a photo in its look, and what a clip is played with. The clip itself is
    /// shared as it was filmed.
    private func stageLook(_ moment: YapVisualMoment, _ look: YapLookRecipe?) async {
        if moment.isVideo {
            var composition: AVVideoComposition?
            if let look, let asset = player?.currentItem?.asset {
                composition = await YapLookRenderer.composition(for: asset, in: look)
            }
            guard isDrawn(moment.id, in: look) else { return }
            clipLook = composition
            return
        }
        var copy: YapStagedMoment?
        if let look, let picture = image?.cgImage {
            copy = await Task.detached(priority: .userInitiated) {
                YapLookRenderer.jpegData(picture, in: look).flatMap { YapStagedMoment(jpegData: $0) }
            }.value
        }
        guard isDrawn(moment.id, in: look) else { return }
        stagedInLook?.remove()
        stagedInLook = copy
    }

    private func updateTranscript(_ moment: YapVisualMoment) {
        transcript = YapMomentTranscript.around(
            moment, turns: model.turns, privacyLockEnabled: isPrivacyLocked,
            isUnlocked: visual.access.open.contains(moment.id)
        )
    }

    // MARK: Page

    /// The day's moments, in the order they were taken.
    private func day(of moment: YapVisualMoment) -> [YapVisualMoment] {
        visual.moments(onDay: YapVibesDates.dayKey(for: moment.capturedAt, calendar: .current), calendar: .current)
    }

    private func show(_ id: UUID) {
        guard id != shownID else { return }
        let before = shownID
        if visual.captioningID == before { visual.finishVoiceCaption() }
        evict()
        visual.closeLockedMoment(before)
        swipedTo = id
    }

    private func content(_ moment: YapVisualMoment, size: CGSize, insets: EdgeInsets) -> some View {
        let peek = YapMomentDrawer<EmptyView, EmptyView>.peek + insets.bottom
        let day = day(of: moment)
        return ZStack(alignment: .bottom) {
            TabView(selection: Binding(get: { shownID }, set: { show($0) })) {
                ForEach(day) { item in
                    page(item, isShown: item.id == moment.id, bottomInset: isChromeVisible ? peek + 48 : 0)
                        .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar(moment)
                Spacer(minLength: 0)
                if let notice {
                    Text(notice)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Color.black.opacity(0.72), in: Capsule())
                        .padding(.bottom, 8)
                        .transition(.opacity)
                        .accessibilityIdentifier("visual_detail_notice")
                }
                if !selection.isEmpty { selectionBar }
                if let player, let transcript, !transcript.markers.isEmpty {
                    YapClipMarkers(player: player, transcript: transcript)
                        .padding(.horizontal, 24)
                }
                if day.count > 1 {
                    YapMomentFilmstrip(moments: day, current: moment.id, onPick: show)
                        .padding(.vertical, 6)
                }
                YapMomentDrawer(isOpen: $isDrawerOpen, height: size.height + insets.bottom, bottomInset: insets.bottom) {
                    toolbar(moment)
                } content: {
                    cards(moment)
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .opacity(isChromeVisible ? 1 : 0)
            .allowsHitTesting(isChromeVisible)
            .accessibilityHidden(!isChromeVisible)
        }
        .animation(.easeOut(duration: 0.18), value: isChromeVisible)
        .animation(.easeOut(duration: 0.18), value: selection.isEmpty)
        .animation(.easeOut(duration: 0.18), value: notice)
        .task(id: Shown(id: moment.id, filename: moment.imageFilename, isOpen: isOpen)) {
            await load(moment)
        }
        // Covered, uncovered, or the page's other picture: what was read of the last one is let go
        // of before the new one is read.
        .onChange(of: moment.imageFilename) { _, _ in evict() }
        // The text has been read, or a caption was said.
        .onChange(of: [moment.caption, moment.ocrText]) { _, _ in words = visual.words(of: moment) }
        .onChange(of: visual.sealedRevision) { _, _ in words = visual.words(of: moment) }
        .onChange(of: drawnLook(moment)) { _, _ in
            guard image != nil else { return }
            Task { await drawLook(moment) }
        }
        // A meeting that is still being recorded says more.
        .onChange(of: model.turns.count) { _, _ in if isOpen { updateTranscript(moment) } }
        .confirmationDialog(moment.isVideo ? "Delete Clip?" : "Delete Photo?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(moment.isVideo ? "Delete Clip" : "Delete Photo", role: .destructive) {
                player?.pause()
                guard visual.delete(moment) else {
                    say("Couldn't delete. Try again.")
                    return
                }
                dismiss()
            }
        } message: {
            Text(moment.isVideo
                ? "The clip and the text read from it are removed from this iPhone. This can't be undone."
                : "The photo and the text read from it are removed from this iPhone. This can't be undone.")
        }
        .alert("Caption", isPresented: $isEditingCaption) {
            TextField("What is this?", text: $captionDraft)
            Button("Save") {
                visual.setCaption(moment.id, captionDraft)
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// One moment of the day. Only the one that is shown has its picture at full size, its words
    /// and its player.
    @ViewBuilder
    private func page(_ moment: YapVisualMoment, isShown: Bool, bottomInset: CGFloat) -> some View {
        if !visual.access.allows(moment) {
            YapLockedMomentView(moment: moment) { unlock(moment) }
                .transition(.identity)
        } else if isShown, moment.isVideo, let player {
            // The clip itself, with the system's own controls.
            YapClipPlayer(player: player, bottomInset: bottomInset, look: clipLook) { isPeeking = $0 }
                .overlay(alignment: .top) { peekBadge }
                .accessibilityLabel("\(moment.displayLabel), \(moment.video?.durationLabel ?? "")")
                .accessibilityIdentifier("visual_detail_video")
                .transition(.identity)
        } else if isShown, !moment.isVideo, let image {
            YapGlimpsePlayerView(moment: moment) {
                YapMomentCanvas(
                    image: image, graded: graded, lines: lines, isLiveTextEnabled: redacting == nil,
                    isChromeVisible: isChromeVisible, bottomInset: bottomInset,
                    onTap: {
                        if isDrawerOpen { isDrawerOpen = false } else { isChromeVisible.toggle() }
                    },
                    onSelection: { selection = $0 },
                    onPeek: { isPeeking = $0 }
                )
            }
            .overlay(alignment: .top) { peekBadge }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(moment.kind.displayLabel) photo")
            .accessibilityIdentifier("visual_detail_photo")
            .transition(.identity)
        } else {
            YapMomentPoster(moment: moment)
                .transition(.identity)
        }
    }

    @ViewBuilder
    private var peekBadge: some View {
        if isPeeking { YapLookPeekBadge().padding(.top, 118) }
    }

    // MARK: Over the Photo

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.black.opacity(0.45), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Done")
        .accessibilityIdentifier("visual_detail_done")
    }

    private var closeOnly: some View {
        VStack {
            HStack {
                closeButton
                Spacer()
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private func topBar(_ moment: YapVisualMoment) -> some View {
        HStack(spacing: 10) {
            closeButton
            Spacer(minLength: 0)
            VStack(spacing: 1) {
                Text(moment.displayLabel)
                    .font(.subheadline.weight(.semibold))
                Text(moment.capturedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(Color.black.opacity(0.45), in: Capsule())
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    /// For the words selected on the photo. They are not typed into anything from here: they wait
    /// for the keyboard.
    private var selectionBar: some View {
        HStack(spacing: 8) {
            Button {
                sendToKeyboard(selection)
            } label: {
                Label("Send to Keyboard", systemImage: "keyboard")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Color.white, in: Capsule())
            }
            .accessibilityIdentifier("visual_detail_selection_send")
            Button {
                model.copyToClipboard(selection)
                say("Copied")
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Color.black.opacity(0.72), in: Capsule())
            }
            .accessibilityIdentifier("visual_detail_selection_copy")
        }
        .buttonStyle(.plain)
        .padding(.bottom, 8)
        .transition(.opacity)
    }

    private func say(_ text: String) {
        notice = text
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if notice == text { notice = nil }
        }
    }

    // MARK: Toolbar

    /// Share, Redact, Lock and the rest, on the drawer's handle.
    private func toolbar(_ moment: YapVisualMoment) -> some View {
        HStack(spacing: 0) {
            Group {
                if let staged, let stagedInLook, graded != nil {
                    YapLookShareMenu(moment: moment, drawn: stagedInLook, original: staged) {
                        toolLabel("Share", "square.and.arrow.up")
                    }
                } else if let staged {
                    // The picture as it is shown: blocks are in it, solid.
                    ShareLink(item: staged.url) {
                        toolLabel("Share", "square.and.arrow.up")
                    }
                } else {
                    toolLabel("Share", "square.and.arrow.up").opacity(0.4)
                }
            }
            .accessibilityLabel(moment.isVideo ? "Share Clip" : "Share Photo")
            .accessibilityIdentifier("visual_detail_share")
            Button { startRedacting(moment) } label: {
                toolLabel("Redact", "rectangle.fill.on.rectangle.angled.fill")
            }
            // A clip has too many pictures to cover one by one, and a locked photo is opened for
            // good first.
            .disabled(moment.isVideo || moment.isLocked)
            .opacity(moment.isVideo || moment.isLocked ? 0.4 : 1)
            .accessibilityHint(moment.isVideo ? "Not for clips" : "Covers parts of the photo with solid blocks")
            .accessibilityIdentifier("visual_detail_redact")
            Button { toggleLock(moment) } label: {
                toolLabel(moment.isLocked && !isOpen ? "Unlock" : "Lock", moment.isLocked && !isOpen ? "lock.open.fill" : "lock.fill")
            }
            .accessibilityLabel(moment.isLocked && !isOpen ? "Unlock" : "Lock with \(YapMomentAuthenticator.name)")
            .accessibilityIdentifier("visual_detail_lock")
            Menu {
                if moment.isLocked, isOpen {
                    Button {
                        if visual.removeLock(moment.id) { say("Lock removed") } else { say("The lock couldn't be removed") }
                    } label: {
                        Label("Remove Lock", systemImage: "lock.slash")
                    }
                    .accessibilityIdentifier("visual_detail_remove_lock")
                }
                if YapStickerLift.isOffered(for: moment, isPrivacyLocked: isPrivacyLocked) {
                    Button { liftSticker(moment) } label: {
                        Label("Lift Sticker", systemImage: "person.and.background.dotted")
                    }
                    .disabled(image == nil || lifting != nil)
                    .accessibilityIdentifier("visual_detail_lift_sticker")
                }
                if !isPrivacyLocked {
                    Button { lifted = YapLiftedSticker() } label: {
                        Label("Lifted Stickers", systemImage: "face.smiling")
                    }
                    .accessibilityIdentifier("visual_detail_lifted_stickers")
                }
                if moment.isRedacted, !moment.isLocked {
                    Button { restoreOriginal(moment) } label: {
                        Label("Remove All Blocks", systemImage: "rectangle.dashed")
                    }
                    .accessibilityIdentifier("visual_detail_remove_blocks")
                }
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label(moment.isVideo ? "Delete Clip" : "Delete Photo", systemImage: "trash")
                }
                .accessibilityIdentifier("visual_detail_delete")
            } label: {
                toolLabel("More", "ellipsis")
            }
            .accessibilityIdentifier("visual_detail_more")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
    }

    private func toolLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(height: 22)
            Text(title)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .contentShape(Rectangle())
    }

    private func unlock(_ moment: YapVisualMoment) {
        Task { _ = await visual.openLocked(moment) }
    }

    // MARK: Lift Sticker

    /// Cuts out what stands out in the photo, as it is shown, look and blocks included.
    private func liftSticker(_ moment: YapVisualMoment) {
        guard YapStickerLift.isOffered(for: moment, isPrivacyLocked: isPrivacyLocked), lifting == nil,
              let picture = (graded ?? image)?.cgImage else { return }
        YapHaptics.light()
        say("Lifting…")
        let store = visual.store
        let caption = words.caption
        // The same number later on means that the lock has not been on in between.
        let unlocked = store.confirmedUnlockedGeneration
        lifting = Task {
            defer { lifting = nil }
            do {
                let sticker = try await YapStickerCutoutService.lift(picture, caption: caption, store: store) {
                    unlocked == nil || store.confirmedUnlockedGeneration != unlocked
                }
                guard !Task.isCancelled, isOpen, shownID == moment.id else { return }
                notice = nil
                YapHaptics.success()
                lifted = YapLiftedSticker(newest: sticker.id, isOnKeyboard: sticker.isOnKeyboard)
            } catch {
                guard !Task.isCancelled, isOpen, shownID == moment.id else { return }
                YapHaptics.warning()
                say((error as? YapStickerLiftError ?? .notSaved).message)
            }
        }
    }

    private func letGoOfSticker() {
        lifting?.cancel()
        lifted = nil
    }

    /// Lock needs one tap and nothing else. Opening needs Face ID.
    private func toggleLock(_ moment: YapVisualMoment) {
        if moment.isLocked, !isOpen {
            unlock(moment)
            return
        }
        guard visual.lock(moment) else {
            YapHaptics.warning()
            say(YapMomentAuthenticator.isAvailable ? "That couldn't be locked" : "Set a passcode on this iPhone first")
            return
        }
        evict()
        isDrawerOpen = false
        YapHaptics.success()
        say(YapMomentAuthenticator.lockedLabel)
    }

    /// The editor, on the photo as it was before any block. Seeing that again takes Face ID.
    ///
    /// From here on the photo goes nowhere until the editor is closed, wherever it was opened from
    /// and whatever Yap is asked to send meanwhile.
    private func startRedacting(_ moment: YapVisualMoment) {
        guard heldForBlocks == nil else { return }
        heldForBlocks = moment.id
        visual.beginEditing(moment.id)
        Task {
            var isPlacing = false
            defer { if !isPlacing { endHoldForBlocks() } }
            if moment.isRedacted {
                guard await visual.openLocked(moment, reason: "Show the photo without its blocks.") else { return }
            }
            guard let data = visual.photoForRedaction(of: moment) else { return }
            let picture = await Task.detached(priority: .userInitiated) {
                YapVisualImageProcessor.decode(data).map { UIImage(cgImage: $0) }
            }.value
            // As it is now. Yap may have left the screen while the photo was being decoded, and
            // what Face ID allowed went with it: that the page is still open says nothing of that.
            guard let picture, isOpen, shownID == moment.id, let current = visual.moment(moment.id),
                  current.imageFilename == moment.imageFilename, visual.access.allowsOriginal(of: current) else { return }
            isDrawerOpen = false
            selection = ""
            isPlacing = true
            redacting = picture
        }
    }

    private func endRedacting() {
        redacting = nil
        if visual.moment(shownID)?.isLocked == false { visual.closeLockedMoment(shownID) }
    }

    private func endHoldForBlocks() {
        guard let id = heldForBlocks else { return }
        heldForBlocks = nil
        visual.endEditing(id)
    }

    private func restoreOriginal(_ moment: YapVisualMoment) {
        Task {
            guard await visual.openLocked(moment, reason: "Show the photo without its blocks.") else { return }
            say(visual.removeRedaction(moment) ? "Blocks removed" : "The blocks couldn't be removed")
        }
    }

    private func sendToKeyboard(_ text: String) {
        guard visual.sendToKeyboard(text, source: .photo) else {
            YapHaptics.warning()
            say("That couldn't be left for the keyboard")
            return
        }
        YapHaptics.success()
        say(YapIncomingChipPayload.confirmation)
    }

    // MARK: Cards

    /// The receipt this is a photo of, when there is a total to be read on it.
    private func receipt(_ moment: YapVisualMoment) -> YapReceipt? {
        YapReceiptLineReader.receipt(
            ocrText: words.ocrText, capturedAt: moment.capturedAt,
            currencyHint: Locale.current.currency?.identifier, gate: model.pureYapGate
        )
    }

    @ViewBuilder
    private func cards(_ moment: YapVisualMoment) -> some View {
        // Of a locked one too: it says nothing of what is in it.
        let leftovers = visual.photosLeftovers.filter { $0.momentID == moment.id }
        if !leftovers.isEmpty { leftoverCard(moment, leftovers) }
        if isOpen {
            if let reason = visual.hold.reason(moment.id) {
                heldCard(moment, reason)
            } else if isStuck(moment) {
                stuckCard
            }
            // First, and not there at all when nothing was said. What was said about the photo is
            // the caption, under it, and never in it.
            if let transcript {
                YapSaidAroundCard(transcript: transcript, player: player) { jump(to: $0) }
                    .id(moment.id)
            }
            captionCard(moment)
            if moment.kind.readsText { textCard(moment) }
            if let page = moment.page, !moment.isRedacted, !moment.isLocked { pageCard(moment, page) }
            if let look = moment.look, let state = moment.lookState(looks.rules, words: words) {
                YapDrawerCard {
                    YapLookRow(
                        state: state,
                        options: YapLookBypass.options(
                            for: look, isDocument: moment.isDocument(words: words),
                            staysOffDocuments: looks.rules.staysOffDocuments
                        )
                    ) { visual.setLook(moment.id, YapLookBypass.choice(for: $0)) }
                }
            }
            // A day's cover is a picture: a clip is not offered as one, nor a photo behind a lock.
            if !moment.isVideo, !moment.isLocked { coverCard(moment) }
        } else {
            YapDrawerCard {
                Label(YapMomentAuthenticator.lockedLabel, systemImage: "lock.fill")
                    .foregroundStyle(.secondary)
            }
        }
        Text(footer(for: moment))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("visual_detail_footer")
    }

    /// Photos has a copy from before the blocks or the lock, or may have.
    private func leftoverCard(_ moment: YapVisualMoment, _ leftovers: [YapPhotosLeftover]) -> some View {
        YapDrawerCard(YapPhotosLeftover.title(for: leftovers)) {
            Text(YapPhotosLeftover.message(for: leftovers))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_photos_leftover")
            Button {
                visual.forgetPhotosLeftovers(of: moment.id)
            } label: {
                Label("I Deleted It", systemImage: "checkmark.circle")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Stops showing this")
            .accessibilityIdentifier("visual_detail_photos_leftover_done")
        }
    }

    /// A photo that waits for the user's word, and the way to give it.
    private func heldCard(_ moment: YapVisualMoment, _ reason: YapCaptureHold.Reason) -> some View {
        YapDrawerCard("Kept on this iPhone") {
            Text(heldBecause(reason))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_held")
            Button {
                visual.sendAsItIs(moment.id)
                say("No longer held")
            } label: {
                Label("Stop Holding It", systemImage: "arrow.up.circle")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Lets it go where your photos go")
            .accessibilityIdentifier("visual_detail_stop_holding")
            if reason == .recordLost {
                Button {
                    visual.sendAllThatWereLostTrackOf()
                    say("No longer held")
                } label: {
                    Label("Stop Holding All of Them", systemImage: "arrow.up.circle")
                        .modifier(YapDrawerKey())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Lets every photo kept for this reason go where your photos go")
                .accessibilityIdentifier("visual_detail_stop_holding_all")
            }
        }
    }

    private func heldBecause(_ reason: YapCaptureHold.Reason) -> String {
        switch reason {
        case .lockFailed:
            return "It couldn't be locked, so it stays here until you say otherwise."
        case .interrupted:
            return "Yap closed while this was open, so it stays here until you say otherwise."
        case .recordLost:
            return "Yap lost track of which photos to keep here, so every photo that hadn't been sent stays until you say otherwise."
        }
    }

    /// Nothing goes anywhere now, this photo included: what is held could not be read or written.
    private func isStuck(_ moment: YapVisualMoment) -> Bool {
        visual.hold.isBlocked && moment.goesToMac && !moment.isSyncedToMac
    }

    private var stuckCard: some View {
        YapDrawerCard("Kept on this iPhone") {
            Text("Yap can't save which photos to keep here, so none are sent to your Mac or copied to Photos. This iPhone's storage may be full.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("visual_detail_stuck")
            Button {
                say(visual.keepHoldAgain() ? "Saved" : "Still can't be saved")
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
                    .modifier(YapDrawerKey())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("visual_detail_stuck_retry")
        }
    }

    private func captionCard(_ moment: YapVisualMoment) -> some View {
        YapDrawerCard("Caption") {
            let isCaptioning = visual.captioningID == moment.id
            if isCaptioning {
                // What has been heard so far.
                Text(visual.captionPartial.isEmpty ? "Listening…" : visual.captionPartial)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("visual_detail_caption_partial")
            } else if let caption = words.caption {
                Text(caption)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("visual_detail_caption")
            }
            HStack(spacing: 8) {
                // Say it: a short dictation that becomes the caption, on this iPhone.
                Button {
                    visual.toggleVoiceCaption(for: moment)
                } label: {
                    if isCaptioning {
                        HStack(spacing: 8) {
                            YapWaveformView(
                                level: visual.captionLevel, isActive: true, barCount: 4,
                                tint: .white, maxBarHeight: 16, barWidth: 2.5, spacing: 2
                            )
                            Text("Done")
                        }
                        .modifier(YapDrawerKey())
                    } else {
                        Label(words.caption == nil ? "Say It" : "Say It Again", systemImage: "mic")
                            .modifier(YapDrawerKey())
                    }
                }
                .disabled(!isCaptioning && !visual.canRecordCaption)
                .accessibilityLabel(isCaptioning ? "Finish Voice Caption" : "Record Voice Caption")
                .accessibilityIdentifier("visual_detail_voice_caption")
                Button {
                    captionDraft = words.caption ?? ""
                    isEditingCaption = true
                } label: {
                    Label(words.caption == nil ? "Write" : "Edit", systemImage: "pencil")
                        .modifier(YapDrawerKey())
                }
                .disabled(isCaptioning)
                .accessibilityLabel(words.caption == nil ? "Add Caption" : "Edit Caption")
                .accessibilityIdentifier("visual_detail_edit_caption")
            }
            .buttonStyle(.plain)
        }
    }

    /// Everything that was read, for VoiceOver and for a photo Live Text finds nothing in.
    private func textCard(_ moment: YapVisualMoment) -> some View {
        YapDrawerCard("All text") {
            if let text = words.ocrText {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("visual_detail_ocr")
                HStack(spacing: 8) {
                    Button { sendToKeyboard(text) } label: {
                        Label("Send to Keyboard", systemImage: "keyboard")
                            .modifier(YapDrawerKey())
                    }
                    .accessibilityIdentifier("visual_detail_send_to_keyboard")
                    Button {
                        model.copyToClipboard(text)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .modifier(YapDrawerKey())
                    }
                    .accessibilityIdentifier("visual_detail_copy_ocr")
                }
                .buttonStyle(.plain)
                if let receipt = receipt(moment) {
                    Button {
                        isSplittingReceipt = true
                    } label: {
                        Label("Split Receipt", systemImage: "person.2")
                            .modifier(YapDrawerKey())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("visual_detail_split_receipt")
                    .sheet(isPresented: $isSplittingReceipt) {
                        YapReceiptSplitView(receipt: receipt).environmentObject(model)
                    }
                }
            } else if visual.readingIDs.contains(moment.id) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Reading text…")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(moment.isRedacted ? "No text outside the blocks." : "No text found in this photo.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Both pictures of a page are kept. This says which one the moment is.
    private func pageCard(_ moment: YapVisualMoment, _ page: YapVisualPage) -> some View {
        YapDrawerCard("Page") {
            Picker("Page", selection: Binding(
                get: { page.usesFlattened },
                set: { visual.setFlattened(moment, $0) }
            )) {
                Text("Use flattened").tag(true)
                Text("Keep original").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("visual_detail_page_picker")
        }
    }

    private func coverCard(_ moment: YapVisualMoment) -> some View {
        YapDrawerCard {
            Toggle(isOn: Binding(
                get: { moment.useAsDayCover },
                set: { visual.setDayCover(moment, $0) }
            )) {
                Label("Use as Vibes Cover", systemImage: "sparkles")
            }
            .accessibilityIdentifier("visual_detail_cover_toggle")
            // With "Real-Photo Day Covers" off the switch still keeps the choice, and
            // the line under it says that Vibes does not show it, and where to change
            // that.
            Text(YapPhotoCoverCopy.detailFooter(
                day: moment.capturedAt.formatted(.dateTime.weekday(.wide).month().day()),
                useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("visual_detail_cover_footer")
        }
    }

    /// Shows a line where it was heard: its meeting, or the Ambient timeline.
    private func jump(to line: YapMomentTranscript.Line) {
        let meeting = transcript?.meetingId
        dismiss()
        // The camera may be under this page, and is over the tabs.
        visual.isCameraPresented = false
        if let meeting {
            model.showMeetingsTab(.meetings, route: .meeting(YapMeetingLibrary.localID(meeting)))
        } else {
            model.open(.ambient)
        }
    }

    /// When it was taken, in which meeting, and whether the Mac has it.
    private func footer(for moment: YapVisualMoment) -> String {
        var parts = [moment.capturedAt.formatted(date: .abbreviated, time: .shortened)]
        if let meetingId = moment.meetingId {
            let meetings = model.meetings.hidingGeneratedTitles(model.settings.privacyLockEnabled)
            let title = (meetings.first { $0.id == meetingId } ?? model.activeMeeting.flatMap { $0.id == meetingId ? $0 : nil })?.title
            parts.append(title.map { $0.isEmpty ? "Meeting" : $0 } ?? "Meeting")
        }
        if moment.isRedacted {
            parts.append("Redacted")
        }
        if let video = moment.video {
            // A clip stays on this iPhone, and says whether it has sound.
            parts.append(video.durationLabel)
            parts.append(video.hasAudio ? "Kept on this iPhone" : "No sound · kept on this iPhone")
        } else if moment.isLocked {
            parts.append("Kept on this iPhone")
        } else if model.sync.isPaired {
            let name = model.sync.state.macName ?? "your Mac"
            // One that is held says so in a card of its own.
            parts.append(visual.hold.reason(moment.id) != nil || isStuck(moment) ? "Not sent" : moment.isSyncedToMac ? "Saved on \(name)" : "Waiting to sync")
        }
        return parts.joined(separator: " · ")
    }
}

/// A key in the drawer.
private struct YapDrawerKey: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// A moment beside the one that is shown, and the one that is shown until its picture is read.
private struct YapMomentPoster: View {
    let moment: YapVisualMoment
    @State private var picture: YapDecodedPicture?
    @ObservedObject private var looks = YapLookSwitches.shared

    var body: some View {
        ZStack {
            Color.black
            if let picture, picture.shows(moment) {
                Image(uiImage: picture.image).resizable().scaledToFit().transition(.identity)
            }
        }
        .task(id: YapDecodedPicture.key(of: moment, looks.rules)) {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: YapVisualImageProcessor.maxLongEdge)
            guard !Task.isCancelled else { return }
            picture = loaded
        }
        .accessibilityHidden(true)
    }
}

// MARK: - A Day's Photos in Vibes

/// The photos taken on one day, in a row under that day's cover. Nothing at all when there
/// are none, and nothing while Privacy Lock is on.
struct YapVisualMomentStrip: View {
    /// `yyyy-MM-dd`, counted in `calendar`.
    let day: String
    let calendar: Calendar

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var viewing: YapVisualMoment?
    @State private var suggested: YapVisualMoment?
    @Namespace private var zoom

    var body: some View {
        let photos = model.settings.privacyLockEnabled || visual.isPrivacyLocked ? [] : visual.moments(onDay: day, calendar: calendar)
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VibeSectionHeader("Photos")
                if let suggested, photos.contains(suggested), model.settings.useRealPhotoDayCovers { suggestion(suggested) }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(photos) { moment in
                            Button {
                                viewing = moment
                            } label: {
                                YapVisualThumbnail(moment: moment, side: 92, cornerRadius: 14)
                                    .overlay(alignment: .topTrailing) {
                                        // Marked as the day's cover only when it is shown as one.
                                        if moment.useAsDayCover, model.settings.useRealPhotoDayCovers {
                                            Image(systemName: "sparkles")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(YapTheme.accent)
                                                .frame(width: 22, height: 22)
                                                .background(.black.opacity(0.5), in: Circle())
                                                .padding(6)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .yapMomentZoomSource(moment.id, in: zoom)
                            .accessibilityLabel("\(moment.kind.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                            .accessibilityIdentifier("vibes_day_photo")
                        }
                    }
                }
                .scrollClipDisabled()
            }
            .yapMomentViewer($viewing, in: zoom, model: model)
            .accessibilityIdentifier("vibes_day_photo_strip")
            // Asked again when a photo comes, goes or changes, and when a cover is chosen.
            .task(id: Wanted(files: photos.map(\.imageFilename), hasCover: photos.contains(where: \.useAsDayCover),
                             isOn: model.settings.useRealPhotoDayCovers)) {
                suggested = nil
                // One photo is not a choice.
                guard photos.count > 1, model.settings.useRealPhotoDayCovers else { return }
                let best = await YapPhotoKeeperService.shared.coverCandidate(among: photos) { [model, visual] in
                    model.settings.privacyLockEnabled || visual.isPrivacyLocked || !visual.store.isPrivacyLockConfirmedOff()
                }
                if !Task.isCancelled { suggested = best }
            }
        }
    }

    private struct Wanted: Equatable {
        var files: [String]
        var hasCover: Bool
        var isOn: Bool
    }

    /// The photo of the day that looks best, to be its cover with one tap. Nothing is chosen for the
    /// user, and a day that has a photo for a cover is left alone.
    private func suggestion(_ moment: YapVisualMoment) -> some View {
        HStack(spacing: 12) {
            YapVisualThumbnail(moment: moment, side: 48, cornerRadius: 10)
            Text("Best photo of the day")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Use as Cover") {
                YapHaptics.light()
                visual.setDayCover(moment, true)
            }
            .buttonStyle(YapMatteButtonStyle(height: 44))
            .fixedSize()
            .accessibilityIdentifier("vibes_day_suggested_cover")
        }
        .accessibilityElement(children: .contain)
    }
}
