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
        center.getDeliveredNotifications { [center] delivered in
            center.removeDeliveredNotifications(withIdentifiers: delivered.filter {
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
        [.banner, .list, .sound]
    }
}
