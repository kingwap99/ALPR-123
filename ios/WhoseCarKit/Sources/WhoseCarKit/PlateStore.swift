// 本機事件表（規格 §7.1）+ 定位狀態（§7.2）。SQLite because the app must keep working with
// no account and no network, and a flat JSON file would be rewritten on every lock.
import Foundation
import SQLite3

/// `geocode_state` — coordinates are always captured offline, the human-readable address
/// needs a network round trip, so the record carries which of the three the user is
/// currently looking at (spec §7.2's 3-state UI).
public enum GeocodeState: String, Codable, Sendable {
    case off       // user disabled location (Settings)
    case pending   // coordinates stored, address not resolved yet
    case resolved
    case failed    // tried and failed; retried once when the device is online again

    /// Rows eligible for a backfill pass.
    public var needsGeocode: Bool { self == .pending || self == .failed }
}

/// One stored sighting — what the record list and export both render.
public struct PlateEvent: Equatable, Identifiable, Sendable {
    public var id: Int64
    public var timestamp: Date
    public var plate: String
    public var plateRaw: String
    /// Repair trace as JSON text; `nil` when nothing was changed (spec §5: audit trail).
    public var repairFrom: String?
    public var kind: PlateKind?
    public var direction: String?
    public var confidenceRaw: Double
    public var confidenceGram: Double
    public var confidenceFused: Double
    public var framesVoted: Int
    public var detectorScore: Double?
    public var ocrMeanProb: Double?
    public var sharpness: Double?
    public var boxWidthPx: Int?
    /// Relative path of the reference crop JPEG inside the app's Data container.
    public var imagePath: String?
    /// 同一當下**整張畫面**的相對路徑（v4）。使用者要求「紀錄要同時有完整的照片」：
    /// 裁切小圖能證明字怎麼讀，完整畫面才能證明那台車當時在什麼位置、旁邊有什麼參照物。
    /// 舊紀錄（v4 以前存的）這裡是 nil，介面要能講出「這一筆沒有全景」而不是顯示破圖。
    public var fullImagePath: String?
    public var latitude: Double?
    public var longitude: Double?
    public var locationAccuracy: Double?
    public var geocodeState: GeocodeState
    public var address: String?
    /// Which engine produced the read, because Vision and the ONNX path have different
    /// confidence semantics (see Confidence.swift).
    public var engine: String
    public var note: String?
    /// 使用者標星。保留天數裁剪放過這些列（§8.1「標星」＋ §8.4「保留天數」）。
    public var starred: Bool

    public init(id: Int64 = 0, timestamp: Date, plate: String, plateRaw: String, repairFrom: String? = nil,
                kind: PlateKind? = nil, direction: String? = nil, confidenceRaw: Double = 0,
                confidenceGram: Double = 0, confidenceFused: Double = 0, framesVoted: Int = 1,
                detectorScore: Double? = nil, ocrMeanProb: Double? = nil, sharpness: Double? = nil,
                boxWidthPx: Int? = nil, imagePath: String? = nil, latitude: Double? = nil,
                longitude: Double? = nil, locationAccuracy: Double? = nil,
                geocodeState: GeocodeState = .off, address: String? = nil, engine: String, note: String? = nil,
                starred: Bool = false, fullImagePath: String? = nil) {
        self.starred = starred
        self.id = id
        self.timestamp = timestamp
        self.plate = plate
        self.plateRaw = plateRaw
        self.repairFrom = repairFrom
        self.kind = kind
        self.direction = direction
        self.confidenceRaw = confidenceRaw
        self.confidenceGram = confidenceGram
        self.confidenceFused = confidenceFused
        self.framesVoted = framesVoted
        self.detectorScore = detectorScore
        self.ocrMeanProb = ocrMeanProb
        self.sharpness = sharpness
        self.boxWidthPx = boxWidthPx
        self.imagePath = imagePath
        self.fullImagePath = fullImagePath
        self.latitude = latitude
        self.longitude = longitude
        self.locationAccuracy = locationAccuracy
        self.geocodeState = geocodeState
        self.address = address
        self.engine = engine
        self.note = note
    }
}

public enum StoreError: Error, Equatable {
    case openFailed(code: Int32)
    case prepareFailed(code: Int32, sql: String)
    case stepFailed(code: Int32, sql: String)
    case migrationFailed(String)
    /// A plate the grammar would never accept, so it must not be written at all.
    case invalidPlate(String)
}

