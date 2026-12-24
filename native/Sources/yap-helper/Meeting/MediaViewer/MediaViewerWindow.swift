import AppKit
import Combine
import SwiftUI

// MARK: - The viewer's window

/// A resizable window that does not bring Yap to the front, so the app the user was typing in
/// keeps its caret. Every key goes to the viewer first, whatever in it has the focus.
final class MediaViewerPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 760, height: 460)
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .black
        animationBehavior = .documentWindow
        title = "Photo"
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey?(event) == true { return }
        super.sendEvent(event)
    }

    /// ⌘C and the like are offered here before the menu bar has them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, onKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

/// Opens photos and clips large, one window for all of them.
@MainActor
final class MediaViewerController: NSObject, NSWindowDelegate {
    static let shared = MediaViewerController()

    private(set) weak var store: AppStore?
    private(set) var model: MediaViewerModel?
    private var panel: MediaViewerPanel?
    private var subscriptions: Set<AnyCancellable> = []
    private let previousApp = MediaPreviousApp()
    private weak var unlockedSession: UnlockedAmbientSession?
    /// Remembered by itself: the session may be gone by the time its lock is told of here.
    private var hasUnlockedSession = false
    private var tidied = false
    private var onClose: (() -> Void)?
    /// The photo a page asked for, while the viewer is open because of it.
    private var openedFor: String?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: .yapMediaMomentsChanged, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.store?.reloadSyncedMedia() } }
    }

    var isOpen: Bool { panel?.isVisible ?? false }

    /// A view that shows photos is on screen: it says whose photos they are. From then on the
    /// app the user comes from is known, for Insert.
    func use(_ store: AppStore) {
        self.store = store
        previousApp.start()
        guard !tidied else { return }
        tidied = true
        // What a crash left: copies staged for sharing, and an attachment that was being locked.
        Task { [weak store] in
            let changed = await Task.detached(priority: .utility) {
                MediaStaging.removeLeftovers()
                DayCardStaging.removeLeftovers()
                return MediaMomentStore.finishAttachmentLocks()
            }.value
            if changed { store?.attachments.reload() }
        }
    }

    /// The Ambient moment unlocked right now, or none. One that is locked again takes the viewer
    /// with it, and everything it had decoded.
    func setUnlocked(_ session: UnlockedAmbientSession?) {
        let locked = hasUnlockedSession && session == nil
        hasUnlockedSession = session != nil
        unlockedSession = session
        model?.unlockedSession = session
        guard locked else { return }
        model?.ambientLocked()
        close()
    }

    /// Opens `item`. `onClose` runs once, when the viewer closes or is opened for something else.
    func open(
        _ item: MediaViewerItem, among items: [MediaViewerItem]? = nil, previews: [String: NSImage] = [:],
        openedFor photo: String? = nil, onClose: (() -> Void)? = nil
    ) {
        // Where the user was typing, before the viewer takes the keys. Opened again while it is
        // open, it is still the same place.
        let insertion = previousApp.pid.flatMap(MediaInsertionTarget.capture(pid:))
        let previous = self.onClose
        self.onClose = onClose
        openedFor = photo
        previous?()
        let model = model ?? makeModel()
        model.unlockedSession = unlockedSession
        model.previewImages = previews
        model.open(item, among: items, insertion: insertion)
        // Quick Look and the viewer never show two things at once.
        AttachmentQuickLook.shared.close()
        let panel = panel ?? makePanel(model)
        if !panel.isVisible { place(panel) }
        panel.makeKeyAndOrderFront(nil)
    }

    /// Opens an image or a movie attached on this Mac, or closes the viewer when it is showing
    /// it. False for any other kind of file, which is Quick Look's.
    func toggle(_ attachment: AmbientLocalAttachment) -> Bool {
        guard store != nil, let item = MediaViewerItem(attachment) else { return false }
        if isOpen, model?.item?.id == item.id { close() } else { open(item) }
        return true
    }

    func close() { panel?.close() }

    /// The page that asked for `photo` takes that back: it was locked, forgotten or left.
    func close(openedFor photo: String) {
        if openedFor == photo { close() }
    }

    private func makeModel() -> MediaViewerModel {
        let model = MediaViewerModel(store: store)
        model.onClose = { [weak self] in self?.close() }
        self.model = model
        return model
    }

    private func makePanel(_ model: MediaViewerModel) -> MediaViewerPanel {
        let panel = MediaViewerPanel()
        FloatingOverlaySpaces.shared.adopt(panel, as: .card)
        panel.delegate = self
        panel.contentView = FirstClickHostingView(rootView: MediaViewerView(model: model))
        panel.onKey = { [weak self] event in self?.handle(event) ?? false }
        self.panel = panel
        guard let store else { return panel }
        // What may be shown is asked again whenever any of it changes. The lists tell before they
        // change, so they are read on the next turn.
        let lists: [AnyPublisher<Void, Never>] = [
            store.$ambientSyncedMedia.map { _ in }.eraseToAnyPublisher(),
            store.$meetingSyncedMedia.map { _ in }.eraseToAnyPublisher(),
            store.$meetingSessions.map { _ in }.eraseToAnyPublisher(),
            store.attachments.$visible.map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(lists)
            .receive(on: DispatchQueue.main)
            .sink { [weak model] in MainActor.assumeIsolated { model?.itemsChanged() } }
            .store(in: &subscriptions)
        // The traffic lights go with the rest of the controls.
        model.$chromeVisible
            .removeDuplicates()
            .sink { [weak panel] visible in
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.22
                    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                        panel?.standardWindowButton(kind)?.animator().alphaValue = visible ? 1 : 0
                    }
                }
            }
            .store(in: &subscriptions)
        return panel
    }

    private static let frameName = "YapMediaViewer"

    /// Where the user left it, else large in the middle of the display they are on.
    private func place(_ panel: NSPanel) {
        panel.setFrameAutosaveName(Self.frameName)
        if panel.setFrameUsingName(Self.frameName),
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) { return }
        guard let visible = FloatingOverlaySpaces.activeScreen()?.visibleFrame else { return }
        let size = NSSize(width: min(1240, visible.width * 0.78), height: min(860, visible.height * 0.82))
        panel.setFrame(
            NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height),
            display: false)
    }

    func windowWillClose(_ notification: Notification) {
        model?.close()
        // The next one is made afresh: a closed viewer holds nothing.
        subscriptions = []
        panel?.onKey = nil
        panel?.contentView = nil
        panel?.delegate = nil
        panel = nil
        model = nil
        let done = onClose
        onClose = nil
        openedFor = nil
        done?()
    }

    func windowDidBecomeKey(_ notification: Notification) { model?.refreshVerdict() }

    // MARK: Keys

    private func handle(_ event: NSEvent) -> Bool {
        guard let model else { return false }
        // Held down, Space would close what it has only just opened, or play and pause by turns.
        if event.keyCode == 49, event.isARepeat, model.draft == nil { return true }
        var modifiers: MediaViewerCommand.Modifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        guard let command = MediaViewerCommand.command(
            keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? "", modifiers: modifiers,
            redacting: model.draft != nil, isClip: model.isShowingClip)
        else { return false }
        // Words selected in the side rail are copied from there.
        if command == .copy, let text = panel?.firstResponder as? NSText, text.selectedRange.length > 0 { return false }
        perform(command, on: model)
        return true
    }

    private func perform(_ command: MediaViewerCommand, on model: MediaViewerModel) {
        switch command {
        case .close: close()
        case .playPause: model.togglePlayback()
        case .previous: model.step(by: -1)
        case .next: model.step(by: 1)
        case .copy: model.copy()
        case .copyOriginal: model.copy(original: true)
        case .insert: if !model.selectedText.isEmpty { model.insertOrCopy() }
        case .zoomIn: model.zoom(by: 1.5)
        case .zoomOut: model.zoom(by: 1 / 1.5)
        case .actualFit: model.resetZoom()
        case .undoRedaction: model.undoRedaction()
        case .deleteRedaction: model.deleteRedaction()
        case .leaveRedaction: model.cancelRedaction()
        }
        if model.item != nil { model.noteActivity() }
    }
}

