import SwiftUI
import UIKit
import YapCore

// How a photo taken in Yap is drawn small: its thumbnail, its marks, and the strip of a day's photos
// in Vibes. Its row in the Ambient timeline is `AmbientRailRow`'s, the grid is `YapMomentGrid`, and
// at full size it is in the viewer (`YapMediaViewerController`).
//
// Under Privacy Lock no photo is shown anywhere, and nothing that was read from one: the Ambient
// timeline has a line that says it is locked, and Vibes and the grid have nothing. A moment that is
// locked by itself shows its colours and a lock everywhere.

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

    /// Changes whenever another picture is to be drawn, or the same one with other pixels: a photo that
    /// gets a larger place in its group is decoded again for it.
    static func key(of moment: YapVisualMoment, maxPixel: Int, _ rules: YapLookRules) -> String {
        "\(moment.imageFilename)@\(maxPixel)|\(moment.drawnLook(rules)?.drawingKey ?? "")"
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
/// from the same update of the screen on that the lock is in: the photo does not fade out. A clip
/// says how long it is, where there is room for it.
struct YapVisualThumbnail: View {
    let moment: YapVisualMoment
    /// How high it is, and how wide unless `width` says otherwise.
    var side: CGFloat = 64
    var cornerRadius: CGFloat = 12
    var width: CGFloat?
    var showsDuration = true

    /// The size the smaller places share, so that a photo is decoded once for all of them.
    static let pixelSize = 320

    private let maxPixel: Int
    @State private var picture: YapDecodedPicture?
    @ObservedObject private var looks = YapLookSwitches.shared

    /// `detail`: how many times the pixels of its size, for a square cut out of a long photo.
    init(
        moment: YapVisualMoment, side: CGFloat = 64, cornerRadius: CGFloat = 12, width: CGFloat? = nil, showsDuration: Bool = true, detail: CGFloat = 1
    ) {
        self.moment = moment
        self.side = side
        self.cornerRadius = cornerRadius
        self.width = width
        self.showsDuration = showsDuration
        maxPixel = YapThumbnailBucket.pixels(points: max(side, width ?? 0) * detail, scale: UITraitCollection.current.displayScale)
        _picture = State(initialValue: .ready(for: moment, maxPixel: maxPixel))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if moment.isLocked {
                YapLockedMomentFace(moment: moment, glyph: max(10, min(side, width ?? side) * 0.26))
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
        .frame(width: width ?? side, height: side)
        .clipShape(shape)
        // What is cut off of a wide picture is not there for a finger either: it would take the taps
        // of the one beside it.
        .contentShape(shape)
        .overlay {
            if cornerRadius > 0 { shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5) }
        }
        .overlay(alignment: .bottomTrailing) {
            if showsDuration, side >= 60, !moment.isLocked, let video = moment.video {
                YapClipLengthMark(video: video).padding(6)
            }
        }
        .accessibilityHidden(true)
        .task(id: YapDecodedPicture.key(of: moment, maxPixel: maxPixel, looks.rules)) {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            picture = loaded
        }
    }
}

/// `0:23` on a clip's picture, and that it was filmed without sound.
struct YapClipLengthMark: View {
    let video: YapVisualVideo

    var body: some View {
        HStack(spacing: 3) {
            if !video.hasAudio { Image(systemName: "speaker.slash.fill").font(.system(size: 8, weight: .bold)) }
            Text(video.durationLabel).font(.caption2.weight(.semibold).monospacedDigit())
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.65), radius: 2, y: 0.5)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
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

    var body: some View {
        // Around the strip and not on it: the viewer stays up when the strip's last photo goes.
        VStack(spacing: 0) { strip }
            .yapMediaViewer($viewing.viewerRequest("vibes") { _ in .day(day) }, model: model)
    }

    @ViewBuilder
    private var strip: some View {
        let photos = model.settings.privacyLockEnabled || visual.isPrivacyLocked ? [] : visual.moments(onDay: day, calendar: calendar)
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VibeSectionHeader("Photos")
                if let suggested, photos.contains(suggested), model.settings.useRealPhotoDayCovers { suggestion(suggested) }
                ScrollViewReader { scroller in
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
                                    .yapMediaZoomSource(moment.id, group: "vibes", cornerRadius: 14)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(moment.kind.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                            .accessibilityIdentifier("vibes_day_photo")
                        }
                    }
                }
                .scrollClipDisabled()
                .yapFollowsViewer { scroller.scrollTo($0) }
                }
            }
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
