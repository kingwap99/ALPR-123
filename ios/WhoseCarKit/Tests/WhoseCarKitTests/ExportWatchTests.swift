// 匯出、監控名單、保留天數、以及 v1 資料庫升級。
//
// These four are the parts of P0 that touch data the user cannot re-derive: an exported file,
// a watched plate they typed by hand, records the retention window must not eat, and a database
// written by an older build.  All four are therefore asserted on real SQLite files, not mocks.
import Foundation
import SQLite3
import Testing

@testable import WhoseCarKit

private func day(_ daysAgo: Double, _ hour: Int = 9) -> Date {
    var components = DateComponents()
    components.year = 2026; components.month = 12; components.day = 20
    components.hour = hour
    let base = Calendar.current.date(from: components)!
    return base.addingTimeInterval(-daysAgo * 86_400)
}

private func event(_ plate: String, at date: Date, kind: PlateKind? = .carNew,
                   address: String? = nil, note: String? = nil, starred: Bool = false,
                   imagePath: String? = nil) -> PlateEvent {
    let reading = kind == .carNew ? PlateReader.evaluate(raw: plate) : PlateReader.evaluate(raw: plate)
    return PlateEvent(timestamp: date, plate: reading.plate ?? plate, plateRaw: plate,
                      kind: reading.kind ?? kind, confidenceRaw: 0.91, confidenceGram: 1.0,
                      confidenceFused: 0.88, framesVoted: 2, sharpness: 0.77, boxWidthPx: 267,
                      imagePath: imagePath, latitude: 25.033, longitude: 121.565,
                      locationAccuracy: 12, geocodeState: address == nil ? .pending : .resolved,
                      address: address, engine: "vision-fast", note: note, starred: starred)
}

@Suite("匯出")
struct ExportTests {
    @Test("CSV 標題就是 §7.1 的欄位，且與資料行數一致")
    func headerMatchesRows() {
        let rows = [event("ADF1101", at: day(0)), event("A123456", at: day(1), kind: .motorcycleNew)]
        let csv = PlateExport.csv(rows)
        let lines = csv.split(whereSeparator: \.isNewline).map(String.init)
        #expect(lines.count == 3)
        let header = lines[0].replacingOccurrences(of: "\u{FEFF}", with: "").components(separatedBy: ",")
        #expect(header == PlateExport.columns)
        for line in lines.dropFirst() {
            #expect(line.components(separatedBy: ",").count == PlateExport.columns.count)
        }
        #expect(csv.hasPrefix("\u{FEFF}"), "Excel 需要 BOM 才不會把中文地址變成亂碼")
    }

    @Test(".address 與含逗號、引號、公式的欄位都要正確 escape")
    func escaping() {
        let dirty = PlateEvent(timestamp: day(0), plate: "ADF-1101", plateRaw: "ADF,1101\"",
                               kind: .carNew, address: "台北市中正區, 承德路",
                               engine: "vision-fast", note: "=HYPERLINK(\"http://x\")")
        let csv = PlateExport.csv([dirty])
        #expect(csv.contains("\"台北市中正區, 承德路\""))
        #expect(csv.contains("\"ADF,1101\"\"\""), "引號要雙寫：\(csv)")
        // A leading `=` must not stay a formula once the file reaches a desktop spreadsheet.
        #expect(csv.contains("'=HYPERLINK"))
        #expect(!csv.lowercased().contains(",=hyperlink"), "公式前面的逗號也要被包進引號")
    }

