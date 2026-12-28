// 截圖比對卡（規格 §3 之 4b）＋掃描頁「最近 N 筆」浮水印（§8.1）的資料層。
//
// Why this is a kit file and not SwiftUI: the card's whole job is to say *this is what we
// think the plate says*, and that claim has to be checkable without a screen.  Splitting a
// plate into the two groups the font is drawn around, deciding light/dark from the pixels we
// actually measured, and wording "剛剛 / 3 分鐘前" are all pure functions, so `swift test`
// covers them; the view below the fold only paints the struct.
import CoreGraphics
import Foundation

/// Geometry for redrawing plate characters without changing the font's advances.
///
/// This mirrors ``draw_plate_card`` in the fixed-camera app on :8099.  A
/// narrow glyph such as ``1`` remains narrow, but receives the same fixed slot
/// width as a letter, so repeated digits cannot bunch up.
public enum PlateLayout {
    public static let slotRatio: Double = 0.375
    public static let separatorRatio: Double = 1.35

    /// One fixed slot width per character, including the separator slot.
    public static func slotWidths(for text: String, size: CGFloat) -> [CGFloat] {
        text.map { character in
            let ratio = character == "-" ? separatorRatio : slotRatio
            return size * CGFloat(ratio)
        }
    }

    /// The largest font size that keeps all fixed slots inside the card.
    public static func fittingSize(plate: String, width: CGFloat, height: CGFloat,
                                   heightRatio: CGFloat = 0.62,
                                   widthFill: CGFloat = 0.88) -> CGFloat {
        let unitSlots = plate.reduce(0.0) { total, character in
            total + (character == "-" ? separatorRatio : slotRatio)
        }
        guard unitSlots > 0, width > 0, height > 0 else { return 0 }
        return min(height * heightRatio,
                   width * widthFill / CGFloat(unitSlots))
    }
}

/// Everything the redrawn plate face needs, already decided.
public struct PlateCardModel: Equatable, Sendable {
    /// `light` = 白底黑字（白天拍的牌），`dark` = 黑底白字（夜間/逆光拍的牌）。
    public enum Theme: String, Equatable, Sendable, Codable, CaseIterable {
        case light
        case dark

        public var label: String { self == .light ? "白底黑字" : "黑底白字" }
    }

    /// Left group, as printed (`ADF`, `AB`, `1234`, `A12`).
    public var group: String
    /// Right group (`1101`, `ABC`, `3456`).
    public var serial: String
    /// Canonical plate with the hyphen, for copy/share.
    public var plate: String
    /// Vehicle class line printed under the number on the mock.
    public var kindLabel: String
    public var theme: Theme
    /// Which layout the split came from — kept so the UI can name it instead of guessing.
    public var kind: PlateKind

    public init(group: String, serial: String, plate: String, kindLabel: String,
                theme: Theme, kind: PlateKind) {
        self.group = group
        self.serial = serial
        self.plate = plate
        self.kindLabel = kindLabel
        self.theme = theme
        self.kind = kind
    }
}

public enum PlateCard {
    /// Mean luma (0...255) below which a plate crop is drawn as the dark variant.
    ///
    /// 128 is the midpoint of the scale, not a tuned constant: the card only has to *look like
    /// the photo it is checking itself against*, and `PlateCardTests` asserts the decision
    /// flips on a synthetic inverted pair rather than pretending 128 is physics.
    public static let darkLumaThreshold: Double = 128

    /// Pick the card theme from the brightness of the plate crop that produced the read.
    public static func theme(meanLuma: Double, threshold: Double = darkLumaThreshold) -> PlateCardModel.Theme {
        meanLuma < threshold ? .dark : .light
    }

    /// Mean luma of one rectangle of an 8-bit grayscale buffer.
    ///
    /// `nil` (not 0) for unusable input: a missing measurement must not be able to turn the
    /// card black, and 0 *is* black — an absent reading would silently pick the night theme.
    public static func meanLuma(ofGray gray: [UInt8], width: Int, height: Int,
                               region: CGRect? = nil) -> Double? {
        guard width > 0, height > 0, gray.count >= width * height else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let area = (region ?? bounds).intersection(bounds)
        // `intersection` returns `.null`, not nil, when the rectangles miss.
        guard !area.isNull, area.width >= 1, area.height >= 1 else { return nil }
        let x0 = max(0, Int(area.minX.rounded(.down)))
        let y0 = max(0, Int(area.minY.rounded(.down)))
        let x1 = min(width, Int(area.maxX.rounded(.up)))
        let y1 = min(height, Int(area.maxY.rounded(.up)))
        guard x1 - x0 >= 1, y1 - y0 >= 1 else { return nil }
        var sum = 0
        var count = 0
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                sum += Int(gray[row + x])
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return Double(sum) / Double(count)
    }

