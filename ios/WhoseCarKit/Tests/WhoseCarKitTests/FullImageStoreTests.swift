// 「紀錄要同時有完整的照片」（2026-12-25 使用者回饋第 3 條）。
//
// 真機收回來的資料庫證明舊行為：10 筆 events 全部只有 `crops/N.jpg`，也就是只有車牌那塊小圖。
// 要證明「那台車當時停在哪」需要整張畫面，所以 v4 加了 `events.full_image_path`。
// 這裡測的是三件事：舊檔升得上來、新欄位讀得回來、裁剪時兩種檔都要被交出去（否則全景會變成
// 孤兒檔永遠留在手機裡）。
import Foundation
import SQLite3
import Testing

@testable import WhoseCarKit

@Suite("紀錄同時存完整畫面（schema v4）")
struct FullImageStoreTests {
    private func event(_ plate: String, at date: Date = Date()) -> PlateEvent {
        let reading = PlateReader.evaluate(raw: plate)
        return PlateEvent(timestamp: date, plate: reading.plate ?? plate, plateRaw: plate,
                          kind: reading.kind, confidenceFused: 0.9, framesVoted: 3,
                          geocodeState: .off, engine: "vision-fast")
    }

    @Test("新紀錄寫得進完整畫面，讀回來也還在")
    func roundTrip() async throws {
        let store = try PlateStore(path: ":memory:")
        let id = try await store.insert(event("ADF-1101"))
        try await store.attachImage(id: id, path: "crops/\(id).jpg")
        try await store.attachFullImage(id: id, path: "frames/\(id).jpg")
        let row = try #require(await store.event(id: id))
        #expect(row.imagePath == "crops/\(id).jpg", "裁切那一份不能不見")
        #expect(row.fullImagePath == "frames/\(id).jpg", "完整畫面要讀得回來")
        // 列表讀的是同一組 SELECT，不能只有單筆查詢看得到。
        let listed = try await store.all(limit: 10)
        #expect(listed.first?.fullImagePath == "frames/\(id).jpg")
    }

    @Test("裁剪要把裁切與全景兩種路徑都交出來")
    func pruneReturnsBothPaths() async throws {
        let store = try PlateStore(path: ":memory:")
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let id = try await store.insert(event("ADF-1101", at: old))
        try await store.attachImage(id: id, path: "crops/\(id).jpg")
        try await store.attachFullImage(id: id, path: "frames/\(id).jpg")
        let result = try await store.prune(olderThan: Date())
        #expect(result.deleted == 1)
        #expect(result.imagePaths.contains("crops/\(id).jpg"))
        #expect(result.imagePaths.contains("frames/\(id).jpg"),
                "只刪裁切會讓全景檔留在手機裡：\(result.imagePaths)")
        #expect(result.imagePaths.count == 2)
    }

    /// build 5 那一版寫出來的資料庫（schema 3：有姓名電話，沒有 full_image_path）。
    private func writeV3Database(at path: String) throws {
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
        CREATE TABLE watched_plates(
          plate TEXT PRIMARY KEY, note TEXT, name TEXT, phone TEXT,
          notify INTEGER NOT NULL DEFAULT 1, quiet_start_minute INTEGER,
          quiet_end_minute INTEGER, created_ms INTEGER NOT NULL);
        """)
        run("INSERT INTO meta(key, value) VALUES('schema_version','3');")
        // 他手機上那一筆：只有裁切圖。
        run("""
        INSERT INTO events(ts_ms, plate, plate_raw, plate_type, confidence_fused, frames_voted,
                           image_path, geocode_state, engine)
        VALUES(1766000000000,'DL-7068','DL-7068','car_new',0.73,4,'crops/1.jpg','off','vision-fast');
        """)
        sqlite3_close(handle)
    }

    @Test("build 5 的舊檔升上來：既存的裁切照與時間不能掉，全景欄位立刻能用")
    func v3UpgradesInPlace() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whosecar-v4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("events.sqlite").path
        try writeV3Database(at: path)

        let store = try PlateStore(path: path)
        #expect(try await store.schemaVersionOnDisk() == PlateStore.schemaVersion)
        let rows = try await store.all(limit: 10)
        #expect(rows.count == 1, "升級不能吃掉既有紀錄")
        let row = try #require(rows.first)
        #expect(row.plate == "DL-7068")
        #expect(row.imagePath == "crops/1.jpg", "舊的裁切照路徑要原封不動")
        #expect(row.fullImagePath == nil, "舊紀錄本來就沒有全景，不能憑空變出來")

        // 同一檔立刻能補上全景（之後掃到的新紀錄走的這條路）。
        try await store.attachFullImage(id: row.id, path: "frames/\(row.id).jpg")
        let reread = try #require(await store.event(id: row.id))
        #expect(reread.fullImagePath == "frames/\(row.id).jpg")
    }
}
