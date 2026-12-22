// 詳情頁：把「憑什麼存這筆」全部攤開（raw text、修補痕跡、三種信心度、投票幀數、定位狀態）。
// 規格 §5 要求修補痕跡可見，這一頁就是那個要求的實作。
import MapKit
import SwiftUI
import WhoseCarKit

struct RecordDetailView: View {
    @Bindable var model: ScanViewModel
    let event: PlateEvent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                crop
                    .frame(maxWidth: .infinity).frame(height: 180)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

                Text(event.plate).font(.system(size: 40, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .center)

                GroupBox("判讀") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        row("型別", event.kind?.label ?? "未分類")
                        row("原始 OCR", event.plateRaw)
                        row("修補痕跡", repairsText)
                        row("引擎", event.engine)
                        row("投票幀數", "\(event.framesVoted)")
                    }
                    .font(.callout)
                    .padding(4)
                }

                GroupBox("信心度") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        row("模型 raw", percent(event.confidenceRaw))
                        row("文法", percent(event.confidenceGram))
                        row("綜合", percent(event.confidenceFused))
                        if let detector = event.detectorScore { row("偵測分", percent(detector)) }
                        else { row("偵測分", "此引擎無偵測器") }
                        if let sharpness = event.sharpness { row("清晰度", percent(sharpness)) }
                        if let width = event.boxWidthPx { row("車牌寬度", "\(width) px") }
                    }
                    .font(.callout)
                    .padding(4)
                }

                GroupBox("地點") {
                    VStack(alignment: .leading, spacing: 8) {
                        switch event.geocodeState {
                        case .off: Label("未存定位（設定可開啟）", systemImage: "location.slash")
                        case .pending where event.latitude == nil:
                            Label("座標尚未取得", systemImage: "location.circle")
                        case .pending:
                            Label("座標已存，地址待補（上網後自動補一次）", systemImage: "location.circle")
                            coords
                        case .failed:
                            Label("地址補檔失敗，可重試", systemImage: "exclamationmark.markmap")
                            coords
                            Button("重試地址") { Task { await model.backfillAddresses() } }
                        case .resolved:
                            Label(event.address ?? "—", systemImage: "mappin")
                            coords
                        }
                    }
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

                if let lat = event.latitude, let lon = event.longitude {
                    Map(initialPosition: .region(MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                        span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)))) {
                        Marker(event.plate, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
                    }
                    .frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 12))
                }

                if let note = event.note, !note.isEmpty {
                    GroupBox("備註") { Text(note).frame(maxWidth: .infinity, alignment: .leading) }
                }

                Text(event.timestamp, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
        }
        .navigationTitle("紀錄")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var crop: some View {
        if let url = ScanViewModel.cropURL(for: event), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var coords: some View {
        if let lat = event.latitude, let lon = event.longitude {
            Text(String(format: "%.5f, %.5f　精度 %@m", lat, lon,
                        event.locationAccuracy.map { String(format: "%.0f", $0) } ?? "?"))
                .font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }

    private var repairsText: String {
        let repairs = RepairTrace.decode(event.repairFrom)
        guard !repairs.isEmpty else { return "未修改" }
        return repairs.map(\.description).joined(separator: "、")
    }

    private func row(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func percent(_ value: Double) -> String { "\\(Int((value * 100).rounded()))%" }
}
