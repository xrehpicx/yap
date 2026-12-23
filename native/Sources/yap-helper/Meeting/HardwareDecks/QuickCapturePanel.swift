import AVFoundation
import AppKit
import SwiftUI

// MARK: - Quick Capture (floating panel: camera, screen region, a pocket for dropped files)

final class QuickCaptureFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Owns the floating Quick Capture panel. The camera runs only while the panel is open.
final class QuickCaptureController {
    static let panelSize = NSSize(width: 484, height: 664)
    /// ⌥⌘C, while a Yap window is in front. It is not registered system-wide: Finder uses the
    /// same keys for Copy as Pathname.
    static let shortcutDisplay = "⌥⌘C"

    let camera: QuickCaptureCamera
    private var panel: QuickCaptureFloatingPanel?
    private var keyMonitor: Any?
    private var hasPositioned = false
    /// Called before the panel opens and takes the keyboard.
    var onWillShow: (() -> Void)?
    var onScanText: (() -> Void)?

    init(camera: QuickCaptureCamera = QuickCaptureCamera()) { self.camera = camera }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle(store: AppStore) {
        if isVisible { hide() } else { show(store: store) }
    }

    func show(store: AppStore) {
        onWillShow?()
        let panel = ensurePanel(store: store)
        // Where the user left it, unless they are on another display now.
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if !hasPositioned || FloatingOverlaySpaces.activeScreen()?.frame.contains(center) != true {
            position(panel)
            hasPositioned = true
        }
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        camera.start()
    }

    func hide() {
        removeKeyMonitor()
        panel?.orderOut(nil)
        camera.stop()
        AttachmentQuickLook.shared.close()
    }

    /// Steps out of the picture while a screen region is being chosen, then comes back.
    func stepAside() { panel?.orderOut(nil) }

    func comeBack() {
        guard let panel, keyMonitor != nil else { return }
        panel.orderFrontRegardless()
    }

