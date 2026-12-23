import SwiftUI
import UIKit
import YapCore

/// Silent Lip-Reading: the camera's picture with the lips traced over it, how the two engines
/// are doing, and the three sentences the lips may have said. Tap one and it is on its way to
/// the keyboard.
///
/// Always dark, like Yap's camera: the picture is what is lit.
struct YapLipReadingSheet: View {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var service = YapLipReadingService.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var isCalibrating = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                enginePicker
                if let notice = service.plan.notice { YapLipNotice(text: notice) }
                // While calibrating the picture is on that page, and it can only be in one place.
                YapLipStage(service: service, live: service.live, height: 176, showsPicture: !isCalibrating)
                YapLipTelemetryStrip(service: service, live: service.live)
                results
            }
            .padding(.horizontal, YapEditorialPalette.margin)
            .padding(.vertical, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .background(YapEditorialPalette.canvas.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let toast = service.toast {
                YapEditorialToast(message: toast)
                    .padding(.top, 54)
                    .accessibilityIdentifier("lip_toast")
            }
        }
        .animation(.snappy(duration: 0.2), value: service.toast)
        .sheet(isPresented: $isCalibrating, onDismiss: { service.endCalibration() }) {
            YapLipCalibrationView(service: service)
        }
        .preferredColorScheme(.dark)
        .tint(YapTheme.control)
        .onAppear { service.start() }
        .onChange(of: scenePhase) { _, phase in
            // The camera is off whenever Yap is not on screen.
            if phase == .background { service.stop() }
            if phase == .active, service.status == .idle || service.status == .locked { service.start() }
        }
        .onChange(of: service.status) { _, status in if status == .locked { isCalibrating = false } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lip_reading_sheet")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Silent Lip-Read")
                .font(.yap(20, .bold, relativeTo: .title3, limit: 1.25))
                .tracking(-0.3)
                .accessibilityAddTraits(.isHeader)
            Text("Beta")
                .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.25))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(YapEditorialPalette.control, in: Capsule())
            Spacer(minLength: 0)
            Button {
                service.isPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(YapEditorialPalette.control, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("lip_close")
        }
        .padding(.leading, YapEditorialPalette.margin)
        .padding(.trailing, 10)
        .padding(.vertical, 4)
        .background(YapEditorialPalette.canvas)
    }

    private var enginePicker: some View {
        Picker("Engine", selection: Binding(get: { service.kind }, set: { service.select($0) })) {
            ForEach(YapLipEngineKind.allCases) { kind in
                Text(kind.shortTitle).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("lip_engine_picker")
    }

    // MARK: What It Read

    @ViewBuilder
    private var results: some View {
        if service.showsWayBack {
            Label(YapKeyboardWakeStage.returnInstruction, systemImage: "checkmark.circle.fill")
                .font(.yap(14, .medium, relativeTo: .subheadline))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .yapEditorialCard()
                .accessibilityIdentifier("lip_way_back")
        }
        if service.candidates.isEmpty {
            Text(service.note ?? "Mouth a short line without a sound. Lip-reading picks from everyday phrases and your own snippets.")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 84)
                .accessibilityIdentifier("lip_hint")
        } else {
            VStack(spacing: 8) {
                if let sentence = service.sentence {
                    YapGlanceSentenceCard(service: service, glance: service.glance, sentence: sentence)
                }
                ForEach(Array(service.candidates.enumerated()).dropFirst(service.sentence == nil ? 0 : 1), id: \.element.text) { index, candidate in
                    YapLipCandidateCard(candidate: candidate, isFirst: index == 0) { service.insert(candidate) }
                        .accessibilityIdentifier("lip_candidate_\(index)")
                }
            }
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 10) {
            if let sentence = service.sentence {
                YapGlanceChangeBar(service: service, glance: service.glance, sentence: sentence)
            }
            if service.takesTaps { YapLipSyncStripView(service: service) }
            HStack(spacing: 10) {
                YapLipTalkControl(service: service, live: service.live)
                Button {
                    service.setAutomatic(!service.isAutomatic)
                    YapHaptics.light()
                } label: {
                    Text(service.isAutomatic ? "Auto" : "Hold")
                        .font(.yap(14, .semibold, relativeTo: .subheadline, limit: 1.2))
                        .frame(width: 66, height: 50)
                        .background(YapEditorialPalette.control, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(service.isAutomatic ? "Detects lines by itself" : "Reads while you hold")
                .accessibilityHint("Double tap to change")
                .accessibilityIdentifier("lip_auto_toggle")
            }
            HStack {
                Button {
                    isCalibrating = true
                } label: {
                    Label("Calibrate My Lips", systemImage: "mouth")
                }
                .disabled(model.settings.privacyLockEnabled)
                .accessibilityIdentifier("lip_calibrate")
                Spacer(minLength: 8)
                Text(calibrationCaption)
                    .font(.yap(12, relativeTo: .caption1, limit: 1.25))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !service.calibrationSummary.isEmpty || model.settings.privacyLockEnabled {
                    Button("Reset") { service.resetCalibration() }
                        .accessibilityLabel("Reset Calibration")
                        .accessibilityIdentifier("lip_calibration_reset")
                }
            }
            .buttonStyle(YapQuietActionStyle(emphasized: true))
        }
        .padding(.horizontal, YapEditorialPalette.margin)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(YapEditorialPalette.canvas)
        .overlay(alignment: .top) { YapHairline() }
    }

    private var calibrationCaption: String {
        if model.settings.privacyLockEnabled { return "Hidden by Privacy Lock" }
        let count = service.calibrationSummary.phrases.count
        return count == 0 ? "About 30 seconds" : "\(count) line\(count == 1 ? "" : "s") recorded"
    }
}

/// Puts the lip-reading screen over the app, wherever it was asked for.
struct YapLipReadingHost: ViewModifier {
    @EnvironmentObject private var model: YapAppModel
    @ObservedObject private var service = YapLipReadingService.shared

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $service.isPresented) {
            YapLipReadingSheet()
                .environmentObject(model)
        }
    }
}

