import SwiftUI
import UIKit
import VisionKit
import YapCore

// The parts of a moment's page: the photo or clip that can be zoomed and read, its lock, what was
// said around it, and the blocks. The viewer they are in is `YapMediaViewerController`.

// MARK: - Photo

/// The photo on the screen, and the words in it. A pinch zooms; a double tap brings the text
/// under it to the width of the screen, or zooms in where there is none; a finger moves the
/// photo only while it is zoomed, and otherwise goes to whatever this is in; a long press selects a
/// word or lifts the subject, which is Live Text's own.
struct YapMomentCanvas: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> YapMomentCanvasView {
        YapMomentCanvasView()
    }

    func updateUIView(_ view: YapMomentCanvasView, context: Context) {
        view.show(image, graded: nil)
        view.setLiveText(enabled: true, isChromeVisible: true, bottomInset: 0)
    }

    static func dismantleUIView(_ view: YapMomentCanvasView, coordinator: ()) {
        view.letGo()
    }
}

/// A photo, or a clip's first frame with the clip over it. A photo in a look is held to see it as it
/// was taken. What is read is always that.
final class YapMomentCanvasView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate, ImageAnalysisInteractionDelegate {
    var onTap: () -> Void = {}
    var onSelection: (String) -> Void = { _ in }
    var onPeek: (Bool) -> Void = { _ in }
    /// The user zoomed in from the whole picture, or a double tap brought the whole of it back.
    var onZoom: (_ isIn: Bool) -> Void = { _ in }
    /// Where the lines of text are, for the double tap.
    var lines: [YapRedactionRect] = []

    private static let analyzer = ImageAnalyzer.isSupported ? ImageAnalyzer() : nil
    /// What is zoomed: the picture, and the clip over it.
    private let content = UIView()
    private let picture = UIImageView()
    /// As it was taken, and in its look. `picture` has one or the other.
    private var original: UIImage?
    private var graded: UIImage?
    /// What is shown until the picture has been read: its thumbnail.
    private var placeholder: UIImage?
    /// How large the clip is, which its first frame may not say exactly.
    private var clipSize: CGSize?
    private weak var clip: UIView?
    private let peek = UILongPressGestureRecognizer()
    private let liveText = ImageAnalysisInteraction()
    private var analysis: Task<Void, Never>?
    private var isLiveTextEnabled = false
    private var fittedTo: CGSize = .zero
    private var fittedAspect: CGFloat = 0
    private var coveredBottom: CGFloat = 0
    /// The size or the place is being changed from here, and not by a finger.
    private var isSettling = false
    private var wasZoomed = false
    /// The part of the page the whole picture is fitted into. The rest is under a sheet.
    private(set) var fitInsets: UIEdgeInsets = .zero

