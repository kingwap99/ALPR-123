// 截圖比對卡與浮水印的資料層測試（規格 §3 之 4b、§8.1）。
//
// The card is the one place the app redraws a number instead of showing pixels, so the two
// things that must never silently break are: (1) the split into printed groups per layout —
// a card that draws `AD` + `F1101` looks authoritative and is wrong — and (2) the card not
// appearing at all for something that is not a plate.
import CoreGraphics
import Foundation
import Testing

@testable import WhoseCarKit

@Suite("牌卡的固定字元槽位")
struct PlateLayoutTests {
    @Test("1 与字母用同一槽位；分隔符维持自己的宽槽")
    func repeatedDigitsHaveUniformPitch() {
        let ones = PlateLayout.slotWidths(for: "1111", size: 100)
        #expect(ones == [37.5, 37.5, 37.5, 37.5])
        let letters = PlateLayout.slotWidths(for: "ABC", size: 100)
        #expect(letters == Array(ones.prefix(3)))
        let separator = PlateLayout.slotWidths(for: "A-1", size: 100)
        #expect(separator[1] == 135)
        #expect(separator[1] > separator[0])
    }

    @Test("四种牌面在真实比例下都取得正数字号且不超过安全边距")
    func plateFormatsFitTheCard() {
        for plate in ["ABC-1234", "AB-1234", "A12-3456", "1234-ABC"] {
            let width = 474.0, height = 200.0
            let size = PlateLayout.fittingSize(plate: plate, width: width, height: height)
            let slots = PlateLayout.slotWidths(for: plate, size: size).reduce(0, +)
            #expect(size > 0)
            #expect(slots <= width * 0.88)
            #expect(size <= height * 0.62)
        }
    }
}

@Suite("截圖比對卡")
struct PlateCardModelTests {
    @Test("四種 P0 型別都照實際印刷位置切開")
    func splitsPerKind() throws {
        let cases: [(String, String, String, PlateKind)] = [
            ("ADF-1101", "ADF", "1101", .carNew),
            ("AB-1234", "AB", "1234", .carOld),
            ("1234-ABC", "1234", "ABC", .motorcycleOld),
            // D-4 the user asked for: the new motorcycle plate splits after three characters.
            ("A12-3456", "A12", "3456", .motorcycleNew),
        ]
        for (plate, group, serial, kind) in cases {
            let card = try #require(PlateCard.model(plate: plate), "\(plate) 應該畫得出牌卡")
            #expect(card.group == group, "\(plate) 左半組切成 \(card.group)")
            #expect(card.serial == serial, "\(plate) 右半組切成 \(card.serial)")
            #expect(card.plate == plate, "牌卡上的車號要與入庫的正規形一致")
            #expect(card.kind == kind)
            #expect(card.kindLabel == kind.label)
        }
    }

    @Test("髒字串先進文法再畫：adf1101 也要出 ADF-1101 的牌面")
    func dirtyInputIsCanonicalised() throws {
        let card = try #require(PlateCard.model(plate: "adf 1101"))
        #expect(card.plate == "ADF-1101")
        #expect(card.group == "ADF" && card.serial == "1101")
    }

    @Test("不是車號的東西不畫牌卡，包括中文與店名")
    func nonPlatesHaveNoCard() {
        // §4.6：擷取到的中文行、地址、營業資訊都不能被包裝成一塊確信的牌面。
        for noise in ["TOYOTA", "台北市中正區", "小客車出租", "營業中 0800-123-456", "", "-", "ADF110", "ABC12345"] {
            #expect(PlateCard.model(plate: noise) == nil, "「\(noise)」不該畫出牌卡")
        }
    }

    @Test("暗拍走黑底白字：亮度閘門要能被反色樣本翻轉")
    func themeFollowsLuma() throws {
        let width = 40, height = 20
        // White plate face: BGR = 245,245,245 with one padding byte.
        var bright = [UInt8](repeating: 0, count: width * height * 4)
        // Night plate face: same layout, inverted.
        var dark = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            bright[i * 4] = 245; bright[i * 4 + 1] = 245; bright[i * 4 + 2] = 245
            dark[i * 4] = 10; dark[i * 4 + 1] = 10; dark[i * 4 + 2] = 10
        }
        let brightLuma = try #require(PlateCard.meanLuma(ofBGRA: bright, width: width, height: height))
        let darkLuma = try #require(PlateCard.meanLuma(ofBGRA: dark, width: width, height: height))
        #expect(brightLuma > PlateCard.darkLumaThreshold, "白牌面亮度只有 \(brightLuma)")
        #expect(darkLuma < PlateCard.darkLumaThreshold, "夜拍牌面亮度有 \(darkLuma)")
        #expect(PlateCard.theme(meanLuma: brightLuma) == .light)
        #expect(PlateCard.theme(meanLuma: darkLuma) == .dark)
        // Rec.601 luma of a mid grey, checked against the weights rather than trusted.
        var grey = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) { grey[i * 4] = 7; grey[i * 4 + 1] = 7; grey[i * 4 + 2] = 7 }
        let greyLuma = try #require(PlateCard.meanLuma(ofBGRA: grey, width: width, height: height))
        #expect(abs(greyLuma - 7) < 1, "灰階權重跑掉了：\(greyLuma)")
    }

    @Test("亮度只算車牌框，框外不參與；框不合法回 nil 而不是 0")
    func lumaIsRegional() throws {
        let width = 40, height = 20
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value: UInt8 = x < width / 2 ? 250 : 5
                let i = (y * width + x) * 4
                bgra[i] = value; bgra[i + 1] = value; bgra[i + 2] = value
            }
        }
        let left = try #require(PlateCard.meanLuma(ofBGRA: bgra, width: width, height: height,
                                                  region: CGRect(x: 0, y: 0, width: width / 2, height: height)))
        let right = try #require(PlateCard.meanLuma(ofBGRA: bgra, width: width, height: height,
                                                   region: CGRect(x: width / 2, y: 0, width: width / 2, height: height)))
        #expect(left > 200 && right < 50, "左右兩半：\(left) / \(right)")
        #expect(PlateCard.theme(meanLuma: left) == .light && PlateCard.theme(meanLuma: right) == .dark)
        // Whole frame is the average of both halves — proof the region actually selected pixels.
        let whole = try #require(PlateCard.meanLuma(ofBGRA: bgra, width: width, height: height))
        #expect(whole > right && whole < left)
        // Off-buffer region and short buffers must be nil: a missing reading may not paint 黑底.
        #expect(PlateCard.meanLuma(ofBGRA: bgra, width: width, height: height,
                                  region: CGRect(x: 500, y: 0, width: 10, height: 10)) == nil)
        #expect(PlateCard.meanLuma(ofBGRA: [0, 0, 0], width: 4, height: 4) == nil)
        #expect(PlateCard.meanLuma(ofBGRA: bgra, width: 0, height: 10) == nil)
    }
}