    @Test("JSON 有版本、筆數，且欄位名與 CSV 相同")
    func jsonEnvelope() throws {
        let rows = [event("ADF1101", at: day(0), address: "台北市中正區"),
                    event("1234ABC", at: day(2), kind: .motorcycleOld)]
        let data = try PlateExport.json(rows, exportedAt: day(0))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["schema"] as? Int == 1)
        #expect(object?["count"] as? Int == 2)
        let events = try #require(object?["events"] as? [[String: Any]])
        #expect(events.first?["plate"] as? String == "ADF-1101")
        #expect(events.last?["plate_type"] as? String == PlateKind.motorcycleOld.rawValue)
        for key in ["ts_iso8601", "confidence_fused", "geocode_state", "starred"] {
            #expect(events.first?.keys.contains(key) == true, "缺 \(key)")
        }
        #expect((object?["exported_at"] as? String)?.hasSuffix("Z") == true)
    }

    @Test("單筆分享：地址還沒補時要講『地址待補』，不能留白")
    func shareText() {
        let withAddress = event("ADF1101", at: day(0), address: "台北市中正區承德路1段")
        let text = PlateExport.shareText(withAddress)
        #expect(text.contains("ADF-1101"))
        #expect(text.contains("台北市中正區承德路1段"))
        #expect(text.contains("信心度 88%"))

        let coordsOnly = event("ADF1101", at: day(0))
        #expect(PlateExport.shareText(coordsOnly).contains("地址待補"))
        var off = event("ADF1101", at: day(0))
        off.geocodeState = .off; off.latitude = nil; off.longitude = nil
        #expect(PlateExport.shareText(off).contains("未存定位"))
    }
}

@Suite("監控名單")
struct WatchListTests {
    private func entry(_ plate: String, quiet: (Int, Int)? = nil, notify: Bool = true) -> WatchedPlate {
        WatchedPlate(plate: plate, notify: notify,
                     quietStartMinute: quiet?.0, quietEndMinute: quiet?.1)
    }

    private func instant(_ hour: Int, _ minute: Int = 0) -> Date {
        var components = DateComponents()
        components.year = 2026; components.month = 12; components.day = 20
        components.hour = hour; components.minute = minute
        return Calendar.current.date(from: components)!
    }

    private static let taipei = TimeZone(identifier: "Asia/Taipei")!

    @Test("跨午夜的靜默時段要用環繞判斷，不是 start < end")
    func quietAcrossMidnight() {
        // 23:00–07:00 住家最常見的時段
        let late = entry("ADF-1101", quiet: (23 * 60, 7 * 60))
        #expect(WatchPolicy.isQuiet(late, at: instant(23, 30), timeZone: Self.taipei))
        #expect(WatchPolicy.isQuiet(late, at: instant(3), timeZone: Self.taipei))
        #expect(WatchPolicy.isQuiet(late, at: instant(6, 59), timeZone: Self.taipei))
        #expect(!WatchPolicy.isQuiet(late, at: instant(7), timeZone: Self.taipei))
        #expect(!WatchPolicy.isQuiet(late, at: instant(12), timeZone: Self.taipei))

        let daytime = entry("ADF-1101", quiet: (9 * 60, 18 * 60))
        #expect(WatchPolicy.isQuiet(daytime, at: instant(12), timeZone: Self.taipei))
        #expect(!WatchPolicy.isQuiet(daytime, at: instant(23, 30), timeZone: Self.taipei))
    }