    init() {
        super.init(frame: .zero)
        delegate = self
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        // A picture that is whole does not move, and the drag goes on to the pager or the page.
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        bounces = true
        bouncesZoom = true
        minimumZoomScale = 1
        maximumZoomScale = CGFloat(YapViewerZoom.minimumMaximumScale)
        picture.isUserInteractionEnabled = true
        picture.isAccessibilityElement = false
        picture.contentMode = .scaleToFill
        addSubview(content)
        content.addSubview(picture)
        liveText.delegate = self
        picture.addInteraction(liveText)

        let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        twice.numberOfTapsRequired = 2
        twice.delegate = self
        addGestureRecognizer(twice)
        let once = UITapGestureRecognizer(target: self, action: #selector(tapped))
        once.require(toFail: twice)
        once.delegate = self
        addGestureRecognizer(once)
        peek.addTarget(self, action: #selector(held(_:)))
        peek.minimumPressDuration = YapLookPeek.holdSeconds
        peek.allowableMovement = YapLookPeek.slop
        peek.delegate = self
        peek.isEnabled = false
        addGestureRecognizer(peek)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Picture

    /// The thumbnail, at once. It is the same picture and can be zoomed as it is.
    func showPlaceholder(_ image: UIImage?) {
        guard original == nil, let image else { return }
        placeholder = image
        settlePicture()
        setNeedsLayout()
    }

    func show(_ image: UIImage, graded: UIImage?) {
        if self.graded !== graded {
            self.graded = graded
            settlePeek()
            settleLiveTextTypes()
            if original === image { settlePicture() }
        }
        guard original !== image else { return }
        let isAnother = original != nil
        original = image
        placeholder = nil
        settlePicture()
        liveText.analysis = nil
        onSelectionEnded()
        // Its own thumbnail was here before it, and may have been zoomed already.
        if isAnother { fittedTo = .zero }
        setNeedsLayout()
        analyze()
    }

    /// The clip goes over its first frame, in the same place, and is zoomed with it.
    func showClip(_ surface: UIView, size: CGSize) {
        clipSize = size.width > 0 && size.height > 0 ? size : nil
        if surface.superview !== content {
            content.addSubview(surface)
            clip = surface
        }
        surface.frame = content.bounds
        setNeedsLayout()
    }

    /// Of a clip that is not being played its first frame stays.
    func setClipSize(_ size: CGSize) {
        clipSize = size.width > 0 && size.height > 0 ? size : nil
        setNeedsLayout()
    }

    func removeClip() {
        if clip?.superview === content { clip?.removeFromSuperview() }
        clip = nil
    }

    /// The page is gone, or locked: neither the picture nor its words are held on to.
    func letGo() {
        analysis?.cancel()
        liveText.resetTextSelection()
        liveText.analysis = nil
        picture.image = nil
        original = nil
        graded = nil
        placeholder = nil
        lines = []
        removeClip()
        settlePeek()
        fittedTo = .zero
    }

    var hasPicture: Bool { picture.image != nil }

    /// Where the picture is on this page, as it is now.
    var pictureFrame: CGRect {
        layoutIfNeeded()
        return convert(content.frame, to: superview)
    }

    private var isHeld: Bool { peek.state == .began || peek.state == .changed }

    private func settlePicture() {
        let next = (isHeld ? original : graded ?? original) ?? placeholder
        if picture.image !== next { picture.image = next }
    }

    /// Only for something there is anything to compare of. Live Text has the long press of the rest.
    private func settlePeek() {
        peek.isEnabled = graded != nil || clipHasLook
    }

    /// The clip is shown in a look, and is held to see it as it was filmed.
    var clipHasLook = false {
        didSet { settlePeek() }
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        settlePicture()
        switch press.state {
        case .began: onPeek(true)
        case .ended, .cancelled, .failed: onPeek(false)
        default: break
        }
    }

    /// Lifting the subject is a long press too, and what it lifts is the picture that is shown. A
    /// photo in a look is held to see the original instead.
    private var liveTextTypes: ImageAnalysisInteraction.InteractionTypes {
        graded == nil ? [.textSelection, .dataDetectors, .imageSubject] : [.textSelection, .dataDetectors]
    }

    private func settleLiveTextTypes() {
        if isLiveTextEnabled, liveText.analysis != nil { liveText.preferredInteractionTypes = liveTextTypes }
    }

    // MARK: Layout

    private var mediaSize: CGSize? {
        if let clipSize { return clipSize }
        guard let size = picture.image?.size, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// Fits the whole picture into what is left of the page.
    func setFitInsets(_ insets: UIEdgeInsets) {
        guard fitInsets != insets else { return }
        fitInsets = insets
        fittedTo = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let size = mediaSize, bounds.width > 0, bounds.height > 0 else { return }
        // Its thumbnail has the same shape, give or take a pixel, and is not another picture.
        let aspect = size.width / size.height
        if fittedTo != bounds.size || abs(aspect - fittedAspect) > fittedAspect * 0.02 { fit(size, aspect: aspect) }
        settleMaximum()
        centre()
    }

    private func fit(_ size: CGSize, aspect: CGFloat) {
        // Turned on its side: the same part of the picture stays in the middle, as large.
        let before = fittedTo == .zero || abs(aspect - fittedAspect) > fittedAspect * 0.02 ? nil : visibleMiddle
        let zoom = before == nil ? 1 : zoomScale
        isSettling = true
        defer { isSettling = false }
        fittedTo = bounds.size
        fittedAspect = aspect
        zoomScale = 1
        let space = CGRect(origin: .zero, size: bounds.size).inset(by: fitInsets)
        let fitted = YapMediaFit.fitted(size: size, in: space)
        content.bounds = CGRect(origin: .zero, size: fitted.size)
        picture.frame = content.bounds
        clip?.frame = content.bounds
        contentSize = fitted.size
        settleMaximum()
        guard let before, zoom > 1.01 else {
            contentOffset = .zero
            wasZoomed = false
            return
        }
        zoomScale = min(zoom, maximumZoomScale)
        centre()
        contentOffset = CGPoint(
            x: Self.offset(before.x * contentSize.width, bounds.width, contentSize.width),
            y: Self.offset(before.y * contentSize.height, bounds.height, contentSize.height)
        )
    }

    private static func offset(_ middle: CGFloat, _ shown: CGFloat, _ whole: CGFloat) -> CGFloat {
        min(max(0, middle - shown / 2), max(0, whole - shown))
    }

    /// The middle of what is shown, as a part of the picture.
    private var visibleMiddle: CGPoint? {
        guard contentSize.width > 0, contentSize.height > 0 else { return nil }
        // `fittedTo` is how large the page was, and `bounds` how large it is now.
        return CGPoint(
            x: min(1, max(0, (contentOffset.x + fittedTo.width / 2 - max(0, (fittedTo.width - contentSize.width) / 2)) / contentSize.width)),
            y: min(1, max(0, (contentOffset.y + fittedTo.height / 2 - max(0, (fittedTo.height - contentSize.height) / 2)) / contentSize.height))
        )
    }

    private func settleMaximum() {
        let pixels = max(
            (original ?? placeholder).map { $0.size.width * $0.scale } ?? 0, clipSize?.width ?? 0
        )
        let most = CGFloat(YapViewerZoom.maximumScale(
            pixelWidth: pixels, fittedWidth: content.bounds.width, screenScale: max(1, traitCollection.displayScale)
        ))
        // Not while it is being zoomed: a finger is on it.
        if !isZooming, maximumZoomScale != most, zoomScale <= most { maximumZoomScale = most }
    }

    /// The picture is in the middle of what it is fitted into, by its own place and not by insets,
    /// which a zoom that is being animated would jump between.
    private func centre() {
        let space = bounds.size.height - fitInsets.top - fitInsets.bottom
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = fitInsets.top + max(0, (space - contentSize.height) / 2)
        let middle = CGPoint(x: x + contentSize.width / 2, y: y + contentSize.height / 2)
        if content.center != middle { content.center = middle }
        // Zoomed with a sheet up, its foot can still be brought out from under it.
        let under = zoomScale > 1.01 ? fitInsets.top + fitInsets.bottom : 0
        if contentInset.bottom != under { contentInset.bottom = under }
        // Live Text's button, clear of what is over the foot of the page.
        let covered = max(0, (y + contentSize.height) - (bounds.height - coveredBottom)) / max(zoomScale, 0.01)
        let button = UIEdgeInsets(top: 0, left: 0, bottom: covered + 8, right: 8)
        if liveText.supplementaryInterfaceContentInsets != button {
            liveText.supplementaryInterfaceContentInsets = button
        }
    }

    // MARK: Zoom

    var isZoomed: Bool { zoomScale > 1.01 }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        guard !isSettling, isZoomed != wasZoomed else { return }
        wasZoomed = isZoomed
        if isZoomed { onZoom(true) }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        zoom(at: tap.location(in: content))
    }

    private func zoom(at point: CGPoint) {
        guard !isZoomed else {
            setZoomScale(1, animated: true)
            onZoom(false)
            return
        }
        let size = content.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let place = YapPagePoint(x: Double(point.x / size.width), y: Double(point.y / size.height))
        var middle = point
        var scale = YapViewerZoom.plainScale
        if let block = YapViewerZoom.block(at: place, lines: lines) {
            scale = YapViewerZoom.scale(for: block, fittedWidth: Double(size.width / bounds.width))
            middle.x = CGFloat(block.x + block.width / 2) * size.width
        }
        let rect = YapViewerZoom.doubleTapRect(
            tap: middle, scale: min(scale, Double(maximumZoomScale)), picture: size, viewport: bounds.size
        )
        zoom(to: rect, animated: true)
    }

    /// For VoiceOver, which has no pinch.
    func zoomIn() {
        if !isZoomed { zoom(at: CGPoint(x: content.bounds.midX, y: content.bounds.midY)) }
    }

    func zoomOut() {
        if isZoomed { zoom(at: .zero) }
    }

    @objc private func tapped() {
        if liveText.hasActiveTextSelection {
            liveText.resetTextSelection()
            return
        }
        onTap()
    }

    /// Links, numbers and Live Text's button take their own taps.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // On words a long press selects them.
        if recognizer === peek { return clipHasLook || (graded != nil && !liveText.hasText(at: touch.location(in: picture))) }
        guard let tap = recognizer as? UITapGestureRecognizer, tap.numberOfTapsRequired == 1 else { return true }
        let point = touch.location(in: picture)
        return !liveText.hasDataDetector(at: point) && !liveText.hasSupplementaryInterface(at: point)
    }

    // MARK: Live Text

    func setLiveText(enabled: Bool, isChromeVisible: Bool, bottomInset: CGFloat) {
        if coveredBottom != bottomInset {
            coveredBottom = bottomInset
            setNeedsLayout()
        }
        if liveText.isSupplementaryInterfaceHidden == isChromeVisible {
            liveText.setSupplementaryInterfaceHidden(!isChromeVisible, animated: true)
        }
        guard enabled != isLiveTextEnabled else { return }
        isLiveTextEnabled = enabled
        liveText.preferredInteractionTypes = enabled ? liveTextTypes : []
        if enabled {
            analyze()
        } else {
            analysis?.cancel()
            liveText.resetTextSelection()
            liveText.analysis = nil
        }
    }

    private func analyze() {
        analysis?.cancel()
        guard isLiveTextEnabled, let analyzer = Self.analyzer, let image = original else { return }
        analysis = Task { [weak self] in
            let found = try? await analyzer.analyze(image, configuration: .init([.text, .machineReadableCode]))
            // Another photo, or blocks being placed, by the time it is done.
            guard !Task.isCancelled, let self, self.isLiveTextEnabled, self.original === image else { return }
            self.liveText.analysis = found
            self.liveText.preferredInteractionTypes = self.liveTextTypes
        }
    }

    func textSelectionDidChange(_ interaction: ImageAnalysisInteraction) {
        let text = interaction.hasActiveTextSelection ? interaction.selectedText : ""
        // Asked for in the middle of a view update otherwise.
        DispatchQueue.main.async { [weak self] in self?.onSelection(text) }
    }

    private func onSelectionEnded() {
        DispatchQueue.main.async { [weak self] in self?.onSelection("") }
    }
}

// MARK: - Locked

/// A locked moment: its colours and a lock. Never the photo, not even blurred: a blur can be
/// read.
struct YapLockedMomentView: View {
    let moment: YapVisualMoment
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VibePaletteGradient(palette: moment.displayPalette)
                .overlay(Color.black.opacity(0.35))
                .ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 34, weight: .semibold))
                Text(YapMomentAuthenticator.lockedLabel)
                    .font(.headline)
                Button(action: onUnlock) {
                    Label("Unlock", systemImage: YapMomentAuthenticator.symbolName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .frame(height: 44)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("visual_detail_unlock")
            }
            .foregroundStyle(.white)
            .padding(.bottom, 120)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual_detail_moment_locked")
    }
}

