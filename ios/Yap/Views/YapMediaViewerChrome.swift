import Combine
import SwiftUI
import UIKit
import YapCore

// What floats over the picture: glass, and nothing else. A tap on the picture takes all of it away.

extension View {
    /// Liquid Glass where there is any, the thin material with a hairline before that. Always
    /// monochrome.
    func yapViewerGlass<S: InsettableShape>(in shape: S, isInteractive: Bool = true) -> some View {
        modifier(YapViewerGlass(shape: shape, isInteractive: isInteractive))
    }
}

private struct YapViewerGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let isInteractive: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // Over a whiteboard glass alone is as white as what is written on it.
            content.glassEffect(
                .regular.tint(scheme == .dark ? .black.opacity(0.45) : nil).interactive(isInteractive), in: shape
            )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5) }
        }
    }
}

/// Glass beside glass is drawn together.
private struct YapGlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// A round key over the picture.
private struct YapViewerKeyFace: View {
    let symbol: String
    var size: CGFloat = 48
    var glyph: CGFloat = 18

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: glyph, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .yapViewerGlass(in: Circle())
    }
}

// MARK: - Top

struct YapViewerTopBar: View {
    @ObservedObject var model: YapMediaViewerModel
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            YapViewerCloseButton(action: onClose)
            Spacer(minLength: 0)
            if model.moment != nil {
                VStack(spacing: 1) {
                    Text(model.title)
                        .font(.subheadline.weight(.semibold))
                    Text(model.place)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .yapViewerGlass(in: Capsule(), isInteractive: false)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("visual_detail_title")
            }
            Spacer(minLength: 0)
            YapViewerMoreMenu(model: model)
        }
        .padding(.horizontal, 16)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

struct YapViewerCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { YapViewerKeyFace(symbol: "xmark", size: 44, glyph: 16) }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("visual_detail_done")
    }
}

private struct YapViewerMoreMenu: View {
    @ObservedObject var model: YapMediaViewerModel