// MARK: - Pieces

private struct YapLipNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.3))
            .foregroundStyle(YapEditorialPalette.ochre)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .background(YapEditorialPalette.ochre.opacity(0.13), in: Capsule())
            .accessibilityIdentifier("lip_notice")
    }
}

private extension YapLipEngineKind {
    /// Engine A is drawn in the caret orange and Engine B in a cool blue, on the picture and in
    /// the numbers alike.
    var tint: Color { self == .visionVisual ? Color(hex: 0x8EB1C7) : YapEditorialPalette.accent }
}

/// The camera's picture, upright and mirrored.
private struct YapLipPreview: UIViewRepresentable {
    let feed: YapLipPreviewFeed

    func makeUIView(context: Context) -> View { View(feed: feed) }

    func updateUIView(_ view: View, context: Context) {
        if view.feed !== feed { view.show(feed) }
    }

    final class View: UIView {
        private(set) var feed: YapLipPreviewFeed

        init(feed: YapLipPreviewFeed) {
            self.feed = feed
            super.init(frame: .zero)
            clipsToBounds = true
            layer.addSublayer(feed.layer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(_ next: YapLipPreviewFeed) {
            feed.layer.removeFromSuperlayer()
            feed = next
            layer.addSublayer(next.layer)
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let orientation = YapLipPictureOrientation(window?.windowScene?.interfaceOrientation ?? .portrait)
            feed.orientation = orientation
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            feed.layer.bounds = CGRect(
                origin: .zero,
                size: orientation.swapsSides ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
            )
            feed.layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            feed.layer.setAffineTransform(orientation.transform)
            CATransaction.commit()
        }
    }
}

/// The picture with the lips traced over it, a ring that opens with the mouth, and what is in
/// the way when there is no picture.
private struct YapLipStage: View {
    @ObservedObject var service: YapLipReadingService
    @ObservedObject var live: YapLipLiveReadout
    let height: CGFloat
    var showsPicture = true

