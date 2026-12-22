// 紀錄頁：誰的車 + 在哪看到（D-6）。地址沒補起來時要明確顯示「座標已存」，不能空著讓人以為壞了。
import SwiftUI
import WhoseCarKit

struct RecordsView: View {
    @Bindable var model: ScanViewModel
    @State private var query = ""

    var filtered: [PlateEvent] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return model.records }
        let q = query.uppercased()
        return model.records.filter { $0.plate.contains(q) || ($0.address ?? "").contains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if model.records.isEmpty {
                    ContentUnavailableView("還沒有紀錄", systemImage: "viewfinder",
                                           description: Text("到「掃描」頁對準車牌"))
                }
                ForEach(filtered) { event in
                    NavigationLink { RecordDetailView(model: model, event: event) } label: {
                        Row(event: event)
                    }
                }
                .onDelete(perform: delete)
            }
            .searchable(text: $query, prompt: "車號或地段")
            .navigationTitle("紀錄（\(model.records.count)）")
            .refreshable { await model.reloadRecords() }
            .task { await model.backfillAddresses() }
        }
    }

    private func delete(at offsets: IndexSet) {
        let doomed = offsets.map { filtered[$0] }
        Task {
            for event in doomed {
                _ = try? await model.delete(event)
            }
        }
    }

    private struct Row: View {
        let event: PlateEvent

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(event.plate).font(.headline.monospaced())
                    if let kind = event.kind {
                        Text(kind.label).font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Spacer()
                    Text(event.timestamp, style: .time).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Image(systemName: placeIcon)
                        .foregroundStyle(placeColor).font(.caption2)
                    Text(placeText).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text("信心度 \(Int(event.confidenceFused * 100))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }

        private var placeIcon: String {
            switch event.geocodeState {
            case .resolved: "mappin"
            case .pending: "location.circle"
            case .failed: "exclamationmark.markmap"
            case .off: "location.slash"
            }
        }

        private var placeColor: Color {
            switch event.geocodeState {
            case .resolved: .green
            case .pending: .orange
            case .failed: .red
            case .off: .secondary
            }
        }

        private var placeText: String {
            if let address = event.address, !address.isEmpty { return address }
            switch event.geocodeState {
            case .off: return "未存定位"
            case .pending where event.latitude == nil: return "定位中…"
            case .pending: return "座標已存，地址待補"
            case .failed: return String(format: "地址補檔失敗 (%.4f, %.4f)",
                                        event.latitude ?? 0, event.longitude ?? 0)
            case .resolved: return "—"
            }
        }
    }
}
