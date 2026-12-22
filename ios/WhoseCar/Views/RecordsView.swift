// 紀錄頁（規格 §8.2）：誰的車 + 在哪看到（D-6）。
//
// The three geocode states each get their own row treatment because "address not filled in yet"
// must never look like a bug that lost the location.  Filters run through `PlateStore.search`
// so the SQL path is what the user exercises (and what the kit tests cover).
import SwiftUI
import WhoseCarKit

struct RecordsView: View {
    @Bindable var model: ScanViewModel
    @State private var query = ""
    @State private var filter: Filter = .all
    /// The list shown while the store query for `query`/`filter` is in flight.  Keeping it as
    /// view state (instead of deriving from `model.records`) means a keystroke never blanks
    /// the list, which on a long scroll reads like the app deleted things.
    @State private var rows: [PlateEvent] = []
    @State private var reloadTask: Task<Void, Never>?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case car = "汽車"
        case motorcycle = "機車"
        case starred = "標星"
        var id: String { rawValue }

        var kinds: [PlateKind] {
            switch self {
            case .all: return []
            case .car: return [.carNew, .carOld]
            case .motorcycle: return [.motorcycleNew, .motorcycleOld]
            case .starred: return []
            }
        }
        var starredOnly: Bool { self == .starred }
    }

    var body: some View {
        NavigationStack {
            List {
                if rows.isEmpty {
                    ContentUnavailableView(emptyTitle, systemImage: "viewfinder",
                                           description: Text(emptyHint))
                }
                ForEach(rows) { event in
                    NavigationLink { RecordDetailView(model: model, eventID: event.id) } label: {
                        Row(event: event)
                    }
                    .swipeActions(edge: .trailing) {
                        Button {
                            Task { await model.setStarred(event, !event.starred); await reload() }
                        } label: {
                            Label(event.starred ? "取消標星" : "標星",
                                  systemImage: event.starred ? "star.slash" : "star")
                        }
                        .tint(.orange)
                    }
                }
                .onDelete(perform: delete)
            }
            .searchable(text: $query, prompt: "車號或地段")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("過濾", selection: $filter) {
                            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: { Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") }
                }
            }
            .navigationTitle("紀錄（\(rows.count)）")
            .refreshable { await reload() }
            .task { await reload() }
            .onChange(of: query) { _, _ in scheduleReload() }
            .onChange(of: filter) { _, _ in Task { await reload() } }
            .task { await model.backfillAddresses(); await reload() }
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "還沒有紀錄"
        case .car: return "還沒有汽車紀錄"
        case .motorcycle: return "還沒有機車紀錄"
        case .starred: return "還沒有標星紀錄"
        }
    }

    private var emptyHint: String {
        query.isEmpty && filter == .all ? "到「掃描」頁對準車牌" : "換個車號或關掉過濾看看"
    }

    /// Debounce typing.  SQLite on a phone is fast, but re-querying on every keystroke while the
    /// shutter loop is running is free-to-avoid contention.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    private func reload() async {
        rows = await model.records(matching: query, kinds: filter.kinds, starredOnly: filter.starredOnly)
    }

    private func delete(at offsets: IndexSet) {
        let doomed = offsets.map { rows[$0] }
        Task {
            for event in doomed { await model.delete(event) }
            await reload()
        }
    }

    private struct Row: View {
        let event: PlateEvent

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if event.starred {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                    }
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
