// 保留天數、修正、監控名單、匯出：P0 #3/#5/#7 與 §8.4 都在 App target 這一側。
//
// These run inside the app on the simulator because they exercise `ScanViewModel` — the object
// the screens actually talk to — not just the kit.  A bug in how the view model passes a
// setting through (retention = 0 meaning "forever", for example) is invisible to `swift test`.
import Foundation
import Testing
import WhoseCarKit
@testable import WhoseCar

@MainActor
struct RecordFeatureTests {
    private func setup(retentionDays: Int = 0) throws -> (ScanViewModel, PlateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-features-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try PlateStore(path: dir.appendingPathComponent("events.sqlite").path)
        let defaults = UserDefaults(suiteName: "whoscar-features-\(UUID().uuidString)")!
        let settings = AppSettings(defaults: defaults)
        settings.retentionDays = retentionDays
        // Crops live under `dir`, so prune can be asserted against real files on disk.
        return (ScanViewModel(store: store, settings: settings, storageRoot: dir), store, dir)
    }

    private func row(_ plate: String, daysAgo: Double, image: String? = nil,
                     starred: Bool = false) -> PlateEvent {
        let reading = PlateReader.evaluate(raw: plate)
        return PlateEvent(timestamp: Date().addingTimeInterval(-daysAgo * 86_400),
                          plate: reading.plate ?? plate, plateRaw: plate, kind: reading.kind,
                          confidenceFused: 0.9, framesVoted: 2, imagePath: image,
                          geocodeState: .off, engine: "vision-fast", starred: starred)
    }

    @Test("保留天數 = 0 是永久：一筆都不該刪")
    func retentionZeroKeepsEverything() async throws {
        let (model, store, dir) = try setup(retentionDays: 0)
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await store.insert(row("ABC1234", daysAgo: 400))
        #expect(await model.pruneIfNeeded() == 0)
        #expect(try await store.count() == 1)
    }

    @Test("保留 30 天：過期的連截圖一起清，標星的留著")
    func retentionPrunesWithCrops() async throws {
        let (model, store, dir) = try setup(retentionDays: 30)
        defer { try? FileManager.default.removeItem(at: dir) }
        let crops = dir.appendingPathComponent("crops", isDirectory: true)
        try FileManager.default.createDirectory(at: crops, withIntermediateDirectories: true)
        let staleCrop = crops.appendingPathComponent("1.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: staleCrop)
        let old = try await store.insert(row("ABC1234", daysAgo: 45, image: "crops/1.jpg"))
        _ = try await store.insert(row("DEF1234", daysAgo: 1))
        _ = try await store.insert(row("GHI5678", daysAgo: 90, starred: true))

        #expect(await model.pruneIfNeeded() == 1)
        let left = try await store.all()
        #expect(left.count == 2, "剩下 \(left.map(\.plate))")
        #expect(!left.contains { $0.id == old })
        #expect(left.contains { $0.starred }, "標星的那筆應該被留下來")
        #expect(!FileManager.default.fileExists(atPath: staleCrop.path), "列刪了但截圖還在，越存越肥")
    }

    @Test("手動改車號：合法就存成正規格式，不合法要給使用者看得懂的話")
    func correctionPath() async throws {
        let (model, store, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await store.insert(row("ADF1101", daysAgo: 0))

        #expect(await model.correct(id: id, plate: "adf 1102", note: "其實尾號是 2") == nil)
        let fixed = try await store.event(id: id)
        #expect(fixed?.plate == "ADF-1102")
        #expect(fixed?.note == "其實尾號是 2")

        let message = await model.correct(id: id, plate: "TOYOTA", note: nil)
        #expect(message?.contains("不是合法車號") == true, "回傳：\(message ?? "nil")")
        #expect(try await store.event(id: id)?.plate == "ADF-1102", "被拒絕的修正不能動到資料")
    }

    @Test("名單：OCR 讀成 ADFIIOI 也要能命中，因為兩邊都過同一套文法")
    func watchListMatching() async throws {
        let (model, _, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await model.watch(plate: "adf1101") == nil)
        let decision = await model.watchDecision(plate: "ADFIIOI")
        #expect(decision.shouldNotify, "修補後的車號該命中名單：\(decision.reason)")

        let wrong = await model.watch(plate: "XYZ")
        #expect(wrong?.contains("不是可監控的車號") == true, "回傳：\(wrong ?? "nil")")
    }

    @Test("設定頁把通知關掉時，原因要寫明是全域開關，不是名單壞掉")
    func globalSwitchExplainsItself() async throws {
        let (model, _, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = await model.watch(plate: "ADF-1101")
        model.settings.notifyWatched = false
        let decision = await model.watchDecision(plate: "ADF-1101")
        #expect(decision.reason == .globallyOff)
        model.settings.notifyWatched = true
        #expect(await model.watchDecision(plate: "ADF-1101").reason == .notify)
    }

    @Test("匯出 CSV 落到暫存目錄，內文帶車號與欄位標題")
    func exportCSV() async throws {
        let (model, store, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await store.insert(row("ADF1101", daysAgo: 0, image: "crops/9.jpg"))
        guard let url = await model.exportURL(format: .csv) else {
            Issue.record("匯出不該回 nil"); return
        }
        // Read the bytes, not a decoded string: `String(contentsOf:encoding:.utf8)` eats the
        // BOM, and the BOM is the whole point (Excel needs it to show 中文 addresses).
        let data = try Data(contentsOf: url)
        #expect(Array(data.prefix(3)) == [0xEF, 0xBB, 0xBF], "UTF-8 BOM 不見了")
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("ADF-1101"))
        let header = text.split(whereSeparator: \.isNewline).first?.replacingOccurrences(of: "\u{FEFF}", with: "")
        #expect(header?.components(separatedBy: ",").count == PlateExport.columns.count)

        // 空資料庫不該產生一個只有標題的檔，然後讓使用者传一個空的出去
        _ = try await store.delete(id: 1)
        #expect(await model.exportURL(format: .json) == nil)
    }

    @Test("診斷頁要有數據：跑一幀之後分段計時與分位數都就緒")
    func diagnosticsFillIn() async throws {
        let (model, _, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = try Data(contentsOf: FixtureBundle.url("01_carNew_ADF1101_320px_clean.jpg"))
        guard let buffer = PixelBufferFactory.decode(data) else {
            Issue.record("fixture 解不動"); return
        }
        await model.processFrame(FrameRef(buffer: buffer))
        #expect(model.timingSummary.frames == 1)
        let frame = try #require(model.stageTimings.first)
        #expect(frame.detectMs > 0, "OCR 那段沒計時，診斷頁就是擺設")
        #expect(frame.totalMs >= frame.detectMs)
        #expect(model.timingSummary.totalP95 == LatencyStats.milliseconds(model.timingSummary.totalP95)
                || model.timingSummary.totalP95 > 0)
    }
}
