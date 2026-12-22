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
    private func launchApp() -> XCUIApplication {
        if let app { return app }
        let application = XCUIApplication()
        application.launchArguments += ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW"]
        application.launch()
        app = application
        allowLocationIfNeeded()
        XCTAssertTrue(tab("掃描").waitForExistence(timeout: 30), "啟動後看不到分頁列")
        return application
    }

    private func tab(_ name: String) -> XCUIElement { app.tabBars.buttons[name] }

    /// First launch asks for location.  The alert belongs to Springboard, so without tapping it
    /// through Springboard's own handle every later query fails with a confusing timeout.
    private func allowLocationIfNeeded() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for title in ["使用App期間允許", "允許一次", "允許"] {
            let button = springboard.buttons[title]
            if button.waitForExistence(timeout: 3) {
                button.tap()
                return
            }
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
        XCTAssertTrue(find("自動入庫"), "點設定之後看不到掃描區塊，可能是分頁沒切過去")
        XCTAssertTrue(find("保留天數"), "設定頁少了保留天數（§8.4）")
        for (fragment, why) in [("診斷", "§8.5 診斷區"), ("目前使用", "引擎列"),
                                ("匯出 CSV", "P0 #7 匯出")] {
            XCTAssertTrue(find(fragment), "設定頁少了「\(fragment)」— \(why)")
        }
    }
}
