// SPDX-License-Identifier: Apache-2.0
// Local notifications only: scheduled by this device, with no push service,
// server or key. Warns before a Mac removes an unused Tailcat pairing.

import Foundation
import UserNotifications

enum AccessReminder {
    private static func id(_ hostID: String) -> String { "access-\(hostID)" }

    /// When to warn: 3 days before removal, or 1 day for short limits. Nil when the Mac never removes devices.
    static func date(lastUsed: Date, autoRevokeDays: Int?) -> Date? {
        guard let days = autoRevokeDays, days > 1 else { return nil }
        let lead = days > 7 ? 3 : 1
        return lastUsed.addingTimeInterval(Double(days - lead) * 86_400)
    }

    static func reschedule(for host: PairedHost, autoRevokeDays: Int?, now: Date = Date()) async {
        let center = UNUserNotificationCenter.current()
        cancel(hostID: host.id)
        guard let date = date(lastUsed: now, autoRevokeDays: autoRevokeDays) else { return }
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Your access is about to end")
        // The Mac's name stays out of the text: it can show on the lock screen.
        content.body = String(localized: "A computer you haven't used for a while will remove this device soon. Open Open0 and connect to keep access.")
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(60, date.timeIntervalSince(now)), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: id(host.id), content: content, trigger: trigger))
    }

    static func cancel(hostID: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id(hostID)])
    }
}
