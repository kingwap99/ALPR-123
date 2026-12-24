// 端到端：一幀真實圖 → 引擎 → 文法/幾何閘門 → 投票 → SQLite 一列 + 車牌裁切圖。
//
// 這條路徑在 Mac 的 `swift test` 裡測不到（相機層、App target、iOS 版 Vision 都不在），
// 但它正是「按下就有一筆紀錄」的使用者承諾。所以這裡不用假相機：直接把 fixture
// 餵進 `processFrame`，剩下的全都走 App 真正的程式碼。
import CoreVideo
import Foundation
import Testing
import WhoseCarKit
@testable import WhoseCar

@MainActor
struct ScanPipelineTests {
    private static func buffer(_ file: String) throws -> CVPixelBuffer {
        let data = try Data(contentsOf: FixtureBundle.url(file))
        guard let buffer = PixelBufferFactory.decode(data) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return buffer
    }

    private func viewModel() throws -> (ScanViewModel, PlateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try PlateStore(path: dir.appendingPathComponent("events.sqlite").path)
        // A private defaults domain so a previous run's toggles cannot change the outcome.
        let defaults = UserDefaults(suiteName: "whoscar-tests-\(UUID().uuidString)")!
        let model = ScanViewModel(store: store, settings: AppSettings(defaults: defaults))
        return (model, store, dir)
    }

    /// Two clean frames of the same plate must satisfy the 2-vote rule and store one row.
    @Test("同一車牌兩票後入庫，並留下車牌裁切圖與引擎名稱")
    func twoVotesStoreOneRow() async throws {
        let (model, store, dir) = try viewModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 320px plate: above the 120px working-distance gate, and the case where Vision's raw
        // read is `ADFIIOI` — i.e. this test only passes if the repair layer is wired in.
        let frame = try FrameRef(buffer: Self.buffer("01_carNew_ADF1101_320px_clean.jpg"))

        // One frame must never store: two votes are required (spec §6.4).  *Which* frame
        // stores depends on Vision's cold-start latency, measured at 13 ms warm and ~500 ms
        // cold in this very simulator — the latter is longer than the 700 ms vote window, so a
        // fresh process can throw its first vote away.  Loop instead of hard-coding a frame
        // count; the window itself is asserted on pure logic in WhoseCarKit.
        await model.processFrame(frame)
        #expect(model.records.isEmpty, "一票不該入庫")
        var attempts = 0
        while model.records.isEmpty && attempts < 4 {
            await model.processFrame(frame)
            attempts += 1
        }
        #expect(model.records.count == 1, "暖機後兩票該入庫（用了 \(attempts) 幀）")
        #expect(attempts <= 3, "不該超過 1+3 幀還鎖不上：\(attempts)")
        #expect(model.engineHealthSnapshot.frames == attempts + 1,
                "引擎計數要對得上實際呼叫次數")

        let row = try #require(model.records.first)
        #expect(row.plate == "ADF-1101", "入庫車號 \(row.plate)")
        #expect(row.kind == .carNew)
        #expect(row.engine == "vision-fast", "預設引擎已是 .fast（§4.3 實測），實測 \(row.engine)")
        #expect(row.framesVoted >= 2, "入庫至少要湊滿兩票，實測 \(row.framesVoted)")
        // The box width stored (and used by the confidence model) has to be *plate* width.
        // A raw Vision text box here is ~210px; the plate is 320px, so a value under 260 means
        // the calibration got lost somewhere between the engine and the store.
        #expect((row.boxWidthPx ?? 0) >= 260, "boxWidthPx=\(row.boxWidthPx ?? -1) 看起來還是未經校準的文字框")
        #expect(row.repairFrom?.contains("欄位級別") == true, "修補痕跡不見了：\(row.repairFrom ?? "nil")")
        #expect(row.geocodeState == .pending, "沒定位時該是 pending，不是 off")

        // Second plate identity must not duplicate the first row (cooldown) but still shows.
        await model.processFrame(frame)
        #expect(model.records.count == 1)