// MARK: - Cards

/// One group of things in the sheet.
struct YapDrawerCard<Content: View>: View {
    let title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Said Around This

/// What was being said, by the clock. In a clip the line being said is lit as it plays, and a tap
/// goes to it. For a photo the line closest to it is lit, and a tap plays the meeting from there
/// or shows it in its timeline.
struct YapSaidAroundCard: View {
    let momentID: UUID
    let transcript: YapMomentTranscript
    /// Plays the clip, when this is one.
    let clip: YapClipPlayback?
    /// Shows a line where it was heard.
    let onJump: (YapMomentTranscript.Line) -> Void
    @EnvironmentObject private var model: YapAppModel
    @StateObject private var playback = YapMeetingPlayback()
    /// The line the meeting was played from.
    @State private var playing: String?

    var body: some View {
        YapDrawerCard("Said around this") {
            if let clip, transcript.clipDuration != nil {
                YapClipLine(clip: clip) { lines(lit: $0) }
            } else {
                lines(lit: playback.isPlaying ? playing : transcript.focusedID)
            }
        }
        .onAppear {
            // Set up as a meeting's own page sets it up: it never takes the microphone.
            playback.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
            playback.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }
        }
        // The sheet stays open while the pages turn: what one was playing does not go on over the next.
        .onChange(of: momentID) { _, _ in
            playback.stop()
            playing = nil
        }
        .onDisappear { playback.stop() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual_detail_said_around")
    }