    /// Mean Rec.601 luma of one rectangle of a BGRA camera buffer.
    ///
    /// Same weights as `SharpnessEstimator.grayscale(fromBGRA:)` and the Vision crop path, so
    /// the number that picks the theme is the number the focus gate already computed over the
    /// same pixels.
    public static func meanLuma(ofBGRA bgra: [UInt8], width: Int, height: Int,
                               region: CGRect? = nil) -> Double? {
        guard width > 0, height > 0, bgra.count >= width * height * 4 else { return nil }
        return meanLuma(ofGray: SharpnessEstimator.grayscale(fromBGRA: bgra, width: width, height: height),
                        width: width, height: height, region: region)
    }

    /// Turn a stored/recognised plate string into the card, or `nil` when it is not a plate.
    ///
    /// Returning nil matters: the card is a claim about a number plate, so wrapping shop signs
    /// or half-read strings in a confident plate face would be the app asserting more than it
    /// knows.  Everything goes through `PlateGrammar.canonical` first, so the face always shows
    /// the same canonical string that is in the database — not whatever Vision emitted.
    public static func model(plate: String, theme: PlateCardModel.Theme = .light) -> PlateCardModel? {
        guard let canonical = PlateGrammar.canonical(plate) else { return nil }
        let folded = canonical.replacingOccurrences(of: "-", with: "")
        guard let kind = PlateGrammar.layout(of: folded) else { return nil }
        let chars = Array(folded)
        let split = kind.hyphenAfter
        guard split > 0, split < chars.count else { return nil }
        return PlateCardModel(group: String(chars[0..<split]),
                              serial: String(chars[split...]),
                              plate: PlateGrammar.display(folded, kind: kind),
                              kindLabel: kind.label,
                              theme: theme,
                              kind: kind)
    }

    /// One line of the scanner watermark: plate first, then when, then where we can say.
    ///
    /// Plate leads because that is the question the app answers ("誰的車"); time is how the user
    /// tells "just now" from a stale sighting; the place suffix is deliberately three different
    /// honest strings (§7.2) instead of a blank when the address is not there yet.
    ///
    /// - Parameter now: injectable for deterministic tests.
    public static func recentLine(for event: PlateEvent, now: Date = Date(),
                                 timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var line = "\(event.plate)　\(ago(event.timestamp, now: now, timeZone: timeZone))"
        switch event.geocodeState {
        case .off:
            break
        case .resolved:
            if let address = event.address, !address.isEmpty { line += "・\(address)" }
        case .pending:
            line += "・地點待補"
        case .failed:
            line += "・地址查失敗"
        }
        return line
    }

    /// 剛剛 / N 分鐘前 / N 小時前 / 日期 — the only time wording the watermark and the record
    /// list share, so "剛剛" cannot mean two different windows in two screens.
    public static func ago(_ timestamp: Date, now: Date = Date(),
                           timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let seconds = now.timeIntervalSince(timestamp)
        if seconds < 60 { return "剛剛" }
        if seconds < 3_600 { return "\(Int(seconds / 60)) 分鐘前" }
        if seconds < 86_400 { return "\(Int(seconds / 3_600)) 小時前" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: timestamp)
        let thisYear = calendar.dateComponents([.year], from: now).year ?? 0
        let year = parts.year ?? 0
        if year == thisYear { return "\(parts.month ?? 0)/\(parts.day ?? 0)" }
        return "\(year)/\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    /// The watermark itself: newest first, at most `limit` lines.
    ///
    /// Empty list returns `[]` (not a "尚無紀錄" placeholder) — the scanner overlay has to be
    /// able to disappear entirely rather than cover the viewfinder with chrome.
    public static func recentWatermark(for events: [PlateEvent], now: Date = Date(),
                                       limit: Int = 5) -> [String] {
        events.prefix(max(0, limit)).map { recentLine(for: $0, now: now) }
    }
}

// MARK: - 「最近」浮水印：兩個時間分開講（2026-12-25 使用者回饋）
//
// 回饋原話：「最近車牌的清單的出現時間，再跟車牌被加入監控名單時間分開，因為剛才被加入監控後，
// 出現的時間也跟著被變更了」。查證結果（他手機收回來的 events.sqlite，10 筆）：
//
//   DL-7068  9 筆  09:55:34 → 21:09:13
//   HDL-7068 1 筆  17:34:44
//
// 掃描在切到「紀錄／名單」分頁時照樣在跑（`ScannerView` 在 `TabView` 裡不會被卸載），
// 同一個車號因此會一直新增目擊列；舊浮水印只有「剛剛」這種相對時間，於是他看到的是
// 「我按了加入監控，出現時間就跟著跳」。兩件事其實毫不相干，但舊介面沒有能力把這件事講出來。
// 所以這裡把兩條來源拆成兩個欄位，而且**目擊時間一定是時鐘時間**，不再只用相對措辭。
public struct RecentEntry: Equatable, Sendable, Identifiable {
    public var plate: String
    /// 目擊時間：`events` 裡這個車號**最新一筆**的 timestamp。加入／編輯監控都不會碰到它。
    public var lastSeen: Date
    /// 折疊進這一行的目擊次數。真機實測同一車號 9 筆，不折疊會佔掉整個浮水印。
    public var sightings: Int
    /// 加入監控時間：`watched_plates.created_ms`。不在名單上 = nil。
    /// 這是第二個時間，和 `lastSeen` 不同來源；編輯姓名電話不會改它（`PlateStore.watch`
    /// 的 `ON CONFLICT DO UPDATE` 刻意不含 `created_ms`）。
    public var watchAdded: Date?
    /// 地址狀態後綴（§7.2 那三種誠實文案之一，或空字串）。
    public var placeSuffix: String

