import Foundation
import UserNotifications
import YapCore

/// Posts Ambient Alerts as local notifications: a watched word was said, or a watched sound
/// was heard. What a notification may say is decided in YapCore (`YapAmbientAlertEngine`),
/// Privacy Lock included; this only asks iOS for permission and hands the alert over.
///
/// Permission is asked for once, at the moment the user switches an alert on in Settings.
/// Nothing is ever sent to a server: these are local notifications.
@MainActor
final class YapLocalNotifier: NSObject, ObservableObject {
    static let shared = YapLocalNotifier()

    enum Permission: Equatable {
        case unknown
        /// Never asked.
        case notDetermined
        case allowed
        /// Turned off in Settings → Notifications → Yap.
        case denied
    }

    @Published private(set) var permission: Permission = .unknown

    private static let threadIdentifier = "yap.ambient.alerts"
    private let center = UNUserNotificationCenter.current()

    private override init() {
        super.init()
    }

    /// Called once at launch, so an alert that fires while Yap is on screen still shows.
    /// Does not prompt.
    func activate() {
        center.delegate = self
        Task { await refresh() }
    }

    func refresh() async {
        let settings = await center.notificationSettings()
        permission = Self.permission(for: settings.authorizationStatus)
    }

    /// Asks iOS for permission if it has never been asked. Returns whether alerts can be
    /// shown. Called when the user switches an alert on, never before.
    @discardableResult
    func requestPermission() async -> Bool {
        await refresh()
        if permission == .notDetermined {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            yapLog(.app, "alerts.permission", ["granted": granted])
            await refresh()
        }
        return permission == .allowed
    }

    /// Takes back the alerts posted since `date`: what they quote was not to be kept.
    func withdraw(since date: Date) {
        center.getDeliveredNotifications { delivered in
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: delivered.filter {
                $0.date >= date && $0.request.content.threadIdentifier == "yap.ambient.alerts"
            }.map(\.request.identifier))
        }
    }

    /// Posts `alert` now. Dropped without a prompt when notifications are not allowed.
    func post(_ alert: YapAmbientAlert) {
        guard permission == .allowed else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        content.threadIdentifier = Self.threadIdentifier
        let request = UNNotificationRequest(
            identifier: "yap.ambient.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        center.add(request) { error in
            if let error {
                yapLog(.app, "alerts.post_failed", ["code": YapDiagnosticLog.code(for: error)])
            }
        }
        // Which kind of rule fired, never the word or the sentence.
        switch alert.kind {
        case .mention:
            yapLog(.app, "alerts.posted", ["kind": "mention"])
        case .sound(let category):
            yapLog(.app, "alerts.posted", ["kind": "sound", "sound": category.rawValue])
        }
    }

    // MARK: Chats

    /// What `YapMeshNotices` begins its threads and identifiers with.
    private nonisolated static let chatPrefix = "yap.chat."
    /// Privacy Lock, read afresh. Until Chats has said how, nothing of it is posted.
    var isChatLocked: @Sendable () -> Bool = { true }
    /// The thread of a notification that was tapped.
    var onOpenChat: (String) -> Void = { _ in }
    /// Those handed to iOS since Yap was started: what it has not shown yet, it does not tell of.
    private var chatRequests: [String: String] = [:]

    /// iOS answers in its own time, and a call to it can wait for as long as it likes: never on the main thread, or
    /// Privacy Lock would wait with it. One after the other, so that nothing overtakes a withdrawal.
    private nonisolated static let chatLane = DispatchQueue(label: "com.yap-dictate.ios.chat-notices", qos: .userInitiated)

    func postChat(id: String, thread: String, title: String, body: String) {
        guard permission == .allowed, thread.hasPrefix(Self.chatPrefix) else { return }
        chatRequests[id] = thread
        let isLocked = isChatLocked
        Self.chatLane.async {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = thread
            let center = UNUserNotificationCenter.current(), request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            // The last thing before it leaves Yap.
            guard !isLocked() else { return }
            center.add(request) { _ in
                // The lock came on while iOS was taking it.
                guard isLocked() else { return }
                Self.chatLane.async {
                    let center = UNUserNotificationCenter.current()
                    center.removePendingNotificationRequests(withIdentifiers: [id])
                    center.removeDeliveredNotifications(withIdentifiers: [id])
                }
            }
        }
    }

    /// Those of one chat, or with nil of all of them.
    func withdrawChats(thread: String?) {
        let known = chatRequests.filter { thread == nil || $0.value == thread }.map(\.key), prefix = thread ?? Self.chatPrefix
        known.forEach { chatRequests[$0] = nil }
        Self.chatLane.async {
            let center = UNUserNotificationCenter.current()
            if !known.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: known)
                center.removeDeliveredNotifications(withIdentifiers: known)
            }
            // And those from before Yap was started this time.
            center.getDeliveredNotifications { delivered in
                let old = delivered.map(\.request).filter { $0.content.threadIdentifier.hasPrefix(prefix) }.map(\.identifier)
                guard !old.isEmpty else { return }
                Self.chatLane.async { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: old) }
            }
        }
    }

    fileprivate func opened(_ thread: String) { if thread.hasPrefix(Self.chatPrefix) { onOpenChat(thread) } }
    fileprivate func mayShow(_ thread: String) -> Bool { !thread.hasPrefix(Self.chatPrefix) || !isChatLocked() }

    private static func permission(for status: UNAuthorizationStatus) -> Permission {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return .allowed
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unknown
        }
    }
}

extension YapLocalNotifier: UNUserNotificationCenterDelegate {
    /// Ambient Listening runs with Yap open as often as not: show the alert there too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let thread = notification.request.content.threadIdentifier
        return await MainActor.run { self.mayShow(thread) } ? [.banner, .list, .sound] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let thread = response.notification.request.content.threadIdentifier
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        await MainActor.run { self.opened(thread) }
    }
}
