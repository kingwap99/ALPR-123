// 掃描頁（規格 §8）。狀態一定要用文字講清楚，因為「何時算一筆」是自動快門模式最大的不信任來源。
import AVFoundation
import SwiftUI
import WhoseCarKit

struct ScannerView: View {
    @Bindable var model: ScanViewModel

    /// `$model.settings.x` cannot be projected: `settings` is a `let` on the view model, so
    /// SwiftUI has no writable key path to build. Bind straight through the `AppSettings`
    /// instance (which is `@Observable`) instead.
    private func setting<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0 })
    }

    var body: some View {
        NavigationStack {
            ZStack {
                CameraPreview(session: model.camera.session)
                    .ignoresSafeArea()

                // 疊層要和取景層量到同一個尺寸：少了 `.ignoresSafeArea()`，GeometryReader 量的
                // 是導航列以下那塊（390x760 對上取景層的 390x844），aspect-fill 的比例就差了
                // 1.078 倍，於是每一個框都比車牌小一成、還整個往下滑一個導航列的高度。
                // 這是使用者截圖裡那個「框沒框到車牌」的一半原因（WhoseCarKit 的
                // `ViewportMapping` 測試把數字固定住）。
                OverlayBoxesView(boxes: model.overlayBoxes, frameSize: model.frameSize,
                                 debugRawBoxes: model.settings.showAllBoxes)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                VStack(spacing: 0) {
                    // 上半部只有「會變高」更新的東西：狀態膠囊、hit 橫幅（含聯絡人／備註）、
                    // 最近 5 筆。整個包進 ScrollView 是為了讓這一區在空間不足時**自行容納**，
                    // 而不是把下面的功能鍵群推出螢幕——回饋 2026-12-27（iPhone XS）：
                    // 「下方的功能按鈕會消失」。舊版把功能鍵群和這些資訊塞在同一條沒有防線
                    // 的 VStack 裡，資訊一長高，下面整排就跟著被推出安全區。
                    // 內容少時它浮在頂部，內容多時自己捲動，功能鍵群不會跟著被推。
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 0) {
                            PhaseChip(phase: model.phase, sharpness: model.lastSharpness)
                                .padding(.top, 8)
                            // 名單命中：畫面自己講（§8.3）。放最上面是因為掃描時眼睛在取景框中間，
                            // 這一條既不會被手擋住，也不會蓋住正在對準的車牌。
                            if let hit = model.watchHit {
                                WatchHitBanner(hit: hit)
                                    .padding(.horizontal, 12)
                            }
                            // §8.1「最近 5 筆」：讓人在按快門前後都看得到剛存了什麼，
                            // 不用跳到紀錄頁再跳回來（那是會讓人不願用這個功能的那種摩擦）。
                            RecentWatermark(entries: model.recentEntries())
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)

                    // 下半部是功能鍵群：鎖定列、狀態、快門。這一段必須**獨立於上區的長度**，
                    // 所以放在 ScrollView 之外、直接釘在底部。小螢幕、放大字級、命中橫幅
                    // 帶長備註都會讓資訊變高——代價只該由上面的資訊區吸收。
                    if let lock = model.lastLock {
                        LockToast(lock: lock, canRevoke: lock.revocableUntil > Date()) {
                            Task { await model.revokeLastLock() }
                        }
                    }
                    if let message = model.statusMessage {
                        Text(message)
                            .font(.footnote).foregroundStyle(.white)
                            .padding(8).background(.ultraThinMaterial, in: Capsule())
                    }
                    HStack {
                        Button {
                            Task { await model.shutter() }
                        } label: {
                            Image(systemName: "camera.circle.fill").font(.system(size: 68))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                        }
                        .accessibilityLabel("快門：跳過投票直接辨識")
                    }
                    .padding(.bottom, 18)
                }
            }
            .navigationTitle("誰的車")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("顯示所有文字框", isOn: setting(\.showAllBoxes))
                        Toggle("掃描用 .fast", isOn: setting(\.fastScan))
                            .onChange(of: model.settings.fastScan) { _, _ in model.applyEnginePreference() }
                    } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .task { await model.start() }
            .onDisappear { model.stop() }
        }
    }
}

struct PhaseChip: View {
    let phase: ScanPhase
    let sharpness: Double

