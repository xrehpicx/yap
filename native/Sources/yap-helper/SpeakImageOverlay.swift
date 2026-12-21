import AppKit
import SwiftUI

// MARK: - Observable State for Speak-an-Image (`⌥⇧I`)

/// The microphone level, sixteen times a second: observed by the bars alone, not the whole card.
final class AudioLevelModel: ObservableObject {
    @Published var value: Float = 0
}

final class SpeakImageOverlayModel: ObservableObject {
    enum Phase: Equatable {
        case hidden
        case needsModel
        case downloading(progress: Double)
        case listening
        case generating
        case ready
        case error(String)
    }

    @Published var phase: Phase = .hidden
    @Published var prompt: String = ""
    @Published var sanitizedNote: String? = nil
    @Published var previewImage: NSImage? = nil
    @Published var palette: CoverColorPalette? = nil
    @Published var imageRevision: Int = 0
    @Published var generationSeconds: Double? = nil
    let level = AudioLevelModel()
    @Published var copiedFeedback: Bool = false
    @Published var savedFeedback: Bool = false
    @Published var isRegenerating: Bool = false
    @Published var shortcutDisplay: String = "⌥⇧I"

    var isRendering: Bool { phase == .generating || isRegenerating }

    var onStopListening: (() -> Void)?
    var onCopyPNG: (() -> Void)?
    var onSavePNG: (() -> Void)?
    var onRegenerate: (() -> Void)?
    var onDownloadModel: (() -> Void)?
    var onCancelDownload: (() -> Void)?
    var onOpenModelsSettings: (() -> Void)?
    var onSpeakAgain: (() -> Void)?
    var onDismiss: (() -> Void)?
}

// MARK: - Floating Matte-Dark Glass Panel (`512×512` Square Preview)

final class SpeakImageOverlay {
    let model = SpeakImageOverlayModel()

    private var panel: NSPanel?
    private var clickOutsideMonitor: Any?
    private var localKeyMonitor: Any?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func show() {
        let p = ensurePanel()
        positionOnActiveScreen(p)
        p.orderFrontRegardless()
        installEventMonitors()
    }

