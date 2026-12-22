// 監控名單命中時的本地通知（P0 #5、規格 §8.3）。
//
// Everything *decisive* — should this plate ring, is it quiet hours — lives in
// `WhoseCarKit.WatchPolicy` and is unit-tested there.  This file only talks to
// UserNotifications, so the thing that cannot be tested headlessly is as small as possible.
import Foundation
import UserNotifications
import WhoseCarKit

@MainActor
enum NotificationService {
    /// Cached so the settings page can show the truth instead of re-asking on every redraw.
    static var status: UNAuthorizationStatus = .notDetermined

    /// Ask once.  Called from the settings page rather than at first launch: the app is useful
    /// with notifications off, and a permission prompt before the user has seen a single plate
    /// is a prompt they spend on nothing.
    static func requestAuthorization() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            status = granted ? .authorized : await currentStatus()
            return granted
        } catch {
            status = await currentStatus()
            return false
        }
    }

    static func refreshStatus() async {
        status = await currentStatus()
    }

    /// 給設定頁看的中文狀態。`denied` 要附帶「去哪開」，因為 App 自己改不了這個權限。
    static var statusText: String {
        switch status {
        case .authorized, .provisional, .ephemeral: return "已開啟"
        case .notDetermined: return "尚未詢問（按「要求權限」）"
        case .denied: return "已被拒絕，到「設定 → 通知 → 誰的車」開啟"
        @unknown default: return "未知狀態"
        }
    }

    private static func currentStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Deliver the sighting notice.  `identifier` is the plate, so a second sighting of the
    /// same car inside the cooldown replaces the earlier banner instead of stacking two.
    static func deliver(title: String, body: String, identifier: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["plate": identifier]
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            // A rejected notification must never look like a failed scan; the record is already stored.
            NSLog("notification failed for \(identifier): \(error.localizedDescription)")
        }
    }

    static func cancel(plate: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [plate])
    }
}