    var body: some View {
        Text(text)
            .font(.callout.monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(color.opacity(0.85), in: Capsule())
    }

    private var text: String {
        switch phase {
        case .searching: return "搜尋車牌中…"
        case .aligning(let reason):
            switch reason {
            case .tooSmall: return "太遠，靠近一點"
            case .tooBlurry: return "對不上焦（清晰度 \(Int(sharpness * 100))%）"
            case .lowConfidence: return "再穩一下，信心度不足"
            }
        case .reading(let accepted, let needed): return "辨識中 \(accepted)/\(needed)"
        }
    }

    private var color: Color {
        switch phase {
        case .searching: return .gray
        case .aligning: return .orange
        case .reading: return .blue
        }
    }
}

/// 掃描頁左上角的最近幾筆。空的時候整塊不畫 —— 蓋著取景框的「尚無紀錄」是純干擾。
struct RecentWatermark: View {
    /// 一個車號一列；同一車號的多筆目擊已經在 Kit 裡折疊過了。
    let entries: [RecentEntry]

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("最近").font(.caption2).foregroundStyle(.white.opacity(0.7))
                ForEach(entries) { entry in
                    // 兩個時間分開兩行講（回饋第 1 條）：第一行是目擊（events），
                    // 第二行是加入監控（watched_plates）。擠在同一行時使用者會讀成「時間自己會跳」。
                    VStack(alignment: .leading, spacing: 1) {
                        Text(PlateCard.sightingText(entry))
                            .font(.caption.monospaced()).foregroundStyle(.white)
                            .lineLimit(1)
                            // identifier 一定要掛在 `Text` 上：VStack 本身不是 accessibility
                            // element，掛在容器上的識別字 XCUITest 查不到（實測 2026-12-25）。
                            .accessibilityIdentifier("recentEntry-\(entry.plate)")
                        if let watch = PlateCard.watchText(entry) {
                            Text(watch)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.white.opacity(0.75))
                                .accessibilityIdentifier("recentWatchLine-\(entry.plate)")
                        }
                    }
                }
            }
            .padding(8)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .accessibilityIdentifier("recentWatermark")
        }
    }
}

/// 名單命中時畫面自己講的那一條（§8.3、D-10）。
///
/// 為什麼不是只靠系統橫幅：那個權限在系統那邊、App 改不了，而被拒絕時 `add()` 還是會成功，
/// 於是用戶看到的是「掃到了但沒反應」——使用者的回饋裡就回報成「完全無法偵測到車牌」。
/// 這一條不靠任何權限，所以它一定要出現；有聯絡人時順手把「打給他」也放上來，
/// 因為那正是「誰的車」這支 App 的最後一步。
struct WatchHitBanner: View {
    let hit: ScanViewModel.WatchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "bell.badge.fill")
                Text(hit.title).font(.headline.monospaced())
            }
            Text(hit.body)
                .font(.caption).opacity(0.92)
                .fixedSize(horizontal: false, vertical: true)
            if let name = hit.name, !name.isEmpty {
                Text(name).font(.caption.bold())
            }
            if let phone = hit.phone, !phone.isEmpty {
                PhoneLink(phone: phone).font(.caption.bold())
                    .accessibilityIdentifier("hitPhoneLink")
            }
            if let note = hit.note, !note.isEmpty {
                Text("備註：\(note)").font(.caption2).opacity(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if hit.muted, let reason = hit.mutedReason {
                // 「為什麼沒響」一定要講出來，不然這一列看起來就像沒反應。
                Label(reason, systemImage: "bell.slash").font(.caption2).opacity(0.8)
                    .accessibilityIdentifier("hitMutedReason")
            }
        }
        .foregroundStyle(.white)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("watchHitBanner")
    }
}

struct OverlayBoxesView: View {
    let boxes: [ScanViewModel.OverlayBox]
    /// Pixel size of the sample buffer the boxes came from.  Hardcoding 1280x720 silently
    /// misplaces every box the moment the session picks another size (and it made the boxes
    /// look ~2% off even at 720p, because the old constant said 1264).
    var frameSize: CGSize = CGSize(width: 1280, height: 720)
    /// 「顯示所有文字框」：被拒絕的候選畫 Vision 原始的文字框，不畫放大後的車牌框。
    /// 除錯時要看到的是「引擎實際讀了哪一條線」，我們的校正不該混進那個畫面裡。
    var debugRawBoxes: Bool = false

