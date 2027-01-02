import UserNotifications

enum Notifier {
    static func status() async -> UNAuthorizationStatus { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    /// Shows the system permission prompt. Only called after the user taps a button that says so.
    static func ask() async { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }

    /// Replaces all pending reminders with `reminders`. Does nothing until reminders are turned on.
    static func schedule(_ reminders: [Reminder]) async {
        let c = UNUserNotificationCenter.current()
        guard !reminders.isEmpty else { c.removeAllPendingNotificationRequests(); return }
        guard await status() == .authorized else { return }
        c.removeAllPendingNotificationRequests()
        for r in reminders {
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            content.sound = .default
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: r.date)
            try? await c.add(UNNotificationRequest(identifier: r.id, content: content,
                                                   trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }
}
