import Combine
import SwiftUI
import UIKit
import YapCore

// The photos and clips as a wall of them: a day's under Ambient's Visuals, and all of them on a page
// of their own. A tap opens the viewer out of the one tapped, and Select takes several at once.

extension View {
    /// Keeps the picture the viewer shows on the page under it, so that closing goes back into it.
    /// `scroll` is for one so far off that its thumbnail has not been made yet.
    func yapFollowsViewer(_ scroll: @escaping (UUID) -> Void) -> some View {
        onReceive(YapMediaZoomSources.shared.$current.compactMap { $0 }.removeDuplicates()) { id in
            guard !YapMediaZoomSources.shared.reveal(id) else { return }
            scroll(id)
        }
    }
}

// MARK: - Selecting

/// What is selected in a grid, and what can be done with it.
@MainActor
final class YapMomentSelection: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var ids: Set<UUID> = []
    @Published private(set) var toast: String?
    @Published private(set) var isSaving = false

    private let sharer = YapMomentSharer()
    private var visual: YapVisualCaptureService { .shared }

    func begin() { isActive = true }

    func end() {
        isActive = false
        ids = []
    }

    func toggle(_ id: UUID) {
        YapHaptics.selection()
        if ids.remove(id) == nil { ids.insert(id) }
    }

    /// In the order they were taken. One that is gone is not among them.
    var moments: [YapVisualMoment] {
        visual.moments.filter { ids.contains($0.id) }.sorted { $0.capturedAt < $1.capturedAt }
    }

    /// One behind a lock can be deleted, and neither shared nor saved.
    var canLeave: Bool { !ids.isEmpty && !moments.isEmpty && moments.allSatisfy { !$0.isLocked } }

    func share(_ moments: [YapVisualMoment]) {
        sharer.share(moments) { UIApplication.yapTopController }
    }

    func save(_ moments: [YapVisualMoment]) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            var saved = 0
            for moment in moments {
                switch await visual.saveToPhotos(moment) {
                case .saved: saved += 1
                case .noPermission:
                    YapHaptics.warning()
                    return say("Photos access is off")
                // The lock is on: there is nobody to tell.
                case .refusedByPrivacyLock: return
                case .failed: break
                }
            }
            guard saved == moments.count else {
                YapHaptics.warning()
                return say(saved == 0 ? "Couldn't save" : "\(saved) of \(moments.count) saved")
            }
            YapHaptics.success()
            say("Saved to Photos")
            end()
        }
    }

    func delete(_ moments: [YapVisualMoment]) {
        guard visual.deleteSoon(moments) else {
            YapHaptics.warning()
            return say("Couldn't delete. Try again.")
        }
        YapHaptics.medium()
        AccessibilityNotification.Announcement("Deleted. Undo is available.").post()
        end()
    }

    func say(_ text: String) {
        toast = text
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if toast == text { toast = nil }
        }
    }
}

