// 詳情頁（規格 §8.1–§8.2）：把「憑什麼存這筆」全部攤開，並且讓使用者改得動。
//
// Two things this page exists for beyond display: the manual correction flow (P0 #3) and the
// audit trail (§5).  A wrong plate that cannot be fixed turns one bad OCR into a permanent
// record, and a repaired plate with no explanation trains the user to distrust every number.
import MapKit
import SwiftUI
import WhoseCarKit

struct RecordDetailView: View {
    @Bindable var model: ScanViewModel
    let eventID: Int64

    @State private var event: PlateEvent?
    /// 截圖比對卡（§3 之 4b）。在 `load()` 裡算一次：牌面明暗要讀截圖的像素，
    /// 放 body 會讓每次重繪都碰一次磁碟。
    @State private var card: PlateCardModel?
    @State private var plateDraft = ""
    @State private var noteDraft = ""
    @State private var isEditing = false
    @State private var feedback: String?
    /// 這塊牌在名單上的那一筆（含聯絡人）；nil = 陌生車號。
    @State private var watchedEntry: WatchedPlate?
    @State private var watchEditor = false

    var body: some View {
        Group {
            if let event {
                content(event)
            } else {
                ContentUnavailableView("這張紀錄已經被刪除", systemImage: "questionmark.folder")
            }
        }
        .navigationTitle("紀錄")
                .fullScreenCover(item: $fullPhoto) { photo in
                    FullPhotoViewer(image: photo.image)
                }
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let event {
                    Button {
                        Task {
                            await model.setStarred(event, !event.starred)
                            await load()
                        }
                    } label: {
                        Image(systemName: event.starred ? "star.fill" : "star")
                            .foregroundStyle(event.starred ? .yellow : .secondary)
                    }
                    .accessibilityLabel(event.starred ? "取消標星" : "標星")
                }
            }
        }
    }

    @ViewBuilder private func content(_ event: PlateEvent) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let card {
                    // 牌卡與截圖並排在最上面：這兩個放在一起才是「辨識結果 vs. 實拍」的比對，
                    // 中間隔了任何其他欄位都會讓人比不了。
                    GroupBox("截圖比對卡") {
                        PlateCardView(card: card, footnote: "辨識原文：\(event.plateRaw)")
                            .padding(4)
                    }
                }

                crop
                    .frame(maxWidth: .infinity).frame(height: 180)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))

                // 完整畫面（回饋第 3 條：「紀錄要同時有完整的照片」）。裁切圖答的是「字怎麼讀」，
                // 這一張答的是「那台車當時在哪、旁邊有什麼」——事後要證明位置，只有裁切圖是沒東西可看的。
                GroupBox("完整畫面") {
                    // 這裡是 `content(_ event: PlateEvent)`，參數把可選的 `@State event` 遮蔽掉了，
                    // 所以直接傳值，不要再 flatMap。
                    if let url = model.fullImageURL(for: event),
                       let image = UIImage(contentsOfFile: url.path) {
                        VStack(alignment: .leading, spacing: 4) {
                            Button { fullPhoto = FullPhoto(image: image) } label: {
                                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("fullPhotoButton")
                            HStack {
                                Text("點一下看大圖").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                                    Text("\(size / 1024) KB").font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(4)
                    } else {
                        Text("這一筆是舊版存的，只有車牌裁切圖；從這一版開始，每筆紀錄都會同時留完整畫面。")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("fullPhotoMissing")
                            .padding(4)
                    }
                }

                plateBlock(event)

                // 已經登記過的聯絡人攤在牌卡下面：站在車位前面時要的是「這是誰、電話多少」，
                // 不該再點一層。
                if let entry = watchedEntry, entry.name != nil || entry.phone != nil {
                    GroupBox("監控聯絡人") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let name = entry.name { Label(name, systemImage: "person") }
                            if let phone = entry.phone { PhoneLink(phone: phone) }
                            if let note = entry.note, !note.isEmpty {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                    }
                }

                GroupBox("判讀") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        row("型別", event.kind?.label ?? "未分類")
                        row("原始 OCR", event.plateRaw)
                        row("修補痕跡", repairsText(event))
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
                            coords(event)
                        case .failed:
                            Label("地址補檔失敗，可重試", systemImage: "exclamationmark.markmap")
                            coords(event)
                            Button("重試地址") { Task { await model.backfillAddresses(); await load() } }
                        case .resolved:
                            Label(event.address ?? "—", systemImage: "mappin")
                            coords(event)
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

                noteBlock(event)
                actions(event)

                Text(event.timestamp, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
        }
    }

    /// The plate, plus the correction form.  The draft is validated as the user types so the
    /// only way to press 儲存 is with something the grammar accepts — `PlateStore.update`
    /// checks again, because that is the boundary that actually protects the database.
    @ViewBuilder private func plateBlock(_ event: PlateEvent) -> some View {
        VStack(spacing: 6) {
            if isEditing {
                TextField("ABC-1234", text: $plateDraft)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                Text(plateHint)
                    .font(.caption).foregroundStyle(plateIsLegal ? Color.green : Color.orange)
                HStack {
                    Button("取消") { isEditing = false }
                    Spacer()
                    Button("儲存", action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(!plateIsLegal)
                }
            } else {
                Text(event.plate).font(.system(size: 40, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .center)
                Button("修正車號") {
                    plateDraft = event.plate
                    isEditing = true
                }
                .font(.callout)
            }
            if let feedback {
                Text(feedback).font(.caption).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var plateIsLegal: Bool { PlateGrammar.canonical(plateDraft) != nil }

    private var plateHint: String {
        guard !plateDraft.isEmpty else { return "輸入車號，例：ABC-1234、A12-3456" }
        guard let canonical = PlateGrammar.canonical(plateDraft) else {
            return "目前格式還不像車號（汽車 ABC-1234／AB-1234，機車 1234-ABC／A12-3456）"
        }
        return canonical == plateDraft.uppercased()
            ? "格式正確"
            : "會存成 \(canonical)"
    }

    @ViewBuilder private func noteBlock(_ event: PlateEvent) -> some View {
        GroupBox("備註") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("這台車為什麼要記下來", text: $noteDraft, axis: .vertical)
                    .lineLimit(2...4)
                    .font(.callout)
                HStack {
                    Button("存備註") {
                        Task {
                            feedback = await model.correct(id: event.id, plate: event.plate, note: noteDraft)
                            await load()
                        }
                    }
                    Spacer()
                }
            }
            .padding(4)
        }
    }

    @ViewBuilder private func actions(_ event: PlateEvent) -> some View {
        HStack(spacing: 10) {
            Button { watchEditor = true } label: {
                // Same sheet as the record list, so 姓名/電話 always goes through one form.
                Label(watchedEntry == nil ? "加入監控" : "聯絡人", systemImage: "bell.badge")
            }
            .accessibilityIdentifier("watchEditorButton")
            .sheet(isPresented: $watchEditor) {
                WatchPlateSheet(plate: event.plate, existing: watchedEntry, model: model,
                                onChange: { Task { await load() } })
            }
            ShareLink(item: model.shareText(for: event)) {
                Label("分享這筆", systemImage: "square.and.arrow.up")
            }
            if let url = model.cropURL(for: event) {
                ShareLink(item: url) { Label("截圖", systemImage: "photo") }
            }
        }
        .buttonStyle(.bordered)
    }

    /// 完整畫面的大圖檢視。用 fullScreenCover 是因為詳情頁本身已經在 navigation stack 裡，
    /// 再 push 一層會讓「返回」變成兩下。
    ///
    /// 刻意包一層 `FullPhoto`，不是幫 `UIImage` 加 `Identifiable`：那是 UIKit 型別，對它做
    /// retroactive conformance 會變成全 app 都看得到的全域擴充，日後 SDK 自己提供了 `id`
    /// 就會撞名。包一層結構體同時保證「每一次點擊都是一個新的 item」，大圖才會重新呈現。
    @State private var fullPhoto: FullPhoto?

    @ViewBuilder private var crop: some View {
        if let url = event.flatMap(model.cropURL(for:)), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func coords(_ event: PlateEvent) -> some View {
        if let lat = event.latitude, let lon = event.longitude {
            Text(String(format: "%.5f, %.5f　精度 %@m", lat, lon,
                        event.locationAccuracy.map { String(format: "%.0f", $0) } ?? "?"))
                .font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }

    private func repairsText(_ event: PlateEvent) -> String {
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

    private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private func save() {
        let draft = plateDraft
        Task {
            // `eventID`, not `event?.id`: the row can be deleted while the keyboard is up, and
            // then there is nothing to save into.
            if let problem = await model.correct(id: eventID, plate: draft, note: noteDraft) {
                feedback = problem
            } else {
                feedback = nil
                isEditing = false
            }
            await load()
        }
    }

    private func load() async {
        guard let row = await model.record(id: eventID) else { event = nil; card = nil; return }
        event = row
        card = model.card(for: row)
        if !isEditing { plateDraft = row.plate }
        if noteDraft.isEmpty { noteDraft = row.note ?? "" }
        watchedEntry = await model.watchedEntry(plate: row.plate)
    }
}


/// 全螢幕看完整畫面：雙指放大交給 `UIScrollView`，單指點一下關閉。
/// 這一頁存在的唯一理由是「我要看清那台車停在哪裡」，所以不放任何按鈕遮到圖。
struct FullPhotoViewer: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            ScrollView([.horizontal, .vertical]) {
                Image(uiImage: image).resizable().scaledToFit()
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title).foregroundStyle(.white, .black.opacity(0.5))
            }
            .padding()
            .accessibilityLabel("關閉大圖")
            .accessibilityIdentifier("closeFullPhoto")
        }
    }
}


/// `fullScreenCover(item:)` 要的 Identifiable 載體。
///
/// 為什麼不直接對 `UIImage` 加 conformance：它是 UIKit 的型別，retroactive conformance 是對
/// 整個模組生效的全域改動，日後 SDK 自己提供了 `id` 就會變成含糊引用。包一層結構體同時還修掉
/// 一個實際行為：拿物件辨識度做 id 時，同一張圖第二次點擊不會被當成新的 item，大圖就不會再呈現。
struct FullPhoto: Identifiable {
    let id = UUID()
    let image: UIImage
}
