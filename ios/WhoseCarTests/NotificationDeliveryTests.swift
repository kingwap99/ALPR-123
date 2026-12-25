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

    /// 通知被系統關掉時，`add()` 會成功、畫面卻永遠不會出現那一則。本機測試主機大多就是這個
    /// 狀態（上面那兩個 XCTSkip 的測試同一個原因），所以「命中了但沒反應」在真機上很容易被回報成
    /// 「辨識不到」。這一條釘的是：那種時候掃描頁要自己講出來，而且不能在通知開著時也講。
    @Test("通知顯示不出來時，命中當下要講出來；開著的時候不要亂講")
    func blockedDeliveryIsAdmittedAtTheMomentOfTheHit() async throws {
        let previous = NotificationService.status
        defer { NotificationService.status = previous }

        for status in [UNAuthorizationStatus.authorized, .provisional, .ephemeral] {
            NotificationService.status = status
            #expect(NotificationService.deliveryBlockedReason == nil,
                    "通知開得出來（\(status.rawValue)）卻被當成關掉")
        }
        for (status, phrase) in [(UNAuthorizationStatus.denied, "被系統關掉"),
                                 (UNAuthorizationStatus.notDetermined, "還沒開啟")] {
            NotificationService.status = status
            let reason = try #require(NotificationService.deliveryBlockedReason,
                                     "這個權限狀態顯示不出通知，卻說沒問題：\(status.rawValue)")
            #expect(reason.contains(phrase), "狀態 \(status.rawValue) 的說法不對：\(reason)")
            // App 自己改不了這個權限，所以「去哪開」必須在同一句話裡。
            #expect(reason.contains("設定"), "要一併講去哪裡開：\(reason)")
        }

        // 端到端只看使用者看得見的那一行字：走的是掃描命中同一條 `notifyIfWatched`。
        let (model, _, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        NotificationService.status = .denied
        await model.runSimulatedSighting(rawPlate: "adf1101")
        #expect(model.statusMessage?.contains("已存入紀錄；通知被系統關掉") == true,
                "掃描頁說：\(model.statusMessage ?? "（什麼都沒有）")")

        // 換一個車號避開同車號冷卻，否則第二次根本不會走到送通知那一步。
        NotificationService.status = .authorized
        model.statusMessage = nil
        await model.runSimulatedSighting(rawPlate: "KKM8801")
        #expect(model.records.map(\.plate).contains("KKM-8801"))
        #expect(model.statusMessage == nil, "通知開著的時候不該跳出「被關掉」那句話")
    }

    /// 命中那一條是 App 自己畫的，不靠通知權限（§8.3）。模擬器上實測過：系統那則送得進去
    /// （上面兩條 authorized 測試都是 passed，不是 skip），橫幅卻從來不渲染 —
    /// 所以「使用者看得見的回應」不能寄託在系統橫幅上。這一條釘的就是那個回歸。
    @Test("名單命中時畫面自己要有回應，而且講的是同一句話")
    func hitAlwaysShowsAnInAppBanner() async throws {
        let previous = NotificationService.status
        defer { NotificationService.status = previous }
        let (model, _, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 關著通知也要看得到：這一條的成立不該依賴任何權限狀態。
        NotificationService.status = .denied
        _ = await model.watch(plate: "ADF-1101", name: "王小明", phone: "0912345678")
        await model.runSimulatedSighting(rawPlate: "adf1101")

        let hit = try #require(model.watchHit, "命中之後畫面上那一條是空的")
        #expect(hit.title == "看見 ADF-1101", "標題和通知用的不是同一句話：\(hit.title)")
        #expect(hit.body.contains("王小明"), "有聯絡人時要先講人是誰：\(hit.body)")
        #expect(hit.phone == "0912345678", "螢幕上要能直接撥：\(hit.phone ?? "（沒有電話）")")

        // 會自己收起來：下一輛車來的時候不該被上一條佔著畫面。
        model.presentWatchHit(hit, seconds: 0.2)
        #expect(model.watchHit != nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(model.watchHit == nil, "那一條沒收，會一直蓋著取景畫面")
    }

    @Test("不在名單上的車不該跳出那一條")
    func unknownPlateShowsNoBanner() async throws {
        let (model, _, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        await model.runSeededSighting(rawPlate: "kkm8801")   // 只入庫，不進名單
        #expect(model.watchHit == nil, "沒在名單上卻假報命中")
        #expect(model.records.map(\.plate) == ["KKM-8801"])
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
