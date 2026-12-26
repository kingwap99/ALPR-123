// 紀錄頁（規格 §8.2）：誰的車 + 在哪看到（D-6）。
//
// The three geocode states each get their own row treatment because "address not filled in yet"
// must never look like a bug that lost the location.  Filters run through `PlateStore.search`
// so the SQL path is what the user exercises (and what the kit tests cover).
//
// Tapping a row is where D-10 lives: an **unknown** plate asks 要不要加入監控名單 right there, with
// 姓名/電話 in the same sheet.  That is the moment a sighting is worth turning into a contact, and
// making the user find the watch-list page to type it in is how the contact never gets typed.
// Already-watched plates open the detail directly, and every row shows a bell when it is watched —
// two different tap behaviours with no visual difference would read as a broken list.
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
    /// 名單上的車號 → 那一筆的內容。列表要能分辨「這一點會跳詳情、那一點會問要不要監控」，
    /// 而更新時表單要預填既有姓名與電話，所以存整筆而不是只有車號。
    @State private var watched: [String: WatchedPlate] = [:]
    /// 程式化導航：陌生車號要先問一次，所以不能再用 `NavigationLink` 直接過頁。
    @State private var path: [Int64] = []
    /// 非 nil = 正在問「這塊要加入監控嗎」。
    @State private var watchTarget: PlateEvent?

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
        NavigationStack(path: $path) {
            List {
                if rows.isEmpty {
                    ContentUnavailableView(emptyTitle, systemImage: "viewfinder",
                                           description: Text(emptyHint))
                }
                ForEach(rows) { event in
                    Button { select(event) } label: {
                        // 整筆名單傳進去，不是只傳布林：回饋 2026-12-26「紀錄那一頁要同時顯示
                        // 對映的監控名單的訊息」——鈴鐺只講「這車在名單上」，使用者要的是
                        // 「是誰的車、怎麼聯絡」，而那正是這一列按進詳情前最想先看到的。
                        Row(event: event, entry: watched[event.plate])
                    }
                    .buttonStyle(.plain)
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
            .navigationDestination(for: Int64.self) { id in
                RecordDetailView(model: model, eventID: id)
            }
            .sheet(item: $watchTarget) { event in
                WatchPlateSheet(plate: event.plate, existing: watchEntry(for: event.plate),
                                model: model,
                                // 「先看這筆紀錄」：先把問答收掉，再進詳情，兩個動作不會疊在一起。
                                onViewRecord: {
                                    watchTarget = nil
                                    path.append(event.id)
                                },
                                onChange: { Task { await reload() } })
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
        let entries = await model.watchedPlates()
        watched = Dictionary(entries.map { ($0.plate, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// 點一列。已監控 → 直接看詳情；陌生車號 → 當場問要不要加入名單（D-10）。
    private func select(_ event: PlateEvent) {
        if watched[event.plate] != nil {
            path.append(event.id)
        } else {
            watchTarget = event
        }
    }

    private func watchEntry(for plate: String) -> WatchedPlate? { watched[plate] }

    private func delete(at offsets: IndexSet) {
        let doomed = offsets.map { rows[$0] }
        Task {
            for event in doomed { await model.delete(event) }
            await reload()
        }
    }

    private struct Row: View {
        let event: PlateEvent
        /// 名單上的那一筆。nil = 不在名單上，列上不出現聯絡人與鈴鐺；非 nil 時這一列點了
        /// 會直接進詳情（`select` 靠同一個判斷），圖與行為來自同一個來源才不會互相矛盾。
        var entry: WatchedPlate? = nil

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if event.starred {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                    }
                    Text(event.plate).font(.headline.monospaced())
                    if entry != nil {
                        Image(systemName: "bell.badge.fill").foregroundStyle(.tint).font(.caption)
                            .accessibilityLabel("已在監控名單")
                    }
                    if let kind = event.kind {
                        Text(kind.label).font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Spacer()
                    Text(event.timestamp, style: .time).font(.caption).foregroundStyle(.secondary)
                }
                // 聯絡人第二行（姓名・電話・備註）。字串來自 Kit 的 `contactSummary`，和掃描頁
                // 框上那一行同源；列寬有限時讓電話之後的備註被壓掉，所以 lineLimit(1) 加上
                // .truncationMode(.tail)（Text 預設值）就够了，姓名與電話排在前段自然留得住。
                if let entry {
                    Text(entry.contactSummary)
                        .font(.footnote).foregroundStyle(.tint)
                        .lineLimit(1)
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