/// Thin, explicit SQLite wrapper (no ORM): the schema is small and the app's whole value
/// proposition is that nothing leaves the device, so the write path should be readable.
public actor PlateStore {
    /// sqlite3's handle is not Sendable; access is serialized by the actor, and `deinit`
    /// needs it to close the database, so it is marked nonisolated(unsafe) explicitly.
    nonisolated(unsafe) private var db: OpaquePointer?
    public let path: String

    /// v2 adds `events.starred` and the `watched_plates` table (§8.1 / §8.3).
    /// v3 adds `watched_plates.name` and `.phone`: a watched plate is only useful if the user can
    /// reach the owner, and a sighting list they have to memorize names for is not one they keep.
    /// Bump together with a step in `migrate`: an existing database is upgraded in place and
    /// never rebuilt, because this file is the user's only copy of their sightings (D-5).
    /// v4：`events.full_image_path`。使用者要求「紀錄要同時有完整的照片」——v3 以前只有車牌裁切小圖，
    /// 事後想證明「那時候整台車就在這」是沒有東西可以看的。
    static let schemaVersion = 4

    /// Every read names its columns.  `ALTER TABLE ADD COLUMN` appends to the end of an
    /// existing table, so `SELECT *` would mean different column indexes on a fresh database
    /// and on one migrated from v1; `Column` below is the contract instead of row order.
    static let selectColumns = """
        id, ts_ms, plate, plate_raw, repair_from, plate_type, direction,
        confidence_raw, confidence_gram, confidence_fused, frames_voted,
        detector_score, ocr_mean_prob, sharpness, box_width_px, image_path,
        lat, lon, location_accuracy, geocode_state, address, engine, note, starred,
        full_image_path
        """

    /// `:memory:` works too, which is what the unit tests use.
    public init(path: String) throws {
        self.path = path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let code = sqlite3_errcode(handle)
            sqlite3_close(handle)
            throw StoreError.openFailed(code: code)
        }
        db = handle
        try Self.migrate(handle)
    }

    deinit { sqlite3_close(db) }

    private static func migrate(_ handle: OpaquePointer?) throws {
        try Self.execute(handle, """
        CREATE TABLE IF NOT EXISTS meta(
          key TEXT PRIMARY KEY, value TEXT NOT NULL
        );
        """)
        try Self.execute(handle, """
        CREATE TABLE IF NOT EXISTS events(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts_ms INTEGER NOT NULL,
          plate TEXT NOT NULL,
          plate_raw TEXT NOT NULL,
          repair_from TEXT,
          plate_type TEXT,
          direction TEXT,
          confidence_raw REAL NOT NULL DEFAULT 0,
          confidence_gram REAL NOT NULL DEFAULT 0,
          confidence_fused REAL NOT NULL DEFAULT 0,
          frames_voted INTEGER NOT NULL DEFAULT 1,
          detector_score REAL,
          ocr_mean_prob REAL,
          sharpness REAL,
          box_width_px INTEGER,
          image_path TEXT,
          lat REAL,
          lon REAL,
          location_accuracy REAL,
          geocode_state TEXT NOT NULL DEFAULT 'off',
          address TEXT,
          engine TEXT NOT NULL DEFAULT '',
          note TEXT,
          starred INTEGER NOT NULL DEFAULT 0,
          full_image_path TEXT
        );
        """)
        try Self.execute(handle, "CREATE INDEX IF NOT EXISTS events_ts ON events(ts_ms DESC);")
        try Self.execute(handle, "CREATE INDEX IF NOT EXISTS events_plate ON events(plate);")
        try Self.execute(handle, """
        CREATE TABLE IF NOT EXISTS watched_plates(
          plate TEXT PRIMARY KEY,
          note TEXT,
          name TEXT,
          phone TEXT,
          notify INTEGER NOT NULL DEFAULT 1,
          quiet_start_minute INTEGER,
          quiet_end_minute INTEGER,
          created_ms INTEGER NOT NULL
        );
        """)

        let v = try meta(handle, "schema_version")
        if v == nil {
            try setMeta(handle, "schema_version", String(schemaVersion))
        } else {
            let found = Int(v ?? "0") ?? 0
            guard found <= Self.schemaVersion else {
                throw StoreError.migrationFailed("database is newer than this build (\(v ?? "?"))")
            }
            // Column-level upgrades only.  A v1 database has every table this build reads, it is
            // only missing `starred`; a v2 database is missing the two contact columns.  Both use
            // `ADD COLUMN`, which appends — hence why every read names its columns.
            if found < 2 {
                try Self.addColumnIfMissing(handle, table: "events", column: "starred",
                                            declaration: "INTEGER NOT NULL DEFAULT 0")
            }
            if found < 3 {
                try Self.addColumnIfMissing(handle, table: "watched_plates", column: "name",
                                            declaration: "TEXT")
                try Self.addColumnIfMissing(handle, table: "watched_plates", column: "phone",
                                            declaration: "TEXT")
            }
            if found < 4 {
                try Self.addColumnIfMissing(handle, table: "events", column: "full_image_path",
                                            declaration: "TEXT")
            }
            try Self.setMeta(handle, "schema_version", String(Self.schemaVersion))
        }
    }

    /// `ALTER TABLE ADD COLUMN` errors when the column already exists, and the app opens the
    /// same file on every launch, so the existence check has to be part of the migration.
    private static func addColumnIfMissing(_ handle: OpaquePointer?, table: String,
                                          column: String, declaration: String) throws {
        var existing: [String] = []
        let stmt = try Self.prepare(handle, "PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW, let name = Self.text(stmt, 1) {
            existing.append(name)
        }
        guard !existing.contains(column) else { return }
        try Self.execute(handle, "ALTER TABLE \(table) ADD COLUMN \(column) \(declaration);")
    }

    /// Schema version recorded in this file (0 = written before the meta table existed).
    /// Exposed so a migration test can prove it read an old file rather than a fresh one.
    public func schemaVersionOnDisk() throws -> Int {
        try Self.meta(db, "schema_version").flatMap(Int.init) ?? 0
    }

    // MARK: - writes

    @discardableResult
    public func insert(_ event: PlateEvent) throws -> Int64 {
        let sql = """
        INSERT INTO events(ts_ms, plate, plate_raw, repair_from, plate_type, direction,
                           confidence_raw, confidence_gram, confidence_fused, frames_voted,
                           detector_score, ocr_mean_prob, sharpness, box_width_px, image_path,
                           lat, lon, location_accuracy, geocode_state, address, engine, note, starred)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        var index: Int32 = 1
        sqlite3_bind_int64(stmt, index, Int64(event.timestamp.timeIntervalSince1970 * 1000)); index += 1
        sqlite3_bind_text(stmt, index, event.plate, -1, Self.transient); index += 1
        sqlite3_bind_text(stmt, index, event.plateRaw, -1, Self.transient); index += 1
        Self.bind(event.repairFrom, at: &index, stmt)
        Self.bind(event.kind?.rawValue, at: &index, stmt)
        Self.bind(event.direction, at: &index, stmt)
        sqlite3_bind_double(stmt, index, event.confidenceRaw); index += 1
        sqlite3_bind_double(stmt, index, event.confidenceGram); index += 1
        sqlite3_bind_double(stmt, index, event.confidenceFused); index += 1
        sqlite3_bind_int(stmt, index, Int32(event.framesVoted)); index += 1
        Self.bind(event.detectorScore, at: &index, stmt)
        Self.bind(event.ocrMeanProb, at: &index, stmt)
        Self.bind(event.sharpness, at: &index, stmt)
        Self.bind(event.boxWidthPx.map(Double.init), at: &index, stmt)
        Self.bind(event.imagePath, at: &index, stmt)
        Self.bind(event.latitude, at: &index, stmt)
        Self.bind(event.longitude, at: &index, stmt)
        Self.bind(event.locationAccuracy, at: &index, stmt)
        sqlite3_bind_text(stmt, index, event.geocodeState.rawValue, -1, Self.transient); index += 1
        Self.bind(event.address, at: &index, stmt)
        sqlite3_bind_text(stmt, index, event.engine, -1, Self.transient); index += 1
        Self.bind(event.note, at: &index, stmt)
        sqlite3_bind_int(stmt, index, event.starred ? 1 : 0)

        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
        return sqlite3_last_insert_rowid(db)
    }

    /// Point a record at its reference crop.  The row is inserted first (so the id exists),
    /// then the JPEG is written, then this fills in the relative path.
    public func attachImage(id: Int64, path: String) throws {
        let sql = "UPDATE events SET image_path=? WHERE id=?;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, Self.transient)
        sqlite3_bind_int64(stmt, 2, id)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
    }

    /// 同一筆紀錄的**完整畫面**（不是裁切）。和 `attachImage` 一樣先寫檔再填路徑，
    /// 所以任何一半失敗時，資料庫裡那欄不會指向一個不存在的檔案。
    public func attachFullImage(id: Int64, path: String) throws {
        let sql = "UPDATE events SET full_image_path=? WHERE id=?;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, Self.transient)
        sqlite3_bind_int64(stmt, 2, id)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
    }

    /// Address backfill once the device is online (spec §7.2: resolve at most once per row).
    public func markGeocoded(id: Int64, state: GeocodeState, address: String?) throws {
        let sql = "UPDATE events SET geocode_state=?, address=? WHERE id=?;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, state.rawValue, -1, Self.transient)
        Self.bind(address, at: 2, stmt)
        sqlite3_bind_int64(stmt, 3, id)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
    }

    /// The record screen's manual correction and star toggle (P0 #3, §8.1).  A plate is
    /// re-checked against the grammar before it is written: this is the one place after入庫
    /// where a plate number can still change, and storing `ADF-Il0l` there would keep the
    /// wrong number forever with no repair trace left behind.
    @discardableResult
    public func update(id: Int64, plate: String? = nil, note: String? = nil,
                       starred: Bool? = nil) throws -> PlateEvent {
        var assignments: [String] = []
        var values: [Any] = []
        if let plate {
            guard let canonical = PlateGrammar.canonical(plate) else {
                throw StoreError.invalidPlate(plate)
            }
            assignments.append("plate=?")
            values.append(canonical)
        }
        if let note {
            assignments.append("note=?")
            values.append(note)
        }
        if let starred {
            assignments.append("starred=?")
            values.append(starred ? 1 : 0)
        }
        guard !assignments.isEmpty else {
            guard let unchanged = try event(id: id) else { throw StoreError.invalidPlate("row \(id)") }
            return unchanged
        }
        values.append(id)
        let sql = "UPDATE events SET \(assignments.joined(separator: ", ")) WHERE id=?;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let v as String: sqlite3_bind_text(stmt, index, v, -1, Self.transient)
            case let v as Int: sqlite3_bind_int(stmt, index, Int32(v))
            case let v as Int64: sqlite3_bind_int64(stmt, index, v)
            default: sqlite3_bind_null(stmt, index)
            }
        }
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
        guard let updated = try event(id: id) else {
            throw StoreError.stepFailed(code: code, sql: "row \(id) vanished")
        }
        return updated
    }

    /// 保留天數裁剪（設定頁 §8.4）。回傳被刪列的**兩種**截圖相對路徑（裁切＋全景），讓呼叫端
    /// 去檔案系統刪檔：資料庫不該假裝知道 `crops/` 被放在哪個 container。只回裁切路徑的話，
    /// 全景檔會變成孤兒永遠留在手機裡 —— 那正是這支 App 最容易被抱怨的那種漏。
    /// 標星的列一律留 — 使用者特別留下的紀錄不該被一個全域開關無聲吃掉。
    public struct PruneResult: Equatable, Sendable {
        public var deleted: Int
        public var imagePaths: [String]
        public init(deleted: Int, imagePaths: [String]) {
            self.deleted = deleted
            self.imagePaths = imagePaths
        }
    }

    @discardableResult
    public func prune(olderThan cutoff: Date, keepStarred: Bool = true) throws -> PruneResult {
        let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000)
        let sql = "SELECT id, image_path, full_image_path FROM events WHERE ts_ms < ?"
            + (keepStarred ? " AND starred = 0;" : ";")
        var ids: [Int64] = []
        var paths: [String] = []
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cutoffMs)
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(stmt, 0))
            if let path = Self.text(stmt, 1) { paths.append(path) }
            if let full = Self.text(stmt, 2) { paths.append(full) }
        }
        guard !ids.isEmpty else { return PruneResult(deleted: 0, imagePaths: []) }
        // One transaction: a prune that dies halfway must not leave half a retention window.
        try Self.execute(db, "BEGIN;")
        for id in ids {
            let delete = try Self.prepare(db, "DELETE FROM events WHERE id=?;")
            defer { sqlite3_finalize(delete) }
            sqlite3_bind_int64(delete, 1, id)
            let code = sqlite3_step(delete)
            guard code == SQLITE_DONE else {
                try Self.execute(db, "ROLLBACK;")
                throw StoreError.stepFailed(code: code, sql: "prune id \(id)")
            }
        }
        try Self.execute(db, "COMMIT;")
        return PruneResult(deleted: ids.count, imagePaths: paths)
    }

    // MARK: - watched plates (§8.3)

    /// Add or replace a watched plate, stored in canonical form (`ADF-1101`).
    ///
    /// Replace, not merge: a re-watch with no `note` clears the note.  The list editor always
    /// submits the whole row, so partial-update semantics here would only hide a missing field
    /// instead of showing it in the saved row.
    @discardableResult
    public func watch(_ plate: WatchedPlate) throws -> WatchedPlate {
        guard let canonical = PlateGrammar.canonical(plate.plate) else {
            throw StoreError.invalidPlate(plate.plate)
        }
        var entry = plate
        entry.plate = canonical
        let sql = """
        INSERT INTO watched_plates(plate, note, name, phone, notify,
                                   quiet_start_minute, quiet_end_minute, created_ms)
        VALUES(?,?,?,?,?,?,?,?)
        ON CONFLICT(plate) DO UPDATE SET note=excluded.note, name=excluded.name,
               phone=excluded.phone, notify=excluded.notify,
               quiet_start_minute=excluded.quiet_start_minute, quiet_end_minute=excluded.quiet_end_minute;
        """
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, canonical, -1, Self.transient)
        Self.bind(entry.note, at: 2, stmt)
        Self.bind(entry.name, at: 3, stmt)
        Self.bind(entry.phone, at: 4, stmt)
        sqlite3_bind_int(stmt, 5, entry.notify ? 1 : 0)
        if let start = entry.quietStartMinute { sqlite3_bind_int(stmt, 6, Int32(start)) }
        else { sqlite3_bind_null(stmt, 6) }
        if let end = entry.quietEndMinute { sqlite3_bind_int(stmt, 7, Int32(end)) }
        else { sqlite3_bind_null(stmt, 7) }
        sqlite3_bind_int64(stmt, 8, Int64(entry.created.timeIntervalSince1970 * 1000))
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
        return entry
    }

    public func watched() throws -> [WatchedPlate] {
        // `created_ms DESC` 加上車號當第二位：毫秒分辨率下，同一毫秒加進兩筆（連點兩次加入、
        // 或從備份還原）之前會在同一個畫面的兩次刷新之間交換順序 —— 名單在手指底下自己重排，
        // 比任何一個特定順序都糟。
        let sql = """
        SELECT plate, note, name, phone, notify, quiet_start_minute, quiet_end_minute, created_ms
        FROM watched_plates ORDER BY created_ms DESC, plate ASC;
        """
        return try Self.watchedRows(try Self.prepare(db, sql))
    }

    /// Lookup that ignores hyphen and case: the row may have been typed by hand while the
    /// match happens on a repaired read.
    public func watched(plate: String) throws -> WatchedPlate? {
        guard let canonical = PlateGrammar.canonical(plate) else { return nil }
        let sql = """
        SELECT plate, note, name, phone, notify, quiet_start_minute, quiet_end_minute, created_ms
        FROM watched_plates WHERE plate=?;
        """
        let stmt = try Self.prepare(db, sql)
        sqlite3_bind_text(stmt, 1, canonical, -1, Self.transient)
        return try Self.watchedRows(stmt).first
    }

    @discardableResult
    public func unwatch(plate: String) throws -> Bool {
        guard let canonical = PlateGrammar.canonical(plate) else { return false }
        let stmt = try Self.prepare(db, "DELETE FROM watched_plates WHERE plate=?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, canonical, -1, Self.transient)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: "unwatch") }
        return sqlite3_changes(db) > 0
    }

    private static func watchedRows(_ stmt: OpaquePointer?) throws -> [WatchedPlate] {
        defer { sqlite3_finalize(stmt) }
        var out: [WatchedPlate] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(WatchedPlate(
                plate: text(stmt, 0) ?? "",
                name: text(stmt, 2),
                phone: text(stmt, 3),
                note: text(stmt, 1),
                notify: sqlite3_column_int(stmt, 4) != 0,
                quietStartMinute: Self.int(stmt, 5),
                quietEndMinute: Self.int(stmt, 6),
                created: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 7)) / 1000)))
        }
        return out
    }

    @discardableResult
    public func delete(id: Int64) throws -> Bool {
        let sql = "DELETE FROM events WHERE id=?;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: sql) }
        return sqlite3_changes(db) > 0
    }

    // MARK: - reads

    public func all(limit: Int = 200, offset: Int = 0) throws -> [PlateEvent] {
        try Self.rows(db, """
            SELECT \(Self.selectColumns) FROM events ORDER BY ts_ms DESC LIMIT ? OFFSET ?;
            """, bind: [limit, offset])
    }

    /// Newest-first search over plate and address; empty query returns everything.
    /// `kinds` / `starredOnly` back the record filters in §8.2: 汽車 and 機車 are each *two*
    /// layouts (new + old), so the filter takes a set rather than one `PlateKind`.
    public func search(_ query: String, kinds: [PlateKind] = [], starredOnly: Bool = false,
                       limit: Int = 200) throws -> [PlateEvent] {
        var clauses: [String] = []
        var binds: [Any] = []
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            // Search must survive the hyphen in *both* directions: rows are stored as
            // `ADF-1101` (spec §5 display form), people type `ADF1101`, and a paste from
            // somewhere else arrives hyphenated.  Stripping it from the query and from the
            // column makes all three hit.  Addresses keep the raw query.
            clauses.append("(replace(plate, '-', '') LIKE ? ESCAPE '\\' OR address LIKE ? ESCAPE '\\')")
            let plateKey = Self.escapeLike(q.uppercased().replacingOccurrences(of: "-", with: ""))
            binds.append("%\(plateKey)%")
            binds.append("%\(Self.escapeLike(q))%")
        }
        if !kinds.isEmpty {
            clauses.append("plate_type IN (" + Array(repeating: "?", count: kinds.count).joined(separator: ",") + ")")
            binds.append(contentsOf: kinds.map(\.rawValue))
        }
        if starredOnly { clauses.append("starred=1") }
        binds.append(limit)
        let filter = clauses.isEmpty ? "" : " WHERE \(clauses.joined(separator: " AND "))"
        return try Self.rows(db, """
            SELECT \(Self.selectColumns) FROM events\(filter) ORDER BY ts_ms DESC LIMIT ?;
            """, bind: binds)
    }

    public func event(id: Int64) throws -> PlateEvent? {
        try Self.rows(db, "SELECT \(Self.selectColumns) FROM events WHERE id=?;", bind: [Int(id)]).first
    }

    /// Rows whose address still owes a lookup.
    public func needingGeocode(limit: Int = 20) throws -> [PlateEvent] {
        try Self.rows(db, """
            SELECT \(Self.selectColumns) FROM events
            WHERE geocode_state IN ('pending','failed') AND lat IS NOT NULL ORDER BY ts_ms DESC LIMIT ?;
            """, bind: [limit])
    }

    public func count() throws -> Int {
        let sql = "SELECT COUNT(*) FROM events;"
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Distinct plates, most recent first — the "誰的車" list the user actually skims.
    public func distinctPlates(limit: Int = 100) throws -> [String] {
        let sql = """
        SELECT plate FROM events GROUP BY plate ORDER BY MAX(ts_ms) DESC LIMIT ?;
        """
        let stmt = try Self.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let s = Self.text(stmt, 0) { out.append(s) }
        }
        return out
    }

    // MARK: - plumbing

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `%` and `_` are LIKE wildcards, so a query containing one must not silently turn into a
    /// pattern.  Paired with `ESCAPE '\'` in `search`.  Quotes are *not* doubled: every value
    /// is bound rather than interpolated, and the v1 habit of doubling them turned a real `'`
    /// into two when someone searched for `O'neil`.
    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func prepare(_ handle: OpaquePointer?, _ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard code == SQLITE_OK else { throw StoreError.prepareFailed(code: code, sql: sql) }
        return stmt
    }

    private static func execute(_ handle: OpaquePointer?, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &error)
        if code != SQLITE_OK {
            let detail = error.map { String(cString: $0) } ?? ""
            sqlite3_free(error)
            throw StoreError.migrationFailed(detail)
        }
    }

    private static func meta(_ handle: OpaquePointer?, _ key: String) throws -> String? {
        let stmt = try Self.prepare(handle, "SELECT value FROM meta WHERE key=?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return text(stmt, 0)
    }

    private static func setMeta(_ handle: OpaquePointer?, _ key: String, _ value: String) throws {
        let stmt = try Self.prepare(handle, "INSERT OR REPLACE INTO meta(key, value) VALUES(?,?);")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, value, -1, Self.transient)
        let code = sqlite3_step(stmt)
        guard code == SQLITE_DONE else { throw StoreError.stepFailed(code: code, sql: "meta set") }
    }

    private static func bind(_ value: String?, at index: inout Int32, _ stmt: OpaquePointer?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, Self.transient) }
        else { sqlite3_bind_null(stmt, index) }
        index += 1
    }

    private static func bind(_ value: Double?, at index: inout Int32, _ stmt: OpaquePointer?) {
        if let value { sqlite3_bind_double(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
        index += 1
    }

    private static func bind(_ value: String?, at index: Int32, _ stmt: OpaquePointer?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, Self.transient) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private static func text(_ stmt: OpaquePointer?, _ column: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: cString)
    }

    private static func double(_ stmt: OpaquePointer?, _ column: Int32) -> Double? {
        sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, column)
    }

    private static func int(_ stmt: OpaquePointer?, _ column: Int32) -> Int? {
        sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, column))
    }

    private enum Column: Int32 {
        case id = 0, ts, plate, plateRaw, repairFrom, kind, direction
        case confRaw, confGram, confFused, framesVoted, detectorScore, ocrProb, sharpness, boxWidth
        case imagePath, lat, lon, accuracy, geocodeState, address, engine, note, starred, fullImagePath
    }

    private static func rows(_ handle: OpaquePointer?, _ sqlText: String, bind binds: [Any]) throws -> [PlateEvent] {
        let stmt = try Self.prepare(handle, sqlText)
        defer { sqlite3_finalize(stmt) }
        for (i, value) in binds.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case let v as Int: sqlite3_bind_int(stmt, index, Int32(v))
            case let v as Int64: sqlite3_bind_int64(stmt, index, v)
            case let v as Double: sqlite3_bind_double(stmt, index, v)
            case let v as String: sqlite3_bind_text(stmt, index, v, -1, Self.transient)
            default: sqlite3_bind_null(stmt, index)
            }
        }
        var out: [PlateEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(PlateEvent(
                id: sqlite3_column_int64(stmt, Column.id.rawValue),
                timestamp: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, Column.ts.rawValue)) / 1000),
                plate: Self.text(stmt, Column.plate.rawValue) ?? "",
                plateRaw: Self.text(stmt, Column.plateRaw.rawValue) ?? "",
                repairFrom: Self.text(stmt, Column.repairFrom.rawValue),
                kind: PlateKind(rawValue: Self.text(stmt, Column.kind.rawValue) ?? ""),
                direction: Self.text(stmt, Column.direction.rawValue),
                confidenceRaw: sqlite3_column_double(stmt, Column.confRaw.rawValue),
                confidenceGram: sqlite3_column_double(stmt, Column.confGram.rawValue),
                confidenceFused: sqlite3_column_double(stmt, Column.confFused.rawValue),
                framesVoted: Int(sqlite3_column_int(stmt, Column.framesVoted.rawValue)),
                detectorScore: double(stmt, Column.detectorScore.rawValue),
                ocrMeanProb: double(stmt, Column.ocrProb.rawValue),
                sharpness: double(stmt, Column.sharpness.rawValue),
                boxWidthPx: int(stmt, Column.boxWidth.rawValue),
                imagePath: Self.text(stmt, Column.imagePath.rawValue),
                latitude: double(stmt, Column.lat.rawValue),
                longitude: double(stmt, Column.lon.rawValue),
                locationAccuracy: double(stmt, Column.accuracy.rawValue),
                geocodeState: GeocodeState(rawValue: Self.text(stmt, Column.geocodeState.rawValue) ?? "off") ?? .off,
                address: Self.text(stmt, Column.address.rawValue),
                engine: Self.text(stmt, Column.engine.rawValue) ?? "",
                note: Self.text(stmt, Column.note.rawValue),
                starred: sqlite3_column_int(stmt, Column.starred.rawValue) != 0,
                fullImagePath: Self.text(stmt, Column.fullImagePath.rawValue)))
        }
        return out
    }
}