    func ensurePanel(store: AppStore) -> QuickCaptureFloatingPanel {
        if let panel { return panel }
        let root = QuickCapturePanelView(
            store: store, attachments: store.attachments, camera: camera,
            onClose: { [weak self] in self?.hide() },
            onGrabScreen: { [weak self] in
                store.grabScreenRegion(
                    willGrab: { self?.stepAside() }, didGrab: { self?.comeBack() })
            },
            onScanText: { [weak self] in
                self?.hide()
                self?.onScanText?()
            })
        let host = FirstClickHostingView(rootView: root)
        let panel = QuickCaptureFloatingPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Moved by the `WindowDragArea`s in the view.
        panel.isMovable = true
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        FloatingOverlaySpaces.shared.adopt(panel, as: .card)
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame else { return }
        let size = Self.panelSize
        let height = min(size.height, visible.height - 24)
        let x = visible.maxX - size.width - 28
        let y = max(visible.minY + 12, visible.maxY - height - 44)
        panel.setFrame(NSRect(x: round(x), y: round(y), width: size.width, height: height), display: true)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else { return event }
            if event.keyCode == 53 {  // Escape
                self.hide()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

extension AppStore {
    /// Whether ⌥⌘C may open Quick Capture: not when one of Yap's own shortcuts already uses it.
    var quickCaptureShortcutIsFree: Bool {
        QuickCaptureShortcut.isFree(
            among: config.hotkeys + [
                config.meetingHotkey, config.readClipboardHotkey, config.meetingBookmarkHotkey,
                config.meetingNoteHotkey, config.speakImageHotkey, config.recapHotkey,
                config.rewriteSelectionHotkey, config.scanToCursorHotkey,
            ].compactMap { $0 })
    }
}

enum QuickCaptureShortcut {
    static let spec = "option+command+c"

    /// Whether none of `configured` (Yap's own hotkeys, as they are kept in the config) is the
    /// same keys as ⌥⌘C.
    static func isFree(among configured: [String]) -> Bool {
        !configured.contains { HotkeySpec.same($0, spec) }
    }
}

/// An invisible button that carries ⌥⌘C for whichever view it is placed in, when it is free.
struct QuickCaptureShortcutButton: View {
    let store: AppStore

    var body: some View {
        if store.quickCaptureShortcutIsFree {
            Button("Quick Capture") { store.onToggleQuickCapture?() }
                .keyboardShortcut("c", modifiers: [.option, .command])
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Parts shared with Scan to Cursor

/// Which camera is used, over the picture it makes.
struct QuickCaptureCameraMenu: View {
    @ObservedObject var camera: QuickCaptureCamera
    /// A name for an off-screen render, in place of the camera's.
    var previewName: String? = nil

    private var selectedName: String {
        previewName ?? camera.devices.first(where: { $0.id == camera.selectedDeviceID })?.name
            ?? (camera.devices.isEmpty ? "No camera" : "Choose camera")
    }

    var body: some View {
        Menu {
            ForEach(camera.devices) { device in
                Button {
                    camera.select(device.id)
                } label: {
                    Label(device.name, systemImage: device.id == camera.selectedDeviceID ? "checkmark" : device.symbol)
                }
            }
            if camera.devices.isEmpty { Text("No camera connected") }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "video.fill").font(.system(size: 9, weight: .medium))
                Text(selectedName).font(.deckUI(11, .medium)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(Color.black.opacity(0.5)))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(camera.isRecording)
        .help("Choose a camera, including an iPhone through Continuity Camera")
        .accessibilityLabel("Camera: \(selectedName)")
    }
}

/// Why there is no picture yet, or at all.
struct QuickCaptureCameraNotice: View {
    let availability: QuickCaptureCamera.Availability

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: availability == .starting || availability == .idle ? "camera" : "video.slash")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Color.white.opacity(0.5))
                .allowsHitTesting(false)
            Text(availability.message)
                .font(.deckUI(11.5))
                .foregroundStyle(Color.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .allowsHitTesting(false)
            if availability == .denied {
                Button("Open Camera Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - The panel

/// The floating capture deck: where it attaches, the camera with its selector, the Photo and Video
/// modes, the shutter, the screen-region key, and a tray that takes dropped files and shows what
/// was attached lately. Drawn as a sampler in dark and as white stone in light.
struct QuickCapturePanelView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var attachments: LocalAttachmentsModel
    @ObservedObject var camera: QuickCaptureCamera
    let onClose: () -> Void
    let onGrabScreen: () -> Void
    /// Reads text with the camera instead, into the field that had the keyboard.
    var onScanText: (() -> Void)? = nil
    /// A still to draw in the viewfinder for an off-screen render, in place of the camera.
    var previewFrame: NSImage? = nil
    /// A fixed clock for an off-screen render.
    var previewNow: Date? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var dropTargeted = false
    /// When this panel was opened: the pocket shows what was attached since.
    @State private var openedAt = Date()

    private var deck: DeckTheme { scheme == .dark ? .teDark : .alabasterLight }
    private var target: AmbientLocalAttachment.Target { store.liveAttachmentTarget }
    private var isMeeting: Bool { target.meetingId != nil }

    /// What was attached to the thing in front, newest first.
    private var pocketItems: [AmbientLocalAttachment] {
        let mine: [AmbientLocalAttachment]
        if let meeting = target.meetingId {
            mine = attachments.meeting(meeting)
        } else {
            let cutoff = (previewNow ?? openedAt).addingTimeInterval(-12 * 3600)
            mine = attachments.ambient.filter { $0.capturedAt >= cutoff }
        }
        return Array(mine.reversed().prefix(4))
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            DeckSeam(deck: deck).allowsHitTesting(false)
            VStack(spacing: 0) {
                destination.frame(height: 16).padding(.bottom, 12).allowsHitTesting(false)
                viewfinder.frame(height: 256)
                controls.padding(.vertical, 14)
                pocket
            }
            .padding(14)
            .background(deck.chassis.allowsHitTesting(false))
        }
        .frame(width: QuickCaptureController.panelSize.width)
        .frame(maxHeight: .infinity)
        // The title bar and every gap between the controls move the panel.
        .background { WindowDragArea() }
        .background(scheme == .dark ? Color(deckHex: 0x24272A) : Color(deckHex: 0xEDEDEB))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(deck.dark ? Color.white.opacity(0.14) : Color.black.opacity(0.16), lineWidth: 0.5)
        )
        .onDrop(of: AttachmentDrop.types, isTargeted: $dropTargeted) { providers in
            AttachmentDrop.handle(providers) { urls in store.attachToLive(urls: urls) }
        }
        .onAppear { openedAt = Date() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick Capture")
    }

    private var titleBar: some View {
        ZStack {
            HStack {
                Button(action: onClose) {
                    Circle()
                        .fill(deck.ink.opacity(0.16))
                        .frame(width: 13, height: 13)
                        .overlay(Image(systemName: "xmark").font(.system(size: 6.5, weight: .heavy)).foregroundStyle(deck.ink2))
                        .contentShape(Rectangle().inset(by: -5))
                }
                .buttonStyle(DeckGlyphButtonStyle())
                .help("Close Quick Capture (Esc)")
                .accessibilityLabel("Close")
                Spacer()
                if let onScanText {
                    Button(action: onScanText) {
                        Image(systemName: "text.viewfinder")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(deck.ink2)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(DeckGlyphButtonStyle())
                    .disabled(camera.isRecording)
                    .help("Scan to Cursor: read text with the camera and insert it where you were typing")
                    .accessibilityLabel("Scan to Cursor")
                }
            }
            .padding(.horizontal, 13)
            Text("Quick Capture").font(.deckUI(12.5, .semibold)).foregroundStyle(deck.ink)
                .allowsHitTesting(false)
        }
        .frame(height: 36)
    }

    /// Where a capture goes, and whether that is listening now.
    private var destination: some View {
        HStack(spacing: 6) {
            Image(systemName: isMeeting ? "record.circle" : "waveform")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(deck.engrave)
            Text(store.attachmentTargetLabel)
                .font(.deckUI(12, .medium))
                .foregroundStyle(deck.ink)
                .lineLimit(1)
            Spacer(minLength: 12)
            DeckLED(
                deck: deck, color: DeckLamp.orange,
                on: isMeeting ? !store.isMeetingPaused : store.ambientSnapshot.isActivelyListening, size: 5)
            DeckLegend(statusText, size: 11, color: deck.engrave)
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Attaches to \(store.attachmentTargetLabel), \(statusText)")
    }

    private var statusText: String {
        if isMeeting { return store.isMeetingPaused ? "Paused" : "Recording" }
        return AmbientDeckContent(status: AmbientDeckContent.status(for: store.ambientSnapshot)).statusLabel
    }

    private var isLive: Bool { previewFrame != nil || camera.availability == .live }

    private var viewfinder: some View {
        DeckOLED(radius: 12) {
            ZStack {
                if let previewFrame {
                    // An overlay, so a picture of any shape fills the glass and never resizes it.
                    Color.clear
                        .overlay(Image(nsImage: previewFrame).resizable().aspectRatio(contentMode: .fill))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(3)
                } else if camera.availability == .live {
                    QuickCapturePreviewView(session: camera.session)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(3)
                }
                // Over the picture, under the controls: the viewfinder moves the panel too.
                WindowDragArea()
                if !isLive {
                    QuickCaptureCameraNotice(availability: camera.availability)
                }
                VStack {
                    HStack(alignment: .top) {
                        QuickCaptureCameraMenu(camera: camera, previewName: previewFrame == nil ? nil : "FaceTime HD Camera")
                        Spacer()
                        if camera.isRecording { recordingChip.allowsHitTesting(false) }
                    }
                    Spacer()
                }
                .padding(14)
            }
        }
    }

    private var recordingChip: some View {
        HStack(spacing: 6) {
            DeckLED(deck: deck, color: DeckLamp.red, on: true, size: 5)
            DeckTicking(previewNow: previewNow, live: true) { now in
                DeckLegend(
                    DeckClock.elapsed(now.timeIntervalSince(camera.recordingStartedAt ?? now)), size: 11, color: .white)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Capsule().fill(Color.black.opacity(0.5)))
    }

    private var modeToggle: some View {
        HStack(spacing: 2) {
            ForEach(QuickCaptureCamera.Mode.allCases) { mode in
                let selected = camera.mode == mode
                Button {
                    camera.mode = mode
                } label: {
                    Text(mode.rawValue)
                        .onOneLine()
                        .font(.deckUI(11.5, selected ? .semibold : .medium))
                        .foregroundStyle(selected ? deck.ink : deck.engrave)
                        .padding(.horizontal, 13)
                        .frame(height: 24)
                        .background {
                            if selected {
                                Capsule().fill(deck.keyTop)
                                    .shadow(color: .black.opacity(deck.dark ? 0.4 : 0.14), radius: 1, y: 0.5)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(camera.isRecording)
                .accessibilityLabel("\(mode.rawValue) mode")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2.5)
        .background(Capsule().fill(deck.dark ? deck.well : deck.ink.opacity(0.07)))
    }

    private var controls: some View {
        HStack(spacing: 0) {
            modeToggle.frame(maxWidth: .infinity, alignment: .leading)
            shutter
            DeckPad(
                deck: deck,
                key: DeckKey(
                    label: "Region", spoken: "Capture a region of the screen", symbol: "rectangle.dashed",
                    help: "Capture a region of the screen", action: onGrabScreen),
                height: 58)
            .frame(width: 104)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var shutter: some View {
        let recording = camera.isRecording
        let video = camera.mode == .video
        return Button(action: fire) {
            ZStack {
                Circle().fill(deck.well).frame(width: 68, height: 68)
                Circle()
                    .fill(
                        LinearGradient(
                            colors: recording
                                ? [Color(red: 0.98, green: 0.3, blue: 0.27), Color(red: 0.82, green: 0.14, blue: 0.12)]
                                : [Color(red: 1, green: 0.44, blue: 0.2), Color(red: 0.92, green: 0.29, blue: 0.07)],
                            startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 58, height: 58)
                    .overlay(
                        Circle().strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.45), .clear], startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(deck.dark ? 0.6 : 0.25), radius: 2, y: 2)
                Image(systemName: recording ? "stop.fill" : (video ? "video.fill" : "camera.fill"))
                    .font(.system(size: recording ? 15 : 17, weight: .medium))
                    .foregroundStyle(.white)
            }
            .contentShape(Circle())
        }
        .buttonStyle(DeckGlyphButtonStyle())
        .disabled(!isLive || camera.isCapturing)
        .keyboardShortcut(.space, modifiers: [])
        .help(recording ? "Stop and attach the clip" : (video ? "Record a clip of up to a minute, without sound" : "Take a photo and attach it (Space)"))
        .accessibilityLabel(recording ? "Stop recording" : (video ? "Record clip" : "Take photo"))
    }

    /// The shutter: a still, or the start or end of a clip, attached to whatever is live.
    private func fire() {
        let target = store.liveAttachmentTarget
        let taken = Date()
        switch camera.mode {
        case .photo:
            camera.snapPhoto { data in
                guard let data else {
                    attachments.say("The camera didn’t return a picture.", isError: true)
                    return
                }
                attachments.attach(
                    data: data, fileExtension: "jpg", as: .cameraPhoto, target: target, capturedAt: taken,
                    displayName: "Camera snap")
            }
        case .video:
            camera.toggleClip { url in
                guard let url else {
                    attachments.say("The clip couldn’t be recorded.", isError: true)
                    return
                }
                attachments.attach(
                    urls: [url], as: .cameraVideo, target: target, capturedAt: taken, displayName: "Camera clip")
            }
        }
    }

    private var pocket: some View {
        let items = pocketItems
        // A notice takes a row's place rather than pushing the last one out of the panel.
        let shown = items.prefix(attachments.notice == nil ? 4 : 3)
        return VStack(alignment: .leading, spacing: 8) {
            if !items.isEmpty {
                HStack(spacing: 0) {
                    DeckLegend("Drop files here", size: 11, color: deck.engrave)
                    Spacer(minLength: 0)
                    DeckLegend(
                        attachments.isAttaching ? "Attaching…" : "\(items.count) \(items.count == 1 ? "item" : "items")",
                        size: 11, color: deck.engrave)
                }
                .padding(.horizontal, 2)
                .allowsHitTesting(false)
            }
            VStack(spacing: 5) {
                if let notice = attachments.notice {
                    HStack(spacing: 7) {
                        Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(notice.isError ? DeckLamp.amber : DeckLamp.green)
                        Text(notice.text)
                            .font(.deckUI(11))
                            .foregroundStyle(deck.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if items.isEmpty {
                    Button { store.chooseFilesToAttach() } label: {
                        VStack(spacing: 5) {
                            Text(attachments.isAttaching ? "Attaching…" : (dropTargeted ? "Release to attach" : "Drop files here"))
                                .font(.deckUI(12, .medium))
                                .foregroundStyle(deck.ink2)
                            if attachments.withheld > 0, !isMeeting {
                                Label("\(attachments.withheld) locked", systemImage: "lock.fill")
                                    .font(.deckUI(11))
                                    .foregroundStyle(deck.engrave)
                                    .help("Locked in the Ambient Vault")
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(DeckGlyphButtonStyle())
                    .help("Drop files, or click to choose them, up to \(AmbientLocalAttachmentStore.byteLabel(AmbientLocalAttachmentStore.maxBytes)) each")
                    .accessibilityLabel(
                        attachments.withheld > 0 && !isMeeting
                            ? "Choose files to attach, \(attachments.withheld) locked in the Ambient Vault"
                            : "Choose files to attach")
                } else {
                    ForEach(shown) { item in row(item) }
                    Spacer(minLength: 0)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(dropTargeted ? DeckLamp.orange.opacity(0.09) : (deck.dark ? Color.black.opacity(0.18) : Color.black.opacity(0.03)))
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        dropTargeted ? DeckLamp.orange.opacity(0.8) : deck.ink.opacity(items.isEmpty ? 0.2 : 0.08),
                        style: StrokeStyle(lineWidth: 1, dash: items.isEmpty || dropTargeted ? [3, 3] : []))
                    .allowsHitTesting(false)
            )
            .animation(.easeOut(duration: 0.15), value: dropTargeted)
            .animation(.easeOut(duration: 0.15), value: attachments.notice)
        }
    }

    private func row(_ item: AmbientLocalAttachment) -> some View {
        let page = item.media == .pdf || item.media == .other
        return HStack(spacing: 9) {
            Button { AmbientAttachmentActions.quickLook(item, privacy: attachments.privacy) } label: {
                AmbientAttachmentThumbnail(
                    attachment: item, width: page ? 23 : 42, height: 30, cornerRadius: 3,
                    privacy: attachments.privacy, previewImage: attachments.previewImages[item.id])
                .frame(width: 42)
            }
            .buttonStyle(.plain)
            .help("Quick Look")
            .accessibilityLabel("Quick Look \(item.kindLabel)")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.deckUI(12, .medium)).foregroundStyle(deck.ink).lineLimit(1).truncationMode(.middle)
                Text(item.detail).font(.deckUI(10.5)).foregroundStyle(deck.ink2).lineLimit(1)
            }
            Spacer(minLength: 4)
            DeckLegend(AmbientFormat.time.string(from: item.capturedAt), size: 11, color: deck.engrave)
                .help(AmbientAttachmentActions.status(item))
                .accessibilityLabel(AmbientAttachmentActions.status(item))
            Button { attachments.remove(item) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(deck.ink3)
                    .frame(width: 18, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(DeckGlyphButtonStyle())
            .help("Delete this attachment")
            .accessibilityLabel("Delete attachment")
        }
        .padding(.horizontal, 8)
        .frame(height: 41)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(deck.card))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(deck.cardStroke, lineWidth: 0.75))
        .contextMenu {
            AmbientAttachmentMenu(attachment: item, privacy: attachments.privacy) { attachments.remove(item) }
        }
    }
}