    @Environment(\.openURL) private var openURL

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        ZStack {
            Color.black
            if showsPicture, let preview = service.preview { YapLipPreview(feed: preview) }
            if service.status == .running {
                Canvas { context, size in draw(in: &context, size) }
                    .accessibilityHidden(true)
            }
            message
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                live.snapshot.isInLine ? YapEditorialPalette.accent : YapEditorialPalette.hairline,
                lineWidth: live.snapshot.isInLine ? 2 : 0.5
            )
        }
        .overlay(alignment: .topLeading) {
            if service.plan.isDemo, service.status == .running {
                tag("Demo · synthetic mouth").accessibilityIdentifier("lip_demo_badge")
            }
        }
        .overlay(alignment: .bottom) {
            if service.status == .running { caption.padding(.bottom, 10) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lip_stage")
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.yap(11, .semibold, relativeTo: .caption2, limit: 1.25))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.55), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
            .padding(10)
    }

    @ViewBuilder
    private var caption: some View {
        if live.snapshot.isInLine {
            tag("Reading")
        } else if !live.snapshot.hasFace {
            tag("Bring your face into view")
        } else if let phrase = service.demoPhrase {
            tag("It says “\(phrase)”")
        }
    }

    @ViewBuilder
    private var message: some View {
        switch service.status {
        case .idle, .running:
            EmptyView()
        case .starting:
            ProgressView().tint(.white)
        case .cameraDenied:
            offer("Lip-reading needs the front camera. What it sees is measured on this iPhone and never saved.") {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        case .locked:
            Label("Lip-reading is off while Privacy Lock is on.", systemImage: "lock")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.white.opacity(0.85))
                .padding(24)
                .accessibilityIdentifier("lip_locked")
        case .failed(let reason):
            offer(reason) { Button("Try Again") { service.start() } }
        }
    }

    private func offer<Action: View>(_ text: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 14) {
            Text(text)
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                action()
                Button("Try the Demo") { service.startDemo() }
            }
            .buttonStyle(YapMatteButtonStyle())
            .fixedSize()
        }
        .padding(24)
    }

    private func draw(in context: inout GraphicsContext, _ size: CGSize) {
        let snapshot = live.snapshot
        // The picture fills the frame: what sticks out is cut off, evenly on both sides.
        let width = max(size.width, size.height * snapshot.aspect), height = width / snapshot.aspect
        func place(_ point: YapLipPoint) -> CGPoint {
            CGPoint(x: size.width / 2 + (point.x - 0.5) * width, y: size.height / 2 + (point.y - 0.5) * height)
        }
        for (engine, loops) in snapshot.contours.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            for loop in loops where loop.count > 2 {
                var path = Path()
                path.addLines(loop.map(place))
                path.closeSubpath()
                context.stroke(path, with: .color(engine.tint.opacity(0.22)), lineWidth: 6)
                context.stroke(path, with: .color(engine.tint), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
            }
        }
        let points = snapshot.contours.values.joined().joined().map(place)
        guard snapshot.hasFace, let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return }
        let radius = min((right - left) * (0.72 + 0.3 * snapshot.energy), size.height / 2 - 6)
        let ring = Path(ellipseIn: CGRect(
            x: (left + right) / 2 - radius, y: (top + bottom) / 2 - radius, width: radius * 2, height: radius * 2
        ))
        context.stroke(ring, with: .color(.white.opacity(snapshot.isInLine ? 0.7 : 0.2)), lineWidth: 1 + 2 * snapshot.energy)
    }
}

