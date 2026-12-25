// 監控名單頁（規格 §8.3，P0 #5）：車號 → 是否通知／靜默時段。
//
// The page prints *why* a plate would not ring (WatchDecision.Reason).  A quiet window that
// swallows a notification with no explanation is indistinguishable from a broken app, and the
// user cannot tell whether to trust the feature.
//
// Every row also carries 姓名／電話 (D-10).  A watch list that ends at a phone number you have to
// remember is a list people stop using, so the contact sits on the row — visible without opening
// anything — and the number is a real `tel:` link.
import SwiftUI
import WhoseCarKit

struct WatchedView: View {
    @Bindable var model: ScanViewModel
    @State private var entries: [WatchedPlate] = []
    @State private var draft = ""
    @State private var noteDraft = ""
    @State private var error: String?
    @State private var status = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            TextField("車號，例：ADF-1101", text: $draft)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.characters)
                                .font(.body.monospaced())
                            Button("加入") { add() }.buttonStyle(.borderedProminent)
                                .disabled(PlateGrammar.canonical(draft) == nil)
                        }
                        TextField("備註（可留空）", text: $noteDraft)
                        if let error { Text(error).font(.caption).foregroundStyle(.red) }
                        else if !draft.isEmpty, let canonical = PlateGrammar.canonical(draft) {
                            Text("會存成 \(canonical)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("加入監控")
                } footer: {
                    Text("命中時發本地通知；汽車 ABC-1234／AB-1234、機車 1234-ABC／A12-3456 都可以。"
                         + "姓名與電話加在每一列上，方便連繫。\n\(status)")
                        .font(.caption)
                }

                Section("名單（\(entries.count)）") {
                    if entries.isEmpty {
                        ContentUnavailableView("還沒有監控的車號", systemImage: "bell.slash",
                                               description: Text("從這裡輸入，或在紀錄頁按「加入監控」"))
                    }
                    ForEach(entries) { entry in
                        Row(model: model, entry: entry, changed: reload)
                    }
                    .onDelete(perform: remove)
                }
            }
            .navigationTitle("監控名單")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await model.refreshNotificationStatus() } }
                        label: { Image(systemName: "bell.badge") }
                }
            }
            .task { await reload() }
            .refreshable { await reload() }
        }
    }

    private func add() {
        error = nil
        Task {
            if let problem = await model.watch(plate: draft, note: noteDraft.isEmpty ? nil : noteDraft) {
                error = problem
            } else {
                draft = ""
                noteDraft = ""
            }
            await reload()
        }
    }

    private func remove(at offsets: IndexSet) {
        for index in offsets {
            let plate = entries[index].plate
            Task { await model.unwatch(plate: plate); await reload() }
        }
    }

    private func reload() async {
        entries = await model.watchedPlates()
        // 目擊時間來自 records；這一頁自己不會新增紀錄，所以一定要主動重讀，
        // 否則從掃描頁切過來時看到的是上一次進頁的舊時間。
        await model.reloadRecords()
        await model.refreshNotificationStatus()
        status = "通知權限：\(model.notificationStatusText)"
    }

    private struct Row: View {
        let model: ScanViewModel
        let entry: WatchedPlate
        let changed: () async -> Void

        @State private var decision: WatchDecision?
        // `DatePicker` with `.hourAndMinute` binds to `Date`, not to minutes, so the row keeps
        // `Date` and converts at the two edges.  Minutes are what the kit and SQLite store.
        @State private var editor = false
        @State private var showQuiet = false
        @State private var start = WatchedView.date(minutes: 23 * 60)
        @State private var end = WatchedView.date(minutes: 7 * 60)

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(entry.plate).font(.headline.monospaced())
                    if let note = entry.note, !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Toggle("通知", isOn: notifyBinding)
                        .labelsHidden()
                }
                timeLine
                contactLine
                Toggle("靜默時段", isOn: $showQuiet)
                    .onChange(of: showQuiet) { _, on in commit(quiet: on) }
                if showQuiet {
                    DatePicker("開始", selection: $start, displayedComponents: .hourAndMinute)
                        .onChange(of: start) { _, _ in commit(quiet: true) }
                    DatePicker("結束", selection: $end, displayedComponents: .hourAndMinute)
                        .onChange(of: end) { _, _ in commit(quiet: true) }
                    Text("跨午夜也可以（例 23:00–07:00 只在睡覺時不響）")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let decision {
                    Label(decisionText(decision), systemImage: decision.shouldNotify ? "bell.badge" : "bell.slash")
                        .font(.caption)
                        .foregroundStyle(decision.shouldNotify ? .green : .secondary)
                }
            }
            .padding(.vertical, 2)
            .task {
                // Seed the wheels from the stored row; a row that has no quiet window keeps
                // the default 23:00–07:00 as a starting point, not as an applied rule.
                if let start = entry.quietStartMinute, let end = entry.quietEndMinute {
                    showQuiet = true
                    self.start = WatchedView.date(minutes: start)
                    self.end = WatchedView.date(minutes: end)
                }
                await refresh()
            }
        }

        /// 兩個時間分開攤開（2026-12-25 回饋第 1 條）。
        ///
        /// 真機資料庫裡 `DL-7068` 有 9 筆目擊，掃描在別的分頁也照樣在跑，所以名單上那一列的
        /// 時間會一直自己跳；他按了「加入監控」剛好和一次新目擊撞在一起，讀起來就成了
        /// 「加入監控把我的出現時間改掉了」。這兩個數字其實來自不同的表：目擊是 `events`，
        /// 加入時間是 `watched_plates.created_ms`（`PlateStore.watch` 的 UPDATE 刻意不碰它）。
        /// 所以這裡一個用「同日到大秒的時鐘時間」、一個用「日期＋時分」，格式不一樣就不可能看錯。
        @ViewBuilder private var timeLine: some View {
            HStack(spacing: 12) {
                if let hit = model.sightingSummary(for: entry.plate) {
                    Label("目擊 \(PlateCard.clock(hit.time))\u{30FB}共 \(hit.count) 次",
                          systemImage: "viewfinder")
                        .foregroundStyle(.primary)
                } else {
                    Label("還沒有掃到過", systemImage: "viewfinder")
                }
                Label("加入監控 \(WatchedView.dayText(entry.created))", systemImage: "bell.badge")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityIdentifier("watchTimes-\(entry.plate)")
        }

        /// 聯絡人那一列。姓名與電話**直接顯示**，不用點進去：這張名單的使用場景是站在車位前
        /// 當場要看、要撥，不是回家慢慢翻。
        @ViewBuilder private var contactLine: some View {
            HStack(spacing: 8) {
                Button { editor = true } label: {
                    Label(summary, systemImage: entry.name == nil && entry.phone == nil
                          ? "person.crop.circle.badge.plus" : "person.crop.circle")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("contactEditor")
                Spacer()
                if let phone = entry.phone {
                    PhoneLink(phone: phone).font(.callout)
                }
            }
            .sheet(isPresented: $editor) {
                WatchPlateSheet(plate: entry.plate, existing: entry, model: model,
                                onChange: { Task { await changed() } })
            }
        }

        /// 沒有聯絡人時要把「可以加」講出來，否則那個按鈕看起來像一列壞掉的空白。
        private var summary: String {
            var parts: [String] = []
            if let name = entry.name { parts.append(name) }
            if let phone = entry.phone { parts.append(phone) }
            return parts.isEmpty ? "加姓名／電話" : parts.joined(separator: "　")
        }

        private var notifyBinding: Binding<Bool> {
            Binding(get: { entry.notify }, set: { value in
                Task {
                    _ = await model.watch(plate: entry.plate, note: entry.note, notify: value,
                                          quiet: quietWindow)
                    await changed()
                }
            })
        }

        private var quietWindow: (Int, Int)? {
            guard showQuiet else { return nil }
            return (WatchedView.minutes(start), WatchedView.minutes(end))
        }

        private func commit(quiet: Bool) {
            Task {
                // 姓名/電話這裡不傳＝「維持原值」（見 `ScanViewModel.watch`）。靜默時段的開關
                // 不該把住戶資料一起抹掉。
                _ = await model.watch(plate: entry.plate, note: entry.note, notify: entry.notify,
                                      quiet: quiet ? quietWindow : nil)
                await changed()
            }
        }

        private func refresh() async {
            decision = await model.watchDecision(plate: entry.plate)
        }

        private func decisionText(_ decision: WatchDecision) -> String {
            switch decision.reason {
            case .notify: return "現在會通知"
            case .globallyOff: return "設定頁的通知開關是關的"
            case .mutedByPlate: return "這塊牌的通知被關掉"
            case .notWatched: return "名單裡找不到這塊牌（車號格式不對？）"
            case .quiet(let start, let end):
                return "靜默中 \(WatchedView.minutesText(start))–\(WatchedView.minutesText(end))"
            }
        }
    }

    /// 加入監控的時間用「日期＋時分」：它幾乎一定是以前的事，只給時分會讓人以為是今天。
    static func dayText(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy/MM/dd HH:mm"
        return format.string(from: date)
    }

    static func minutesText(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    static func date(minutes: Int) -> Date {
        var components = DateComponents()
        components.hour = min(23, max(0, minutes / 60))
        components.minute = min(59, max(0, minutes % 60))
        return Calendar.current.date(from: components) ?? Date()
    }

    static func minutes(_ date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}
