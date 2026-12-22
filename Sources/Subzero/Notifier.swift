import Foundation
import UserNotifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var enabled = true
    private var onClick: (@MainActor (NotificationTarget?) -> Void)?

    /// UNUserNotificationCenter crashes outside an app bundle (e.g. `swift run`).
    private var available: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Runs `action` on a click on a notification, with where it leads (nil: posted by an older Subzero).
    /// Call before the app finishes launching: a click may be what launches it.
    func handleClicks(_ action: @escaping @MainActor (NotificationTarget?) -> Void) {
        guard available else { return }
        onClick = action
        UNUserNotificationCenter.current().delegate = self
    }

    // Not the async variant: it calls the system's completion handler off the main queue.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let target = NotificationTarget(userInfo: response.notification.request.content.userInfo)
            Task { @MainActor in self.onClick?(target) }
        }
        completionHandler()
    }

    // Nothing while Subzero is in front, as without this method. The demo's buttons are in its own window, so there it shows.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(DemoMode.isOn ? [.banner, .list, .sound] : [])
    }

    func requestAuthorizationIfNeeded() {
        guard enabled, available else { return }
        // Async API: a completion closure here would be @MainActor yet called off the main queue.
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    func post(title: String, body: String, target: NotificationTarget) {
        guard enabled, available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = target.userInfo
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
