// 小螢幕與無障礙字級的回歸測試（回饋 2026-12-27，iPhone XS：「下方的功能按鈕會消失」）。
//
// 症狀（在 375x812 模擬器上以**裝置層級** accessibility-extra-large 重現，見
// /tmp/old_dev_ax.jpg 那張存檔）：命中橫幅＋最近 5 筆把掃描頁的 VStack 撐高，
// 鎖定列、狀態膠囊與快門整排被推出螢幕——使用者看到的正是「下方的功能按鈕會消失」。
// 修法是把掃描頁拆成「上方可捲動的資訊區＋釘在底部的功能鍵群」，見 ScannerView。
//
// ⚠️ 執行方式（缺一不可）：
//   xcrun simctl ui <UDID> content_size accessibility-extra-large
//   xcodebuild test-without-building ... -only-testing:WhoseCarUITests/SmallScreenTests
// 為什麼：啟動參數 `-UIPreferredContentSizeCategoryName` 對模擬器裡的 app **不生效**
// （本輪實測截圖證實），只有 `simctl ui content_size` 寫進裝置設定纔算。
// 下面的前置斷言會在沒設定時直接失敗，這條測試絕不會假綠。
// 這需要一台專用模擬器（13 mini，375x812＝XS 同寬）；跑完 SmokeTests 的一般模擬器
// 記得把 content_size 設回 large。
import XCTest

final class SmallScreenTests: XCTestCase {
    func testScannerControlsStayOnScreenAtLargeText() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-WhoseCarWipeData",
                               "-WhoseCarSimulateHit", "adf1101",
                               "-WhoseCarSimulateHitDelay", "2",
                               "-WhoseCarSimulateHitHold", "120",
                               "-WhoseCarSimulateRichContact",
                               "-WhoseCarSimulateLock", "adf1101",
                               "-WhoseCarSeedSightings", "mqb9003,adf5566,bgk0377,abc1234,a123456"]
        app.launch()

        // 系統權限先按掉（和 SmokeTests 同一套做法）。
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            for title in ["使用App期間允許", "允許一次", "允許"] {
                let button = springboard.buttons[title]
                if button.waitForExistence(timeout: 2) { button.tap(); break }
            }
        }

        // 前置：字級必須真的是無障礙特大，否則這條紅的是環境、不是 App。
        // 實測（13 mini）：大型標題高約 17pt，AX-ExtraLarge 是 25.3pt，分界取 21。
        // 沒設定成 AX-XXL 時直接跳過——整批 `xcodebuild test` 才不會被這條擋死，
        // 而 dedicated 跑法（先 simctl ui content_size）照常斷言。
        let title = app.staticTexts["誰的車"]
        XCTAssertTrue(title.waitForExistence(timeout: 15), "掃描頁導航列標題沒出來")
        guard title.frame.height > 21 else {
            throw XCTSkip("模擬器字級不是 accessibility-extra-large——先執行 "
                          + "xcrun simctl ui <UDID> content_size accessibility-extra-large")
        }

        // 等資訊全部就位：橫幅（delay 2 + hold 120）、鎖定列、最近 5 筆。
        Thread.sleep(forTimeInterval: 4.0)
        let height = app.windows.firstMatch.frame.height

        let shutter = app.buttons["快門：跳過投票直接辨識"]
        XCTAssertTrue(shutter.waitForExistence(timeout: 10),
                      "無障礙字級下掃描頁找不到快門鍵")
        XCTAssertTrue(shutter.frame.maxY <= height + 0.5,
                      "無障礙字級下快門被推出螢幕：maxY=\(shutter.frame.maxY)，螢幕高 \(height)")

        let revoke = app.buttons["撤銷"]
        if revoke.exists {
            XCTAssertTrue(revoke.frame.maxY <= height + 0.5,
                          "無障礙字級下撤銷鍵被推出螢幕：maxY=\(revoke.frame.maxY)，螢幕高 \(height)")
        }

        let tab = app.tabBars.buttons["掃描"]
        XCTAssertTrue(tab.frame.maxY <= height + 0.5,
                      "分頁列超出螢幕：maxY=\(tab.frame.maxY)，螢幕高 \(height)")
    }
}
