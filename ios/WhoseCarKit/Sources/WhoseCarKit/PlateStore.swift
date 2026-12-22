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
    public var latitude: Double?
    public var longitude: Double?
    public var locationAccuracy: Double?
    public var geocodeState: GeocodeState
    public var address: String?
    /// Which engine produced the read, because Vision and the ONNX path have different
    /// confidence semantics (see Confidence.swift).
    public var engine: String
    public var note: String?

    public init(id: Int64 = 0, timestamp: Date, plate: String, plateRaw: String, repairFrom: String? = nil,
                kind: PlateKind? = nil, direction: String? = nil, confidenceRaw: Double = 0,
                confidenceGram: Double = 0, confidenceFused: Double = 0, framesVoted: Int = 1,
                detectorScore: Double? = nil, ocrMeanProb: Double? = nil, sharpness: Double? = nil,
                boxWidthPx: Int? = nil, imagePath: String? = nil, latitude: Double? = nil,
                longitude: Double? = nil, locationAccuracy: Double? = nil,
                geocodeState: GeocodeState = .off, address: String? = nil, engine: String, note: String? = nil) {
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
}

/// Thin, explicit SQLite wrapper (no ORM): the schema is small and the app's whole value
/// proposition is that nothing leaves the device, so the write path should be readable.
public actor PlateStore {
    /// sqlite3's handle is not Sendable; access is serialized by the actor, and `deinit`
    /// needs it to close the database, so it is marked nonisolated(unsafe) explicitly.
    nonisolated(unsafe) private var db: OpaquePointer?
    public let path: String

    static let schemaVersion = 1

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
          note TEXT
        );
        """)
        try Self.execute(handle, "CREATE INDEX IF NOT EXISTS events_ts ON events(ts_ms DESC);")
        try Self.execute(handle, "CREATE INDEX IF NOT EXISTS events_plate ON events(plate);")

        let v = try meta(handle, "schema_version")
        if v == nil {
            try setMeta(handle, "schema_version", String(schemaVersion))
        } else if let v, Int(v) ?? 0 > schemaVersion {
            throw StoreError.migrationFailed("database is newer than this build (\(v))")
        }
    }

    // MARK: - writes

    @discardableResult
    public func insert(_ event: PlateEvent) throws -> Int64 {
        let sql = """
        INSERT INTO events(ts_ms, plate, plate_raw, repair_from, plate_type, direction,
                           confidence_raw, confidence_gram, confidence_fused, frames_voted,
                           detector_score, ocr_mean_prob, sharpness, box_width_px, image_path,
                           lat, lon, location_accuracy, geocode_state, address, engine, note)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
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
        try Self.rows(db, "SELECT * FROM events ORDER BY ts_ms DESC LIMIT ? OFFSET ?;", bind: [limit, offset])
    }

    /// Newest-first search over plate and address; empty query returns everything.
    public func search(_ query: String, limit: Int = 200) throws -> [PlateEvent] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return try all(limit: limit) }
        let pattern = "%\(q.replacingOccurrences(of: "'", with: "''"))%"
        return try Self.rows(db, "SELECT * FROM events WHERE plate LIKE ? OR address LIKE ? ORDER BY ts_ms DESC LIMIT ?;",
                        bind: [pattern, pattern, limit])
    }

    public func event(id: Int64) throws -> PlateEvent? {
        try Self.rows(db, "SELECT * FROM events WHERE id=?;", bind: [Int(id)]).first
    }

    /// Rows whose address still owes a lookup.
    public func needingGeocode(limit: Int = 20) throws -> [PlateEvent] {
        try Self.rows(db, "SELECT * FROM events WHERE geocode_state IN ('pending','failed') AND lat IS NOT NULL ORDER BY ts_ms DESC LIMIT ?;",
                 bind: [limit])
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
        case imagePath, lat, lon, accuracy, geocodeState, address, engine, note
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
                note: Self.text(stmt, Column.note.rawValue)))
        }
        return out
    }
}
