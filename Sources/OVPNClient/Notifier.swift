import Foundation
import UserNotifications

/// Best-effort user notifications. Notification delivery needs a signed, launched-from-Finder
/// app bundle, so every failure here is ignored rather than surfaced.
enum Notifier {
    private static var didRequestAuthorization = false

    static func requestAuthorizationIfNeeded() {
        guard !didRequestAuthorization, Bundle.main.bundleIdentifier != nil else { return }
        didRequestAuthorization = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    static func show(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
