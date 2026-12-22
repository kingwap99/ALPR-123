// 截圖比對卡（規格 §3 之 4b）＋掃描頁「最近 N 筆」浮水印（§8.1）的資料層。
//
// Why this is a kit file and not SwiftUI: the card's whole job is to say *this is what we
// think the plate says*, and that claim has to be checkable without a screen.  Splitting a
// plate into the two groups the font is drawn around, deciding light/dark from the pixels we
// actually measured, and wording "剛剛 / 3 分鐘前" are all pure functions, so `swift test`
// covers them; the view below the fold only paints the struct.
import CoreGraphics
import Foundation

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