extension UIApplication {
    /// What is in front, for something that is presented from no view in particular.
    @MainActor static var yapTopController: UIViewController? {
        let window = shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// Share, Save to Photos and Delete, for what is selected.
struct YapMomentSelectionBar: View {
    @ObservedObject var selection: YapMomentSelection

    var body: some View {
        HStack(spacing: 4) {
            key("Share", "square.and.arrow.up", isOn: selection.canLeave) { selection.share(selection.moments) }
            key("Save to Photos", "square.and.arrow.down", isOn: selection.canLeave && !selection.isSaving) {
                selection.save(selection.moments)
            }
            key("Delete", "trash", isOn: !selection.ids.isEmpty) { selection.delete(selection.moments) }
        }
        .padding(.horizontal, 8)
        .yapViewerGlass(in: Capsule(), isInteractive: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual_selection_bar")
    }

    private func key(_ title: String, _ symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 64, height: 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.35)
        .accessibilityLabel(title)
        .accessibilityIdentifier("visual_selection_\(symbol)")
    }
}

// MARK: - Cell

/// One photo of the wall, and its marks: how long a clip is, that it is its day's cover, and that
/// something was said around it. Of a locked one its colours and a lock, and no marks.
private struct YapMomentGridCell: View {
    let moment: YapVisualMoment
    let side: CGFloat
    let group: String
    let hasWords: Bool
    @ObservedObject var selection: YapMomentSelection
    let onOpen: () -> Void

    @EnvironmentObject private var model: YapAppModel

    private var visual: YapVisualCaptureService { .shared }
    private var isSelected: Bool { selection.ids.contains(moment.id) }

    var body: some View {
        Button {
            if selection.isActive { selection.toggle(moment.id) } else { onOpen() }
        } label: {
            YapVisualThumbnail(moment: moment, side: side, cornerRadius: 0, showsDuration: false)
                // The marks are white, and so is many a whiteboard.
                .overlay(alignment: .bottom) {
                    if !moment.isLocked, hasWords || moment.isVideo || selection.isActive {
                        LinearGradient(colors: [.clear, .black.opacity(0.42)], startPoint: .top, endPoint: .bottom)
                            .frame(height: side * 0.36)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !selection.isActive, !moment.isLocked, let video = moment.video { YapClipLengthMark(video: video).padding(6) }
                }
                .overlay { if selection.isActive, isSelected { Color.white.opacity(0.2) } }
                .overlay(alignment: .topTrailing) {
                    if !moment.isLocked, moment.useAsDayCover, model.settings.useRealPhotoDayCovers { mark("sparkles") }
                }
                .overlay(alignment: .bottomLeading) { if !moment.isLocked, hasWords { mark("waveform") } }
                .overlay(alignment: .bottomTrailing) { if selection.isActive { check } }
                .yapMediaZoomSource(moment.id, group: group)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { if !selection.isActive { menu } } preview: { YapMomentPreview(moment: moment) }
        .accessibilityLabel(label)
        .accessibilityHint(selection.isActive ? "" : moment.isVideo ? "Shows the clip" : "Shows the photo")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("visual_grid_cell")
    }

    private var label: String {
        var parts = [moment.displayLabel, moment.capturedAt.formatted(date: .abbreviated, time: .shortened)]
        if let video = moment.video, !moment.isLocked { parts.append(video.durationLabel) }
        if moment.isLocked { parts.append("Locked") } else if hasWords { parts.append("Has words") }
        return parts.joined(separator: ", ")
    }

    private func mark(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.65), radius: 2, y: 0.5)
            .padding(6)
    }

    private var check: some View {
        ZStack {
            if isSelected {
                Circle().fill(YapTheme.accent)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            } else {
                Circle().fill(Color.black.opacity(0.18))
            }
            Circle().strokeBorder(.white, lineWidth: 1.5)
        }
        .frame(width: 22, height: 22)
        .shadow(color: .black.opacity(0.3), radius: 2)
        .padding(6)
    }

    @ViewBuilder
    private var menu: some View {
        if !moment.isLocked {
            Button("Share", systemImage: "square.and.arrow.up") { selection.share([moment]) }
            Button("Save to Photos", systemImage: "square.and.arrow.down") { selection.save([moment]) }
            let words = [moment.trimmedCaption, moment.trimmedOCRText].compactMap { $0 }.joined(separator: "\n\n")
            if !words.isEmpty {
                Button("Copy Text", systemImage: "doc.on.doc") {
                    guard !visual.isLockedNow() else { return }
                    model.copyToClipboard(words)
                    selection.say("Copied")
                }
            }
            if !moment.isVideo {
                Button(
                    moment.useAsDayCover ? "Remove as Vibes Cover" : "Use as Vibes Cover",
                    systemImage: moment.useAsDayCover ? "minus.circle" : "sparkles"
                ) { visual.setDayCover(moment, !moment.useAsDayCover) }
            }
            Button("Lock with \(YapMomentAuthenticator.name)", systemImage: "lock") {
                guard !visual.lock(moment) else { return YapHaptics.success() }
                YapHaptics.warning()
                selection.say(YapMomentAuthenticator.isAvailable ? "That couldn't be locked" : "Set a passcode on this iPhone first")
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { selection.delete([moment]) }
    }
}

/// The whole picture, while a cell of the grid is held. It is in a window of its own, which outlives
/// the grid: when Privacy Lock comes on it goes black by itself, and stays so.
private struct YapMomentPreview: View {
    let moment: YapVisualMoment
    @State private var picture: YapDecodedPicture?
    @State private var isPrivacyLocked: Bool

    private var visual: YapVisualCaptureService { .shared }

    init(moment: YapVisualMoment) {
        self.moment = moment
        let isPrivacyLocked = YapVisualCaptureService.shared.isLockedNow()
        _isPrivacyLocked = State(initialValue: isPrivacyLocked)
        guard !isPrivacyLocked else { return }
        let sizes = [YapVisualImageProcessor.maxLongEdge] + YapThumbnailBucket.sizes.reversed()
        _picture = State(initialValue: sizes.lazy.compactMap { YapDecodedPicture.ready(for: moment, maxPixel: $0) }.first)
    }

    var body: some View {
        ZStack {
            if isPrivacyLocked {
                Color.black
                    .frame(minWidth: 240, minHeight: 240)
                    .overlay {
                        Image(systemName: "lock.fill").font(.system(size: 28, weight: .semibold)).foregroundStyle(.white)
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Hidden by Privacy Lock")
            } else if let picture, picture.shows(moment) {
                YapMomentPreviewPicture(image: picture.image)
            } else {
                YapLockedMomentFace(moment: moment, glyph: 28).frame(width: 240, height: 240)
            }
        }
        .onReceive(visual.$isPrivacyLocked) { if $0 { hide() } }
        .task {
            let loaded = await YapDecodedPicture.load(for: moment, maxPixel: YapVisualImageProcessor.maxLongEdge)
            guard !visual.isLockedNow() else { return hide() }
            if !Task.isCancelled, !isPrivacyLocked, let loaded { picture = loaded }
        }
    }

    private func hide() {
        isPrivacyLocked = true
        picture = nil
    }
}

/// The picture of the preview. The lock takes the grid away as well, and UIKit puts the preview away in
/// the same update: SwiftUI does not get to draw it again, and it would shrink with the photo in it. So
/// it blackens itself, there and then.
private struct YapMomentPreviewPicture: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> YapMomentPreviewView { YapMomentPreviewView() }

    func updateUIView(_ view: YapMomentPreviewView, context: Context) { view.show(image) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: YapMomentPreviewView, context: Context) -> CGSize? {
        let room = proposal.replacingUnspecifiedDimensions(by: image.size)
        guard image.size.width > 0, image.size.height > 0 else { return .zero }
        let scale = min(room.width / image.size.width, room.height / image.size.height)
        guard scale.isFinite else { return image.size }
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }
}

private final class YapMomentPreviewView: UIImageView {
    private var lock: AnyCancellable?

    init() {
        super.init(frame: .zero)
        contentMode = .scaleAspectFit
        backgroundColor = .black
        lock = YapVisualCaptureService.shared.$isPrivacyLocked.filter { $0 }.sink { [weak self] _ in
            guard let self else { return }
            self.image = nil
            // On the screen before anything is moved, whatever else this update has in it.
            self.layer.contents = nil
            CATransaction.flush()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ image: UIImage) {
        guard !YapVisualCaptureService.shared.isLockedNow() else { return self.image = nil }
        if self.image !== image { self.image = image }
    }
}

// MARK: - Words

/// Which moments something was said around. Worked out away from the main thread, and again when
/// there are other moments or something more was said.
private struct YapMomentWordMarks: ViewModifier {
    let moments: [YapVisualMoment]
    let isPrivacyLocked: Bool
    @Binding var found: Set<UUID>
    @EnvironmentObject private var model: YapAppModel

    private struct Key: Equatable {
        var ids: [UUID]
        var turns: Int
        var last: UUID?
        var isPrivacyLocked: Bool
    }

    func body(content: Content) -> some View {
        let turns = model.turns
        content.task(id: Key(ids: moments.map(\.id), turns: turns.count, last: turns.last?.id, isPrivacyLocked: isPrivacyLocked)) {
            guard !isPrivacyLocked else {
                found = []
                return
            }
            let marked = await Task.detached(priority: .utility) { [moments] in
                YapMomentTranscript.momentsWithWords(moments: moments, turns: turns, privacyLockEnabled: false)
            }.value
            guard !Task.isCancelled else { return }
            if found != marked { found = marked }
        }
    }
}

// MARK: - A Day

/// The photos and clips of one day, under Ambient's Visuals. Never made under Privacy Lock: the
/// timeline's own locked rows are there then.
struct YapMomentDayGrid: View {
    let moments: [YapVisualMoment]
    @ObservedObject var selection: YapMomentSelection
    let onOpen: (YapVisualMoment) -> Void
    @State private var withWords: Set<UUID> = []
    @State private var width: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                .background {
                    GeometryReader { geo in
                        Color.clear.onChange(of: geo.size.width, initial: true) { _, next in width = next }
                    }
                }
            if width > 0 {
                let gap = CGFloat(YapMomentGridLayout.gap), side = CGFloat(YapMomentGridLayout.side(width: width))
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(side), spacing: gap), count: YapMomentGridLayout.columns(width: width)),
                    alignment: .leading, spacing: gap
                ) {
                    ForEach(moments) { moment in
                        YapMomentGridCell(
                            moment: moment, side: side, group: "ambient", hasWords: withWords.contains(moment.id), selection: selection
                        ) { onOpen(moment) }
                        .id("grid-\(moment.id)")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous))
            }
        }
        .modifier(YapMomentWordMarks(moments: moments, isPrivacyLocked: false, found: $withWords))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ambient_visual_grid")
    }
}

