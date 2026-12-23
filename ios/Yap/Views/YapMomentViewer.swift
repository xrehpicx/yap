import AVKit
import SwiftUI
import UIKit
import VisionKit
import YapCore

// The parts of a moment's page (`YapVisualMomentDetailView`): the photo that can be zoomed and
// read, the clip's player, the drawer, what was said around it, and the blocks.

// MARK: - Opening

extension View {
    /// The thumbnail a moment's page grows out of. From iOS 18; on iOS 17 the page fades in over
    /// it (`yapMomentZoom`).
    @ViewBuilder
    func yapMomentZoomSource<ID: Hashable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
    }

    /// The page, growing out of the thumbnail with the same `id` and going back into it.
    @ViewBuilder
    func yapMomentZoom<ID: Hashable>(from id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            modifier(YapMomentFadeIn())
        }
    }

    /// Goes on whatever presents a moment's page. On iOS 17 it keeps the page from sliding up, so
    /// that it can fade in.
    @ViewBuilder
    func yapMomentPresenter<Value: Equatable>(_ value: Value) -> some View {
        if #available(iOS 18.0, *) {
            self
        } else {
            transaction(value: value) { $0.disablesAnimations = true }
        }
    }

    /// Opens a moment over everything, out of its thumbnail.
    func yapMomentViewer(_ moment: Binding<YapVisualMoment?>, in namespace: Namespace.ID, model: YapAppModel) -> some View {
        fullScreenCover(item: moment) { moment in
            YapVisualMomentDetailView(momentID: moment.id)
                .environmentObject(model)
                .yapMomentZoom(from: moment.id, in: namespace)
        }
        .yapMomentPresenter(moment.wrappedValue)
    }
}

private struct YapMomentFadeIn: ViewModifier {
    @State private var isShown = false

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .presentationBackground(.clear)
            .onAppear {
                withAnimation(.easeOut(duration: 0.22)) { isShown = true }
            }
    }
}

// MARK: - Photo

/// The photo on the screen, and the words in it. A pinch zooms; a double tap brings the text
/// under it to the width of the screen, or zooms in where there is none; a finger moves the
/// photo only while it is zoomed, and otherwise goes to the next one; a long press selects a
/// word or lifts the subject, which is Live Text's own.
///
/// A photo in a look is held to see it as it was taken. What is read is always that.
struct YapMomentCanvas: UIViewRepresentable {
    let image: UIImage
    /// The same picture in its look, when it is shown in one.
    var graded: UIImage?
    /// Where the lines of text are, for the double tap.
    var lines: [YapRedactionRect] = []
    /// Off while blocks are being placed: a drag is a block then.
    var isLiveTextEnabled = true
    /// The buttons over the photo are shown. Live Text's own goes with them.
    var isChromeVisible = true
    /// How much of the bottom the drawer covers.
    var bottomInset: CGFloat = 0
    var onTap: () -> Void = {}
    var onSelection: (String) -> Void = { _ in }
    var onPeek: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> YapMomentCanvasView {
        YapMomentCanvasView()
    }

    func updateUIView(_ view: YapMomentCanvasView, context: Context) {
        view.onTap = onTap
        view.onSelection = onSelection
        view.onPeek = onPeek
        view.lines = lines
        view.show(image, graded: graded)
        view.setLiveText(enabled: isLiveTextEnabled, isChromeVisible: isChromeVisible, bottomInset: bottomInset)
    }

    static func dismantleUIView(_ view: YapMomentCanvasView, coordinator: ()) {
        view.letGo()
    }
}

final class YapMomentCanvasView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate, ImageAnalysisInteractionDelegate {
    var onTap: () -> Void = {}
    var onSelection: (String) -> Void = { _ in }
    var onPeek: (Bool) -> Void = { _ in }
    var lines: [YapRedactionRect] = []

    private static let analyzer = ImageAnalyzer.isSupported ? ImageAnalyzer() : nil
    private let picture = UIImageView()
    /// As it was taken, and in its look. `picture` has one or the other.
    private var original: UIImage?
    private var graded: UIImage?
    private let peek = UILongPressGestureRecognizer()
    private let liveText = ImageAnalysisInteraction()
    private var analysis: Task<Void, Never>?
    private var isLiveTextEnabled = false
    private var fittedTo: CGSize = .zero
    private var coveredBottom: CGFloat = 0