    func hide() {
        removeEventMonitors()
        panel?.orderOut(nil)
        model.phase = .hidden
        model.copiedFeedback = false
        model.savedFeedback = false
        model.isRegenerating = false
        model.palette = nil
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }
        let hosting = FirstClickHostingView(rootView: SpeakImageOverlayView(model: model))
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 392, height: 500),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.contentView = hosting
        self.panel = p
        return p
    }

    private func positionOnActiveScreen(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        panel.layoutIfNeeded()
        let width: CGFloat = 392
        let height: CGFloat = 500
        let x = visible.midX - width / 2
        let y = visible.minY + (visible.height - height) * 0.58
        panel.setFrame(NSRect(x: round(x), y: round(y), width: width, height: height), display: true)
    }

    private func installEventMonitors() {
        removeEventMonitors()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                switch self.model.phase {
                case .listening, .generating, .downloading:
                    return
                default:
                    break
                }
                let loc = NSEvent.mouseLocation
                if !panel.frame.contains(loc) {
                    self.model.onDismiss?()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.model.onDismiss?()
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let m = clickOutsideMonitor {
            NSEvent.removeMonitor(m)
            clickOutsideMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}

// MARK: - SwiftUI Matte-Dark Glass Card

struct SpeakImageOverlayView: View {
    @ObservedObject var model: SpeakImageOverlayModel

    private let cardWidth: CGFloat = 392
    private let squareCanvas: CGFloat = 368

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1:1 Square 512×512 Preview Canvas
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.09))

                if let nsImage = model.previewImage {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: squareCanvas, height: squareCanvas)
                        .clipped()
                        .id(model.imageRevision)
                        .transition(.opacity.animation(.easeOut(duration: 0.2)))
                } else {
                    stagePlaceholder
                }

                // Subtle top scrim for floating status pills
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color.black.opacity(model.previewImage != nil ? 0.50 : 0.0), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 56)
                    Spacer()
                }
                .allowsHitTesting(false)

                if model.isRegenerating {
                    ZStack {
                        Color.black.opacity(0.45)
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(.white)
                            Text("Rendering 512×512…")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                    .allowsHitTesting(false)
                }

                // Keep controls above the busy scrim, including during regeneration.
                VStack {
                    HStack(spacing: 6) {
                        statusPill
                        Spacer(minLength: 6)
                        if !model.isRendering, let secs = model.generationSeconds, model.previewImage != nil {
                            Text(String(format: "%.1fs · 512²", secs))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.55), in: Capsule())
                        }
                        Button {
                            model.onDismiss?()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.88))
                                .frame(width: 30, height: 30)
                                .background(Color.black.opacity(0.72), in: Circle())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(model.isRendering ? "Cancel render and close" : "Close")
                        .accessibilityIdentifier("speakImage.close")
                        .help(model.isRendering ? "Cancel render and close (Esc)" : "Close (Esc)")
                    }
                    .padding(10)
                    Spacer()
                }
            }
            .frame(width: squareCanvas, height: squareCanvas)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        model.palette?.hairlineColor(for: .dark) ?? Color.white.opacity(0.10),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )
            .padding(.top, 12)
            .padding(.horizontal, 12)

            // Prompt & Action Footer
            VStack(alignment: .leading, spacing: 10) {
                if !model.prompt.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.prompt)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(2)
                        if let note = model.sanitizedNote {
                            Text(note)
                                .font(.system(size: 10))
                                .foregroundStyle(Color.orange.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                } else {
                    Text(footerHintText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.58))
                        .lineLimit(2)
                }

                footerActionBar
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .frame(width: cardWidth)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(red: 0.09, green: 0.09, blue: 0.10).opacity(0.96))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                if let palette = model.palette {
                    let dom = palette.clampedWashRGB(palette.dominant, isDark: true).swiftUIColor
                    let sec = palette.clampedWashRGB(palette.secondary, isDark: true).swiftUIColor
                    let acc = palette.clampedAccentRGB(isDark: true).swiftUIColor
                    ZStack {
                        LinearGradient(
                            colors: [dom.opacity(0.18), sec.opacity(0.12), Color.clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        RadialGradient(
                            colors: [acc.opacity(0.16), Color.clear],
                            center: .top,
                            startRadius: 20,
                            endRadius: 340
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    model.palette?.haloColor(for: .dark) ?? Color.white.opacity(0.14),
                    lineWidth: 1.1
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: (model.palette?.dominant.swiftUIColor ?? Color.black).opacity(model.palette != nil ? 0.34 : 0.0),
            radius: 24,
            x: 0,
            y: 4
        )
        .shadow(color: Color.black.opacity(0.55), radius: 28, x: 0, y: 12)
        .animation(.easeInOut(duration: 0.35), value: model.palette)
    }

    private var footerHintText: String {
        switch model.phase {
        case .needsModel:
            return "Download FLUX.2-Klein-4B (4.6 GB · Apache 2.0) in Settings → Models to generate 512×512 imagery locally."
        case .downloading(let progress):
            return "Downloading FLUX.2-Klein-4B-4bit (\(Int((progress * 100).rounded()))%) · 0 idle RAM when finished."
        case .listening:
            return "Speak a visual scene, material, or landscape. Press \(model.shortcutDisplay) or Stop to render."
        case .generating:
            return "Generating 512×512 2-step image on Apple Silicon MLX (strictly non-human)…"
        case .error(let msg):
            return msg
        default:
            return "Press \(model.shortcutDisplay) to speak a visual idea."
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch model.phase {
        case .listening:
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                Text("Listening")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.62), in: Capsule())

        case .generating:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
                Text("FLUX.2-Klein")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.62), in: Capsule())

        case .ready:
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(model.palette?.accentColor(for: .dark) ?? Color(red: 0.96, green: 0.72, blue: 0.36))
                Text("FLUX.2-Klein · Local")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.58), in: Capsule())

        case .needsModel:
            Text("Model Not Downloaded")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.58), in: Capsule())

        case .downloading(let progress):
            Text("Downloading \(Int((progress * 100).rounded()))%")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.58), in: Capsule())

        case .error:
            Text("Generation Error")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.red.opacity(0.95))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.62), in: Capsule())

        case .hidden:
            EmptyView()
        }
    }

    @ViewBuilder
    private var stagePlaceholder: some View {
        switch model.phase {
        case .needsModel:
            VStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.36))
                Text("FLUX.2-Klein-4B (512×512)")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text("4.6 GB · Apache 2.0 · On-device MLX · 0 idle RAM")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button("Download (4.6 GB)") {
                        model.onDownloadModel?()
                    }
                    .buttonStyle(OverlayPrimaryButtonStyle())

                    Button("Settings → Models") {
                        model.onOpenModelsSettings?()
                    }
                    .buttonStyle(OverlaySecondaryButtonStyle())
                }
                .padding(.top, 4)
            }
            .padding(24)

        case .downloading(let progress):
            VStack(spacing: 12) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Color(red: 0.96, green: 0.72, blue: 0.36))
                    .frame(width: 220)
                Text("Downloading FLUX.2-Klein-4B-4bit… \(Int((progress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                Button("Cancel") {
                    model.onCancelDownload?()
                }
                .buttonStyle(OverlaySecondaryButtonStyle())
            }
            .padding(24)

        case .listening:
            VStack(spacing: 16) {
                // Live reactive audio level bars
                ObservedLeaf(model.level) { level in HStack(spacing: 4) {
                    ForEach(0..<9, id: \.self) { idx in
                        let centerDist = abs(CGFloat(idx) - 4.0) / 4.0
                        let amp = max(0.18, CGFloat(level.value) * (1.15 - centerDist * 0.55))
                        Capsule()
                            .fill(Color(red: 0.96, green: 0.72, blue: 0.36))
                            .frame(width: 4, height: 12 + amp * 38)
                            .animation(.easeOut(duration: 0.08), value: level.value)
                    }
                } }
                .frame(height: 52)
                Text("Speak a visual idea…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                Text("Architectures, materials, landscapes, still-life objects")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }

        case .generating:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text("Rendering 512×512 (2-step MLX)…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
            }

        case .error(let msg):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.orange)
                Text(msg)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var footerActionBar: some View {
        if model.isRendering {
            HStack {
                Text("Esc to close")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.70))
                Spacer()
                Button("Cancel & Close") { model.onDismiss?() }
                    .buttonStyle(OverlaySecondaryButtonStyle())
                    .accessibilityIdentifier("speakImage.cancel")
            }
        } else {
            idleActions
        }
    }

    @ViewBuilder
    private var idleActions: some View {
        switch model.phase {
        case .listening:
            HStack(spacing: 8) {
                Button {
                    model.onStopListening?()
                } label: {
                    Label("Stop & Render", systemImage: "stop.fill")
                }
                .buttonStyle(OverlayPrimaryButtonStyle())

                Spacer()

                Button("Cancel") {
                    model.onDismiss?()
                }
                .buttonStyle(OverlaySecondaryButtonStyle())
            }

        case .ready:
            HStack(spacing: 8) {
                Button {
                    model.onCopyPNG?()
                } label: {
                    Label(model.copiedFeedback ? "Copied PNG" : "Copy PNG", systemImage: model.copiedFeedback ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(OverlayPrimaryButtonStyle())

                Button {
                    model.onSavePNG?()
                } label: {
                    Label(model.savedFeedback ? "Saved" : "Save", systemImage: model.savedFeedback ? "checkmark" : "square.and.arrow.down")
                }
                .buttonStyle(OverlaySecondaryButtonStyle())

                Button {
                    model.onRegenerate?()
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
                .buttonStyle(OverlaySecondaryButtonStyle())

                Spacer()

                Button {
                    model.onSpeakAgain?()
                } label: {
                    Image(systemName: "mic.fill")
                }
                .buttonStyle(OverlaySecondaryButtonStyle())
                .help("Speak another image (\(model.shortcutDisplay))")
            }

        case .error:
            HStack(spacing: 8) {
                Button("Try Again") {
                    model.onSpeakAgain?()
                }
                .buttonStyle(OverlayPrimaryButtonStyle())
                Spacer()
                Button("Close") {
                    model.onDismiss?()
                }
                .buttonStyle(OverlaySecondaryButtonStyle())
            }

        default:
            HStack {
                Text("Strictly non-human · Pure Swift MLX")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
                Spacer()
                Text(model.shortcutDisplay)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}

private struct OverlayPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Color.white.opacity(configuration.isPressed ? 0.82 : 0.95),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }
}

private struct OverlaySecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Color.white.opacity(configuration.isPressed ? 0.16 : 0.10),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
    }
}