@Suite("掃描頁最近 N 筆浮水印")
struct PlateWatermarkTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ plate: String, secondsAgo: Double, state: GeocodeState = .off,
                       address: String? = nil) -> PlateEvent {
        PlateEvent(timestamp: now.addingTimeInterval(-secondsAgo), plate: plate, plateRaw: plate,
                   geocodeState: state, address: address, engine: "vision-fast")
    }

    @Test("時間以車號開頭，並且把剛剛/分鐘/小時/日期四段都講對")
    func relativeTime() {
        // `now` has to be passed in: the fixture clock is pinned, so a real `Date()` would put
        // every row in the future and the whole suite would read "剛剛" forever.
        func line(_ plate: String, _ secondsAgo: Double) -> String {
            PlateCard.recentLine(for: event(plate, secondsAgo: secondsAgo), now: now)
        }
        #expect(line("ADF-1101", 3).hasPrefix("ADF-1101"))
        #expect(line("ADF-1101", 3).contains("剛剛"))
        #expect(line("ADF-1101", 59).contains("剛剛"))
        #expect(line("ADF-1101", 61).contains("1 分鐘前"))
        #expect(line("ADF-1101", 359).contains("5 分鐘前"))
        #expect(line("ADF-1101", 3_599).contains("59 分鐘前"))
        #expect(line("ADF-1101", 3_600).contains("1 小時前"))
        #expect(line("ADF-1101", 7_200).contains("2 小時前"))
        let old = line("ADF-1101", 86_400 * 40)
        #expect(!old.contains("小時前") && !old.contains("分鐘前"), "超過一天還講相對時間：\(old)")
        #expect(old.contains("ADF-1101") && old.contains("/"), "超過一天要改用日期：\(old)")
    }

    @Test("定位三狀態在浮水印上各說各的話，不藏「地點待補」")
    func geocodeStates() {
        #expect(!PlateCard.recentLine(for: event("ADF-1101", secondsAgo: 5))
            .contains("待補"), "關了定位不該提地點")
        #expect(PlateCard.recentLine(for: event("ADF-1101", secondsAgo: 5, state: .pending))
            .contains("地點待補"))
        #expect(PlateCard.recentLine(for: event("ADF-1101", secondsAgo: 5, state: .failed))
            .contains("地址查失敗"))
        let resolved = PlateCard.recentLine(for: event("ADF-1101", secondsAgo: 5, state: .resolved,
                                                      address: "台北市中正區重慶南路一段"))
        #expect(resolved.contains("台北市中正區重慶南路一段"))
        // resolved 但還沒有 address（補檔中的過渡態）不能留一個懸空的分隔符。
        let bare = PlateCard.recentLine(for: event("ADF-1101", secondsAgo: 5, state: .resolved))
        #expect(!bare.contains("・"), "沒有地址卻畫了分隔符：\(bare)")
    }

    @Test("浮水印最多五筆、空的時候回空陣列，順序不準亂")
    func watermarkWindow() {
        let plates = ["ADF-1101", "ABC-1234", "A12-3456", "1234-ABC", "AB-1234", "XYZ-9999"]
        let events = plates.map { event($0, secondsAgo: Double(60 * (plates.firstIndex(of: $0)! + 1))) }
        let lines = PlateCard.recentWatermark(for: events)
        #expect(lines.count == 5, "浮水印要把取景框讓出來，只留 5 筆")
        #expect(lines.map { $0.split(separator: "　").first.map(String.init) }
                == Array(plates.prefix(5)), "浮水印順序應與傳入（最新在前）一致：\(lines)")
        #expect(PlateCard.recentWatermark(for: []).isEmpty)
        #expect(PlateCard.recentWatermark(for: events, limit: 0).isEmpty)
    }
}