    init() {
        super.init(frame: .zero)
        delegate = self
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        minimumZoomScale = 1
        maximumZoomScale = CGFloat(YapViewerZoom.maximumScale)
        decelerationRate = .fast
        picture.isUserInteractionEnabled = true
        picture.isAccessibilityElement = false
        addSubview(picture)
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
        settlePan()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Picture

    func show(_ image: UIImage, graded: UIImage?) {
        if self.graded !== graded {
            self.graded = graded
            // Only for a photo with something to compare. Live Text has the long press of the rest.
            peek.isEnabled = graded != nil
            settleLiveTextTypes()
            if original === image { settlePicture() }
        }
        guard original !== image else { return }
        original = image
        settlePicture()
        liveText.analysis = nil
        onSelectionEnded()
        fittedTo = .zero
        setNeedsLayout()
        analyze()
    }

    /// The page is gone: neither the picture nor its words are held on to.
    func letGo() {
        analysis?.cancel()
        liveText.analysis = nil
        picture.image = nil
        original = nil
        graded = nil
    }

    private var isHeld: Bool { peek.state == .began || peek.state == .changed }

    private func settlePicture() {
        let next = isHeld ? original : graded ?? original
        if picture.image !== next { picture.image = next }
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

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let size = picture.image?.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        if fittedTo != bounds.size {
            fittedTo = bounds.size
            zoomScale = 1
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            picture.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
            contentSize = picture.frame.size
        }
        centre()
    }

    private func centre() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if contentInset != inset { contentInset = inset }
        // Live Text's button, clear of the drawer.
        let under = max(0, (y + contentSize.height) - (bounds.height - coveredBottom)) / max(zoomScale, 0.01)
        let button = UIEdgeInsets(top: 0, left: 0, bottom: under + 8, right: 8)
        if liveText.supplementaryInterfaceContentInsets != button {
            liveText.supplementaryInterfaceContentInsets = button
        }
    }

    // MARK: Zoom

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        settlePan()
    }

    /// A finger moves the photo only when there is more of it than fits. Otherwise it is the
    /// pager's, which goes to the next photo with it.
    private func settlePan() {
        panGestureRecognizer.isEnabled = zoomScale > 1.01
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard zoomScale <= 1.01 else {
            setZoomScale(1, animated: true)
            return
        }
        let point = tap.location(in: picture)
        guard picture.bounds.width > 0, picture.bounds.height > 0 else { return }
        let place = YapPagePoint(x: Double(point.x / picture.bounds.width), y: Double(point.y / picture.bounds.height))
        var middle = point
        var scale = YapViewerZoom.plainScale
        if let block = YapViewerZoom.block(at: place, lines: lines) {
            scale = YapViewerZoom.scale(for: block, fittedWidth: Double(picture.bounds.width / bounds.width))
            middle.x = CGFloat(block.x + block.width / 2) * picture.bounds.width
        }
        let size = CGSize(width: bounds.width / CGFloat(scale), height: bounds.height / CGFloat(scale))
        zoom(to: CGRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height), animated: true)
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
        if recognizer === peek { return graded != nil && !liveText.hasText(at: touch.location(in: picture)) }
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

// MARK: - Clip

/// The clip, in the system's own player.
struct YapClipPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    /// How much of the bottom the drawer covers: the player's controls stay above it.
    var bottomInset: CGFloat = 0
    /// What the clip is shown in. The movie itself is not changed.
    var look: AVVideoComposition?
    /// It is held, to see it as it was filmed.
    var onPeek: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .clear
        // A moment is not something that goes on playing over other apps or on the Lock Screen.
        controller.allowsPictureInPicturePlayback = false
        controller.updatesNowPlayingInfoCenter = false
        context.coordinator.watch(controller.view)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        if controller.additionalSafeAreaInsets.bottom != bottomInset {
            controller.additionalSafeAreaInsets.bottom = bottomInset
        }
        context.coordinator.onPeek = onPeek
        context.coordinator.show(look, on: player)
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        controller.player?.pause()
        controller.player = nil
    }

    /// Puts the look on what is played, and takes it off for as long as the clip is held. The
    /// player's own controls have their touches as before.
    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onPeek: (Bool) -> Void = { _ in }
        private weak var item: AVPlayerItem?
        private var look: AVVideoComposition?
        private let press = UILongPressGestureRecognizer()

        func watch(_ view: UIView) {
            press.addTarget(self, action: #selector(held(_:)))
            press.minimumPressDuration = YapLookPeek.holdSeconds
            press.allowableMovement = YapLookPeek.slop
            press.cancelsTouchesInView = false
            press.delegate = self
            view.addGestureRecognizer(press)
        }

        func show(_ look: AVVideoComposition?, on player: AVPlayer) {
            guard self.look !== look || item !== player.currentItem else { return }
            self.look = look
            item = player.currentItem
            settle()
        }

        private func settle() {
            item?.videoComposition = press.state == .began || press.state == .changed ? nil : look
        }

        @objc private func held(_ press: UILongPressGestureRecognizer) {
            guard look != nil else { return }
            switch press.state {
            case .began: onPeek(true)
            case .ended, .cancelled, .failed: onPeek(false)
            default: return
            }
            settle()
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }
}

/// The clip along a line, with a mark where each phrase begins. A tap or a finger goes there.
struct YapClipMarkers: View {
    let player: AVPlayer
    let transcript: YapMomentTranscript

