// 跑在 iOS（模拟器/真機）上的驗證測試。
//
// Kit 那支 `VisionRealityTests` 已經在 macOS 用真 Vision 跑過，但 P0 的交付目標是手機：
// Vision 的模型、ANE 委派、可用語言在 iOS 上是另一套實作。這一支把同一批 fixture 帶進
// test bundle，在 App 的執行環境裡重跑，確保「Mac 上綠的」不會變成「手機上紅的」
// （規格 §4.1 的數位、§10 device sweep 的第一手資料都從這裡來）。
import Foundation
import Testing
import WhoseCarKit
@testable import WhoseCar

struct VisionOnIOSTests {
    struct Case: Decodable {
        let file: String
        let expected: String
        let kind: String
        let plateWidthPx: Int
        let tag: String
    }
    struct Manifest: Decodable { let cases: [Case] }

    private final class Marker {}

    private static var fixtures: [Case] {
        get throws { try FixtureBundle.manifest(Manifest.self).cases }
    }

    /// Vision really runs on iOS, and the calibrated gates really accept its boxes.
    @Test("iOS 上 Vision 可用，且校準後的框全部過閘門")
    func visionRunsOniOS() throws {
        let all = try Self.fixtures
        let filter = PlateBoxFilter.vision(level: .fast)
        var usable = 0, checked = 0
        var latencies: [Double] = []
        for c in all where c.plateWidthPx >= 120 {          // below the gate we ask the user closer
            guard let buffer = PixelBufferFactory.decode(
                try Data(contentsOf: FixtureBundle.url(c.file))) else {
                Issue.record("解不動 fixture：\(c.file)"); continue
            }
            let ocr = VisionOCR(level: .fast)
            let start = Date()
            let lines = ocr.lines(in: buffer)
            latencies.append(Date().timeIntervalSince(start) * 1_000)
            checked += 1
            guard let line = lines.first(where: { PlateReader.evaluate(raw: $0.text).isAccepted })
                    ?? lines.first else {
                Issue.record("iOS 上沒讀到東西：\(c.file)"); continue
            }
            // The gate the app applies frame by frame — this is the assertion that would have
            // caught the pre-calibration bug (every Vision box rejected, scanner never locks).
            #expect(filter.isPlausible(width: line.widthPx, height: Int(line.box.height.rounded())),
                    "\(c.file) 被幾何閘門擋了：\(line.box)")
            let plate = PlateReader.evaluate(raw: line.text).plate?
                .replacingOccurrences(of: "-", with: "")
            if plate == c.expected { usable += 1 } else {
                Issue.record("\(c.file): \(line.text) → \(plate ?? "nil")，期望 \(c.expected)")
            }
        }
        #expect(checked >= 13, "應該要跑 13 張够大的 fixture，實測 \(checked)")
        // Measured here: 13/13.  One case of slack for OS-model drift between releases.
        #expect(usable >= checked - 1, "iOS Vision 可用率 \(usable)/\(checked)")
        latencies.sort()
        let p50 = latencies[latencies.count / 2]
        print("IOS-VISION fast hits=\(usable)/\(checked) p50=\(p50) ms")
        #expect(p50 < 80, ".fast p50 過慢：\(p50) ms（§6.1 的掃描預算）")
    }

    /// Why `fastScan` now defaults to true: the same fixtures through `.accurate` on this
    /// simulator.  Recorded, not assumed — and the watchdog has to notice the latency.
    @Test("iOS 上 .accurate 的代價：延遲一個量級，而且有一張完全沒回框")
    func accurateIsTooSlowForTheScanLoop() throws {
        let all = try Self.fixtures
        var hits = 0, exact = 0
        var latencies: [Double] = []
        for c in all {
            guard let buffer = PixelBufferFactory.decode(
                try Data(contentsOf: FixtureBundle.url(c.file))) else { continue }
            let ocr = VisionOCR(level: .accurate)
            let start = Date()
            let outcome = ocr.attempt(in: buffer)
            latencies.append(Date().timeIntervalSince(start) * 1_000)
            if let line = outcome.lines.first(where: { PlateReader.evaluate(raw: $0.text).isAccepted })
                ?? outcome.lines.first {
                hits += 1
                let got = PlateReader.evaluate(raw: line.text).plate?
                    .replacingOccurrences(of: "-", with: "")
                if got == c.expected { exact += 1 }
            }
        }
        latencies.sort()
        let p50 = latencies[latencies.count / 2]
        print("IOS-VISION accurate hits=\(hits)/\(all.count) exact=\(exact)/\(all.count) p50=\(p50) ms")
        // Measured here: hits 13/14, exact 12/14, p50 ≈590 ms (vs .fast 14/14 / 13 exact / 14 ms).
        #expect(hits >= 12, ".accurate hits=\(hits)/\(all.count)")
        #expect(exact >= 11, ".accurate exact=\(exact)/\(all.count)")
        #expect(p50 > 100, ".accurate p50=\(p50) ms，比 .fast 慢一個量級是這支測試的前提")
        // And the watchdog must turn that into a hint, because a slow engine feels like a bug.
        let hint = EngineWatchdog.hint(frames: all.count, emptyStreak: 0, slowestMs: p50, lastError: nil)
        #expect(hint == .slow(slowestMs: (p50 * 10).rounded() / 10), "watchdog 沒識別出慢：\(String(describing: hint))")
    }

    /// The engine the app uses must report the calibration the gates assume.
    @Test("App 的引擎自報校準，且與 Kit 的實測常數一致")
    func engineReportsItsOwnCalibration() async throws {
        let fast = VisionPlateEngine(level: .fast)
        let accurate = VisionPlateEngine(level: .accurate)
        #expect(fast.name == "vision-fast")
        #expect(accurate.name == "vision-accurate")
        #expect(fast.boxCalibration == BoxCalibration.visionFast)
        #expect(accurate.boxCalibration == BoxCalibration.visionAccurate)
        #expect(!fast.reportsUsableOCRConfidence, "Vision 的信心度不能單獨當閘門（§9）")
        // A blank frame must not crash: `recognize` runs on every camera frame.
        let blank = try #require(PixelBufferFactory.make(width: 1_280, height: 720))
        #expect(await fast.recognize(FrameRef(buffer: blank)).isEmpty)
    }

    /// ONNX preprocessing has to be right before the runtime is even linked (spec §12.1).
    @Test("letterbox 計畫與 unletterbox 往返一致")
    func letterboxRoundTrip() {
        let plan = OnnxPlateEngine.letterboxPlan(width: 1_280, height: 720, side: 384)
        // 1280x720 into 384 is width-bound: scale 0.3 -> 384x216, so 84px of grey top/bottom.
        #expect(abs(plan.scale - 0.3) < 0.001)
        #expect(plan.offsetY == 84 && plan.offsetX == 0)
        let box = CGRect(x: 0, y: 84, width: 114, height: 48)
        let back = OnnxPlateEngine.unletterbox(box, scale: plan.scale, width: 1_280, height: 720)
        #expect(abs(back.width - 380) < 2, "114px at 0.3 還原成 \(back.width)")
        #expect(abs(back.height - 160) < 2)
    }
}