    var body: some View {
        GeometryReader { proxy in
            // The preview layer is aspect-fill; `ViewportMapping` is the same math, in one place,
            // with the measured safe-area bug turned into a test.
            let map = ViewportMapping.aspectFill(frameSize: frameSize, into: proxy.size)
            ForEach(boxes) { box in
                BoxView(box: box,
                        rect: map.project(debugRawBoxes && !(box.accepted || box.tooFar)
                                          ? box.rawRect : box.rect))
            }
        }
    }

    /// One candidate: the rectangle, and its label **outside** the box.
    ///
    /// The label used to sit inside at the top-left corner, so any box narrower than the text
    /// wrapped it — `DL-7068` became two lines, and the user read that as a broken frame
    /// ("文字框的比例怪怪的", 2026-12-25 截圖). Above the plate is where it goes now: it names the
    /// box it touches, and it never covers the plate being aimed at. When the plate is against
    /// the top of the view, it flips below.
    private struct BoxView: View {
        let box: ScanViewModel.OverlayBox
        let rect: CGRect

        var body: some View {
            // The label goes outside the box, on whichever side has room (see the comment above).
            // `alignmentGuide` is what moves it fully clear of the border: without it the label's
            // own top edge is aligned to the box, i.e. it would still sit on top of the plate.
            Group {
                // 翻邊的高度必須是「標註真的有多高」。有聯絡人那行時標註是 36pt 而不是 20pt，
                // 還拿 20 去判斷，車牌貼著畫面上緣時會選 .above、第二行直接裁出螢幕外
                // （IMG_8342 綠框 y=57px 就是這種位置）。
                switch OverlayLabel.edge(for: rect,
                                         labelHeight: OverlayLabel.labelHeight(withDetail: box.contact != nil)) {
                case .above:
                    outline.overlay(alignment: .topLeading) {
                        label.alignmentGuide(.top) { $0[.bottom] }
                    }
                case .below:
                    outline.overlay(alignment: .bottomLeading) {
                        label.alignmentGuide(.bottom) { $0[.top] }
                    }
                }
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .accessibilityHidden(true)
        }

        /// Accepted reads get a heavier line: on a moving phone that is the only "this one counted"
        /// signal before the toast appears.
        private var tint: Color {
            if box.accepted { return .green }
            return box.tooFar ? .orange : .yellow
        }

        private var outline: some View {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(tint, lineWidth: box.accepted ? 3 : 1.5)
        }

        /// `fixedSize` is the no-wrap half of the fix: without it the label is proposed the box's
        /// own width, so a narrow box truncates a correct read to `DL-…`.
        ///
        /// 監控中的車牌在這個標註裡多一行聯絡人（`姓名・電話・備註`）。回饋 2026-12-26
        /// 「文字框如果是監控中的車牌，要同時顯示相關訊息」——命中橫幅 6 秒收起來之後，框上這行
        /// 是掃描頁唯一還說得出「這是誰的車」的地方。車號行維持 monospaced（逐字對位），姓名
        /// 用系統字體（中文逐字等寬沒有意義，反而更難讀）。
        private var label: some View {
            VStack(alignment: .leading, spacing: 1) {
                Text(OverlayLabel.text(box.label))
                    .font(.caption2.monospaced())
                if let contact = box.contact {
                    Text(contact)
                        .font(.caption2)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(tint.opacity(box.accepted ? 0.95 : 0.7),
                        in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
        }
    }
}

struct LockToast: View {
    let lock: ScanViewModel.LockedInfo
    let canRevoke: Bool
    let revoke: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(lock.plate).font(.title3.bold().monospaced())
                Text("\(lock.kindLabel)　信心度 \(Int(lock.confidence * 100))%")
                    .font(.caption).foregroundStyle(.secondary)
                // 命中監控車號時，人要在鎖定這一刻就出現（回饋第 2 條），
                // 不是要再去按通知、或切到名單頁用眼睛比對。
                if let contact = lock.contact {
                    Text(contact)
                        .font(.caption.bold())
                        .foregroundStyle(.tint)
                        .lineLimit(2)
                        .accessibilityIdentifier("lockContact")
                }
            }
            Spacer()
            if canRevoke {
                Button("撤銷", action: revoke).buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as? AVCaptureVideoPreviewLayer ?? AVCaptureVideoPreviewLayer()
        }
    }
}