    @Test("start == end 是全天靜音；只填一邊等於沒設定")
    func quietEdges() {
        #expect(WatchPolicy.isQuiet(entry("ADF-1101", quiet: (8 * 60, 8 * 60)),
                                   at: instant(21), timeZone: Self.taipei))
        #expect(!WatchPolicy.isQuiet(WatchedPlate(plate: "ADF-1101", quietStartMinute: 8 * 60),
                                    at: instant(21), timeZone: Self.taipei))
        #expect(!WatchPolicy.isQuiet(entry("ADF-1101"), at: instant(21), timeZone: Self.taipei))
    }

    @Test("通知與否看的是同一塊牌，連字符大小寫都要能對上")
    func matching() {
        #expect(WatchPolicy.shouldNotify(entry("ADF-1101"), plate: "adf1101", at: instant(12),
                                        timeZone: Self.taipei))
        #expect(!WatchPolicy.shouldNotify(entry("ADF-1101"), plate: "ADF-1102", at: instant(12),
                                          timeZone: Self.taipei))
        #expect(!WatchPolicy.shouldNotify(entry("ADF-1101", notify: false), plate: "ADF-1101",
                                          at: instant(12), timeZone: Self.taipei))
        #expect(!WatchPolicy.shouldNotify(nil, plate: "ADF-1101", at: instant(12),
                                          timeZone: Self.taipei))
        let quiet = entry("ADF-1101", quiet: (23 * 60, 7 * 60))
        #expect(!WatchPolicy.shouldNotify(quiet, plate: "ADF-1101", at: instant(1),
                                         timeZone: Self.taipei))
        // 實測過的誤讀：Vision 把 `ADF1101` 唸成 `ADFIIOI`。比對前兩邊都要過同一套
        // 文法修補，否則名單裡的車永遠不會響，而使用者看不出為什麼。
        #expect(WatchPolicy.canonical("ADFIIOI") == "ADF-1101")
        #expect(WatchPolicy.shouldNotify(entry("ADF-1101"), plate: "ADFIIOI", at: instant(12),
                                         timeZone: Self.taipei))
    }

    @Test("通知文案不出英文型別代號，沒地址時寫『地點待補』")
    func notificationText() {
        let text = WatchPolicy.notificationText(plate: "A12-3456", kind: .motorcycleNew,
                                                address: nil, at: instant(23, 5),
                                                timeZone: Self.taipei)
        #expect(text.title == "看見 A12-3456")
        #expect(text.body.contains("機車（新式）"))
        #expect(text.body.contains("地點待補"))
        #expect(text.body.contains("23:05"))
        #expect(!text.body.contains("motorcycleNew"))
    }

    @Test("名單寫入要正規化、查重、並拒絕不合法的車號")
    func storeRoundTrip() async throws {
        let store = try PlateStore(path: ":memory:")
        let saved = try await store.watch(WatchedPlate(plate: "adf1101", note: "對面鄰居"))
        #expect(saved.plate == "ADF-1101")
        // 同一塊牌換種寫法不能長出第二列
        _ = try await store.watch(WatchedPlate(plate: "ADF-1101", note: "隔壁車位", notify: false))
        let all = try await store.watched()
        #expect(all.count == 1)
        #expect(all.first?.notify == false)
        // 整列取代，不是合併：編輯器每次都交整份資料，漏了 note 就該在名單上看見它變空
        #expect(all.first?.note == "隔壁車位")
        _ = try await store.watch(WatchedPlate(plate: "ADF1101", notify: true))
        #expect(try await store.watched(plate: "ADF-1101")?.note == nil)
        // 查詢忽略連字符與大小寫
        #expect(try await store.watched(plate: "adf1101") != nil)
        #expect(try await store.unwatch(plate: "ADF1101"))
        #expect(!(try await store.unwatch(plate: "ADF-1101")))
        do {
            _ = try await store.watch(WatchedPlate(plate: "TOYOTA"))
            Issue.record("不成車牌的字符串不該進名單")
        } catch {
            #expect(error as? StoreError == .invalidPlate("TOYOTA"))
        }
        // 機車新式牌也要能進名單（D-4）
        let bike = try await store.watch(WatchedPlate(plate: "A123456"))
        #expect(bike.plate == "A12-3456")
    }
}

@Suite("保留天數與修正")
struct RetentionTests {
    @Test("裁剪只刪過期的，標星的留下來，並回報要刪的截圖路徑")
    func pruneKeepsStarred() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.insert(event("ABC1234", at: day(1), imagePath: "crops/1.jpg"))
        let keep = try await store.insert(event("DEF1234", at: day(40), starred: true,
                                                imagePath: "crops/2.jpg"))
        _ = try await store.insert(event("GHI5678", at: day(40), imagePath: "crops/3.jpg"))
        _ = try await store.insert(event("JKL9999", at: day(12), starred: true))

        let result = try await store.prune(olderThan: day(30))
        #expect(result.deleted == 1)
        #expect(result.imagePaths == ["crops/3.jpg"])
        let left = try await store.all()
        #expect(left.count == 3)
        #expect(left.contains { $0.id == keep && $0.starred })