    var body: some View {
        let duration = max(transcript.clipDuration ?? 0, 0.1)
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            GeometryReader { geo in
                let place = min(1, max(0, player.currentTime().seconds / duration))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2)).frame(height: 3)
                    Capsule().fill(Color.white.opacity(0.75)).frame(width: geo.size.width * (place.isFinite ? place : 0), height: 3)
                    ForEach(transcript.markers, id: \.id) { marker in
                        Capsule()
                            .fill(Color.white)
                            .frame(width: 2, height: 11)
                            .offset(x: geo.size.width * marker.position - 1)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let part = min(1, max(0, value.location.x / max(1, geo.size.width)))
                    player.seek(to: CMTime(seconds: part * duration, preferredTimescale: 600))
                })
            }
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel("Phrases")
        .accessibilityValue("\(transcript.markers.count) marked")
        .accessibilityIdentifier("visual_detail_clip_markers")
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

// MARK: - Filmstrip

/// The day's moments in the order they were taken, thin, over the drawer's handle.
struct YapMomentFilmstrip: View {
    let moments: [YapVisualMoment]
    let current: UUID
    let onPick: (UUID) -> Void

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(moments) { moment in
                        let isCurrent = moment.id == current
                        Button { onPick(moment.id) } label: {
                            YapVisualThumbnail(moment: moment, side: 38, cornerRadius: 5)
                                .frame(width: isCurrent ? 38 : 26)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .opacity(isCurrent ? 1 : 0.6)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, isCurrent ? 5 : 0)
                        .id(moment.id)
                        .accessibilityLabel("\(moment.displayLabel), \(moment.capturedAt.formatted(date: .omitted, time: .shortened))")
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
            }
            .frame(height: 44)
            .onChange(of: current, initial: true) { _, id in
                withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo(id, anchor: .center) }
            }
        }
        .animation(.easeOut(duration: 0.2), value: current)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("This day")
        .accessibilityIdentifier("visual_detail_filmstrip")
    }
}

// MARK: - Drawer

/// Pulled up from the bottom for the words and the details, and down again for the photo.
struct YapMomentDrawer<Toolbar: View, Content: View>: View {
    @Binding var isOpen: Bool
    /// The height of the page it is on.
    let height: CGFloat
    let bottomInset: CGFloat
    @ViewBuilder var toolbar: Toolbar
    @ViewBuilder var content: Content

    /// The handle and the buttons, which are always there.
    static var peek: CGFloat { 76 }

    @GestureState private var pull: CGFloat = 0

    var body: some View {
        let closed = Self.peek + bottomInset
        let open = max(closed, height * 0.62)
        let shown = min(open, max(closed, (isOpen ? open : closed) - pull))
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Capsule()
                    .fill(Color.white.opacity(0.38))
                    .frame(width: 38, height: 5)
                    .padding(.top, 8)
                toolbar
                    .frame(height: 48)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { isOpen.toggle() }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .global)
                    .updating($pull) { value, pull, _ in pull = value.translation.height }
                    .onEnded { value in
                        let end = value.predictedEndTranslation.height
                        if abs(end) > 60 { isOpen = end < 0 }
                    }
            )
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: isOpen ? "Close Details" : "Open Details") { isOpen.toggle() }
            ScrollView {
                VStack(spacing: 12) { content }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, bottomInset + 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .opacity(shown > closed + 1 ? 1 : 0)
            .accessibilityHidden(!isOpen)
        }
        .frame(height: shown, alignment: .top)
        .frame(maxWidth: 640)
        .background(.regularMaterial, in: UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22, style: .continuous))
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22, style: .continuous))
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: isOpen)
        .animation(.interactiveSpring(response: 0.2, dampingFraction: 0.9), value: pull)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual_detail_drawer")
    }
}

/// One group of things in the drawer.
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
    let transcript: YapMomentTranscript
    /// The clip, when this is one.
    let player: AVPlayer?
    /// Shows a line where it was heard.
    let onJump: (YapMomentTranscript.Line) -> Void

    @EnvironmentObject private var model: YapAppModel
    @StateObject private var playback = YapMeetingPlayback()
    /// The line the meeting was played from.
    @State private var playing: String?

    var body: some View {
        YapDrawerCard("Said around this") {
            if let player, transcript.clipDuration != nil {
                TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                    lines(lit: transcript.activeID(at: player.currentTime().seconds))
                }
            } else {
                lines(lit: playback.isPlaying ? playing : transcript.focusedID)
            }
        }
        .onAppear {
            // Set up as a meeting's own page sets it up: it never takes the microphone.
            playback.isMicrophoneInUse = { YapVisualCaptureService.shared.isMicrophoneInUse }
            playback.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }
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
        if let player, let time = transcript.seekTime(for: line) {
            player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
            return
        }
        if playback.isPlaying, playing == line.id {
            playback.pause()
            return
        }
        guard player == nil, let id = transcript.meetingId, let meeting = model.meetings.first(where: { $0.id == id }) else {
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