    var body: some View {
        Menu {
            if let moment = model.moment {
                if model.isOpen {
                    Section {
                        Button("Save to Photos", systemImage: "square.and.arrow.down", action: model.saveToPhotos)
                            .accessibilityIdentifier("visual_detail_save_to_photos")
                        if let text = model.copyableText {
                            Button("Copy Text", systemImage: "doc.on.doc") { model.copy(text) }
                                .accessibilityIdentifier("visual_detail_copy_text")
                        }
                        if YapPostcardComposer.isOffered(for: moment) { YapCardButtons(make: model.makeCard) }
                        // A day's cover is a picture, and not one behind a lock.
                        if !moment.isVideo, !moment.isLocked {
                            Button(
                                moment.useAsDayCover ? "Remove as Vibes Cover" : "Use as Vibes Cover",
                                systemImage: moment.useAsDayCover ? "minus.circle" : "sparkles"
                            ) { model.setCover(!moment.useAsDayCover) }
                        }
                        if YapStickerLift.isOffered(for: moment, isPrivacyLocked: model.isPrivacyLocked) {
                            Button("Lift Sticker", systemImage: "person.and.background.dotted") { model.liftSticker(moment) }
                                .disabled(model.isLiftingSticker)
                                .accessibilityIdentifier("visual_detail_lift_sticker")
                        }
                        if !model.isPrivacyLocked {
                            Button("Lifted Stickers", systemImage: "face.smiling", action: model.openLiftedStickers)
                                .accessibilityIdentifier("visual_detail_lifted_stickers")
                        }
                    }
                }
                Section {
                    let opens = moment.isLocked && !model.isOpen
                    Button(
                        opens ? "Unlock" : "Lock with \(YapMomentAuthenticator.name)", systemImage: opens ? "lock.open" : "lock",
                        action: model.toggleLock
                    )
                    .accessibilityIdentifier("visual_detail_lock")
                    if moment.isLocked, model.isOpen {
                        Button("Remove Lock", systemImage: "lock.slash", action: model.removeLock)
                            .accessibilityIdentifier("visual_detail_remove_lock")
                    }
                    // A clip has too many pictures to cover one by one, and a locked photo is opened
                    // for good first.
                    if !moment.isVideo, !moment.isLocked {
                        Button("Redact…", systemImage: "rectangle.fill.on.rectangle.angled.fill") { model.startRedacting(moment) }
                            .accessibilityIdentifier("visual_detail_redact")
                    }
                    if moment.isRedacted, !moment.isLocked {
                        Button("Remove All Blocks", systemImage: "rectangle.dashed") { model.restoreOriginal(moment) }
                            .accessibilityIdentifier("visual_detail_remove_blocks")
                    }
                }
                Section {
                    Button(moment.isVideo ? "Delete Clip" : "Delete Photo", systemImage: "trash", role: .destructive, action: model.delete)
                }
            }
        } label: {
            YapViewerKeyFace(symbol: "ellipsis", size: 44, glyph: 17)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More")
        .accessibilityIdentifier("visual_detail_more")
    }
}

// MARK: - Bottom

struct YapViewerBottomBar: View {
    @ObservedObject var model: YapMediaViewerModel
    @ObservedObject var clip: YapClipPlayback
    let onScrub: (YapClipScrub?) -> Void
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        VStack(spacing: 12) {
            YapUndoDeletionPill(isInViewer: true) { model.undoDeletion() }
            if let notice = model.notice {
                Text(notice)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .yapViewerGlass(in: Capsule(), isInteractive: false)
                    .transition(.opacity)
                    .accessibilityIdentifier("visual_detail_notice")
            }
            if !model.selection.isEmpty {
                selectionBar
            } else if let pill = model.pill {
                YapContextPillView(pill: pill) { model.openInspector(atWords: true) }
            }
            if height == .compact {
                // An iPhone on its side: one row, and the picture has the rest.
                HStack(spacing: 12) {
                    shareKey
                    ZStack {
                        Color.clear.frame(height: 48)
                        if model.moment?.isVideo == true { transport } else { filmstrip.clipped() }
                    }
                    detailsKey
                    deleteKey
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
            } else {
                transport
                filmstrip
                HStack {
                    shareKey
                    Spacer()
                    detailsKey
                    Spacer()
                    deleteKey
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 480)
                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.18), value: model.notice)
        .animation(.easeOut(duration: 0.18), value: model.selection.isEmpty)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder
    private var transport: some View {
        if let video = model.moment?.video, model.isOpen {
            YapClipTransportBar(
                clip: clip, video: video, isLoaded: clip.momentID == model.currentID, isRefused: clip.refusedID == model.currentID,
                markers: model.transcript?.markers.map(\.position) ?? [], onScrub: onScrub
            )
        }
    }

    @ViewBuilder
    private var filmstrip: some View {
        if model.order.count > 1 {
            YapFilmstrip(model: model)
                .frame(height: 44)
                .accessibilityIdentifier("visual_detail_filmstrip")
        }
    }

    /// For the words selected on the photo.
    private var selectionBar: some View {
        YapGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                key("Send to Keyboard", "keyboard") { model.sendToKeyboard(model.selection) }
                    .accessibilityIdentifier("visual_detail_selection_send")
                key("Copy", "doc.on.doc") { model.copy(model.selection) }
                    .accessibilityIdentifier("visual_detail_selection_copy")
            }
        }
        .transition(.opacity)
    }