    private func lines(lit: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(transcript.lines) { line in
                let isLit = line.id == lit
                Button { pick(line) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(place(line))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 1) {
                            if showsSpeaker(line) {
                                Text(line.speaker)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(line.text)
                                .font(.callout)
                                .foregroundStyle(isLit ? Color.white : Color.white.opacity(0.72))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .background(isLit ? Color.white.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(line.speaker): \(line.text)")
                .accessibilityAddTraits(isLit ? .isSelected : [])
                .accessibilityIdentifier("visual_detail_said_line")
                .id(line.id)
            }
        }
    }

    /// `−0:12` before the photo, `0:04` after it or into the clip.
    private func place(_ line: YapMomentTranscript.Line) -> String {
        (line.offset < -0.5 ? "−" : "") + YapCameraReadout.clock(abs(line.offset))
    }

    private func showsSpeaker(_ line: YapMomentTranscript.Line) -> Bool {
        guard let index = transcript.lines.firstIndex(where: { $0.id == line.id }), index > 0 else { return true }
        return transcript.lines[index - 1].turnID != line.turnID && transcript.lines[index - 1].speaker != line.speaker
    }

    private func pick(_ line: YapMomentTranscript.Line) {
        YapHaptics.light()
        if let clip, let time = transcript.seekTime(for: line) {
            clip.play(from: time)
            return
        }
        if playback.isPlaying, playing == line.id {
            playback.pause()
            return
        }
        guard clip == nil, let id = transcript.meetingId, let meeting = model.meetings.first(where: { $0.id == id }) else {
            onJump(line)
            return
        }
        let end = meeting.endedAt ?? transcript.lines.last?.timestamp ?? line.timestamp
        playback.load(meeting: id, startedAt: meeting.startedAt, span: end.timeIntervalSince(meeting.startedAt))
        guard playback.hasAudio else {
            onJump(line)
            return
        }
        playback.pause()
        playback.seek(to: line.timestamp.timeIntervalSince(meeting.startedAt))
        playback.play()
        playing = line.id
        if !playback.isPlaying { onJump(line) }
    }
}

/// Drawn again when another line of the clip begins, and at no other time.
private struct YapClipLine<Lines: View>: View {
    @ObservedObject var clip: YapClipPlayback
    @ViewBuilder let lines: (String?) -> Lines

    var body: some View { lines(clip.activeLineID) }
}

// MARK: - Blocks

/// Blocks are drawn over the photo with a finger. Each is drawn to the line or the face it is
/// plainly about, shows the photo in coarse squares while it is being placed, and is solid black
/// in whatever is kept.
struct YapRedactionEditor: View {
    /// The photo without blocks.
    let image: UIImage
    let onCancel: () -> Void
    /// Paints the blocks. Returns whether it could.
    let onSave: (YapRedactionRecipe) async -> Bool

    @State private var rects: [YapRedactionRect]
    @State private var drawing: YapRedactionRect?
    @State private var targets: [YapRedactionTarget] = []
    @State private var mosaic: UIImage?
    @State private var isSaving = false
    @State private var hasFailed = false

    init(
        image: UIImage, recipe: YapRedactionRecipe?,
        onCancel: @escaping () -> Void, onSave: @escaping (YapRedactionRecipe) async -> Bool
    ) {
        self.image = image
        self.onCancel = onCancel
        self.onSave = onSave
        _rects = State(initialValue: recipe?.rects ?? [])
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel", action: onCancel)
                    .accessibilityIdentifier("redaction_cancel")
                Spacer()
                Button {
                    _ = rects.popLast()
                    YapHaptics.light()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 44, height: 44)
                }
                .disabled(rects.isEmpty)
                .accessibilityLabel("Undo Block")
                .accessibilityIdentifier("redaction_undo")
                Button("Done", action: save)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("redaction_done")
            }
            .foregroundStyle(.white)
            .disabled(isSaving)
            .padding(.horizontal, 18)
            .frame(height: 52)
            GeometryReader { geo in
                let frame = Self.fit(image.size, in: geo.size)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image).resizable()
                    if let mosaic {
                        Image(uiImage: mosaic).resizable()
                            .mask(alignment: .topLeading) { blocks(in: frame.size) { Rectangle() } }
                    } else {
                        blocks(in: frame.size) { Rectangle().fill(.black) }
                    }
                    blocks(in: frame.size) { Rectangle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5) }
                    accessibleTargets(in: frame.size)
                }
                .frame(width: frame.width, height: frame.height)
                .contentShape(Rectangle())
                .gesture(drawingGesture(frame.size))
                .position(x: frame.midX, y: frame.midY)
            }
            .padding(.horizontal, 8)
            Text(hasFailed
                ? "That couldn't be saved. Nothing has changed."
                : "Drag over what to cover. Tap a block to remove it. It is saved and shared as solid black.")
                .font(.footnote)
                .foregroundStyle(hasFailed ? YapTheme.danger : Color.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .background(Color.black.ignoresSafeArea())
        .overlay { if isSaving { ProgressView().tint(.white).controlSize(.large) } }
        .task {
            guard let picture = image.cgImage else { return }
            let made = await Task.detached(priority: .userInitiated) { YapPageVision.mosaic(picture) }.value
            guard !Task.isCancelled else { return }
            mosaic = made.map { UIImage(cgImage: $0) }
            let found = await Task.detached(priority: .userInitiated) { YapPageVision.targets(in: picture, faces: true) }.value
            guard !Task.isCancelled else { return }
            targets = found
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("redaction_editor")
    }

    private static func fit(_ size: CGSize, in space: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(space.width / size.width, space.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(
            x: (space.width - fitted.width) / 2, y: (space.height - fitted.height) / 2, width: fitted.width, height: fitted.height
        )
    }

    private func blocks<Block: View>(in size: CGSize, @ViewBuilder _ block: () -> Block) -> some View {
        let block = block()
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array((rects + (drawing.map { [$0] } ?? [])).enumerated()), id: \.offset) { _, rect in
                block
                    .frame(width: rect.width * size.width, height: rect.height * size.height)
                    .offset(x: rect.x * size.width, y: rect.y * size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The lines and faces for VoiceOver, which has no finger to draw with.
    private func accessibleTargets(in size: CGSize) -> some View {
        ForEach(Array(targets.enumerated()), id: \.offset) { _, target in
            let isCovered = rects.contains { $0.overlap(with: target.rect) >= target.rect.area * 0.9 }
            Color.clear
                .frame(width: target.rect.width * size.width, height: target.rect.height * size.height)
                .offset(x: target.rect.x * size.width, y: target.rect.y * size.height)
                .allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityLabel(isCovered ? "Covered" : target.text ?? "Face")
                .accessibilityAddTraits(isCovered ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction {
                    if isCovered {
                        rects.removeAll { $0.overlap(with: target.rect) > 0 }
                    } else {
                        rects.append(YapRedactionSnapper.snap(target.rect, to: [target]))
                    }
                }
        }
    }

    private func drawingGesture(_ size: CGSize) -> some Gesture {
        func point(_ place: CGPoint) -> YapPagePoint {
            YapPagePoint(
                x: min(1, max(0, Double(place.x / max(1, size.width)))), y: min(1, max(0, Double(place.y / max(1, size.height))))
            )
        }
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !isSaving, hypot(value.translation.width, value.translation.height) > 6 else { return }
                drawing = YapRedactionRect(from: point(value.startLocation), to: point(value.location))
            }
            .onEnded { value in
                defer { drawing = nil }
                guard !isSaving else { return }
                guard let drawn = drawing else {
                    // A tap: the block under it goes.
                    if let index = rects.lastIndex(where: { $0.contains(point(value.location)) }) {
                        rects.remove(at: index)
                        YapHaptics.light()
                    }
                    return
                }
                let recipe = YapRedactionRecipe(rects + [YapRedactionSnapper.snap(drawn, to: targets)])
                rects = recipe.rects
                YapHaptics.light()
            }
    }

    private func save() {
        isSaving = true
        hasFailed = false
        Task {
            let isSaved = await onSave(YapRedactionRecipe(rects))
            isSaving = false
            if !isSaved {
                hasFailed = true
                YapHaptics.warning()
            }
        }
    }
}
