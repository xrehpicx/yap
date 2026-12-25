import AppKit

/// Keeps Yap's floating chips and panels in front of the user on every Desktop, over full-screen
/// apps, and on the display they are working on.
///
/// Yap launches as an accessory app (`main.swift`, `LSUIElement`) and returns to `.accessory` as
/// soon as its main window closes (switching to `.regular` only while the main window is open so
/// the user can Cmd+Tab back to it). Every floating panel is set up here with `adopt` and put in
/// front again after each Space or display change without activating Yap.
final class FloatingOverlaySpaces {
    static let shared = FloatingOverlaySpaces()

    enum Role {
        /// Small and always on top: the dictation pill, the meeting chip, toasts and prompts.
        case chip
        /// Larger panels the user opens and works in. They stay below the chips, and below what
        /// they open themselves: a file picker sits at `.modalPanel`, under `.statusBar`.
        case card

        var level: NSWindow.Level { self == .chip ? .statusBar : .floating }

        var collectionBehavior: NSWindow.CollectionBehavior {
            // `.canJoinAllApplications` is the one AppKit names for system overlays: it covers
            // other apps' full-screen Spaces and their Stage Manager sets.
            let everywhere: NSWindow.CollectionBehavior = [
                .canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle,
            ]
            // Stationary only concerns Mission Control: a chip stays where it is, so a recording
            // is never out of sight, while a card would cover the Desktops and steps aside.
            return everywhere.union(self == .chip ? .stationary : .transient)
        }
    }

    private struct Entry {
        weak var panel: NSPanel?
        let role: Role
        let reposition: (() -> Void)?
    }

    private var entries: [Entry] = []
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appCenter: NotificationCenter = .default
    ) {
        observers = [
            (workspaceCenter, NSWorkspace.activeSpaceDidChangeNotification),
            (appCenter, NSApplication.didChangeScreenParametersNotification),
        ].map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.refresh()
            })
        }
    }

    deinit {
        for (center, token) in observers { center.removeObserver(token) }
    }

    /// Sets `panel` up for its role and looks after it for as long as it exists. `reposition` runs
    /// when the Space or the displays change while the panel is showing; without one, a panel is
    /// only moved when its display is gone.
    func adopt(_ panel: NSPanel, as role: Role, reposition: (() -> Void)? = nil) {
        panel.hidesOnDeactivate = false
        // Hide Yap (⌘H) is about its window. A recording must not lose its chip to it.
        if role == .chip { panel.canHide = false }
        apply(role, to: panel)
        entries.removeAll { $0.panel == nil || $0.panel === panel }
        entries.append(Entry(panel: panel, role: role, reposition: reposition))
    }

    private func apply(_ role: Role, to panel: NSPanel) {
        panel.level = role.level
        panel.collectionBehavior = role.collectionBehavior
    }

    /// Puts the panels that are showing in front on the Space that is active now. Hidden ones stay
    /// hidden, and panels that overlap keep their order.
    private func refresh() {
        entries.removeAll { $0.panel == nil }
        let frontToBack = (NSWindow.windowNumbers(options: .allSpaces) ?? []).map(\.intValue)
        let showing = entries.compactMap { entry -> (panel: NSPanel, entry: Entry, depth: Int)? in
            guard let panel = entry.panel, panel.isVisible else { return nil }
            return (panel, entry, frontToBack.firstIndex(of: panel.windowNumber) ?? .max)
        }
        for (panel, entry, _) in showing.sorted(by: { $0.depth > $1.depth }) {
            apply(entry.role, to: panel)
            if let reposition = entry.reposition {
                reposition()
            } else if let origin = Self.rescuedOrigin(panel.frame, screens: NSScreen.screens) {
                panel.setFrameOrigin(origin)
            }
            panel.orderFrontRegardless()
        }
    }

    /// Where to move a panel whose centre is on no display any more, or nil to leave it alone.
    private static func rescuedOrigin(_ frame: NSRect, screens: [NSScreen]) -> NSPoint? {
        rescuedOrigin(frame, screenFrames: screens.map(\.frame), visibleFrames: screens.map(\.visibleFrame))
    }

    static func rescuedOrigin(_ frame: NSRect, screenFrames: [NSRect], visibleFrames: [NSRect]) -> NSPoint? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        guard !screenFrames.isEmpty, !screenFrames.contains(where: { NSMouseInRect(center, $0, false) })
        else { return nil }
        return MeetingHUD.clampedOrigin(frame.origin, panelSize: frame.size, visibleFrames: visibleFrames)
    }

    // MARK: The display in use

    /// The display under the pointer. `NSScreen.main` is only a fallback: it follows the key
    /// window, which may be Yap's own on another display.
    static func activeScreen() -> NSScreen? {
        pick(at: NSEvent.mouseLocation, from: NSScreen.screens, main: NSScreen.main, frame: \.frame)
    }

    /// `NSMouseInRect`, not `contains`: a pointer at the very top of a display is at its `maxY`.
    static func pick<Screen>(
        at mouse: NSPoint, from screens: [Screen], main: Screen?, frame: (Screen) -> NSRect
    ) -> Screen? {
        screens.first { NSMouseInRect(mouse, frame($0), false) } ?? main ?? screens.first
    }
}