/// Frames per second, milliseconds per frame and how sure, for each engine, and who is ahead.
private struct YapLipTelemetryStrip: View {
    @ObservedObject var service: YapLipReadingService
    @ObservedObject var live: YapLipLiveReadout

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(service.plan.engines) { engine in
                    column(engine, live.snapshot.metrics[engine] ?? YapLipEngineMetrics(engine: engine))
                }
            }
            if service.plan.engines.count == 2 {
                YapHairline(faint: true)
                Text(verdict)
                    .font(.yap(12, .medium, relativeTo: .caption1, limit: 1.3))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("lip_verdict")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .yapEditorialCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("lip_telemetry")
    }

    private var verdict: String {
        guard let verdict = service.verdict else {
            let bothRead = service.plan.engines.allSatisfy { (live.snapshot.metrics[$0]?.decodedUtterances ?? 0) > 0 }
            return bothRead ? "Too close to call" : "Mouth a line to compare them on the same frames."
        }
        return "\(verdict.winner.shortTitle) is ahead: \(verdict.reason.rawValue)"
    }

    private func column(_ engine: YapLipEngineKind, _ metrics: YapLipEngineMetrics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.tint.opacity(metrics.isArticulating ? 1 : 0.45))
                    .frame(width: 7, height: 7)
                Text(engine.shortTitle)
                    .font(.yap(12, .semibold, relativeTo: .caption1, limit: 1.25))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text("\(Int(metrics.framesPerSecond.rounded())) fps · \(latency(metrics))")
                .font(.yap(12, mono: true, relativeTo: .caption1, limit: 1.25))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail(metrics))
                .font(.yap(11, mono: true, relativeTo: .caption2, limit: 1.25))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Capsule()
                .fill(YapEditorialPalette.control)
                .frame(height: 5)
                .overlay {
                    GeometryReader { space in
                        Capsule()
                            .fill(engine.tint)
                            .frame(width: max(space.size.width * metrics.confidence, metrics.confidence > 0 ? 5 : 0))
                    }
                }
                .animation(.snappy(duration: 0.25), value: metrics.confidence)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(engine.shortTitle)
        .accessibilityValue(
            "\(Int(metrics.framesPerSecond.rounded())) frames per second, \(latency(metrics)) per frame, "
                + "\(Int(metrics.confidence * 100)) percent sure"
        )
    }

    /// The demo measures nothing, and says so.
    private func latency(_ metrics: YapLipEngineMetrics) -> String {
        metrics.meanLatency > 0 ? String(format: "%.1f ms", metrics.meanLatency) : "– ms"
    }

    private func detail(_ metrics: YapLipEngineMetrics) -> String {
        let p95 = metrics.p95Latency > 0 ? String(format: "%.1f", metrics.p95Latency) : "–"
        return "p95 \(p95) · \(metrics.droppedFrames) dropped"
    }
}

private struct YapLipCandidateCard: View {
    let candidate: YapLipCandidate
    let isFirst: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.text)
                        .font(.yap(isFirst ? 18 : 16, isFirst ? .semibold : .medium, relativeTo: .body))
                        .foregroundStyle(YapEditorialPalette.ink)
                        .multilineTextAlignment(.leading)
                    if !origin.isEmpty {
                        Text(origin)
                            .font(.yap(11, relativeTo: .caption2, limit: 1.25))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(share)
                    .font(.yap(13, .medium, relativeTo: .footnote, limit: 1.25).monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(YapEditorialPalette.ink)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .yapEditorialCard()
        .accessibilityLabel([candidate.text, share, origin].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHint("Copies it and leaves it for the keyboard")
    }

    private var share: String { "\(Int((candidate.confidence * 100).rounded()))%" }

    private var origin: String {
        var parts: [String] = []
        if candidate.engine == .dualBenchmark { parts.append("Both engines") }
        if candidate.matchedPersonalTemplate { parts.append("Your calibration") }
        return parts.joined(separator: " · ")
    }
}

/// While lines are found by themselves this only says so. Otherwise it is the button to hold.
private struct YapLipTalkControl: View {
    @ObservedObject var service: YapLipReadingService
    @ObservedObject var live: YapLipLiveReadout
    @State private var isHeld = false

    var body: some View {
        if service.isAutomatic {
            HStack(spacing: 8) {
                Circle()
                    .fill(live.snapshot.isInLine ? YapEditorialPalette.accent : Color.secondary.opacity(0.5))
                    .frame(width: 8, height: 8)
                Text(live.snapshot.isInLine ? "Reading your lips" : "Just start mouthing")
                    .font(.yap(15, .medium, relativeTo: .body, limit: 1.2))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(YapEditorialPalette.stage, in: Capsule())
            .accessibilityElement(children: .combine)
        } else {
            Text(isHeld ? "Let Go When Done" : "Hold & Mouth")
                .font(.yap(16, .semibold, relativeTo: .headline, limit: 1.2))
                .foregroundStyle(YapEditorialPalette.accentInk)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(YapEditorialPalette.accent.opacity(isHeld ? 0.75 : 1), in: Capsule())
                .contentShape(Capsule())
                .opacity(service.status == .running ? 1 : 0.4)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !isHeld { toggle() } }
                        .onEnded { _ in if isHeld { toggle() } }
                )
                // The system may take the touch away without ending it.
                .onDisappear { if isHeld { toggle() } }
                .accessibilityElement()
                .accessibilityLabel(isHeld ? "Finish" : "Start mouthing")
                .accessibilityAddTraits(.isButton)
                // VoiceOver cannot hold: one tap starts, another finishes.
                .accessibilityAction { toggle() }
                .accessibilityIdentifier("lip_hold")
        }
    }

    private func toggle() {
        guard isHeld || service.status == .running else { return }
        isHeld.toggle()
        YapHaptics.medium()
        if isHeld { service.beginLine() } else { service.finishLine() }
    }
}

