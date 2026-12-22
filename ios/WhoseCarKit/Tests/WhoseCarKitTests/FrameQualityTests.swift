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
