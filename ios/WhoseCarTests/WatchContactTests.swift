// 監控名單的聯絡人在 App 這一層的行為（D-10）。
//
// Kit 那層已經驗過 name/phone 存得進去、v2 檔升得上來；這裡要驗的是**這個 target 的呼叫方式**：
// 名單頁那些小開關（通知、靜默時段）每按一次都會重寫同一列，如果牠們把姓名與電話一起抹掉，
// 使用者失去的是整張名單最有用的部分，而且完全看不見事怎麼發生的。
import Foundation
import Testing
import WhoseCarKit
@testable import WhoseCar

@MainActor
struct WatchContactTests {
    private func model() throws -> (ScanViewModel, PlateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-contact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try PlateStore(path: dir.appendingPathComponent("events.sqlite").path)
        let defaults = UserDefaults(suiteName: "whoscar-contact-tests-\(UUID().uuidString)")!
        return (ScanViewModel(store: store, settings: AppSettings(defaults: defaults)), store, dir)
    }

    @Test("改通知開關不能把姓名與電話一起抹掉")
    func togglesPreserveContact() async throws {
        let (model, store, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(await model.saveWatch(plate: "ADF-1101", name: "王小明",
                                      phone: "0912345678", note: "紅色車") == nil)
        // 名單頁上的通知開關走的是這條（不帶聯絡人欄位）
        #expect(await model.watch(plate: "ADF-1101", notify: false) == nil)
        let afterToggle = try #require(try await store.watched(plate: "ADF-1101"))
        #expect(afterToggle.notify == false)
        #expect(afterToggle.name == "王小明", "關掉通知把姓名也關掉了")
        #expect(afterToggle.phone == "0912345678", "關掉通知把手機也關掉了")
        #expect(afterToggle.note == "紅色車")

        // 靜默時段同理，而且靜默本身要存得進去
        #expect(await model.watch(plate: "ADF-1101", quiet: (1_320, 420)) == nil)
        let quiet = try #require(try await store.watched(plate: "ADF-1101"))
        #expect(quiet.quietStartMinute == 1_320 && quiet.quietEndMinute == 420)
        #expect(quiet.name == "王小明" && quiet.phone == "0912345678")
    }

    @Test("表單留空就是清空；通知與靜默設定不受影響")
    func formWritesExactlyWhatIsShown() async throws {
        let (model, store, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = await model.watch(plate: "ADF-1101", name: "王小明", phone: "0912345678",
                              notify: false, quiet: (1_320, 420))
        #expect(await model.saveWatch(plate: "ADF-1101", name: "", phone: "", note: "  ") == nil)
        let cleared = try #require(try await store.watched(plate: "ADF-1101"))
        #expect(cleared.name == nil, "表單上已經清空，存進去還留著舊姓名")
        #expect(cleared.phone == nil)
        #expect(cleared.note == nil)
        #expect(cleared.notify == false, "改聯絡人不該把通知開關重置")
        #expect(cleared.quietStartMinute == 1_320, "改聯絡人不該把靜默時段重置")
    }

    @Test("通知文字裡有聯絡人，地點與時間不會被擠掉")
    func notificationCarriesContact() {
        let bare = WatchPolicy.notificationText(plate: "ADF-1101", kind: .carNew,
                                                address: "台北市中正區", at: Date())
        let full = WatchPolicy.notificationText(plate: "ADF-1101", kind: .carNew,
                                                address: "台北市中正區", at: Date(),
                                                name: "王小明", phone: "0912345678")
        #expect(!bare.body.contains("王小明"))
        // `Comment` 只吃字面串，直接把 String 傳進去會編譯不過（本輪踩過）。
        #expect(full.body.hasPrefix("王小明 0912345678"), "通知文字不是以聯絡人開頭：\(full.body)")
        #expect(full.body.contains("台北市中正區"))
        #expect(full.title == "看見 ADF-1101")
    }

    @Test("框上的聯絡人行：讀成合法車號才查名單，半截 OCR 原文一筆都不給碰")
    func contactLineOnlyForLegalReads() async throws {
        let (model, _, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = await model.saveWatch(plate: "DL-7068", name: "陳大文", phone: "0912345678", note: "B2 車位")
        await model.refreshWatchCache()

        let full = try #require(model.contactLine(for: "DL-7068"))
        #expect(full == "陳大文・0912345678・B2 車位")
        #expect(model.contactLine(for: "ADF-1101") == nil, "未監控的車牌不該出現第二行")

        // 掃描頁走的是 `contactLine(for: reading)`：`plate == nil` 代表還沒讀出車號，
        // 這時拿去查名單會讓 `BLB` 這種半截讀取命中 `BLB-1112` 那一列。
        let partial = PlateReader.evaluate(raw: "BLB")
        #expect(partial.plate == nil)
        _ = await model.saveWatch(plate: "BLB-1112", name: "", phone: "", note: "")
        await model.refreshWatchCache()
        #expect(model.contactLine(for: partial) == nil, "半截 OCR 原文被查進了名單")

        // 三個欄位全空也要有個交代，否则框上出現「有框無字」的第二行。
        #expect(model.contactLine(for: PlateReader.evaluate(raw: "BLB-1112")) == "已加入監控")
    }

    @Test("詳情頁讀得到那一筆的聯絡人")
    func detailCanReadTheEntry() async throws {
        let (model, _, dir) = try model()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = await model.saveWatch(plate: "A12-3456", name: "李大院", phone: "0988123456", note: "")
        let entry = try #require(await model.watchedEntry(plate: "a123456"))
        #expect(entry.name == "李大院")
        #expect(entry.phone == "0988123456")
        #expect(await model.watchedEntry(plate: "ZZZ-9999") == nil)
    }
}