    public var id: String { plate }

    public init(plate: String, lastSeen: Date, sightings: Int = 1, watchAdded: Date? = nil,
                placeSuffix: String = "") {
        self.plate = plate
        self.lastSeen = lastSeen
        self.sightings = sightings
        self.watchAdded = watchAdded
        self.placeSuffix = placeSuffix
    }
}

public extension PlateCard {
    /// Fold the sighting rows into one line per plate, newest first, and attach the watch-list
    /// timestamp as a *separate* field.
    ///
    /// Newest row wins for `lastSeen`, and the geocode wording comes from that same newest row,
    /// so the line never mixes a time from one sighting with an address from another.
    static func recentEntries(for events: [PlateEvent], watched: [WatchedPlate],
                              limit: Int = 5) -> [RecentEntry] {
        recentEntries(for: events,
                      watchAddedAt: Dictionary(uniqueKeysWithValues: watched.map { ($0.plate, $0.created) }),
                      limit: limit)
    }

    /// Same thing from an already-cached plate → 加入時間 map.  The app keeps that cache next to
    /// the contact fields it needs for the hit banner, and folding must not force a second query.
    static func recentEntries(for events: [PlateEvent], watchAddedAt: [String: Date],
                              limit: Int = 5) -> [RecentEntry] {
        var newest: [String: PlateEvent] = [:]
        var counts: [String: Int] = [:]
        for event in events {
            counts[event.plate, default: 0] += 1
            if let seen = newest[event.plate], seen.timestamp >= event.timestamp { continue }
            newest[event.plate] = event
        }
        return newest.values
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(0, limit))
            .map { event in
                RecentEntry(plate: event.plate,
                            lastSeen: event.timestamp,
                            sightings: counts[event.plate] ?? 1,
                            watchAdded: watchAddedAt[event.plate],
                            placeSuffix: placeSuffix(for: event))
            }
    }

    /// 折疊後的地點後綴，邏輯與 `recentLine` 完全相同（同一個 §7.2 規則不能有兩份）。
    static func placeSuffix(for event: PlateEvent) -> String {
        switch event.geocodeState {
        case .off: return ""
        case .resolved: return (event.address?.isEmpty == false) ? "・\(event.address!)" : ""
        case .pending: return "・地點待補"
        case .failed: return "・地址查失敗"
        }
    }

    /// 時鐘時間。同一天只給 `21:09:13`（浮水印要窄），跨天才補日期。
    /// 這裡用秒，是因為他這一晚就是靠「21:09:13 變成 21:09:55」才看出掃描還在跑；
    /// 只顯示到分的話，那個差異根本看不見。
    static func clock(_ date: Date, now: Date = Date(),
                      timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let sameDay = calendar.isDate(date, inSameDayAs: now)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = sameDay ? "HH:mm:ss" : "MM/dd HH:mm"
        return format.string(from: date)
    }

    /// 第一行：車號＋目擊時鐘＋（相對時間）＋折疊次數。
    /// 「剛剛」留著是為了不用心算，但它一定跟在同一個絕對時間後面——相對時間單獨出現時，
    /// 就又會變回「同一列的時間自己會跳」那種無法查證的感覺。
    static func sightingText(_ entry: RecentEntry, now: Date = Date(),
                             timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var line = "\(entry.plate)　\(clock(entry.lastSeen, now: now, timeZone: timeZone))"
        line += "（\(ago(entry.lastSeen, now: now, timeZone: timeZone))）"
        if entry.sightings > 1 { line += "・這車號看到 \(entry.sightings) 次" }
        line += entry.placeSuffix
        return line
    }

    /// 第二行，只在名單上才有：加入監控的時間。不在名單上回 `nil`（不畫空的第二行）。
    /// 用「加入」而不是「監控」當動詞，是因為這兩個時間的差別就是「看到」與「記下來」。
    static func watchText(_ entry: RecentEntry, timeZone: TimeZone = .autoupdatingCurrent) -> String? {
        guard let added = entry.watchAdded else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = calendar.isDate(added, inSameDayAs: entry.lastSeen) ? "HH:mm" : "MM/dd HH:mm"
        return "已監控・\(format.string(from: added)) 加入"
    }
}
