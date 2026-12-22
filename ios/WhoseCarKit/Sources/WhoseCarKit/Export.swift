// 匯出（規格 P0 #7、§8.2「單筆分享」）。
//
// Written as pure string builders, not as a file-writing service: the app's only copy of the
// data is this database, so "what would the user get if they tapped 匯出" has to be assertable
// in a test without touching the filesystem or a share sheet.
import Foundation

public enum PlateExport {
    /// Column order is the contract with whatever spreadsheet the file ends up in.
    /// Names follow the SQLite columns (spec §7.1) so a row can be traced back to the store.
    public static let columns = [
        "id", "ts_iso8601", "plate", "plate_type", "plate_raw", "repair_from",
        "confidence_raw", "confidence_grammar", "confidence_fused", "frames_voted",
        "detector_score", "ocr_mean_prob", "sharpness", "box_width_px",
        "lat", "lon", "location_accuracy_m", "geocode_state", "address",
        "engine", "note", "starred", "image_path",
    ]

    /// Fixed UTC for the timestamp.  A CSV whose times shift with the machine's locale is not
    /// comparable against the server's `events` table, and this file is exactly the thing a
    /// user opens side by side with it.
    ///
    /// `nonisolated(unsafe)` because Swift 6 cannot know what this formatter guarantees: its
    /// configuration is set once here and never mutated, and `string(from:)` on an immutable
    /// `ISO8601DateFormatter` is documented thread-safe.
    nonisolated(unsafe) public static let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    // MARK: - CSV

    public static func csv(_ events: [PlateEvent]) -> String {
        var lines = [columns.joined(separator: ",")]
        lines.append(contentsOf: events.map { row in
            values(of: row).map(escape).joined(separator: ",")
        })
        // CRLF + BOM: the file is written on an iPhone and opened in Excel, which needs both
        // to show 中文 addresses instead of mojibake.
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }

    /// RFC 4180 quoting, plus the spreadsheet-formula guard: every field here that came from
    /// OCR or a keyboard is untrusted input, and `=HYPERLINK(...)` in an address is a real
    /// vector once the CSV is opened on a desktop.
    static func escape(_ field: String) -> String {
        var text = field
        if let first = text.first, "=+-@\t\r".contains(first) {
            text = "'" + text
        }
        guard text.contains(",") || text.contains("\"") || text.contains("\n") || text.contains("\r")
        else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - JSON

    /// Stable, versioned envelope so a later schema change is visible to whatever reads the file.
    public static func json(_ events: [PlateEvent], exportedAt: Date = Date(),
                           appVersion: String = "0.1.0") throws -> Data {
        var payload: [String: Any] = [
            "app": "誰的車 / Whose Car?",
            "schema": 1,
            "exported_at": timestamp.string(from: exportedAt),
            "app_version": appVersion,
            "count": events.count,
        ]
        payload["events"] = events.map(dictionary)
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
    }

    static func dictionary(_ event: PlateEvent) -> [String: Any] {
        var out: [String: Any] = [
            "id": event.id,
            "ts_iso8601": timestamp.string(from: event.timestamp),
            "plate": event.plate,
            "plate_raw": event.plateRaw,
            "confidence_raw": event.confidenceRaw,
            "confidence_grammar": event.confidenceGram,
            "confidence_fused": event.confidenceFused,
            "frames_voted": event.framesVoted,
            "geocode_state": event.geocodeState.rawValue,
            "engine": event.engine,
            "starred": event.starred,
        ]
        out["plate_type"] = event.kind?.rawValue
        out["direction"] = event.direction
        out["repair_from"] = event.repairFrom
        out["detector_score"] = event.detectorScore
        out["ocr_mean_prob"] = event.ocrMeanProb
        out["sharpness"] = event.sharpness
        out["box_width_px"] = event.boxWidthPx
        out["image_path"] = event.imagePath
        out["lat"] = event.latitude
        out["lon"] = event.longitude
        out["location_accuracy_m"] = event.locationAccuracy
        out["address"] = event.address
        out["note"] = event.note
        return out
    }

    // MARK: - single record

    /// The 單筆分享 text, and the body of the local notification for a watched plate.
    /// Deliberately short enough to survive into Messages/Line without looking like a dump.
    public static func shareText(_ event: PlateEvent) -> String {
        var lines = [event.plate]
        if let kind = event.kind { lines.append(kind.label) }
        lines.append(timestamp.string(from: event.timestamp))
        lines.append("信心度 \(Int((event.confidenceFused * 100).rounded()))%／\(event.framesVoted) 幀")
        if let address = event.address, !address.isEmpty {
            lines.append(address)
        } else if let lat = event.latitude, let lon = event.longitude {
            lines.append(String(format: "%.5f, %.5f（地址待補）", lat, lon))
        } else {
            lines.append("未存定位")
        }
        let repairs = RepairTrace.decode(event.repairFrom)
        if !repairs.isEmpty {
            lines.append("修補：" + repairs.map(\.description).joined(separator: "、"))
        }
        if let note = event.note, !note.isEmpty { lines.append("備註：\(note)") }
        return lines.joined(separator: "\n")
    }

    /// `Optional.map(String.init)` alone is ambiguous enough to stall the type checker inside a
    /// 23-field array literal, and a helper is also the clearest place to say what an absent
    /// measurement looks like in a spreadsheet: empty, never `nil` and never `0`.
    static func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
    static func number(_ value: Int?) -> String { value.map { String($0) } ?? "" }

    /// One record's fields, in the same order as `columns`.
    static func values(of event: PlateEvent) -> [String] {
        [
            String(event.id),
            timestamp.string(from: event.timestamp),
            event.plate,
            event.kind?.rawValue ?? "",
            event.plateRaw,
            event.repairFrom ?? "",
            String(event.confidenceRaw),
            String(event.confidenceGram),
            String(event.confidenceFused),
            String(event.framesVoted),
            number(event.detectorScore),
            number(event.ocrMeanProb),
            number(event.sharpness),
            number(event.boxWidthPx),
            number(event.latitude),
            number(event.longitude),
            number(event.locationAccuracy),
            event.geocodeState.rawValue,
            event.address ?? "",
            event.engine,
            event.note ?? "",
            event.starred ? "1" : "0",
            event.imagePath ?? "",
        ]
    }
}