        // keepStarred = false 時連標星一起刪，這是「清空超過 N 天」的另一種語意
        let everything = try await store.prune(olderThan: day(5), keepStarred: false)
        #expect(everything.deleted == 2)
        #expect(try await store.count() == 1)
    }

    @Test("裁剪不動還在新鮮期內的紀錄")
    func pruneLeavesFreshAlone() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.insert(event("ABC1234", at: day(1)))
        let result = try await store.prune(olderThan: day(30))
        #expect(result.deleted == 0)
        #expect(try await store.count() == 1)
    }

    @Test("手動改車號要重新過文法，並把連字符補成儲存格式")
    func correctionRevalidates() async throws {
        let store = try PlateStore(path: ":memory:")
        let id = try await store.insert(event("ADF1101", at: day(0), note: "原判讀有錯"))
        let fixed = try await store.update(id: id, plate: "adf 1102", note: "人工改成 1102")
        #expect(fixed.plate == "ADF-1102")
        #expect(fixed.note == "人工改成 1102")
        // plate_raw 不動：那是引擎實際讀到的字，改了沒辦法回溯
        #expect(fixed.plateRaw == "ADF1101")
        do {
            _ = try await store.update(id: id, plate: "TOYOTA")
            Issue.record("不成車牌的修正不該被寫進資料庫")
        } catch {
            #expect(error as? StoreError == .invalidPlate("TOYOTA"))
        }
        let untouched = try await store.update(id: id, starred: true)
        #expect(untouched.plate == "ADF-1102" && untouched.starred)
    }

    @Test("搜尋忽略連字符，型別與標星過濾要能組合")
    func searchFilters() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.insert(event("ADF1101", at: day(0), address: "台北市中正區"))
        _ = try await store.insert(event("A123456", at: day(1), kind: .motorcycleNew, starred: true))
        _ = try await store.insert(event("KKE1515", at: day(2)))

        #expect(try await store.search("ADF1101").map(\.plate) == ["ADF-1101"])
        #expect(try await store.search("adf-1101").map(\.plate) == ["ADF-1101"])
        #expect(try await store.search("中正").map(\.plate) == ["ADF-1101"])
        #expect(try await store.search("", kinds: [.motorcycleNew]).map(\.plate) == ["A12-3456"])
        #expect(try await store.search("", starredOnly: true).map(\.plate) == ["A12-3456"])
        // 車號裡出現底線要被當成字面字元，不是萬用字元
        #expect(try await store.search("ADF_101").isEmpty)
    }
}

@Suite("v1 資料庫升級")
struct MigrationTests {
    /// Build a database the way build 0.1.0 did: no `starred`, no `watched_plates`.
    private func writeV1Database(at path: String) throws {
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        func run(_ sql: String) {
            var error: UnsafeMutablePointer<CChar>?
            #expect(sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK,
                    "sqlite failed: \(error.map { String(cString: $0) } ?? "?")")
        }
        run("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);")
        run("""
        CREATE TABLE events(
          id INTEGER PRIMARY KEY AUTOINCREMENT, ts_ms INTEGER NOT NULL, plate TEXT NOT NULL,
          plate_raw TEXT NOT NULL, repair_from TEXT, plate_type TEXT, direction TEXT,
          confidence_raw REAL NOT NULL DEFAULT 0, confidence_gram REAL NOT NULL DEFAULT 0,
          confidence_fused REAL NOT NULL DEFAULT 0, frames_voted INTEGER NOT NULL DEFAULT 1,
          detector_score REAL, ocr_mean_prob REAL, sharpness REAL, box_width_px INTEGER,
          image_path TEXT, lat REAL, lon REAL, location_accuracy REAL,
          geocode_state TEXT NOT NULL DEFAULT 'off', address TEXT,
          engine TEXT NOT NULL DEFAULT '', note TEXT);
        """)
        run("INSERT INTO meta(key, value) VALUES('schema_version','1');")
        run("""
        INSERT INTO events(ts_ms, plate, plate_raw, plate_type, confidence_fused, frames_voted,
                           geocode_state, engine, note, image_path)
        VALUES(1766000000000, 'ADF-1101', 'ADFIIOI', 'carNew', 0.87, 2, 'pending',
               'vision-fast', '舊版寫的', 'crops/1.jpg');
        """)
        sqlite3_close(handle)
    }

    @Test("舊檔開起來要原地補上 starred，既存紀錄一個都不能掉")
    func v1UpgradesInPlace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("whosecar-v1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("events.sqlite").path
        try writeV1Database(at: path)

        let store = try PlateStore(path: path)
        #expect(try await store.schemaVersionOnDisk() == PlateStore.schemaVersion)

        let rows = try await store.all()
        #expect(rows.count == 1, "升級過程掉了使用者唯一的紀錄")
        #expect(rows.first?.plate == "ADF-1101")
        #expect(rows.first?.note == "舊版寫的")
        #expect(rows.first?.imagePath == "crops/1.jpg")
        #expect(rows.first?.starred == false)

        // 補出來的欄位要能用，而且第二個 session 不能再 ALTER 一次
        let id = try #require(rows.first?.id)
        let starred = try await store.update(id: id, starred: true)
        #expect(starred.starred)
        let reopened = try PlateStore(path: path)
        #expect(try await reopened.all().first?.starred == true)

        // 新表在同一個舊檔上也要能用
        _ = try await reopened.watch(WatchedPlate(plate: "ADF-1101"))
        #expect(try await reopened.watched(plate: "adf1101") != nil)
    }
}

