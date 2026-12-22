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
                        .task { await bootstrap() }
                }
            }
        }
    }

    private func bootstrap() async {
        do {
            let store = try StoreLocation.open()
            let started = ScanViewModel(store: store)
            model = started
            // Before the first frame, not "whenever a screen opens": the rule decides how a hit
            // is shown, and the first hit must already obey it.
            NotificationService.installForegroundPresentation()
            if let plate = ScanViewModel.simulatedHitPlate {
                // The simulated hit is the one moment asking for permission is free: the alert
                // covers a startup screen instead of the viewfinder.  Real launches still ask
                // from the settings page (see `NotificationService.requestAuthorization`).
                _ = await NotificationService.requestAuthorization()
                await started.runSimulatedSighting(rawPlate: plate,
                                             notifyAfter: ScanViewModel.simulatedHitDelaySeconds)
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
