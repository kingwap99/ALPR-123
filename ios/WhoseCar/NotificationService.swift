// 監控名單命中時的本地通知（P0 #5、規格 §8.3）。
//
// Everything *decisive* — should this plate ring, is it quiet hours — lives in
// `WhoseCarKit.WatchPolicy` and is unit-tested there.  This file only talks to
// UserNotifications, so the thing that cannot be tested headlessly is as small as possible.
//
// v0.8 adds the part that was quietly missing: no delegate meant iOS did what it always does
// with a notification that arrives while the app is in the foreground — it drops the banner.
// Route A only ever scans in the foreground, so "dropped in the foreground" was not an edge
// case, it was every single hit.  `ForegroundPolicy` is the decision, and it is tested.
import Foundation
import UserNotifications
import WhoseCarKit

@MainActor
enum NotificationService {
    /// Cached so the settings page can show the truth instead of re-asking on every redraw.
    static var status: UNAuthorizationStatus = .notDetermined

    /// Install the foreground presentation rule.  Called once at launch from `WhoseCarApp`.
    static func installForegroundPresentation() {
        // `shared`, not a fresh instance: the notification centre holds its delegate weakly,
        // and an object nobody retains stops answering the phone exactly when a hit lands.
        UNUserNotificationCenter.current().delegate = ForegroundPresenter.shared
    }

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

    /// 通知現在顯示得出來嗎？能顯示回 `nil`，不能的話回一句**當場要講給使用者聽**的話。
    ///
    /// 這是一種會被誤判成辨識故障的失敗：使用者把車號放進名單、也真的掃到了，資料庫有紀錄，
    /// 但螢幕上什麼都沒有，於是他回報的是「完全無法偵測到車牌」。權限在系統那邊、App 改不了，
    /// 所以這句話除了承認「剛剛那筆不會跳」，還要去哪裡開也一併講。
    /// 設定頁本來就有狀態（`statusText`），但那一頁是使用者不會先去看的地方。
    static var deliveryBlockedReason: String? {
        switch status {
        case .authorized, .provisional, .ephemeral: return nil
        case .denied: return "通知被系統關掉了，到「設定 → 通知 → 誰的車」開啟才會跳出來"
        case .notDetermined: return "通知還沒開啟，到「設定 → 通知 → 誰的車」開啟才會跳出來"
        @unknown default: return "通知目前無法顯示，到「設定 → 通知」看一下狀態"
        }
    }

    private static func currentStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Build the request.  Split out of `deliver` so a test can add it with a trigger and read
    /// it back from the notification centre — an immediate delivery is gone before you can ask.
    static func request(title: String, body: String, identifier: String,
                        trigger: UNNotificationTrigger? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["plate": identifier]
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    /// Deliver the sighting notice.  `identifier` is the plate, so a second sighting of the
    /// same car inside the cooldown replaces the earlier banner instead of stacking two.
    static func deliver(title: String, body: String, identifier: String) async {
        let request = request(title: title, body: body, identifier: identifier)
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

/// What to do with a notification that lands while the app is frontmost.
///
/// Always show it.  The tempting rule — "the scanner is already printing this plate, so skip
/// the banner" — is what made this feature invisible for a whole version: route A cannot scan
/// in the background, so suppressing the foreground case suppressed every notification the app
/// can produce.  A watched plate is a rare, deliberate event; covering a corner of the preview
/// for four seconds is what it costs to say "this one you asked about".
enum ForegroundPolicy {
    static func options(for userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        // Our own sightings carry the plate in `userInfo`.  Anything else that ever reaches
        // this delegate gets the same treatment rather than being silently eaten again.
        _ = userInfo["plate"]
        return [.banner, .sound]
    }
}

/// The object the system calls.  It has to be a class (`UNUserNotificationCenterDelegate` is
/// class-bound), which is why it is not the `enum` above.  No stored state, so the
/// `@unchecked Sendable` claim is free: the one method forwards a value type to a pure function.
final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// The single retained instance (see `NotificationService.installForegroundPresentation`).
    static let shared = ForegroundPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                               willPresent notification: UNNotification,
                               withCompletionHandler completionHandler:
                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(ForegroundPolicy.options(for: notification.request.content.userInfo))
    }
}
