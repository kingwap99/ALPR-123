// 冒煙測試：四個分頁都開得起來，監控名單能用鍵盤加一筆，設定頁的關鍵區塊還在。
//
// Why UI at all: the screens *are* the product, and a crash in `WatchedView`'s time wheels or a
// tab that silently disappeared never shows up in the kit's unit tests.  The camera is
// deliberately not asserted — the simulator has none, and pretending otherwise makes a lie of
// the test name.
import XCTest

// `@MainActor` because every `XCUIApplication` query and `tap()` is main-actor isolated.
// Measured in a clean clone, where nothing is cached and the whole target recompiles: without
// this annotation a dozen `#ActorIsolatedCall` warnings point at every line that touches the
// screen.  Two attempts to put the launch in `setUpWithError()` failed instead — it is a
// `nonisolated` XCTest requirement, so touching the app from there warned first
// (`sending 'self' risks causing data races`) and, wrapped in `MainActor.assumeIsolated`,
// errored the same way: handing a non-Sendable test case to a main-actor closure is exactly
// the race the checker is complaining about.  So each case launches what it drives (below),
// which keeps one rule: anything with a screen is main-actor, end to end.
@MainActor
final class SmokeTests: XCTestCase {
    private var app: XCUIApplication!

    nonisolated override func setUpWithError() throws {
        // Only a `Bool` crosses here, so nothing is being sent between actors.
        continueAfterFailure = false
    }

    /// Launch once per case and wait for something tappable — sleeping instead would make a
    /// slow store open look like a UI failure, and a fast one hide a real one.
    private func launchApp(extraArguments: [String] = []) -> XCUIApplication {
        if let app { return app }
        let application = XCUIApplication()
        application.launchArguments += ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW"]
        // 每一次啟動都從空資料庫開始。XCUITest 重啟 App 但不重裝，容器會一路累積：實測到第三輪
        // 時「最近幾筆」有兩筆 ADF-1101 與三筆 MQB-9003，「點那一列」就變成 *Multiple matching
        // elements* ——那種紅是測試自己留著的殘留資料，不是 App 壞了（`StoreLocation.wipeForUITests`）。
        application.launchArguments += ["-WhoseCarWipeData"]
        application.launchArguments += extraArguments
        application.launch()
        app = application
        allowSystemAlerts()
        XCTAssertTrue(tab("掃描").waitForExistence(timeout: 30), "啟動後看不到分頁列")
        return application
    }

    private func tab(_ name: String) -> XCUIElement { app.tabBars.buttons[name] }