    private func key(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .contentShape(Capsule())
                .yapViewerGlass(in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var shareKey: some View {
        share
            .disabled(!model.isOpen)
            .opacity(model.isOpen ? 1 : 0.4)
    }

    private var detailsKey: some View {
        Button { model.openInspector() } label: { YapViewerKeyFace(symbol: "info") }
            .accessibilityLabel("Details")
            .accessibilityIdentifier("visual_detail_info")
    }

    private var deleteKey: some View {
        Button(action: model.delete) { YapViewerKeyFace(symbol: "trash") }
            .accessibilityLabel(model.moment?.isVideo == true ? "Delete Clip" : "Delete Photo")
            .accessibilityIdentifier("visual_detail_delete")
    }

    /// A photo in a look can go in it, or as it was taken.
    @ViewBuilder
    private var share: some View {
        Group {
            if let moment = model.moment, !moment.isVideo, model.drawnLook(moment) != nil {
                Menu {
                    Button("Share Photo", systemImage: "square.and.arrow.up") { model.share() }
                        .accessibilityIdentifier("visual_detail_share_photo")
                    Button("Share Original", systemImage: "photo") { model.share(original: true) }
                        .accessibilityIdentifier("visual_detail_share_original")
                    if YapPostcardComposer.isOffered(for: moment) { YapCardButtons(make: model.makeCard) }
                } label: { YapViewerKeyFace(symbol: "square.and.arrow.up") }
            } else {
                Button { model.share() } label: { YapViewerKeyFace(symbol: "square.and.arrow.up") }
            }
        }
        .accessibilityLabel(model.moment?.isVideo == true ? "Share Clip" : "Share Photo")
        .accessibilityIdentifier("visual_detail_share")
    }
}

/// What was being said, in one line. A tap brings up the rest.
struct YapContextPillView: View {
    let pill: YapMomentContextPill
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: pill.isCaption ? "text.quote" : "waveform")
                    .foregroundStyle(.white.opacity(0.7))
                if let speaker = pill.speaker {
                    Text(speaker).fontWeight(.semibold).lineLimit(1).fixedSize()
                }
                Text(pill.isCaption ? pill.text : "“\(pill.text)”")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .id(pill.text)
                    .transition(.opacity)
            }
            .font(.caption)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .contentShape(Capsule())
            .yapViewerGlass(in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .animation(.easeInOut(duration: 0.2), value: pill)
        .accessibilityLabel(pill.speaker.map { "\($0) said: \(pill.text)" } ?? "Caption: \(pill.text)")
        .accessibilityHint("Shows what was said around this")
        .accessibilityIdentifier("visual_detail_context_pill")
    }
}

/// `Deleted · Undo`, for as long as it can be undone. In the viewer, and on the page under it.
struct YapUndoDeletionPill: View {
    /// It is over black, whatever the rest of Yap is set to.
    var isInViewer = false
    var onUndo: () -> Void = {
        YapHaptics.light()
        YapVisualCaptureService.shared.undoDeletion()
    }
    @State private var pending: YapPendingMomentDeletion?

    var body: some View {
        ZStack {
            if let pending {
                HStack(spacing: 6) {
                    Text(YapPendingMomentDeletion.label(count: pending.ids.count))
                        .foregroundStyle(isInViewer ? Color.white : Color.primary)
                    Text("·").foregroundStyle(.secondary)
                    Button(action: onUndo) {
                        Text("Undo")
                            .fixedSize()
                            .fontWeight(.semibold)
                            .foregroundStyle(isInViewer ? Color.white : Color.primary)
                            .padding(.trailing, 18)
                            .padding(.leading, 4)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("visual_undo_delete")
                }
                .font(.subheadline)
                .padding(.leading, 18)
                .yapViewerGlass(in: Capsule(), isInteractive: false)
                .transition(.opacity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("visual_deleted_pill")
            }
        }
        .animation(.easeOut(duration: 0.2), value: pending)
        .onReceive(YapVisualCaptureService.shared.$pendingDeletion) { pending = $0 }
    }
}

// MARK: - Middle

/// Play, while a clip is stopped with the rest of the buttons up, and again at the end of a long one.
struct YapViewerCenterButton: View {
    @ObservedObject var model: YapMediaViewerModel
    @ObservedObject var clip: YapClipPlayback

    var body: some View {
        let isShown = model.isOpen && clip.momentID == model.currentID && !clip.isPlaying && !clip.isScrubbing
            && model.redacting == nil && (model.isChromeVisible || clip.hasEnded)
        ZStack {
            if isShown {
                Button(action: clip.play) {
                    YapViewerKeyFace(symbol: clip.hasEnded ? "arrow.counterclockwise" : "play.fill", size: 64, glyph: 25)
                }
                .buttonStyle(.plain)
                .transition(.opacity)
                .accessibilityLabel(clip.hasEnded ? "Play Again" : "Play")
                .accessibilityIdentifier("visual_detail_center_play")
            }
        }
        .animation(.easeOut(duration: 0.15), value: isShown)
        .onChange(of: clip.hasEnded) { _, hasEnded in
            if hasEnded, !model.isPrivacyLocked { model.isChromeVisible = true }
        }
    }
}

/// All there is under Privacy Lock. Nothing of the picture, not even its colours or its time.
struct YapViewerLockView: View {
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "lock.fill").font(.system(size: 34, weight: .semibold))
                Text("Hidden by Privacy Lock").font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("visual_detail_locked")
            YapViewerCloseButton(action: onClose)
                .padding(.leading, 16)
                .padding(.top, 4)
        }
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Transport

/// A finger on the clip's line: where in the clip it is, and where on the screen.
struct YapClipScrub: Equatable {
    var seconds: Double
    var point: CGPoint
}

/// Play, the clip along a line with a mark where each phrase begins, and its sound.
private struct YapClipTransportBar: View {
    @ObservedObject var clip: YapClipPlayback
    let video: YapVisualVideo
    /// Not in the moment after the page was turned: it shows by then what it is about to be.
    let isLoaded: Bool
    /// It could not be loaded: it is not about to play either.
    let isRefused: Bool
    @Environment(\.verticalSizeClass) private var height
    let markers: [Double]
    let onScrub: (YapClipScrub?) -> Void

