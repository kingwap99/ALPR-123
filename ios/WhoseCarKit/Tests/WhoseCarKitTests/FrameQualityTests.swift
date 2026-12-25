import Foundation
import Testing

@testable import WhoseCarKit

@Suite("SharpnessEstimator")
struct SharpnessTests {
    /// Checkerboard has maximal edge energy; a blurred copy must score lower.
    private func checker(_ w: Int, _ h: Int, blur: Bool) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                px[y * w + x] = ((x / 4 + y / 4) % 2 == 0) ? 245 : 10
            }
        }
        guard blur else { return px }
        var out = px
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let s = Int(px[y * w + x - 1]) + Int(px[y * w + x]) + Int(px[y * w + x + 1])
                    + Int(px[(y - 1) * w + x]) + Int(px[(y + 1) * w + x])
                out[y * w + x] = UInt8(s / 5)
            }
        }
        return out
    }

    @Test("同一張圖，模糊版比分數低的清晰版差")
    func blurScoresLower() {
        let sharp = SharpnessEstimator.normalized(checker(160, 80, blur: false), width: 160, height: 80)
        let blurry = SharpnessEstimator.normalized(checker(160, 80, blur: true), width: 160, height: 80)
        #expect(sharp > blurry, "metric must be strictly monotone: sharp=\(sharp) blurry=\(blurry)")
        #expect(sharp > 0.8)
        #expect(blurry < sharp)
    }

    @Test("純色畫面清晰度為 0，尺寸不合法也回 0 而不是當錯")
    func degenerate() {
        let flat = [UInt8](repeating: 128, count: 64 * 32)
        #expect(SharpnessEstimator.normalized(flat, width: 64, height: 32) == 0)
        #expect(SharpnessEstimator.normalized([1, 2, 3], width: 1, height: 3) == 0)
        #expect(SharpnessEstimator.normalized(Array(repeating: UInt8(0), count: 4), width: 9, height: 9) == 0)
    }

    @Test("BGRA 轉灰階用亮度權重，白色仍是 255")
    func grayscale() {
        let bgra: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255]
        let gray = SharpnessEstimator.grayscale(fromBGRA: bgra, width: 2, height: 1)
        #expect(gray[0] == 255)
        #expect(gray[1] == 0)
    }
}

@Suite("PlateBoxFilter")
struct PlateBoxFilterTests {
    private let filter = PlateBoxFilter()

    @Test("2.37:1 且夠大的框被視為合理車牌")
    func plausible() {
        #expect(filter.isPlausible(width: 320, height: 135))
        #expect(filter.isPlausible(width: 260, height: 110))
        #expect(filter.verdict(width: 320, height: 135) == .plausible)
    }

    @Test("太窄的框（約 90px 以下）被擋，實測那個尺寸偵測器根本不出框")
    func tooSmall() {
        #expect(filter.verdict(width: 60, height: 25) == .tooSmall(widthPx: 60))
        #expect(filter.isPlausible(width: 120, height: 50))
    }

    @Test("長寬比不對（例如方形招牌字）被擋")
    func badAspect() {
        #expect(filter.verdict(width: 300, height: 300) != .plausible)
        #expect(filter.verdict(width: 400, height: 60) != .plausible)
        if case .badAspect(let aspect) = filter.verdict(width: 300, height: 300) {
            #expect(abs(aspect - 1.0) < 0.01)
        } else {
            Issue.record("expected badAspect")
        }
    }
}

/// 畫在螢幕上的那個框。boxes 的寬高比是使用者唯一看得見的幾何，所以這裡用他自己錄影量出來的
/// Vision 原始框當 fixture（`feed-probe` 2026-12-25，規格 §4.1）：
///   IMG_8335.MOV 遠（車牌 291–300px）  .fast 框 197x64 ／ .accurate 框 204x73
///   IMG_8336.MOV 近（車牌 338–782px）  .fast 框 240x107／.accurate 框 224x102
/// 「比例怪怪的」就是這一格：固定 heightRatio 在近距離把框拉高到車牌的 1.67 倍。
@Suite("畫出來的車牌框")
struct DrawnPlateRectTests {
    private func aspect(_ rect: CGRect) -> Double { rect.width / max(1, rect.height) }

    @Test("遠處真實車牌框：寬度照量測放大，高度不超過車牌本身")
    func farPlate() {
        let drawn = BoxCalibration.visionFast.plateRect(from: CGRect(x: 300, y: 400, width: 197, height: 64))
        #expect(abs(drawn.width - 197 / 0.66) < 1, "寬度仍是量測出來的 plateW")
        #expect(abs(aspect(drawn) - PlateGeometry.aspect) < 0.01,
                "真實車牌應該被畫成 2.37:1，實際 \(aspect(drawn))")
        #expect(drawn.height < 64 / 0.42, "高度必須被 2.37:1 封頂，否則框比車牌高出兩成")
    }

    @Test("貼臉拍的車牌不再被拉成豎框（截圖那個 0.21 長寬比）")
    func closePlate() {
        let raw = CGRect(x: 200, y: 300, width: 240, height: 107)
        let drawn = BoxCalibration.visionFast.plateRect(from: raw)
        #expect(abs(aspect(drawn) - PlateGeometry.aspect) < 0.01, "實際 \(aspect(drawn))")
        #expect(drawn.height < 107 / 0.42 * 0.7, "未封頂會畫到 255px 高（正確值 153）")
        // .accurate 在同一段錄影上的框也一樣收斂
        let accurate = BoxCalibration.visionAccurate.plateRect(from: CGRect(x: 200, y: 300, width: 224, height: 102))
        #expect(abs(aspect(accurate) - PlateGeometry.aspect) < 0.01, "實際 \(aspect(accurate))")
    }

    @Test("框仍然完整蓋住讀到的文字（寬度方向不縮）")
    func coversTheText() {
        let raw = CGRect(x: 200, y: 300, width: 240, height: 107)
        let drawn = BoxCalibration.visionFast.plateRect(from: raw)
        #expect(drawn.width >= raw.width)
        #expect(abs(drawn.midX - raw.midX) < 0.01)
        #expect(abs(drawn.midY - raw.midY) < 0.01, "以文字框中心向外擴大，不能把車牌推出框外")
    }

    @Test("直式招牌字還是會被閘門擋掉——封頂只用在畫面上")
    func gateStillRejectsVerticalText() {
        let vertical = CGRect(x: 60, y: 700, width: 41, height: 124)   // 使用者截圖裡那個黃框
        let drawn = BoxCalibration.visionFast.plateRect(from: vertical)
        #expect(aspect(drawn) >= PlateGeometry.aspect - 0.01, "畫出來的是車牌形，不會是長條")
        var filter = PlateBoxFilter.vision(level: .fast)
        filter.minWidthPx = 20   // 讓它只因長寬比被擋，不是因為太小
        if case .badAspect = filter.verdict(width: 41, height: 124) { } else {
            Issue.record("直式文字必須被長寬比閘門拒絕，否則招牌字會入庫")
        }
    }
}