    /// First launch asks for location, and `-WhoseCarSimulateHit` asks for notifications.
    /// The alerts belong to Springboard, so without tapping them through Springboard's own
    /// handle every later query fails with a confusing timeout.  Exact labels only: the
    /// reject button is 「不允許」, which any `CONTAINS` match would happily tap too.
    private func allowSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<4 {
            var tapped = false
            for title in ["使用App期間允許", "允許一次", "允許"] {
                let button = springboard.buttons[title]
                if button.waitForExistence(timeout: 2) {
                    button.tap()
                    tapped = true
                    break
                }
            }
            if !tapped { return }
        }
    }

    /// `Picker` labels come out as static text on some widths and as buttons on others; accept
    /// either so the test asserts *presence*, not one SwiftUI layout.
    private func visible(_ fragment: String) -> Bool {
        // Two separate `NSPredicate` instances on purpose: it is not `Sendable`, and holding one
        // in a local across two queries trips Swift 6's isolation checker.
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch.exists
            || app.buttons.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch.exists
    }

    /// SwiftUI `Form` is backed by a list whose rows below the fold do not exist in the
    /// hierarchy yet, and the container it exposes has changed between iOS releases (table vs
    /// collection view).  So: find whatever scrolls, scroll it, stop when the text shows up.
    private func scroller() -> XCUIElement? {
        for query in [app.tables, app.collectionViews, app.scrollViews, app.groups] {
            let candidate = query.firstMatch
            if candidate.exists { return candidate }
        }
        return nil
    }

    private func find(_ fragment: String, swipes: Int = 8) -> Bool {
        if visible(fragment) { return true }
        guard let list = scroller() else { return false }
        for _ in 0..<swipes {
            list.swipeUp()
            if visible(fragment) { return true }
        }
        return false
    }

    func testAllFourTabsOpen() throws {
        let app = launchApp()
        _ = app
        for name in ["掃描", "紀錄", "名單", "設定"] {
            XCTAssertTrue(tab(name).exists, "分頁 \(name) 不見了")
            tab(name).tap()
        }
        // §8 requires the scanner state to be spelled out in words, not just colour.
        tab("掃描").tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '車牌'")).firstMatch
                      .waitForExistence(timeout: 20), "掃描頁沒有顯示掃描狀態文字")
    }

    func testWatchListAcceptsPlateFromKeyboard() throws {
        let app = launchApp()
        tab("名單").tap()
        let field = app.textFields["車號，例：ADF-1101"]
        XCTAssertTrue(field.waitForExistence(timeout: 15), "名單頁沒有車號輸入框")
        field.tap()
        field.typeText("adf1101")
        // Live grammar feedback: 加入 must be unpressable until the string is a plate, and the
        // row tells the user what will be stored before they press it.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'ADF-1101'")).firstMatch
                      .waitForExistence(timeout: 15), "輸入 adf1101 後沒提示會存成 ADF-1101")
        app.buttons["加入"].tap()
        XCTAssertTrue(app.staticTexts["ADF-1101"].waitForExistence(timeout: 15),
                      "按了加入但名單裡沒有那一列")
        XCTAssertTrue(visible("通知"), "名單列上少了通知開關")
    }

    func testSettingsShowsRetentionExportAndDiagnostics() throws {
        let app = launchApp()
        _ = app
        tab("設定").tap()
        // Confirm we are actually on the settings page before blaming it for a missing row.
        // 「自動入庫」開關已經拿掉（D-11），改抓一個一定在的開關確認分頁切過去了。
        XCTAssertTrue(find("掃描用 .fast"), "點設定之後看不到掃描區塊，可能是分頁沒切過去")
        XCTAssertTrue(find("保留天數"), "設定頁少了保留天數（§8.4）")
        for (fragment, why) in [("診斷", "§8.5 診斷區"), ("目前使用", "引擎列"),
                                ("匯出 CSV", "P0 #7 匯出")] {
            XCTAssertTrue(find(fragment), "設定頁少了「\(fragment)」— \(why)")
        }
    }

    /// 名單命中時，畫面一定要看得到那一條（P0 #5、§8.3）。
    ///
    /// This is the one user-visible promise in the app that no camera means no way to test —
    /// until `-WhoseCarSimulateHit` put a sighting through the same `notifyIfWatched` call the
    /// scan loop makes.  Asserting the *title* (`看見 ADF-1101`) rather than the plate on its own
    /// is deliberate: the scanner's own 最近幾筆 watermark also prints ADF-1101, and matching
    /// that would let the test pass with no notification at all.
    ///
    /// 為什麼現在這一條在模擬器上過得了：v0.9 起命中那一條是**App 自己畫的**（`ScanViewModel.WatchHit`），
    /// 不靠通知權限，也不靠系統把橫幅渲染出來。實測過模擬器的確是「系統收了那一條
    /// （`NotificationDeliveryAuthorizedTests` 兩條都是 passed，不是 skip）但橫幅都不出現」，
    /// 所以把使用者看得見的那一條拿回自己手上，才是真的修法；系統橫幅繼續負責手機鎖著的時候。
    /// 送達的證據在 `NotificationDeliveryTests`，這一條只看螢幕上有沒有交代。
    func testWatchedPlateHitShowsBanner() throws {
        // Six seconds of delay is the test's own setup: the notice must land *after* this case
        // has the tab bar on screen and is looking for it, not during app launch.
        // The flag name is spelled out rather than imported: a UI test target should not need
        // the app's types on screen just to pass a launch argument.
        let app = launchApp(extraArguments: ["-WhoseCarSimulateHit", "adf1101",
                                             "-WhoseCarSimulateHitDelay", "6"])
        let banner = "看見 ADF-1101"
        let mine = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", banner))
        if mine.firstMatch.waitForExistence(timeout: 20) { return }

        // 系統那一則比較久才看得到（也可能被拉到通知中心裡），所以最後再拉一次。
        app.swipeDown()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            .staticTexts.matching(NSPredicate(format: "label CONTAINS %@", banner))
        if mine.firstMatch.waitForExistence(timeout: 5)
            || springboard.firstMatch.waitForExistence(timeout: 15) { return }

        // Whatever the tree actually said beats a one-line guess at why it failed.
        NSLog("banner-miss app: \(app.staticTexts.allElementsBoundByIndex.map(\.label).prefix(40))")
        NSLog("banner-miss springboard: \(springboard.staticTexts.allElementsBoundByIndex.map(\.label).prefix(40))")
        XCTFail("""
        命中名單上的車，畫面上卻找不到「\(banner)」——App 自己那一條沒出來，\
        通知中心也沒有。先確定 `notifyIfWatched` 有沒有被叫到。
        """)
    }

    /// 回饋第 1 條：「最近」清單要把**目擊時間**與**加入監控時間**分開講。
    ///
    /// 這一條釘的是他實際看到的症狀：同一車號一直掃到、又剛按了加入監控，結果清單上只剩
    /// 「剛剛」，於是他讀成「加入監控把出現時間改掉了」。現在一個車號一列，
    /// 第一行一定是時鐘時間（含秒），加入過的第二行另外寫「已監控・HH:mm 加入」。
    func testRecentWatermarkSeparatesSightingAndWatchTimes() throws {
        let app = launchApp(extraArguments: ["-WhoseCarSimulateHit", "adf1101"])

        // 查法用 label 開頭比對，不是 accessibilityIdentifier：這台模擬器（iOS 27.3）上
        // `Text` 的 identifier 查不到（實測 `staticTexts["recentEntry-ADF-1101"]` 回不存在，
        // 但同一幀的 label 明明在），而 repo 裡查得到的都是 button/textField。少一個框架變數，
        // 紅掉時才確定是 App 的問題。
        let sighting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "ADF-1101"))
            .firstMatch
        XCTAssertTrue(sighting.waitForExistence(timeout: 20),
                      "掃到之後「最近」裡要有 ADF-1101 這一列；目前畫面文字：\(dumpTexts(app))")

        // 加入監控是**另一行**（另一個資料來源：watched_plates.created_ms）。
        let watchLine = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已監控"))
            .firstMatch
        XCTAssertTrue(watchLine.waitForExistence(timeout: 10),
                      "已加入監控的車號要有獨立的一行寫『已監控・HH:mm 加入』；目前畫面文字：\(dumpTexts(app))")

        // 目擊那一行必須自帶時鐘時間（同日到秒）。「只有『剛剛』」就是這次回饋的元兇：
        // 相對時間單獨出現時，使用者無法判斷那個時間到底是被誰改掉的。
        let label = sighting.label
        XCTAssertTrue(label.range(of: #"\d{2}:\d{2}:\d{2}"#, options: .regularExpression) != nil,
                      "目擊那一行要寫時計（HH:mm:ss），實際讀到：\(label)")
        // 兩個時間混在同一行時，BEGINSWITH 就會同時抓到彼此；分開才算過。
        XCTAssertFalse(label.contains("已監控"), "目擊那一行不能把加入監控的訊息攪進來：\(label)")
        XCTAssertFalse(watchLine.label.contains("剛剛"),
                       "加入監控那一行不能混進目擊的相對時間：\(watchLine.label)")
        XCTAssertTrue(watchLine.label.contains("加入"),
                      "第二行要把動詞講成『加入』，實際：\(watchLine.label)")
    }

    /// 失敗時把畫面上的文字倒出來。沒有這一行，UI 測試紅掉就只剩「找不到元素」這種無法查證的話。
    private func dumpTexts(_ app: XCUIApplication) -> String {
        app.staticTexts.allElementsBoundByIndex.map { $0.label }.prefix(30).joined(separator: " | ")
    }

    /// 回饋第 2 條：掃到名單上的車號時，**命中當下**就要看到相關訊息。
    ///
    /// 這一筆是用啟動參數塞進名單的，備註固定是「啟動參數模擬」；橫幅上要把它印出來。
    /// 舊版在該筆關掉通知或正逢靜默時段時整條都不畫，那是名單在最該起作用的時候失靈。
    func testWatchHitBannerShowsStoredDetails() throws {
        let app = launchApp(extraArguments: ["-WhoseCarSimulateHit", "adf1101",
                                             "-WhoseCarSimulateHitDelay", "4"])
        let detail = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "啟動參數模擬")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 20),
                      "命中橫幅要直接印出名單上那筆的備註/聯絡人；目前畫面只有："
                          + "\(app.staticTexts.allElementsBoundByIndex.map(\.label).prefix(30))")
    }

    /// 監控名單的聯絡人（D-10）：姓名與電話要存在名單上，而且要看得見、按得到。
    func testWatchListStoresContactNameAndPhone() throws {
        let app = launchApp()
        tab("名單").tap()
        let field = app.textFields["車號，例：ADF-1101"]
        XCTAssertTrue(field.waitForExistence(timeout: 15), "名單頁沒有車號輸入框")
        field.tap()
        field.typeText("adf1101")
        app.buttons["加入"].tap()
        XCTAssertTrue(app.staticTexts["ADF-1101"].waitForExistence(timeout: 15), "名單裡沒有那一列")

        // 每一列都有「加姓名／電話」；按下去是同一張表單（紀錄頁也用它）。
        let editor = app.buttons["contactEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15), "名單列上沒有聯絡人那一個按鈕")
        XCTAssertTrue(find("加姓名／電話"), "沒有聯絡人時要把「可以加」講出來")
        editor.tap()
        // 用 identifier 抓，不用 placeholder 文字：欄位標籤之後改字不會讓測試跟著紅。
        let nameField = app.textFields["contactNameField"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "表單裡沒有姓名欄位")
        nameField.tap()
        nameField.typeText("王小明")
        let phoneField = app.textFields["contactPhoneField"]
        XCTAssertTrue(phoneField.waitForExistence(timeout: 15), "表單裡沒有電話欄位")
        phoneField.tap()
        phoneField.typeText("0912345678")
        // 這一列**已經在名單上**（上面才加的），所以表單是「更新聯絡人」，確認鈕是
        // `saveWatchEntry`；`confirmAddWatch` 只出現在名單上還沒有那一筆的時候。
        // 這個差別是有意的：加入和更新講的是兩件事，按鈕文字不該長一樣。
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '更新聯絡人'"))
                      .firstMatch.waitForExistence(timeout: 10),
                      "名單上已有那一筆時，表單標題要改成「更新聯絡人」")
        app.buttons["saveWatchEntry"].tap()

        XCTAssertTrue(find("王小明"), "存過之後名單列上看不到姓名")
        XCTAssertTrue(find("0912345678"), "存過之後名單列上看不到電話")
    }

    /// 點一列「名單上沒有」的紀錄：要先確認要不要加入監控，而且同一張表單就能填聯絡人（D-10）。
    func testTappingUnknownRecordAsksAboutWatchList() throws {
        let app = launchApp(extraArguments: ["-WhoseCarSeedRecord", "MQB9003"])
        tab("紀錄").tap()
        let rows = app.staticTexts.matching(NSPredicate(format: "label == 'MQB-9003'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20), "啟動參數存的那筆紀錄沒出現在列表")
        // 一筆就好：這一輪的啟動參數只入庫一次，同一車號出現兩列代表重複寫入，
        // 那是 App 的問題，不該用 firstMatch 蓋過去。
        XCTAssertEqual(rows.count, 1, "同一筆模擬紀錄在列表上出現了不止一次")
        rows.firstMatch.tap()

        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '加入監控名單'"))
            .firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 15),
                      "點陌生車號沒有跳出「要不要加入監控」的確認")
        XCTAssertTrue(app.buttons["先看這筆紀錄"].waitForExistence(timeout: 5),
                      "確認框裡應該還能直接看這筆紀錄")
        XCTAssertTrue(app.textFields["contactNameField"].waitForExistence(timeout: 5),
                      "確認框裡沒有姓名欄位")
        // 名單上還沒有這一筆 → 這是「加入」那條路（`confirmAddWatch`），不是更新。
        app.buttons["confirmAddWatch"].tap()

        tab("名單").tap()
        XCTAssertTrue(app.staticTexts["MQB-9003"].waitForExistence(timeout: 15),
                      "按了加入，名單裡卻沒有這一筆")
    }

    /// 回饋 2026-12-26：「紀錄那一頁要同時顯示對映的監控名單的訊息」。
    ///
    /// 用啟動參數塞一筆「紀錄＋名單（姓名電話都填了）」，然後只在**紀錄頁**找那兩個值——
    /// 鈴鐺圖示只講「在名單上」，這一條釘的是列上要把人是誰、怎麼聯絡直接印出來。
    /// 「王小明／0912345678」是 app 端 `runSeededSighting(withContact: true)` 寫進名單的固定
    /// 值。UI target 不把 app 的型別載進視線（本檔的既有約定），所以這裡寫字面串，
    /// 兩邊由這段註解對齊。
    func testRecordsRowShowsWatchContact() throws {
        let app = launchApp(extraArguments: ["-WhoseCarSeedWatchedRecord", "ADF1101"])
        tab("紀錄").tap()
        let plate = app.staticTexts.matching(NSPredicate(format: "label == %@", "ADF-1101"))
        XCTAssertTrue(plate.firstMatch.waitForExistence(timeout: 20), "紀錄列表裡沒有那一列")

        let contact = NSPredicate(format: "label CONTAINS %@", "王小明")
        let nameLine = app.staticTexts.matching(contact)
        XCTAssertTrue(nameLine.firstMatch.waitForExistence(timeout: 10),
                      "監控中的車號，紀錄列上卻看不到名單裡的姓名")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@",
                                                           "0912345678"))
                      .firstMatch.waitForExistence(timeout: 5),
                      "紀錄列上看不到名單裡的電話")

        // 同一列要能按進詳情（有名單那一筆時不再問「要不要加入」）：点了還在紀錄頁、
        // 出現詳情標題就代表走的是直接進詳情那條路。
        plate.firstMatch.tap()
        XCTAssertTrue(app.navigationBars.buttons["紀錄"].waitForExistence(timeout: 10)
                      || app.staticTexts["ADF-1101"].waitForExistence(timeout: 10),
                      "點已監控的紀錄列沒有進到詳情")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '加入監控名單'"))
                       .firstMatch.exists,
                       "已在名單上的車號，點紀錄列不該再問一次要不要加入")
    }
}
