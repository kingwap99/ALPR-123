// 設定頁（規格 §8.4）＋ 診斷區（§8.5）。
//
// Two duties beyond the switches: say what the app is about to delete (retention), and say why
// the ONNX engine is still dark (weights unlicensed §12.3 + no official ONNX Runtime package).
import SwiftUI
import WhoseCarKit

struct SettingsView: View {
    @Bindable var model: ScanViewModel
    @State private var onnxStatus = ""
    @State private var confirmWipe = false
    @State private var exportURL: URL?
    @State private var exportNote = ""
    @State private var prunedNow = ""

    /// See `ScannerView.setting(_:)` — `model.settings` is a `let`, so `$model.settings.x`
    /// has no writable key path.
    private func setting<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0 })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("掃描") {
                    // 「自動入庫」開關拿掉了（D-11）：這支手機的用途就是把看到的車號記下來，
                    // 留一個開關只會讓人在隔天找不到紀錄時先懷疑 app 有沒有壞。
                    Toggle("掃描用 .fast OCR", isOn: setting(\.fastScan))
                        .onChange(of: model.settings.fastScan) { _, _ in model.applyEnginePreference() }
                    Toggle("顯示所有文字框", isOn: setting(\.showAllBoxes))
                    VStack(alignment: .leading) {
                        Text("掃描幀率 \(model.settings.scanFPS, specifier: "%.0f") fps")
                        Slider(value: setting(\.scanFPS), in: 4...15, step: 1)
                            .onChange(of: model.settings.scanFPS) { _, value in
                                model.camera.preferredFPS = value
                            }
                    }
                    VStack(alignment: .leading) {
                        Text("同車號冷卻 \(model.settings.cooldownSeconds, specifier: "%.0f") 秒")
                        Slider(value: setting(\.cooldownSeconds), in: 5...120, step: 5)
                            .onChange(of: model.settings.cooldownSeconds) { _, _ in
                                model.applyPolicy()
                            }
                    }
                }

                Section("地點（D-6）") {
                    Toggle("儲存目擊地點", isOn: setting(\.saveLocation))
                    Text("離線時仍會存座標；地址需要網路，上線後自動補一次。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("監控與通知（P0 #5）") {
                    Toggle("名單命中時通知", isOn: setting(\.notifyWatched))
                    LabeledContent("系統權限", value: model.notificationStatusText)
                    Button("要求通知權限") { Task { await model.requestNotificationAuthorization() } }
                    NavigationLink("管理監控名單") { WatchedView(model: model) }
                }

                Section("保留與匯出") {
                    Picker("保留天數", selection: setting(\.retentionDays)) {
                        Text("永久").tag(0)
                        Text("7 天").tag(7)
                        Text("30 天").tag(30)
                        Text("90 天").tag(90)
                        Text("180 天").tag(180)
                        Text("365 天").tag(365)
                    }
                    Text(model.settings.retentionDays == 0
                         ? "永久：不會自動刪。"
                         : "超過 \(model.settings.retentionDays) 天的紀錄在下一次啟動時清掉；**標星的紀錄不會被清**。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("現在清理超過保留天數的紀錄") {
                            Task { prunedNow = "已清掉 \(await model.pruneIfNeeded()) 筆" }
                        }
                    }
                    if !prunedNow.isEmpty { Text(prunedNow).font(.caption).foregroundStyle(.secondary) }
                    HStack(spacing: 12) {
                        Button("匯出 CSV") { Task { await export(.csv) } }
                        Button("匯出 JSON") { Task { await export(.json) } }
                    }
                    if let url = exportURL {
                        ShareLink(item: url) { Label("分享 \(url.lastPathComponent)", systemImage: "square.and.arrow.up") }
                            .font(.caption)
                    }
                    if !exportNote.isEmpty { Text(exportNote).font(.caption).foregroundStyle(.secondary) }
                    LabeledContent("紀錄筆數", value: "\(model.records.count)")
                }

                Section("辨識引擎") {
                    LabeledContent("目前使用", value: model.engineName)
                    Text(onnxStatus).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Section("診斷（§8.5）") {
                    let summary = model.timingSummary
                    LabeledContent("已計時幀數", value: "\(summary.frames)")
                    LabeledContent("OCR p50／p95",
                                   value: summary.frames == 0 ? "—" :
                                    "\(LatencyStats.milliseconds(summary.detectP50)) / \(LatencyStats.milliseconds(summary.detectP95)) ms")
                    LabeledContent("整幀 p50／p95",
                                   value: summary.frames == 0 ? "—" :
                                    "\(LatencyStats.milliseconds(summary.totalP50)) / \(LatencyStats.milliseconds(summary.totalP95)) ms")
                    LabeledContent("引擎最慢一幀",
                                   value: "\(model.engineHealthSnapshot.slowestMs) ms")
                    LabeledContent("連續無框幀數", value: "\(model.engineHealthSnapshot.emptyStreak)")
                    if let error = model.engineHealthSnapshot.lastError {
                        Text("引擎錯誤：\(error)").font(.caption).foregroundStyle(.red)
                    }
                    Text("KPI 門檻（§9）：OCR p95 ≤40 ms、偵測 ≤60 ms。模擬器沒有相機，這一頁要上真機才有意義。")
                        .font(.caption2).foregroundStyle(.secondary)
                }

                Section("資料") {
                    Button("重掃待補地址") { Task { await model.backfillAddresses() } }
                    Button("刪除所有紀錄", role: .destructive) { confirmWipe = true }
                        .confirmationDialog("確定要刪除全部紀錄？本機是唯一的一份。",
                                            isPresented: $confirmWipe, titleVisibility: .visible) {
                        Button("刪除", role: .destructive) { Task { await model.deleteAllRecords() } }
                    }
                }

                Section("關於") {
                    Text("誰的車 0.1.0 — 車牌辨識完全在本機進行，不上傳影像。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("辨識用 Apple Vision（系統內建，不帶第三方模型權重）。P1 的 ONNX 路線等授權結案再上（規格 §12.3）。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .task { await model.reloadRecords(); refreshEngineStatus(); await model.refreshNotificationStatus() }
        }
    }

    private func export(_ format: ScanViewModel.ExportFormat) async {
        exportNote = "準備中…"
        if let url = await model.exportURL(format: format) {
            exportURL = url
            exportNote = "已產生 \(url.lastPathComponent)"
        } else {
            exportURL = nil
            exportNote = "現在沒有可匯出的紀錄"
        }
    }

    private func refreshEngineStatus() {
        let onnx = OnnxPlateEngine()
        switch onnx.availability {
        case .success: onnxStatus = "ONNX 引擎就緒（模型已放置）"
        case .failure(let error): onnxStatus = error.localizedDescription
        }
    }
}