// MARK: - Calibrating

/// Ten short lines, said aloud at the camera. Both engines take down how the lips move, and
/// every sentence is matched better for it.
private struct YapLipCalibrationView: View {
    @ObservedObject var service: YapLipReadingService
    @Environment(\.dismiss) private var dismiss
    @State private var ownLine = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let calibration = service.calibration {
                        if calibration.isDone { finished } else { line(calibration) }
                    } else {
                        introduction
                    }
                }
                .padding(YapEditorialPalette.margin)
            }
            .background(YapEditorialPalette.canvas.ignoresSafeArea())
            .navigationTitle("Calibrate My Lips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(YapTheme.control)
        .animation(.snappy(duration: 0.2), value: service.calibration)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Say ten short lines out loud, as you normally would. Yap notes how your lips move for each and uses it to read you when you are silent.")
                .font(.yap(16, relativeTo: .body))
            Text("Only numbers are kept, on this iPhone. No picture, no video and no sound is recorded, and Reset erases it all.")
                .font(.yap(14, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
            Button("Start") { service.startCalibration() }
                .buttonStyle(YapPrimaryButtonStyle())
                .accessibilityIdentifier("lip_calibration_start")
            teachOwn
            if !service.calibrationSummary.isEmpty {
                Button("Reset Calibration", role: .destructive) { service.resetCalibration() }
                    .buttonStyle(YapQuietActionStyle(destructive: true))
            }
        }
    }

    /// A line of the user's own, that lip-reading then knows too.
    private var teachOwn: some View {
        HStack(spacing: 8) {
            TextField("Or teach it a line of your own", text: $ownLine)
                .font(.yap(15, relativeTo: .subheadline))
                .focused($isTyping)
                .submitLabel(.done)
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityIdentifier("lip_own_line")
            Button("Record") {
                isTyping = false
                service.startCalibration(phrases: [ownLine.trimmingCharacters(in: .whitespacesAndNewlines)])
                ownLine = ""
            }
            .buttonStyle(YapMatteButtonStyle(height: 40))
            .fixedSize()
            .disabled(!YapLipPhraseBank.isReadable(ownLine))
        }
    }

    private func line(_ calibration: YapLipReadingService.Calibration) -> some View {
        VStack(spacing: 16) {
            ProgressView(value: calibration.progress)
                .tint(YapEditorialPalette.accent)
                .accessibilityLabel("Line \(calibration.index + 1) of \(calibration.prompts.count)")
            YapLipStage(service: service, live: service.live, height: 220)
            VStack(spacing: 6) {
                Text("Say out loud")
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                Text(calibration.prompt ?? "")
                    .font(.yap(24, .bold, relativeTo: .title2, limit: 1.3))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("lip_calibration_prompt")
                Text(calibration.note ?? " ")
                    .font(.yap(13, .medium, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
            }
            YapLipTalkControl(service: service, live: service.live)
            Button("Skip This Line") { service.skipPrompt() }
                .buttonStyle(YapQuietActionStyle())
                .accessibilityIdentifier("lip_calibration_skip")
        }
    }

    private var finished: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(YapTheme.success)
            Text("Calibrated")
                .font(.yap(22, .bold, relativeTo: .title2))
            Text("Yap knows \(service.calibrationSummary.phrases.count) of your lines. Calibrate again in other light, or with glasses or a new beard, to add to them.")
                .font(.yap(15, relativeTo: .subheadline))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Done") { dismiss() }
                .buttonStyle(YapPrimaryButtonStyle())
                .accessibilityIdentifier("lip_calibration_done")
        }
        .padding(.top, 40)
    }
}
