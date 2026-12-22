// 設定頁。除了掃描參數，這裡也必須把「ONNX 引擎還不能用」的原因講清楚：
// 權重授權未確認（§12.3）＋ ONNX Runtime 沒有官方 iOS 預編譯套件。
import SwiftUI
import WhoseCarKit

struct SettingsView: View {
    @Bindable var model: ScanViewModel
    @State private var onnxStatus = ""
    @State private var confirmWipe = false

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
                    Toggle("自動入庫", isOn: setting(\.autoLockEnabled))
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

                Section("辨識引擎") {
                    LabeledContent("目前使用", value: model.engineName)
                    Text(onnxStatus).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Section("資料") {
                    LabeledContent("紀錄筆數", value: "\(model.records.count)")
                    Button("重掃待補地址", role: .none) { Task { await model.backfillAddresses() } }
                    Button("刪除所有紀錄", role: .destructive) { confirmWipe = true }
                        .confirmationDialog("確定要刪除全部紀錄？本機是唯一的一份。",
                                            isPresented: $confirmWipe, titleVisibility: .visible) {
                        Button("刪除", role: .destructive) { Task { await model.deleteAllRecords() } }
                    }
                }

                Section("關於") {
                    Text("誰的車 0.1.0 — 車牌辨識完全在本機進行，不上传影像。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .task { await model.reloadRecords(); refreshEngineStatus() }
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