    var body: some View {
        let isPlaying = isLoaded ? clip.isPlaying : !isRefused && UIAccessibility.isVideoAutoplayEnabled
        HStack(spacing: 2) {
            Button(action: clip.toggle) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("visual_detail_play")
            YapClipScrubber(clip: clip, duration: video.durationSeconds, markers: markers, onScrub: onScrub)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .padding(.trailing, video.hasAudio ? 0 : 14)
            // A clip that was filmed without sound has none to switch on.
            if video.hasAudio {
                Button(action: clip.toggleSound) {
                    Image(systemName: clip.sound == .on ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .opacity(clip.sound == .heldByMicrophone ? 0.45 : 1)
                        .frame(width: 44, height: 48)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Sound")
                .accessibilityValue(clip.sound == .on ? "On" : "Off")
                .accessibilityIdentifier("visual_detail_sound")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .yapViewerGlass(in: Capsule(), isInteractive: false)
        .frame(maxWidth: 560)
        .padding(.horizontal, height == .compact ? 0 : 16)
    }
}

private struct YapClipScrubber: UIViewRepresentable {
    let clip: YapClipPlayback
    let duration: Double
    let markers: [Double]
    let onScrub: (YapClipScrub?) -> Void

    func makeUIView(context: Context) -> YapClipScrubberControl { YapClipScrubberControl(clip: clip) }

    func updateUIView(_ view: YapClipScrubberControl, context: Context) {
        view.duration = duration
        view.markers = markers
        view.onScrub = onScrub
    }

    static func dismantleUIView(_ view: YapClipScrubberControl, coordinator: ()) { view.stop() }
}

/// The clip's line. It moves by itself while the clip plays, from the display's own clock, so that
/// nothing else is drawn again for it. The finger has it for as long as it is down.
final class YapClipScrubberControl: UIControl {
    var markers: [Double] = [] {
        didSet { if markers != oldValue { rebuildMarks() } }
    }
    var duration = 0.0 {
        didSet { if duration != oldValue { setNeedsLayout() } }
    }
    var onScrub: (YapClipScrub?) -> Void = { _ in }

    private let clip: YapClipPlayback
    private let elapsed = UILabel(), remaining = UILabel()
    private let track = CALayer(), filled = CALayer(), thumb = CALayer()
    private var marks: [CALayer] = []
    private var link: CADisplayLink?
    private var held: Double?
    private var heldAt: CGFloat = 0
    private var snappedTo: Double?
    private var changes: AnyCancellable?

    init(clip: YapClipPlayback) {
        self.clip = clip
        super.init(frame: .zero)
        for label in [elapsed, remaining] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = UIColor.white.withAlphaComponent(0.85)
            label.isAccessibilityElement = false
            addSubview(label)
        }
        remaining.textAlignment = .right
        track.backgroundColor = UIColor.white.withAlphaComponent(0.28).cgColor
        filled.backgroundColor = UIColor.white.cgColor
        thumb.backgroundColor = UIColor.white.cgColor
        for layer in [track, filled, thumb] { self.layer.addSublayer(layer) }
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Position"
        accessibilityIdentifier = "visual_detail_clip_markers"
        // By itself: nothing that is handed to it changes as the clip begins or stops.
        changes = clip.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.settle() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 48) }

    private func rebuildMarks() {
        marks.forEach { $0.removeFromSuperlayer() }
        // One at the very beginning marks nothing.
        marks = markers.filter { $0 > 0.01 }.map { _ in
            let mark = CALayer()
            mark.backgroundColor = UIColor.white.cgColor
            mark.cornerRadius = 1
            layer.insertSublayer(mark, below: thumb)
            return mark
        }
        setNeedsLayout()
    }

    /// The clip began or stopped.
    func settle() {
        let runs = clip.isPlaying && !clip.isScrubbing && window != nil
        if runs, link == nil {
            let link = CADisplayLink(target: YapDisplayLinkTarget(self), selector: #selector(YapDisplayLinkTarget.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !runs {
            stop()
        }
        setNeedsLayout()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        settle()
    }

    fileprivate func tick() { place() }

    private var line: CGRect {
        let label: CGFloat = 38
        return CGRect(x: label + 6, y: bounds.midY, width: max(1, bounds.width - 2 * (label + 6)), height: 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        elapsed.frame = CGRect(x: 0, y: 0, width: 38, height: bounds.height)
        remaining.frame = CGRect(x: bounds.width - 38, y: 0, width: 38, height: bounds.height)
        place()
    }

    private func place() {
        let part = held ?? YapClipTransport.fraction(time: clip.time, duration: duration)
        let line = line, height: CGFloat = held == nil ? 4 : 6
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = CGRect(x: line.minX, y: line.minY - height / 2, width: line.width, height: height)
        track.cornerRadius = height / 2
        filled.frame = CGRect(x: line.minX, y: line.minY - height / 2, width: line.width * part, height: height)
        filled.cornerRadius = height / 2
        let side: CGFloat = held == nil ? 10 : 16
        thumb.frame = CGRect(x: line.minX + line.width * part - side / 2, y: line.minY - side / 2, width: side, height: side)
        thumb.cornerRadius = side / 2
        for (mark, place) in zip(marks, markers.filter { $0 > 0.01 }) {
            mark.frame = CGRect(x: line.minX + line.width * place - 1, y: line.minY - 4, width: 2, height: 8)
            // On the white part of the line it is dark, and on the dark part white.
            mark.backgroundColor = (place <= part ? UIColor.black.withAlphaComponent(0.55) : .white).cgColor
        }
        CATransaction.commit()
        let time = part * duration
        let left = "\(YapClipTransport.clock(time))", right = "-\(YapClipTransport.clock(max(0, duration - time)))"
        if elapsed.text != left { elapsed.text = left }
        if remaining.text != right { remaining.text = right }
    }

    // MARK: Finger

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard clip.duration > 0, clip.momentID != nil else { return false }
        clip.beginScrubbing()
        stop()
        // The line goes on from where it is: a finger that lands beside the thumb does not throw it.
        heldAt = touch.location(in: self).x
        move(to: heldAt, isSlow: false)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard held != nil, clip.isScrubbing else { return false }
        let x = touch.location(in: self).x
        move(to: x, isSlow: abs(x - touch.previousLocation(in: self).x) < 4)
        return true
    }

    private func move(to x: CGFloat, isSlow: Bool) {
        let line = line
        var part = min(1, max(0, Double((x - line.minX) / line.width)))
        let mark = isSlow
            ? YapClipTransport.snapped(fraction: part, markers: markers, within: Double(6 / line.width)) : nil
        if let mark { part = mark }
        if mark != snappedTo {
            snappedTo = mark
            if mark != nil { YapHaptics.selection() }
        }
        held = part
        let seconds = YapClipTransport.time(fraction: part, duration: clip.duration)
        clip.scrub(to: seconds)
        place()
        onScrub(YapClipScrub(seconds: seconds, point: convert(CGPoint(x: line.minX + line.width * part, y: 0), to: nil)))
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { finish() }
    override func cancelTracking(with event: UIEvent?) { finish() }

    private func finish() {
        guard let part = held else { return }
        held = nil
        snappedTo = nil
        clip.endScrubbing(at: YapClipTransport.time(fraction: part, duration: clip.duration))
        onScrub(nil)
        settle()
    }

    // MARK: Accessibility

    override var accessibilityValue: String? {
        get { "\(YapClipTransport.clock(clip.time)) of \(YapClipTransport.clock(clip.duration))" }
        set {}
    }

    override func accessibilityIncrement() { step(1) }
    override func accessibilityDecrement() { step(-1) }

    private func step(_ direction: Double) {
        clip.beginScrubbing()
        clip.endScrubbing(at: min(clip.duration, max(0, clip.time + direction * max(1, clip.duration / 10))))
        place()
    }
}

/// A display link holds on to what it calls.
private final class YapDisplayLinkTarget: NSObject {
    private weak var control: YapClipScrubberControl?

    init(_ control: YapClipScrubberControl) { self.control = control }

    @MainActor @objc func tick(_ link: CADisplayLink) {
        if let control { control.tick() } else { link.invalidate() }
    }
}

/// The phrase under the finger, over it.
final class YapScrubBubble: UIView {
    private let label = UILabel()
    private let glass: UIVisualEffectView

    init() {
        if #available(iOS 26.0, *) {
            glass = UIVisualEffectView(effect: UIGlassEffect())
        } else {
            glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        glass.clipsToBounds = true
        glass.layer.cornerCurve = .continuous
        glass.layer.cornerRadius = 14
        addSubview(glass)
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .white
        label.numberOfLines = 2
        glass.contentView.addSubview(label)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// - Parameter point: in the window.
    func show(_ text: String, over point: CGPoint, in view: UIView) {
        label.text = text
        let most = min(280, view.bounds.width - 32)
        let size = label.sizeThatFits(CGSize(width: most - 28, height: 60))
        let width = min(most, ceil(size.width) + 28), height = ceil(size.height) + 16
        let place = view.convert(point, from: nil)
        frame = CGRect(
            x: min(max(16, place.x - width / 2), view.bounds.width - width - 16), y: place.y - height - 12, width: width, height: height
        )
        glass.frame = bounds
        label.frame = bounds.insetBy(dx: 14, dy: 8)
    }
}

// MARK: - Filmstrip

/// What a swipe goes through, thin. A finger on it goes through the moments as they pass its middle.
private struct YapFilmstrip: UIViewRepresentable {
    @ObservedObject var model: YapMediaViewerModel

    func makeUIView(context: Context) -> YapFilmstripView { YapFilmstripView(model: model) }
    func updateUIView(_ view: YapFilmstripView, context: Context) { view.settle() }
}

/// Thin pictures side by side, and one that may be wider. Where each is follows from its place alone,
/// however many there are.
private final class YapFilmstripLayout: UICollectionViewLayout {
    var count = 0
    var wide: Int?
    var wideWidth: CGFloat = 0
    let size: CGSize, gap: CGFloat

    init(size: CGSize, gap: CGFloat) {
        self.size = size
        self.gap = gap
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func frame(at place: Int) -> CGRect {
        let isAfter = wide.map { place > $0 } ?? false
        return CGRect(
            x: CGFloat(place) * (size.width + gap) + (isAfter ? wideWidth - size.width : 0), y: 0,
            width: place == wide ? wideWidth : size.width, height: size.height
        )
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: count > 0 ? frame(at: count - 1).maxX : 0, height: size.height)
    }

    override func layoutAttributesForItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard path.item < count else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
        attributes.frame = frame(at: path.item)
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard count > 0 else { return [] }
        let step = size.width + gap
        let first = max(0, Int((rect.minX - wideWidth) / step)), last = min(count - 1, max(0, Int(rect.maxX / step)))
        guard first <= last else { return [] }
        return (first...last).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
            .filter { $0.frame.intersects(rect) }
    }
}

final class YapFilmstripView: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    private static let height: CGFloat = 44, thin: CGFloat = 30, gap: CGFloat = 2, air: CGFloat = 6

    private let model: YapMediaViewerModel
    private let layout = YapFilmstripLayout(size: CGSize(width: thin, height: height), gap: gap)
    private let strip: UICollectionView
    private var order: [UUID] = []
    private var shown: [UUID: YapVisualMoment] = [:]
    /// The one that is as wide as its picture. None while a finger is on the strip.
    private var wide: Int?
    private var laidOutFor: CGFloat = 0
    private var isHeld = false

    init(model: YapMediaViewerModel) {
        self.model = model
        strip = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        strip.backgroundColor = .clear
        strip.showsHorizontalScrollIndicator = false
        strip.contentInsetAdjustmentBehavior = .never
        strip.decelerationRate = .fast
        strip.alwaysBounceHorizontal = true
        strip.clipsToBounds = false
        strip.scrollsToTop = false
        strip.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "moment")
        strip.dataSource = self
        strip.delegate = self
        addSubview(strip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        strip.frame = bounds
        guard laidOutFor != bounds.width, bounds.width > 0 else { return }
        laidOutFor = bounds.width
        let side = (bounds.width - Self.thin) / 2
        strip.contentInset = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
        strip.layoutIfNeeded()
        centre(animated: false)
    }

    func settle() {
        let moments = Dictionary(uniqueKeysWithValues: model.order.compactMap { id in model.moment(id).map { (id, $0) } })
        if order != model.order || shown != moments {
            order = model.order
            shown = moments
            wide = isHeld ? nil : model.place(of: model.currentID)
            arrange()
            strip.reloadData()
            strip.layoutIfNeeded()
            if !isHeld { centre(animated: false) }
            return
        }
        guard !isHeld else { return }
        let next = model.place(of: model.currentID)
        guard next != wide else { return }
        let before = wide
        wide = next
        for place in [before, next].compactMap({ $0 }) { configure(at: place) }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.arrange()
            self.strip.layoutIfNeeded()
            self.centre(animated: false)
        }
    }

    private func arrange() {
        layout.count = order.count
        layout.wide = wide
        layout.wideWidth = wide.map { width(at: $0) } ?? Self.thin
        layout.invalidateLayout()
    }

    private func centre(animated: Bool) {
        guard let place = model.place(of: model.currentID), place < order.count else { return }
        strip.setContentOffset(CGPoint(x: layout.frame(at: place).midX - strip.bounds.width / 2, y: 0), animated: animated)
    }

    private func width(at place: Int) -> CGFloat {
        guard place == wide, let moment = shown[order[place]] else { return Self.thin }
        return min(66, max(Self.thin, Self.height * Self.aspect(moment))) + 2 * Self.air
    }

    private static func aspect(_ moment: YapVisualMoment) -> CGFloat {
        if let video = moment.video, video.pixelWidth > 0, video.pixelHeight > 0 {
            return CGFloat(video.pixelWidth) / CGFloat(video.pixelHeight)
        }
        guard !moment.isLocked, let size = YapVisualImageLoader.shared.anyMemoryImage(filename: moment.imageFilename)?.size,
              size.height > 0 else { return 1 }
        return size.width / size.height
    }

    // MARK: Cells

    func collectionView(_ view: UICollectionView, numberOfItemsInSection section: Int) -> Int { order.count }

    func collectionView(_ view: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = view.dequeueReusableCell(withReuseIdentifier: "moment", for: path)
        fill(cell, at: path.item)
        return cell
    }

    private func configure(at place: Int) {
        if let cell = strip.cellForItem(at: IndexPath(item: place, section: 0)) { fill(cell, at: place) }
    }

    private func fill(_ cell: UICollectionViewCell, at place: Int) {
        guard order.indices.contains(place), let moment = shown[order[place]] else { return }
        let isWide = place == wide
        cell.contentConfiguration = UIHostingConfiguration {
            YapVisualThumbnail(
                moment: moment, side: Self.height, cornerRadius: 4,
                width: isWide ? width(at: place) - 2 * Self.air : Self.thin, showsDuration: false
            )
            .overlay(alignment: .bottom) {
                if isWide, !moment.isLocked, let video = moment.video {
                    Text(video.durationLabel)
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.8), radius: 1.5)
                        .padding(.bottom, 2)
                }
            }
            .id(moment.id)
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = "\(moment.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))"
        cell.accessibilityTraits = isWide ? [.button, .selected] : .button
    }

    func collectionView(_ view: UICollectionView, didSelectItemAt path: IndexPath) {
        guard order.indices.contains(path.item) else { return }
        model.go(to: order[path.item])
    }

    // MARK: Finger

    func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
        isHeld = true
        guard let before = wide else { return }
        wide = nil
        configure(at: before)
        // The one under the finger stays where it is as it becomes thin.
        let offset = strip.contentOffset.x
        arrange()
        strip.layoutIfNeeded()
        strip.contentOffset.x = offset
    }

    func scrollViewDidScroll(_ scroll: UIScrollView) {
        guard isHeld, !order.isEmpty else { return }
        let middle = scroll.contentOffset.x + scroll.bounds.width / 2
        let place = min(order.count - 1, max(0, Int(middle / (Self.thin + Self.gap))))
        guard order[place] != model.currentID else { return }
        YapHaptics.selection()
        model.go(to: order[place])
    }

    func scrollViewDidEndDragging(_ scroll: UIScrollView, willDecelerate: Bool) {
        if !willDecelerate { letGo() }
    }

    func scrollViewDidEndDecelerating(_ scroll: UIScrollView) { letGo() }

    private func letGo() {
        guard isHeld else { return }
        isHeld = false
        settle()
    }
}
