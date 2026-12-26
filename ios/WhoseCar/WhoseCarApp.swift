// 誰的車 — 手持車牌掃描器（路線 A，本機離線辨識）。
import SwiftUI
import WhoseCarKit

@main
struct WhoseCarApp: App {
    @State private var model: ScanViewModel?
    @State private var startupError: String?

    init() {
        _model = State(initialValue: nil)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let model {
                    RootView(model: model)
                } else {
                    ProgressView("準備中…")
                }
            }
            // `.task` 綁在**不會消失**的那一層。實測踩過的坑：綁在 `ProgressView` 上時，
            // `model = started` 一發生、那個 view 就從樹上消失，SwiftUI 順手把它的 task 取消，
            // 於是 `bootstrap()` 後半段全在已取消的 task 裡跑 —
            // `Task.sleep` 對取消是直接 throws（`try?` 吞掉），`-WhoseCarSimulateHitDelay 6`
            // 變成 0 秒（實測：延遲設 8 秒，3 秒時橫幅已經在畫面上）。
            // 後果不只是測試不穩：命中、權限狀態、之後任何要 await 的開場工作都會被悄悄截斷。
            .task { await bootstrap() }
        }
    }

    private func bootstrap() async {
        guard model == nil else { return }   // `.task` 只能跑一次；重整 view 樹不該再開第二個 store
        do {
            if ScanViewModel.wipeDataRequested {
                // 先清再開：留著舊資料庫的話，UI 測試看到的是上一輪殘留的紀錄，
                // 「點那一列」會同時匹配三筆而紅掉（`StoreLocation.wipeForUITests`）。
                StoreLocation.wipeForUITests()
            }
            let store = try StoreLocation.open()
            let started = ScanViewModel(store: store)
            model = started
            // Before the first frame, not "whenever a screen opens": the rule decides how a hit
            // is shown, and the first hit must already obey it.
            NotificationService.installForegroundPresentation()
            // 命中那一句話要用的是系統的**實際**權限，不是「我們曾經問過」。第一次取決於這一行的
            // 時序：`notifyIfWatched` 可能在使用者進設定頁之前就先跑一次。
            await NotificationService.refreshStatus()
            if let plate = ScanViewModel.simulatedLockPlate {
                // 探測/回歸用：模擬器沒有相機，`shutter()` 走不到 `lastLock = ...`，
                // 這一顆讓「按下快門後鎖定列也在畫面上」的堆疊能被重現。
                // 放在開場最前面：後段的 await 若被取消，這個同步鉤子仍會生效。
                started.presentSimulatedLock(plate: plate, seconds: 30)
            }
            if let plate = ScanViewModel.simulatedHitPlate {
                // The simulated hit is the one moment asking for permission is free: the alert
                // covers a startup screen instead of the viewfinder.  Real launches still ask
                // from the settings page (see `NotificationService.requestAuthorization`).
                _ = await NotificationService.requestAuthorization()
                await started.runSimulatedSighting(rawPlate: plate,
                                             notifyAfter: ScanViewModel.simulatedHitDelaySeconds)
            }
            if let plate = ScanViewModel.seededRecordPlate {
                // 只要紀錄、不要名單：給「點陌生車號時問要不要監控」那條 UI 路徑用。
                await started.runSeededSighting(rawPlate: plate)
            }
            if !ScanViewModel.seededSightings.isEmpty {
                await started.runSeededSightings(ScanViewModel.seededSightings)
            }
            if let plate = ScanViewModel.seededWatchedRecordPlate {
                // 紀錄＋名單（含姓名電話）：給「紀錄列顯示監控聯絡人」那條 UI 路徑用。
                await started.runSeededSighting(rawPlate: plate, withContact: true)
            }
        } catch {
            // A broken database must not look like a camera bug; say which one it is.
            startupError = "無法開啟本機資料庫：\(error.localizedDescription)"
        }
    }
}

struct RootView: View {
    @Bindable var model: ScanViewModel

    var body: some View {
        TabView {
            ScannerView(model: model)
                .tabItem { Label("掃描", systemImage: "viewfinder") }
            RecordsView(model: model)
                .tabItem { Label("紀錄", systemImage: "list.bullet.rectangle") }
            WatchedView(model: model)
                .tabItem { Label("名單", systemImage: "bell.badge") }
            SettingsView(model: model)
                .tabItem { Label("設定", systemImage: "gearshape") }
        }
    }
}