/// The way to all of them, and how many there are.
struct YapAllPhotosRow: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text("All Photos")
                    .font(.yap(15, .medium, relativeTo: .subheadline))
                    .foregroundStyle(YapEditorialPalette.ink)
                Spacer(minLength: 0)
                Text("\(count)")
                    .font(.yap(13, mono: true, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.2))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("All Photos, \(count)")
        .accessibilityIdentifier("ambient_all_photos")
    }
}

// MARK: - All Photos

/// Every photo and clip there is, newest day first, each day in the order it was taken. The day's
/// name stays at the top while its photos go by.
struct YapMomentGalleryView: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @StateObject private var selection = YapMomentSelection()
    @State private var viewing: YapVisualMoment?
    @State private var withWords: Set<UUID> = []
    @State private var days: [YapMomentDay] = []
    @State private var onlyWhileLocked = false

    /// There is something for the chip to show. One behind a lock of its own does not say where it is from.
    private var hasWhileLocked: Bool { visual.moments.contains(where: Self.isShownAsWhileLocked) }

    private static func isShownAsWhileLocked(_ moment: YapVisualMoment) -> Bool { moment.capturedWhileLocked && !moment.isLocked }

    private var isPrivacyLocked: Bool {
        model.settings.privacyLockEnabled || visual.isPrivacyLocked
    }

    var body: some View {
        ZStack {
            YapEditorialPalette.canvas.ignoresSafeArea()
            if isPrivacyLocked {
                ContentUnavailableView("Hidden by Privacy Lock", systemImage: "lock.fill")
                    .accessibilityIdentifier("visual_gallery_locked")
            } else if days.isEmpty {
                ContentUnavailableView(
                    "No Photos", systemImage: "photo", description: Text("Snap a whiteboard or a slide and it sits here in the day.")
                )
            } else {
                GeometryReader { geo in wall(width: geo.size.width) }
            }
        }
        .navigationTitle(selection.isActive ? (selection.ids.isEmpty ? "Select Items" : "\(selection.ids.count) Selected") : "All Photos")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selection.isActive)
        // The whole height is the photos', and the bar is the Ambient deck's.
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if selection.isActive {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel", action: selection.end).accessibilityIdentifier("visual_gallery_cancel")
                }
            } else if !isPrivacyLocked, !days.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Select", action: selection.begin).accessibilityIdentifier("visual_gallery_select")
                }
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if let toast = selection.toast { YapEditorialToast(message: toast) }
                if selection.isActive, !isPrivacyLocked { YapMomentSelectionBar(selection: selection) }
            }
            .padding(.bottom, 12)
            .animation(.snappy(duration: 0.2), value: selection.isActive)
            .animation(.snappy(duration: 0.2), value: selection.toast)
        }
        // Only there when there is something to show with it, and out of the way while selecting.
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasWhileLocked, !isPrivacyLocked, !selection.isActive {
                HStack {
                    Button { onlyWhileLocked.toggle() } label: {
                        Label(YapLockedCaptureCopy.filter, systemImage: YapLockedCaptureCopy.symbolName)
                    }
                    .buttonStyle(YapChipButtonStyle(selected: onlyWhileLocked))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityAddTraits(onlyWhileLocked ? .isSelected : [])
                    .accessibilityIdentifier("visual_gallery_while_locked")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .background(YapEditorialPalette.canvas)
                // Or the page's name would take the place of the chip's.
                .accessibilityElement(children: .contain)
            }
        }
        .onChange(of: visual.moments, initial: true) { _, moments in
            // The last of them was deleted.
            if !hasWhileLocked { onlyWhileLocked = false }
            sort(moments)
        }
        .onChange(of: onlyWhileLocked) { sort(visual.moments) }
        .onChange(of: isPrivacyLocked, initial: true) { _, locked in
            guard locked else { return }
            viewing = nil
            onlyWhileLocked = false
            withWords = []
            selection.end()
        }
        .modifier(YapMomentWordMarks(moments: visual.moments, isPrivacyLocked: isPrivacyLocked, found: $withWords))
        .onAppear { visual.refreshPrivacyLock() }
        .yapMediaViewer($viewing.viewerRequest("gallery") { _ in onlyWhileLocked ? .whileLocked : .all }, model: model)
        .accessibilityIdentifier("visual_gallery")
    }

    private func sort(_ moments: [YapVisualMoment]) {
        days = YapMomentDay.days(onlyWhileLocked ? moments.filter(Self.isShownAsWhileLocked) : moments, calendar: .current)
    }

    private func wall(width: CGFloat) -> some View {
        let gap = CGFloat(YapMomentGridLayout.gap), side = CGFloat(YapMomentGridLayout.side(width: width))
        return ScrollViewReader { scroller in
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(side), spacing: gap), count: YapMomentGridLayout.columns(width: width)),
                    alignment: .leading, spacing: gap, pinnedViews: [.sectionHeaders]
                ) {
                    ForEach(days) { day in
                        Section {
                            ForEach(day.moments) { moment in
                                YapMomentGridCell(
                                    moment: moment, side: side, group: "gallery", hasWords: withWords.contains(moment.id),
                                    selection: selection
                                ) { viewing = moment }
                                .id(moment.id)
                            }
                        } header: {
                            header(day)
                        }
                    }
                }
                .padding(.bottom, selection.isActive ? 80 : 12)
            }
            .yapFollowsViewer { scroller.scrollTo($0, anchor: .center) }
        }
    }

    private func header(_ day: YapMomentDay) -> some View {
        HStack {
            Text("\(name(of: day)) · \(day.moments.count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .yapViewerGlass(in: Capsule(), isInteractive: false)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("visual_gallery_day")
    }

    private func name(of day: YapMomentDay) -> String {
        guard let taken = day.moments.first?.capturedAt else { return day.key }
        if Calendar.current.isDateInToday(taken) { return "Today" }
        if Calendar.current.isDateInYesterday(taken) { return "Yesterday" }
        return taken.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}
