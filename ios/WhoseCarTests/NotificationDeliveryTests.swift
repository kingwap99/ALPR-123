// 通知送達（規格 §8.3、P0 #5）。
//
// Until v0.8 the notification story had a hole no test could see: `WatchDecision` was tested,
// `notificationText` was tested, and the thing wired to the system had no delegate — so iOS
// did what it does with every notification that arrives in the foreground and dropped it.
// Route A can only scan in the foreground, which made that "every notification", not an edge
// case.  These tests cover the presentation decision, the request the app hands the system,
// and the `-WhoseCarSimulateHit` path that finally lets the notice run on a simulator.
import Foundation
import Testing
import XCTest
import UserNotifications
import WhoseCarKit
@testable import WhoseCar

@MainActor
struct NotificationDeliveryTests {
    private func model() throws -> (ScanViewModel, PlateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-notify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try PlateStore(path: dir.appendingPathComponent("events.sqlite").path)
        let defaults = UserDefaults(suiteName: "whoscar-notify-\(UUID().uuidString)")!
        return (ScanViewModel(store: store, settings: AppSettings(defaults: defaults), storageRoot: dir),
                store, dir)
    }

    @Test("前景命中一定要給 banner：這是本 App 唯一可能的送達時機")
    func foregroundPolicyPresentsBanner() {
        // The old behaviour *was* an empty option set (iOS default with no delegate), so
        // asserting non-empty is asserting the bug stayed fixed.
        for info: [AnyHashable: Any] in [["plate": "ADF-1101"], [:]] {
            let options = ForegroundPolicy.options(for: info)
            #expect(options.contains(.banner), "userInfo \(info) 被吞掉了，使用者永遠看不到橫幅")
            #expect(options.contains(.sound), "名單命中要有聲音，門口的手機通常不在眼前")
        }
    }

    @Test("通知內容帶車號、會響，而且是立刻送達")
    func requestCarriesPlateAndSound() {
        let text = WatchPolicy.notificationText(plate: "ADF-1101", kind: .carNew,
                                                address: "台北市中正區", at: Date())
        let request = NotificationService.request(title: text.title, body: text.body,
                                                  identifier: "ADF-1101")
        #expect(request.identifier == "ADF-1101", "identifier 就是車號，第二次命中才會取代而不是疊兩條")
        #expect(request.trigger == nil, "命中通知不該被排程延後")
        #expect(request.content.title.contains("ADF-1101"))
        #expect(request.content.body.contains("台北市中正區"))
        #expect(request.content.sound != nil)
        #expect(request.content.userInfo["plate"] as? String == "ADF-1101")
    }

    @Test("啟動參數那條路：入庫、進名單、並且判定要通知")
    func simulatedSightingRunsTheRealNotifyPath() async throws {
        let (model, store, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }

        await model.runSimulatedSighting(rawPlate: "adf1101")
        let rows = try await store.all()
        #expect(rows.map(\.plate) == ["ADF-1101"], "實際紀錄：\(rows.map(\.plate))")
        #expect(rows.first?.engine == "simulated", "模擬入庫要標清楚，別混進真機統計")
        #expect(model.records.map(\.plate) == ["ADF-1101"], "介面沒重新讀，列表還是空的")

        let entry = try await store.watched(plate: "ADF-1101")
        #expect(entry?.notify == true, "模擬沒把車號掛進名單，通知當然不會響")
        let decision = await model.watchDecision(plate: "ADF-1101")
        #expect(decision.shouldNotify, "判定不通知：\(decision.reason)")

        // A second hit inside the cooldown must still store, and still be listable.
        await model.runSimulatedSighting(rawPlate: "ADF1101")
        #expect(try await store.count() == 2)
    }

    @Test("不能辨識的字串要在入庫前就被擋掉，而不是塞一筆髒資料")
    func simulatedSightingRejectsNonPlates() async throws {
        let (model, store, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        await model.runSimulatedSighting(rawPlate: "台北市中正區")
        #expect(try await store.count() == 0)
        #expect(model.statusMessage?.contains("模擬車號不可用") == true)
    }
}

/// The two checks that need an *authorized* notification host, in XCTest because that is the
/// one place with an honest skip.
///
/// `simctl privacy` cannot pre-grant notifications (its service list has no entry for them), so
/// on a simulator where nobody has ever tapped 「允許」 these two would fail with
/// `Source is not authorized` — a system answer that reads like a code bug.  Skipping out loud
/// keeps the truth: the app was not allowed to notify, not that it forgot how.
@MainActor
final class NotificationDeliveryAuthorizedTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func requireAuthorized() async throws {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else {
            throw XCTSkip("通知權限未開（status \(status.rawValue)）：先跑一次 UI 測試或在模擬器手動允許，這條才算數")
        }
    }

    /// 正面送達證據：系統把這條目擊收進「已送達」清單，標題與車號都對得上。
    func testDeliveredNotificationsContainTheSighting() async throws {
        try await requireAuthorized()
        let plate = "ADF-1101"
        let center = UNUserNotificationCenter.current()
        let text = WatchPolicy.notificationText(plate: plate, kind: .carNew, address: nil, at: Date())
        await NotificationService.deliver(title: text.title, body: text.body, identifier: plate)
        for _ in 0..<20 {
            let delivered = await center.deliveredNotifications()
            if let hit = delivered.first(where: { $0.request.identifier == plate }) {
                XCTAssertEqual(hit.request.content.title, "看見 \(plate)")
                XCTAssertEqual(hit.request.content.userInfo["plate"] as? String, plate)
                return
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        XCTFail("呼叫過 deliver，但已送達清單找不到 \(plate)")
    }

    /// An immediate delivery disappears before anything can query it, so the dedupe promise is
    /// checked through the pending list with a trigger far enough out to still be waiting.
    func testSecondSightingReplacesTheEarlierRequest() async throws {
        try await requireAuthorized()
        let id = "whoscar-dedupe-\(UUID().uuidString)"
        let center = UNUserNotificationCenter.current()
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3_600, repeats: false)
        defer { center.removePendingNotificationRequests(withIdentifiers: [id]) }
        try await center.add(NotificationService.request(title: "第一次", body: "ADF-1101",
                                                         identifier: id, trigger: trigger))
        try await center.add(NotificationService.request(title: "第二次", body: "ADF-1101",
                                                         identifier: id, trigger: trigger))
        let pending = await center.pendingNotificationRequests().filter { $0.identifier == id }
        XCTAssertEqual(pending.count, 1, "同一車號堆了 \(pending.count) 條待送通知")
        XCTAssertEqual(pending.first?.content.title, "第二次", "留下的必須是最新那次目擊")
    }
}