        // Overlay geometry: the box drawn on screen is the expanded plate rectangle, and its
        // width should track the real plate, not Vision's narrow text line.
        #expect(model.overlayBoxes.contains { $0.accepted && $0.rect.width >= 240 },
                "疊層框看起來沒有放大成車牌：\(model.overlayBoxes.map(\.rect.width))")
        #expect(model.frameSize == CGSize(width: 1_280, height: 720))

        let stored = (try? await store.all(limit: 10)) ?? []
        #expect(stored.count == 1)
        // The stored row, printed: this line is what docs/IOS_APP_SPEC.zh-TW.md §4.4 cites, so
        // the table stays reproducible from the test suite instead of from a deleted probe.
        print("""
        E2E-RECORD plate=\(row.plate) kind=\(row.kind?.rawValue ?? "nil") engine=\(row.engine) \
        boxWidthPx=\(row.boxWidthPx ?? -1) confidenceFused=\(row.confidenceFused) \
        framesVoted=\(row.framesVoted) repairFrom=\(row.repairFrom ?? "nil") \
        geocodeState=\(row.geocodeState.rawValue) image=\(row.imagePath ?? "nil") \
        lat=\(row.latitude.map(String.init(describing:)) ?? "nil")
        """)
    }

    /// §6.1 budgets 6–8 fps for the scan loop.  Measured on the iPhone 17 simulator, same
    /// fixture, over three implementations: ~130 ms/frame while the focus pass went through
    /// `CIContext` on every frame, ~115 ms with the direct whole-frame BGRA walk, and
    /// **p50 ≈28 ms** (p95 ≈34 ms) now that only the plate rectangle is converted.  OCR itself
    /// is ~15 ms of that, which confirms the focus metric — not Vision — was the bottleneck.
    /// A permanent guard beats "it felt smooth on my machine".
    @Test("掃描迴圈每幀成本留在 8 fps 預算內")
    func frameBudget() async throws {
        let (model, _, dir) = try viewModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let frame = try FrameRef(buffer: Self.buffer("00_carNew_ABC1234_380px_clean.jpg"))
        await model.processFrame(frame)          // warm OCR, same as a real session's first frame
        var ms: [Double] = []
        for _ in 0..<10 {
            let started = Date()
            await model.processFrame(frame)
            ms.append(Date().timeIntervalSince(started) * 1_000)
        }
        ms.sort()
        let p50 = ms[ms.count / 2]
        // Printed so the run log carries the number that §4.4 of the spec cites; the assertion
        // below is the guard, this line is the evidence.
        print("FRAME-BUDGET p50=\(p50) ms p95=\(ms[Int(Double(ms.count - 1) * 0.95)]) ms")
        // 8 fps = 125 ms per frame; half of that leaves room for the shutter path and UI.
        // Measured p50 here is ~28 ms, so the gate is not quietly satisfied either.
        #expect(p50 < 60, "每幀 p50 \(p50) ms，8 fps 預算撐不住：\(ms)")
        #expect(model.overlayBoxes.contains { $0.accepted }, "這一幀應該有可用框，否則這個計時沒有意義")
    }

    /// Focus has to be judged on the plate.  Measured (spec §4.2): inside the plate box this
    /// fixture scores 0.76 and the defocused one 0.009; whole-frame they are 0.21 vs 0.001, so
    /// a 0.35 whole-frame gate would refuse every clean frame as "對不上焦".
    @Test("清晰度閘門量在車牌區域：同一張清晰圖，全圖數值會被誤擋")
    func sharpnessIsMeasuredOnThePlate() throws {
        let buffer = try Self.buffer("01_carNew_ADF1101_320px_clean.jpg")
        let gray = try #require(PixelBufferFactory.grayscale(buffer))
        let line = try #require(VisionOCR(level: .fast).lines(in: buffer).first)
        let plate = BoxCalibration.visionFast.plateRect(from: line.box)
        let onPlate = SharpnessEstimator.normalized(gray.gray, width: gray.width, height: gray.height,
                                                   region: plate)
        let whole = SharpnessEstimator.normalized(gray.gray, width: gray.width, height: gray.height)
        let gate = AppSettings().lockPolicy.tuning.minSharpness
        // The gate that shipped before §4.2 was measured on the whole frame.
        let retiredWholeFrameGate = 0.35
        #expect(onPlate >= gate, "車牌區域 \(onPlate) 應該過現行閘門 \(gate)")
        #expect(whole < retiredWholeFrameGate, "全圖 \(whole) 應該低於舊閘門 0.35，否則『必須量在車牌區域』這個論證不存在")
        #expect(onPlate > whole * 2, "車牌區域該比全圖高一個量級以上：\(onPlate) vs \(whole)")

        let blurryBuffer = try Self.buffer("13_carNew_KKE1515_300px_blurry.jpg")
        let blurryGray = try #require(PixelBufferFactory.grayscale(blurryBuffer))
        let blurryLine = VisionOCR(level: .fast).lines(in: blurryBuffer).first?.box
        let blurryOnPlate = SharpnessEstimator.normalized(
            blurryGray.gray, width: blurryGray.width, height: blurryGray.height,
            region: blurryLine.map { BoxCalibration.visionFast.plateRect(from: $0) })
        #expect(blurryOnPlate >= 0 && blurryOnPlate < gate,
                "失焦圖在車牌區域只有 \(blurryOnPlate)，必須低於閘門 \(gate)")
    }

    /// 清晰度那一段的成本必須跟「車牌框」成比例，不能跟整張圖成比例。
    ///
    /// 這是 §4.4 那筆開銷的看守：掃描迴圈曾經每幀花 89 ms 在「把 1280x720 轉灰階」上，
    /// 而 OCR 本身只有 15 ms。改成只轉車牌框之後這一段必須掉一個量級，否則說明有人又把
    /// 全圖轉換塞回熱路徑，8 fps 預算（§6.1）會被同一個地方吃掉。
    @Test("清晰度的成本只付在車牌框上，不是整張圖")
    func focusCostIsProportionalToThePlateNotTheFrame() throws {
        let buffer = try Self.buffer("00_carNew_ABC1234_380px_clean.jpg")
        let line = try #require(VisionOCR(level: .fast).lines(in: buffer).first)
        let plate = BoxCalibration.visionFast.plateRect(from: line.box)

        func median(_ body: () -> Void) -> Double {
            var samples: [Double] = []
            for _ in 0..<12 {
                let started = Date()
                body()
                samples.append(Date().timeIntervalSince(started) * 1_000)
            }
            samples.sort()
            return samples[samples.count / 2]
        }

        // The hot path measures focus on Vision's text box (see `Pending.textRegion`), which is
        // smaller than the calibrated `plate` rect, so the ratio below can only get better.
        _ = ScanViewModel.measureSharpness(buffer: buffer, textRegion: line.box)   // warm
        let cropped = median { _ = ScanViewModel.measureSharpness(buffer: buffer, textRegion: line.box) }
        let whole = median { _ = PixelBufferFactory.grayscale(buffer) }
        print("FOCUS-COST text=\(line.box.integral) calibrated=\(plate.integral) "
            + "plate=\(cropped) ms frame=\(whole) ms ratio=\(whole / max(cropped, 0.001))")
        // Measured here (iPhone 17 simulator, Debug build): plate crop 13 ms vs whole frame
        // 90 ms — ~7x, and the same shift took `frameBudget` from 115 ms to 28 ms per frame.
        // Absolute numbers move with build config and machine, so the assertion is on the ratio:
        // that is what the 8 fps scan budget (spec §6.1) actually depends on.
        // 30 ms is headroom on the measured 13 ms, and still a fraction of the 125 ms/frame
        // that 8 fps allows — a jump past it means the cost stopped being proportional to the box.
        #expect(cropped < 30, "車牌框清晰度 \(cropped) ms，熱路徑不該付這個價")
        #expect(cropped * 5 < whole,
                "裁切 \(cropped) ms 沒有比全圖 \(whole) ms 便宜一個量級，全圖轉換可能被塞回掃描路徑")
    }

    /// The too-far fixture must be *rejected*, not guessed: measured, Vision misreads it
    /// (`ABC1234` -> `ABC1254`), so the distance gate is what protects the record list.
    @Test("110px 的牌被距離閘門擋下，不入庫也不亂修")
    func farPlateIsRefused() async throws {
        let (model, store, dir) = try viewModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let frame = try FrameRef(buffer: Self.buffer("12_carNew_ABC1234_110px_small.jpg"))
        for _ in 0..<4 { await model.processFrame(frame) }
        #expect(model.records.isEmpty, "太遠的牌不該入庫：\(model.records.map(\.plate))")
        if case .aligning(let reason) = model.phase {
            #expect(reason == .tooSmall, "該提示太遠，實測 \(reason)")
        } else {
            Issue.record("相位應為 aligning(.tooSmall)，實測 \(model.phase)")
        }
        // The box is still drawn (with the legible-but-wrong text) so 太遠，靠近一點 points at
        // something real.  Measured: Vision reads this plate as `ABC1254`, which is a perfectly
        // legal plate string, so grammar cannot catch the error — only the distance gate can.
        #expect(!model.overlayBoxes.isEmpty, "太遠的框也要畫出來，否則提示沒有指向")
        let shown = try #require(model.overlayBoxes.first)
        #expect(shown.tooFar && !shown.accepted, "該標成『太遠』而不是可用：\(shown)")
        #expect(shown.label == "ABC-1254", "疊層要誠實顯示它讀到什麼，實測 \(shown.label)")
        // In-memory and on-disk have to agree: a rejected box that still reached SQLite would
        // reappear in the record list after a restart, where no distance gate is re-checked.
        let storedRows = try await store.all()
        #expect(storedRows.isEmpty, "太遠的牌不該進資料庫：\(storedRows.map(\.plate))")
    }

    /// Turning off location (spec D-6 switch) has to be visible in the row, not silently stored.
    @Test("關閉定位後新紀錄的 geocodeState 是 off")
    func locationSwitchIsHonest() async throws {
        let (model, store, dir) = try viewModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.settings.saveLocation = false
        let frame = try FrameRef(buffer: Self.buffer("00_carNew_ABC1234_380px_clean.jpg"))
        for _ in 0..<2 { await model.processFrame(frame) }
        let row = try #require(model.records.first)
        #expect(row.geocodeState == .off)
        #expect(row.latitude == nil)
        // Read the stored row back: the switch must survive a restart, not just quiet the
        // view model for this session.
        let stored = try #require(await store.all().first)
        #expect(stored.geocodeState == .off, "資料庫裡這筆的 geocodeState 該是 off")
        #expect(stored.latitude == nil, "關了定位還寫座標，等於開關沒用")
    }
}