/// 監控名單現在要能記姓名與電話（使用者：「方便連繫」）。兩件事要驗：新欄位存得進去，
/// 以及**舊檔升級不能把已經建好的名單變空**——那是使用者唯一的一份名單（D-5）。
@Suite("監控名單的聯絡人")
struct WatchContactTests {
    @Test("contactSummary 是掃描框與紀錄列共用的那一行")
    func contactSummary() {
        #expect(WatchedPlate(plate: "ADF-1101", name: "陳大文", phone: "0912345678",
                             note: "B2 車位").contactSummary == "陳大文・0912345678・B2 車位")
        #expect(WatchedPlate(plate: "ADF-1101", name: nil, phone: "0912345678")
                .contactSummary == "0912345678", "缺的欄位不該留下多餘的分隔號")
        #expect(WatchedPlate(plate: "ADF-1101").contactSummary == "已加入監控",
                "三個欄位全空時那一列不能是空白")
    }

    @Test("姓名與電話存得進去、讀得出來，空白等於沒有")
    func roundTrip() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.watch(WatchedPlate(plate: "ADF1101", name: "  王小明 ",
                                               phone: "0912-345-678", note: "紅色車"))
        let row = try #require(try await store.watched(plate: "adf-1101"))
        #expect(row.name == "王小明", "前後空白不是資料")
        #expect(row.phone == "0912-345-678", "電話照使用者打的樣子存，重新格式化就是猜")
        #expect(row.note == "紅色車")

        // 更新時沒填要等於清空，不能留著上一個住戶的電話
        _ = try await store.watch(WatchedPlate(plate: "ADF-1101", name: "", phone: "  "))
        let edited = try #require(try await store.watched(plate: "ADF-1101"))
        #expect(edited.name == nil)
        #expect(edited.phone == nil)

        // 名單上的順序與其它欄位不受影響
        _ = try await store.watch(WatchedPlate(plate: "A12-3456", name: "李大院",
                                               phone: "0988123456", notify: false,
                                               quietStartMinute: 1_320, quietEndMinute: 420))
        let list = try await store.watched()
        #expect(list.map(\.plate) == ["A12-3456", "ADF-1101"])
        let bike = list.first { $0.plate == "A12-3456" }
        #expect(bike?.name == "李大院")
        #expect(bike?.phone == "0988123456")
        #expect(bike?.notify == false)
        #expect(bike?.quietStartMinute == 1_320)
        #expect(bike?.quietEndMinute == 420)
    }

    /// 「留空就是清空」這條規則對三個欄位都要成立，備註也不例外。
    /// 表單上把三個欄位都清掉送出來的可能是空字串，也可能是使用者多按的空白鍵；
    ///  存成 `""` 的話，那一列永遠刪不乾淨，匯出檔裡也會多出一欄看起來有內容的空白。
    @Test("姓名、電話、備註：一整串空白等於沒填，不是第二種狀態")
    @MainActor
    func whitespaceCountsAsNoValue() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wc-contact-blank-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(WatchedPlate(plate: "ADF-1101", name: "   ", phone: "\t", note: " \n ")
                .note == nil, "備註留空白會被當成有內容")
        let store = try PlateStore(path: dir.appendingPathComponent("e.sqlite").path)
        _ = try await store.watch(WatchedPlate(plate: "ADF-1101", name: "王小明",
                                               phone: "0912345678", note: "停在騎樓"))
        _ = try await store.watch(WatchedPlate(plate: "ADF-1101", name: "", phone: "", note: "  "))
        let cleared = try #require(try await store.watched(plate: "ADF-1101"))
        #expect(cleared.name == nil)
        #expect(cleared.phone == nil)
        #expect(cleared.note == nil, "資料庫裡還留著那串空白")
    }

    /// A database written by the build the user has installed (schema 2: no contact columns).
    private func writeV2Database(at path: String) throws {
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        func run(_ sql: String) {
            var error: UnsafeMutablePointer<CChar>?
            #expect(sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK,
                    "sqlite failed: \(error.map { String(cString: $0) } ?? "?")")
        }
        run("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);")
        run("""
        CREATE TABLE events(
          id INTEGER PRIMARY KEY AUTOINCREMENT, ts_ms INTEGER NOT NULL, plate TEXT NOT NULL,
          plate_raw TEXT NOT NULL, repair_from TEXT, plate_type TEXT, direction TEXT,
          confidence_raw REAL NOT NULL DEFAULT 0, confidence_gram REAL NOT NULL DEFAULT 0,
          confidence_fused REAL NOT NULL DEFAULT 0, frames_voted INTEGER NOT NULL DEFAULT 1,
          detector_score REAL, ocr_mean_prob REAL, sharpness REAL, box_width_px INTEGER,
          image_path TEXT, lat REAL, lon REAL, location_accuracy REAL,
          geocode_state TEXT NOT NULL DEFAULT 'off', address TEXT,
          engine TEXT NOT NULL DEFAULT '', note TEXT, starred INTEGER NOT NULL DEFAULT 0);
        """)
        run("""
        CREATE TABLE IF NOT EXISTS watched_plates(
          plate TEXT PRIMARY KEY, note TEXT, notify INTEGER NOT NULL DEFAULT 1,
          quiet_start_minute INTEGER, quiet_end_minute INTEGER, created_ms INTEGER NOT NULL);
        """)
        run("INSERT INTO meta(key, value) VALUES('schema_version','2');")
        run("""
        INSERT INTO watched_plates(plate, note, notify, quiet_start_minute, quiet_end_minute, created_ms)
        VALUES('MQB-9003','停在騎樓',1,1320,420,1766000000000);
        """)
        sqlite3_close(handle)
    }

    @Test("v2 名單升級：既存那一筆一個欄位都不能掉，新欄位立刻能用")
    func v2UpgradesInPlace() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whosecar-v2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("events.sqlite").path
        try writeV2Database(at: path)

        let store = try PlateStore(path: path)
        #expect(try await store.schemaVersionOnDisk() == PlateStore.schemaVersion)

        let row = try #require(try await store.watched(plate: "MQB-9003"))
        #expect(row.note == "停在騎樓", "升級把使用者寫好的備註弄掉了")
        #expect(row.notify)
        #expect(row.quietStartMinute == 1_320)
        #expect(row.quietEndMinute == 420)
        #expect(row.created.timeIntervalSince1970 > 1_700_000_000)
        #expect(row.name == nil && row.phone == nil)

        _ = try await store.watch(WatchedPlate(plate: "mqb9003", name: "陳里長",
                                               phone: "0921555123", note: "停在騎樓"))
        let reopened = try PlateStore(path: path)
        let filled = try #require(try await reopened.watched(plate: "MQB-9003"))
        #expect(filled.name == "陳里長")
        #expect(filled.phone == "0921555123")
        // 同一個檔案第二次開啟不能再把名字衝掉
        _ = try await reopened.watch(WatchedPlate(plate: "MQB-9003", name: "陳里長",
                                                  phone: "0921555123", note: "停在騎樓"))
        #expect(try await reopened.watched(plate: "MQB-9003")?.name == "陳里長")
    }
}
