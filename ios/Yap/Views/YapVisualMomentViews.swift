import AVKit
import SwiftUI
import UIKit
import YapCore

// How a photo taken in Yap is drawn outside the camera: its thumbnail, its row in the
// Ambient timeline, the page that shows it at full size, and the strip of a day's photos in
// Vibes.
//
// Privacy Lock hides summaries, and a photo follows the turn next to it: its text stays out
// of Catch-Up and its day's photos out of Vibes, while the Ambient timeline, which shows
// every turn in full, shows the photo and what was read from it too.

// MARK: - Pieces

/// The decoded photo, or its own colors until it is.
struct YapVisualThumbnail: View {
    let moment: YapVisualMoment
    var side: CGFloat = 64
    var cornerRadius: CGFloat = 12

    /// Thumbnails share one decoded size, so a photo is decoded once for every place it is small.
    static let pixelSize = 320

    @State private var image: UIImage?

    init(moment: YapVisualMoment, side: CGFloat = 64, cornerRadius: CGFloat = 12) {
        self.moment = moment
        self.side = side
        self.cornerRadius = cornerRadius
        _image = State(initialValue: YapVisualImageLoader.shared.memoryImage(
            filename: moment.imageFilename, maxPixel: Self.pixelSize
        ))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        VibePaletteGradient(palette: moment.displayPalette)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
            .task(id: moment.imageFilename) {
                let loaded = await YapVisualImageLoader.shared.image(
                    filename: moment.imageFilename, maxPixel: Self.pixelSize
                )
                guard !Task.isCancelled, loaded !== image else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    image = loaded
                }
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

// MARK: - Timeline Row

/// A photo in the Ambient timeline: thumbnail, kind, what was read or said, and its actions.
struct YapVisualMomentRow: View {
    let moment: YapVisualMoment

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @State private var isShowingDetail = false

    /// What Copy puts on the clipboard: the caption and the text in the photo.
    private var copyableText: String? {
        let parts = [moment.trimmedCaption, moment.trimmedOCRText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            YapVisualThumbnail(moment: moment)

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
            isShowingDetail = true
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows the photo")
        .accessibilityIdentifier("ambient_visual_row")
        .sheet(isPresented: $isShowingDetail) {
            YapVisualMomentDetailView(momentID: moment.id)
                .environmentObject(model)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                visual.delete(moment)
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
                visual.delete(moment)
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

// MARK: - Full Photo

/// A photo at full size, with the text read off it to select and copy.
struct YapVisualMomentDetailView: View {
    let momentID: UUID

    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var image: UIImage?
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

    /// Wherever it was opened from, nothing of the photo or the clip is here under the lock.
    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled
    }

    var body: some View {
        NavigationStack {
            Group {
                if isPrivacyLocked {
                    ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                        .accessibilityIdentifier("visual_detail_locked")
                } else if let moment = visual.moment(momentID) {
                    content(moment)
                } else {
                    ContentUnavailableView(
                        "Photo Deleted",
                        systemImage: "photo",
                        description: Text("This photo is no longer on this iPhone.")
                    )
                }
            }
            .background(YapTheme.background)
            .navigationTitle(isPrivacyLocked ? "Photo" : visual.moment(momentID)?.displayLabel ?? "Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(YapTheme.control)
        .toggleStyle(YapSwitchStyle())
        .onChange(of: isPrivacyLocked, initial: true) { _, locked in
            guard locked else { return }
            // A clip being played stops, and neither it nor the picture is held on to.
            player?.pause()
            player = nil
            dropStagedCopy()
            image = nil
            isEditingCaption = false
            captionDraft = ""
            isSplittingReceipt = false
        }
        .onDisappear {
            // A caption still being dictated for this photo ends with what was said.
            if visual.captioningID == momentID {
                visual.finishVoiceCaption()
            }
            player?.pause()
            player = nil
            dropStagedCopy()
        }
        .accessibilityIdentifier("visual_detail_view")
    }

    /// Copies the clip or the photo for as long as this page is shown.
    private func stage(_ moment: YapVisualMoment) async {
        let store = model.store
        let copy = await Task.detached(priority: .userInitiated) { store.stageVisualMoment(moment) }.value
        // Closed or locked in the meantime: the copy goes as it is let go of here.
        guard !Task.isCancelled, !isPrivacyLocked else { return }
        dropStagedCopy()
        staged = copy
        player = moment.isVideo ? copy.map { AVPlayer(url: $0.url) } : nil
    }

    private func dropStagedCopy() {
        staged?.remove()
        staged = nil
    }

    /// The receipt this is a photo of, when there is a total to be read on it.
    private func receipt(_ moment: YapVisualMoment) -> YapReceipt? {
        YapReceiptLineReader.receipt(
            ocrText: moment.trimmedOCRText, capturedAt: moment.capturedAt,
            currencyHint: Locale.current.currency?.identifier, gate: model.pureYapGate
        )
    }

    private func content(_ moment: YapVisualMoment) -> some View {
        List {
            Section {
                photo(moment)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            } footer: {
                Text(footer(for: moment))
            }

            Section("Caption") {
                let isCaptioning = visual.captioningID == moment.id
                if isCaptioning {
                    // What has been heard so far.
                    Text(visual.captionPartial.isEmpty ? "Listening…" : visual.captionPartial)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("visual_detail_caption_partial")
                } else if let caption = moment.trimmedCaption {
                    Text(caption)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("visual_detail_caption")
                }
                // Say it: a short dictation that becomes the caption, on this iPhone.
                Button {
                    visual.toggleVoiceCaption(for: moment)
                } label: {
                    if isCaptioning {
                        Label {
                            Text("Done")
                        } icon: {
                            YapWaveformView(
                                level: visual.captionLevel, isActive: true, barCount: 4,
                                tint: YapTheme.control, maxBarHeight: 16, barWidth: 2.5, spacing: 2
                            )
                        }
                    } else {
                        YapRowLabel(moment.trimmedCaption == nil ? "Voice Caption" : "Redo Voice Caption", systemImage: "mic")
                    }
                }
                .disabled(!isCaptioning && !visual.canRecordCaption)
                .accessibilityLabel(isCaptioning ? "Finish Voice Caption" : "Record Voice Caption")
                .accessibilityIdentifier("visual_detail_voice_caption")
                Button {
                    captionDraft = moment.trimmedCaption ?? ""
                    isEditingCaption = true
                } label: {
                    YapRowLabel(moment.trimmedCaption == nil ? "Add Caption" : "Edit Caption", systemImage: "text.bubble")
                }
                .disabled(isCaptioning)
                .accessibilityIdentifier("visual_detail_edit_caption")
            }

            if moment.kind.readsText {
                Section("Text in Photo") {
                    if let text = moment.trimmedOCRText {
                        Text(text)
                            .font(.callout)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("visual_detail_ocr")
                        Button {
                            model.copyToClipboard(text)
                            copied = true
                        } label: {
                            YapRowLabel(copied ? "Copied" : "Copy Text", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityIdentifier("visual_detail_copy_ocr")
                        if let receipt = receipt(moment) {
                            Button {
                                isSplittingReceipt = true
                            } label: {
                                YapRowLabel("Split Receipt", systemImage: "person.2")
                            }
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
                        Text("No text found in this photo.")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // A day's cover is a picture: a clip is not offered as one.
            if !moment.isVideo {
                Section {
                    Toggle(isOn: Binding(
                        get: { moment.useAsDayCover },
                        set: { visual.setDayCover(moment, $0) }
                    )) {
                        YapRowLabel("Use as Vibes Cover", systemImage: "sparkles")
                    }
                    .accessibilityIdentifier("visual_detail_cover_toggle")
                } footer: {
                    // With "Real-Photo Day Covers" off the switch still keeps the choice, and
                    // the line under it says that Vibes does not show it, and where to change
                    // that.
                    Text(YapPhotoCoverCopy.detailFooter(
                        day: moment.capturedAt.formatted(.dateTime.weekday(.wide).month().day()),
                        useRealPhotoDayCovers: model.settings.useRealPhotoDayCovers
                    ))
                    .accessibilityIdentifier("visual_detail_cover_footer")
                }
            }

            Section {
                if let staged {
                    ShareLink(item: staged.url) {
                        YapRowLabel(moment.isVideo ? "Share Clip" : "Share Photo", systemImage: "square.and.arrow.up")
                    }
                }
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label(moment.isVideo ? "Delete Clip" : "Delete Photo", systemImage: "trash")
                        .foregroundStyle(YapTheme.danger)
                }
                .accessibilityIdentifier("visual_detail_delete")
            }
        }
        .listStyle(.insetGrouped)
        .task(id: moment.imageFilename) {
            image = await YapVisualImageLoader.shared.image(
                filename: moment.imageFilename, maxPixel: YapVisualImageProcessor.maxLongEdge
            )
        }
        .task(id: moment.filenames) {
            await stage(moment)
        }
        .confirmationDialog(moment.isVideo ? "Delete Clip?" : "Delete Photo?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(moment.isVideo ? "Delete Clip" : "Delete Photo", role: .destructive) {
                player?.pause()
                visual.delete(moment)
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

    @ViewBuilder
    private func photo(_ moment: YapVisualMoment) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if let video = moment.video, let player {
            // The clip itself, with the system's own controls.
            VideoPlayer(player: player)
                .aspectRatio(
                    video.pixelWidth > 0 && video.pixelHeight > 0
                        ? CGFloat(video.pixelWidth) / CGFloat(video.pixelHeight) : 4 / 3,
                    contentMode: .fit
                )
                .frame(maxWidth: .infinity)
                .frame(maxHeight: 460)
                .clipShape(shape)
                .accessibilityLabel("\(moment.displayLabel), \(video.durationLabel)")
                .accessibilityIdentifier("visual_detail_video")
        } else if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .clipShape(shape)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("\(moment.kind.displayLabel) photo")
                .accessibilityIdentifier("visual_detail_photo")
        } else {
            VibePaletteGradient(palette: moment.displayPalette)
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(shape)
                .accessibilityHidden(true)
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
        if let video = moment.video {
            // A clip stays on this iPhone, and says whether it has sound.
            parts.append(video.durationLabel)
            parts.append(video.hasAudio ? "Kept on this iPhone" : "No sound · kept on this iPhone")
        } else if model.sync.isPaired {
            let name = model.sync.state.macName ?? "your Mac"
            parts.append(moment.isSyncedToMac ? "Saved on \(name)" : "Waiting to sync")
        }
        return parts.joined(separator: " · ")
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

    var body: some View {
        let photos = model.settings.privacyLockEnabled ? [] : visual.moments(onDay: day, calendar: calendar)
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VibeSectionHeader("Photos")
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
                            .accessibilityLabel("\(moment.kind.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                            .accessibilityIdentifier("vibes_day_photo")
                        }
                    }
                }
                .scrollClipDisabled()
            }
            .sheet(item: $viewing) { moment in
                YapVisualMomentDetailView(momentID: moment.id)
                    .environmentObject(model)
            }
            .accessibilityIdentifier("vibes_day_photo_strip")
        }
    }
}
