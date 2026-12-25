import AppKit
import Combine
import SwiftUI

/// Keeps the window that shows a chat out of screenshots, recordings and shared screens, for as long as something of a
/// protected chat is in it. macOS leaves such a window out by itself. It tells nobody that somebody tried, so on the
/// Mac there is no word of it in the chat either.
struct ChatShield: NSViewRepresentable {
    let isOn: Bool
    var visibility: TabVisibilityModel? = nil

    /// Which windows are protected, by how many of these are in each. A chat and Chat Info may be there together.
    @MainActor
    final class Windows {
        static let shared = Windows()
        private struct Known {
            weak var window: NSWindow?
            var count = 0
            /// As it was before the first time.
            let before: NSWindow.SharingType
        }

        private var known: [ObjectIdentifier: Known] = [:]
        /// Called on macOS releases where `sharingType` cannot flip back from `.none` on the same
        /// `NSWindow`, so the window controller can seamlessly swap in a fresh unprotected window.
        var onNeedsFreshUnprotectedWindow: ((NSWindow) -> Void)?

        /// Whether a window that was let go of can be protected once more. On macOS 27 it cannot: `sharingType` goes on
        /// saying `none` after it was set to something else, and setting `none` again then does nothing. Tried on a
        /// window that nobody sees.
        static let canProtectAgain: Bool = {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.sharingType = .none
            window.sharingType = .readOnly
            return window.sharingType == .readOnly
        }()

        func isProtected(_ window: NSWindow) -> Bool { known[ObjectIdentifier(window)].map { $0.window === window && $0.count > 0 } ?? false }

        func protect(_ window: NSWindow) {
            known = known.filter { $0.value.window != nil }
            let id = ObjectIdentifier(window)
            known[id, default: Known(window: window, before: window.sharingType)].count += 1
            window.sharingType = .none
        }

        func release(_ window: NSWindow) {
            let id = ObjectIdentifier(window)
            guard let one = known[id], one.count > 0 else { return }
            known[id]?.count -= 1
            guard one.count == 1 else { return }
            // Where `canProtectAgain` holds, restore `sharingType` in place. On macOS 27+ where
            // WindowServer keeps `sharingType == .none` sticky on a window, ask the window owner
            // (after this layout turn settles) to swap in a fresh screenshottable NSWindow.
            if Self.canProtectAgain {
                window.sharingType = one.before
            } else if window.sharingType == .none, one.before != .none {
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window, !self.isProtected(window), window.sharingType == .none else { return }
                    self.onNeedsFreshUnprotectedWindow?(window)
                }
            }
        }
    }

    final class Guard: NSView {
        private var isOn = false
        private weak var visibility: TabVisibilityModel?
        private var visibilityCancellable: AnyCancellable?
        private weak var protected: NSWindow?

        private var effectiveIsOn: Bool {
            isOn && (visibility?.isActive ?? true)
        }

        func set(_ isOn: Bool, visibility: TabVisibilityModel? = nil) {
            self.isOn = isOn
            if self.visibility !== visibility {
                self.visibility = visibility
                visibilityCancellable?.cancel()
                visibilityCancellable = visibility?.$isActive.sink { [weak self] active in
                    guard let self else { return }
                    self.settle(in: self.window, activeOverride: active)
                }
            }
            settle()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            // Before anything of it is drawn there.
            settle(in: newWindow)
        }

        func settle() { settle(in: window) }

        private func settle(in window: NSWindow?, activeOverride: Bool? = nil) {
            let active = activeOverride ?? (visibility?.isActive ?? true)
            let wanted = (isOn && active) ? window : nil
            guard wanted !== protected else { return }
            MainActor.assumeIsolated {
                if let wanted { Windows.shared.protect(wanted) }
                if let protected { Windows.shared.release(protected) }
            }
            protected = wanted
        }
    }

    func makeNSView(context: Context) -> Guard {
        let view = Guard()
        view.set(isOn, visibility: visibility)
        return view
    }

    func updateNSView(_ view: Guard, context: Context) { view.set(isOn, visibility: visibility) }
    static func dismantleNSView(_ view: Guard, coordinator: ()) { view.set(false, visibility: nil) }
}

private struct TabAwareChatShieldModifier: ViewModifier {
    @ObservedObject var visibility: TabVisibilityModel
    let isOn: Bool

    func body(content: Content) -> some View {
        content.background {
            ChatShield(isOn: isOn, visibility: visibility)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// A sheet is a window of its own, and has one of its own.
    func chatShield(_ isOn: Bool) -> some View { background { ChatShield(isOn: isOn).allowsHitTesting(false).accessibilityHidden(true) } }

    /// Shields the window only while the enclosing tab (when hosted inside the tabbed main window)
    /// is actually active, so cached hidden tabs never keep other tabs un-screenshottable.
    @ViewBuilder
    func tabAwareChatShield(_ isOn: Bool, visibility: TabVisibilityModel?) -> some View {
        if let visibility {
            modifier(TabAwareChatShieldModifier(visibility: visibility, isOn: isOn))
        } else {
            chatShield(isOn)
        }
    }
}
