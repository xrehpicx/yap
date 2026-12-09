import AppKit
import CryptoKit
import Foundation
import UserNotifications

/// Shows what an approved hook asked for: notifications (with up to four copy / open buttons),
/// allowlisted links, and clipboard copies. Every value has already been sanitized by
/// `HookResponse`; URLs are re-checked here before they are opened.
enum HookActionPresenter {
    static let categoryPrefix = "yap.hook."
    static let actionPrefix = "yap.hook.action."
    private static let actionsKey = "yapHookActions"

    private static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func postNotification(_ notify: HookResponse.Notify, origin: HookActionOrigin) {
        guard isAppBundle else {
            Log.info("hook \(origin.hookId): notify skipped (not running from Yap.app)")
            return
        }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = notify.title.isEmpty ? origin.hookName : notify.title
        content.body = notify.body
        content.threadIdentifier = categoryPrefix + origin.hookId
        let category = notify.actions.isEmpty ? nil : category(for: notify.actions)
        if let category {
            content.categoryIdentifier = category.identifier
            content.userInfo = [
                actionsKey: notify.actions.map { action -> [String: String] in
                    var entry: [String: String] = [:]
                    if let copy = action.copy { entry["copy"] = copy }
                    if let open = action.open { entry["open"] = open.absoluteString }
                    return entry
                }
            ]
        }
        let request = UNNotificationRequest(
            identifier: categoryPrefix + origin.eventId + "." + origin.hookId, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            guard let category else {
                center.add(request)
                return
            }
            center.getNotificationCategories { existing in
                if !existing.contains(where: { $0.identifier == category.identifier }) {
                    // Keep the set bounded: hook categories beyond the newest 16 are dropped.
                    let hooks = existing.filter { $0.identifier.hasPrefix(categoryPrefix) }
                    let others = existing.subtracting(hooks)
                    center.setNotificationCategories(others.union(hooks.prefix(15)).union([category]))
                }
                center.add(request)
            }
        }
    }

    /// One category per distinct set of button labels.
    private static func category(for actions: [HookResponse.NotifyAction]) -> UNNotificationCategory {
        let labels = actions.map(\.label).joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(labels.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let buttons = actions.enumerated().map { index, action in
            UNNotificationAction(
                identifier: actionPrefix + String(index), title: action.label,
                options: action.open != nil ? [.foreground] : [])
        }
        return UNNotificationCategory(
            identifier: categoryPrefix + digest, actions: buttons, intentIdentifiers: [], options: [])
    }

    /// Handles a click on a hook notification. Returns false for notifications that are not Yap
    /// hook notifications so the caller can handle them.
    @discardableResult
    static func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        let content = response.notification.request.content
        guard content.threadIdentifier.hasPrefix(categoryPrefix) || content.categoryIdentifier.hasPrefix(categoryPrefix)
        else { return false }
        let id = response.actionIdentifier
        guard id.hasPrefix(actionPrefix), let index = Int(id.dropFirst(actionPrefix.count)),
              let actions = content.userInfo[actionsKey] as? [[String: String]], actions.indices.contains(index)
        else { return true }
        let action = actions[index]
        let copy = action["copy"]
        let open = action["open"].flatMap(HookResponse.allowedURL)
        DispatchQueue.main.async {
            if let copy { copyToClipboard(copy) }
            if let open { openURL(open) }
        }
        return true
    }

    static func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Opens an allowlisted URL. Anything that is not (`file:`, `javascript:`, …) is refused.
    @discardableResult
    static func openURL(_ url: URL) -> Bool {
        guard let safe = HookResponse.allowedURL(url.absoluteString) else {
            Log.info("hook: refused to open a non-allowlisted URL")
            return false
        }
        return NSWorkspace.shared.open(safe)
    }

    /// True while something other than Yap is playing audio (a spoken hook response would talk
    /// over it).
    static var isOtherAudioPlaying: Bool {
        guard #available(macOS 14.2, *) else { return false }
        return CoreAudioProcessTapCapture.isAnyOtherProcessOutputtingAudio()
    }
}