// MARK: - Opening it from a page

extension View {
    /// Opens `photo` in the media viewer whenever it is set, and sets it back to nil when the
    /// viewer closes. Setting it to nil closes the viewer, so a page that locks or forgets a
    /// photo still has only this to do.
    ///
    /// `selected` is what Space opens while this page is in front and nothing is being typed.
    func mediaViewer(
        _ photo: Binding<AmbientSyncedPhoto?>, store: AppStore? = nil, among photos: [AmbientSyncedPhoto]? = nil,
        previews: [String: NSImage] = [:], unlocked: UnlockedAmbientSession? = nil,
        selected: @escaping () -> DeckVisual? = { nil }
    ) -> some View {
        modifier(MediaViewerPresenter(
            photo: photo, store: store, photos: photos, previews: previews, unlocked: unlocked, selected: selected))
    }
}

private struct MediaViewerPresenter: ViewModifier {
    @Binding var photo: AmbientSyncedPhoto?
    let store: AppStore?
    let photos: [AmbientSyncedPhoto]?
    let previews: [String: NSImage]
    let unlocked: UnlockedAmbientSession?
    let selected: () -> DeckVisual?

    private var viewer: MediaViewerController { .shared }

    func body(content: Content) -> some View {
        content
            .background { MediaViewerSpaceKey(selected: selected) }
            .onAppear {
                if let store { viewer.use(store) }
                if unlocked != nil { viewer.setUnlocked(unlocked) }
            }
            .onChange(of: unlocked.map(ObjectIdentifier.init)) { _, _ in viewer.setUnlocked(unlocked) }
            .onChange(of: photo) { old, new in
                if let new {
                    let binding = $photo
                    viewer.open(
                        MediaViewerItem(new), among: viewer.store == nil ? photos?.map { MediaViewerItem($0) } : nil,
                        previews: Dictionary(uniqueKeysWithValues: previews.map { ("p-\($0.key)", $0.value) }),
                        openedFor: new.id
                    ) { if binding.wrappedValue?.id == new.id { binding.wrappedValue = nil } }
                } else if let old {
                    viewer.close(openedFor: old.id)
                }
            }
    }
}

/// Listens for Space in the window it is in. Only a bare Space, and never while the user is
/// typing: a text field, a note being written and a name being changed keep theirs.
private struct MediaViewerSpaceKey: NSViewRepresentable {
    let selected: () -> DeckVisual?

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.selected = selected }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.stop() }

    final class KeyView: NSView {
        var selected: () -> DeckVisual? = { nil }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) == true }
                return handled ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard event.keyCode == 49, modifiers.isEmpty, !event.isARepeat, let window, event.window === window,
                  window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                  !(window.firstResponder is NSText), let visual = selected()
            else { return false }
            if let item = MediaViewerItem(visual) {
                MediaViewerController.shared.open(item)
            } else if case .attachment(let attachment) = visual {
                AmbientAttachmentActions.quickLook(
                    attachment, privacy: MediaViewerController.shared.store?.attachments.privacy ?? .open)
            }
            return true
        }
    }
}
