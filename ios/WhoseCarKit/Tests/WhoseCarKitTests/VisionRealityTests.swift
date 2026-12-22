// Apple Vision 的「實測行為」測試，不是純邏輯測試。
//
// 這一支跑的是真 Vision、真圖（`tools/make_ios_fixtures.py` 產生），所以 §4.1 表裡的每個
// 數字都有測試擋著：改動閘門或校準常數時，若把 App 變成「永遠鎖不上」或「把太遠的牌收進來」,
// `swift test` 就會紅，而不是等到拿手機對門口才知道。
#if canImport(Vision)
import CoreGraphics
import Foundation
import Testing
import Vision
import WhoseCarKit

struct VisionRealityTests {
    struct Case: Decodable {
        let file: String
        let expected: String
        let kind: String
        let plateWidthPx: Int
        let tag: String
    }
    struct Manifest: Decodable { let cases: [Case] }

    private static var cases: [Case] {
        get throws {
            let dir = try fixtureDirectory()
            return try JSONDecoder().decode(Manifest.self,
                from: Data(contentsOf: dir.appendingPathComponent("manifest.json"))).cases
        }
    }

    private static func fixtureDirectory() throws -> URL {
        if let manifest = Bundle.module.url(forResource: "manifest", withExtension: "json",
                                            subdirectory: "Fixtures") {
            return manifest.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)
    }

    /// Vision reading of one fixture at the scan-path resolution, with timing.
    private static func read(_ c: Case, level: VisionLevel) throws -> (line: VisionLine?, ms: Double) {
        let dir = try fixtureDirectory()
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(c.file)),
              let buffer = PixelBufferFactory.decode(data) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let ocr = VisionOCR(level: level)
        let start = Date()
        let lines = ocr.lines(in: buffer)
        let ms = Date().timeIntervalSince(start) * 1000
        return (lines.first(where: { PlateReader.evaluate(raw: $0.text).isAccepted }) ?? lines.first, ms)
    }

    /// The gate that used to be wrong: Vision's box is the *text line*, aspect ~3.76, so a
    /// filter aimed at 2.37 without calibration rejects every hit (spec §4.1).
    @Test("實測：Vision 的框經校準後必須能過 App 的幾何閘門")
    func calibratedBoxesPass() throws {
        let filter = PlateBoxFilter.vision(level: .fast)
        let gate = LockPolicy().tuning.minPlateWidthPx      // the 120px working-distance rule
        var accepted = 0
        for c in try Self.cases {
            let (line, _) = try Self.read(c, level: .fast)
            guard let box = line?.box else {
                Issue.record("Vision 沒回框：\(c.file)")
                continue
            }
            let verdict = filter.verdict(width: Int(box.width.rounded()),
                                         height: Int(box.height.rounded()))
            let plateWidth = BoxCalibration.visionFast.plateSize(boxWidthPx: Int(box.width.rounded()),
                                                                boxHeightPx: Int(box.height.rounded())).width
            if c.plateWidthPx >= gate {
                // A plate the app is willing to read must survive both aspect and size gates.
                #expect(verdict == .plausible, "\(c.file) box=\(box) verdict=\(verdict)")
                // Calibration must land near the true plate width, or "太遠" means nothing.
                #expect(abs(plateWidth - Double(c.plateWidthPx)) / Double(c.plateWidthPx) < 0.30,
                        "\(c.file) calibrated \(plateWidth) vs true \(c.plateWidthPx)")
                if case .plausible = verdict { accepted += 1 }
            } else {
                // The 110px fixture is the one Vision genuinely misreads (ABC1234→ABC1254);
                // the size gate is what keeps that wrong answer out of the record list.
                #expect(verdict == .tooSmall(widthPx: Int(plateWidth.rounded())),
                        "\(c.file) 應該被距離閘門擋掉，實測 \(verdict)")
            }
        }
        #expect(accepted == 13, "13 張够大的fixture都該過閘，實測 \(accepted)")
    }

    /// Two code paths (direct BGRA walk vs CoreImage round trip) means two chances to disagree,
    /// and §4.2's gate is a measured constant — so the fast path has to be proven equivalent,
    /// not assumed.  The reference is CoreImage's own grayscale conversion of the same image.
    @Test("灰階快速路徑與 CoreImage 的亮度轉換一致")
    func grayscalePathsAgree() throws {
        let dir = try Self.fixtureDirectory()
        for c in try Self.cases.prefix(6) {
            guard let buffer = PixelBufferFactory.decode(
                try Data(contentsOf: dir.appendingPathComponent(c.file))),
                  let fast = PixelBufferFactory.grayscale(buffer),
                  let cg = PixelBufferFactory.pixelBufferImage(buffer) else { continue }
            var reference = [UInt8](repeating: 0, count: cg.width * cg.height)
            let context = CGContext(data: &reference, width: cg.width, height: cg.height,
                                    bitsPerComponent: 8, bytesPerRow: cg.width,
                                    space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            #expect(reference.count == fast.gray.count, "\(c.file) 尺寸對不上")
            let mean = zip(reference, fast.gray)
                .map { abs(Int($0) - Int($1)) }
                .reduce(0, +)
            let average = Double(mean) / Double(max(1, reference.count))
            #expect(average < 2.0, "\(c.file) 兩條灰階路徑平均差 \(average)，通道順序或权重跑掉了")
        }
    }

    /// §4.2 的依據：清晰度必須量在車牌區域。全圖數值（0.18–0.22）會卡在 0.35 舊閘門之下，
    /// 表示那一版 App 對每一張清晰圖都回「對不上焦」。
    @Test("實測：車牌區域清晰度把清晰/失焦分開，全圖數值則會誤判")
    func regionSharpnessSeparates() throws {
        var clean: [Double] = []
        var whole: [Double] = []
        var blurry: Double = -1
        for c in try Self.cases {
            let dir = try Self.fixtureDirectory()
            guard let buffer = PixelBufferFactory.decode(
                try Data(contentsOf: dir.appendingPathComponent(c.file))),
                  let gray = PixelBufferFactory.grayscale(buffer),
                  let line = VisionOCR(level: .fast).lines(in: buffer).first else { continue }
            let region = SharpnessEstimator.normalized(gray.gray, width: gray.width, height: gray.height,
                                                       region: BoxCalibration.visionFast.plateRect(from: line.box))
            let frame = SharpnessEstimator.normalized(gray.gray, width: gray.width, height: gray.height)
            if c.tag == "blurry" { blurry = region } else if c.tag == "clean" {
                clean.append(region)
                whole.append(frame)
            }
        }
        clean.sort(); whole.sort()
        #expect(!clean.isEmpty, "清晰 fixture 一張都沒跑到")
        // Measured: clean region 0.658–0.964, blurry 0.009, whole-frame 0.18–0.22.
        #expect(clean.first! >= 0.5, "清晰車牌區域最低只有 \(clean.first!)")
        #expect(blurry >= 0 && blurry < EngineTuning.minSharpnessFloor, "失焦區 \(blurry) 沒被分離開")
        #expect(whole.max()! < 0.35, "全圖數值若不低於舊閘門 0.35，這個論證就不成立")
    }

    @Test("校準後的方框（店面招牌字）仍然被擋")
    func squareSignStillRejected() {
        let filter = PlateBoxFilter.vision(level: .fast)
        // 300px square text box: calibrated to 454x714, aspect 0.64 against a 2.37 target.
        #expect(filter.verdict(width: 300, height: 300) != .plausible)
        #expect(PlateBoxFilter.vision(level: .accurate).verdict(width: 300, height: 300) != .plausible)
        // Uncalibrated (ONNX detector boxes are already plate rectangles) too.
        #expect(PlateBoxFilter().verdict(width: 300, height: 300) != .plausible)
    }

    /// 生產路徑已改成「只把車牌框轉灰階再量」（省掉 §4.4 實測的 89 ms 全圖轉換），但
    /// `minSharpness = 0.15` 是在「全圖灰階 + 區域」上校準出來的。這一支證明兩條路徑量到
    /// 的是同一件事：裁切版不得把清晰圖掉到閘門下，也不得把失焦圖抬過閘門。
    /// 沒有這支測試，換路徑等於悄悄改了閘門的定義。
    @Test("實測：裁切清晰度與區域清晰度同值，閘門 0.15 的語意不變")
    func croppedSharpnessMatchesRegion() throws {
        let gate = ScanTuning().minSharpness
        var worstGap = 0.0
        var cleanMin = 1.0
        var blurryMax = -1.0
        for c in try Self.cases {
            let dir = try Self.fixtureDirectory()
            guard let buffer = PixelBufferFactory.decode(
                try Data(contentsOf: dir.appendingPathComponent(c.file))),
                  let full = PixelBufferFactory.grayscale(buffer),
                  let line = VisionOCR(level: .fast).lines(in: buffer).first else { continue }
            let plate = BoxCalibration.visionFast.plateRect(from: line.box)
            let region = SharpnessEstimator.normalized(full.gray, width: full.width, height: full.height,
                                                       region: plate)
            guard let crop = PixelBufferFactory.grayscale(buffer, croppedTo: plate) else {
                Issue.record("車牌框裁不动：\(c.file) \(plate)"); continue
            }
            let cropped = SharpnessEstimator.normalized(crop.gray, width: crop.width, height: crop.height)
            // Boundary handling differs by one pixel ring, so the numbers must track closely.
            let gap = abs(cropped - region)
            worstGap = max(worstGap, gap)
            #expect(gap < 0.08, "\(c.file) 裁切 \(cropped) vs 區域 \(region)，差距過大")
            // Same side of the gate — the property the app actually depends on.
            #expect((cropped >= gate) == (region >= gate),
                    "\(c.file) 換路徑後過閘與否變了：裁切 \(cropped) / 區域 \(region) / 閘門 \(gate)")
            if c.tag == "clean" { cleanMin = min(cleanMin, cropped) }
            if c.tag == "blurry" { blurryMax = max(blurryMax, cropped) }
        }
        // Measured: worst gap < 0.01; clean min ≈0.65; blurry ≈0.009.
        print("CROP-GAP worst=\(worstGap) cleanMin=\(cleanMin) blurryMax=\(blurryMax) gate=\(gate)")
        #expect(worstGap < 0.05, "最大差距 \(worstGap)")
        #expect(cleanMin >= gate * 3, "清晰圖在裁切路徑下只剩 \(cleanMin)，閘門 \(gate) 太贴近")
        #expect(blurryMax >= 0 && blurryMax < gate, "失焦圖被裁切路徑抬到 \(blurryMax)")
    }

    @Test("實測：修補層到位後 .fast 可用率不低於 12/14，且延遲在 scan 預算內")
    func fastPathAccuracyAndLatency() throws {
        var usable = 0
        var latencies: [Double] = []
        for c in try Self.cases {
            let (maybeLine, ms) = try Self.read(c, level: .fast)
            guard let line = maybeLine else {
                Issue.record("Vision 沒回結果：\(c.file)"); continue
            }
            latencies.append(ms)
            let reading = PlateReader.evaluate(raw: line.text)
            // The plate-width gate is the honest denominator: below it the app tells the user
            // to step closer instead of storing a guess.
            let plateWidth = BoxCalibration.visionFast
                .plateSize(boxWidthPx: line.widthPx, boxHeightPx: Int(line.box.height.rounded())).width
            // Compare without separators: `expected` in the manifest is bare (`ABC1234`),
            // `reading.plate` is the display form the app stores (`ABC-1234`).
            if c.plateWidthPx >= 120, plateWidth >= 120 {
                let got = reading.plate.map { $0.replacingOccurrences(of: "-", with: "") }
                if got == c.expected { usable += 1 }
                else { Issue.record("\(c.file): \(line.text) → \(reading.plate ?? "nil")，期望 \(c.expected)") }
            }
        }
        #expect(usable >= 12, ".fast 可用率 \(usable)/13（實測 13/13，留一張的滑動空間）")
        latencies.sort()
        let p50 = latencies[latencies.count / 2]
        // Spec §6.1 budgets ~8 fps; at p50 ≈10 ms a single `.fast` pass per frame is affordable.
        #expect(p50 < 60, ".fast p50 \(p50) ms 超出掃描預算")
    }

    @Test("實測：Vision 系統性把 1 讀成 I、0 讀成 O，欄位級別修補要撐住")
    func systematicConfusionIsRepaired() throws {
        // ADF1101 is the fixture where every digit slot came back as I/O; the free
        // slot-class tier in PlateRepair is what recovers it (spec §5).
                let adf: String = try Self.read(.init(file: "01_carNew_ADF1101_320px_clean.jpg",
                                            expected: "ADF1101", kind: "carNew",
                                            plateWidthPx: 320, tag: "clean"), level: .fast).line?.text ?? ""
        let reading = PlateReader.evaluate(raw: adf)
        #expect(reading.plate == "ADF-1101", "Vision 讀成 \(adf)，修補後 \(reading.plate ?? "nil")")
        #expect(reading.repairs.contains(where: { $0.rule.contains("欄位級別") }),
                "痕跡要寫明是欄位級別修正：\(reading.repairs)")
    }

    @Test("實測語言清單：預設 .fast 一個中文都沒有，所以中文只能被丟掉、不能被依賴")
    func languageSupportIsHonest() throws {
        // Measured 2026-12-23 with `shot-ocr` (SHOT_OCR_SUPPORTED=1) on 27.3:
        //   fast     = en-US,fr-FR,it-IT,de-DE,es-ES,pt-BR
        //   accurate = the above + zh-Hans,zh-Hant,yue-*,ko-KR,ja-JP,…
        // So the `zh-Hant` in the app's list only does something after the user switches to
        // .accurate in settings; at the default level a 台灣 label line simply never appears.
        // Assert the consequence, not the list, so a future OS that adds Chinese to `.fast`
        // does not turn this into a false alarm.
        let fast = try VNRecognizeTextRequest.supportedRecognitionLanguages(for: .fast, revision: 3)
        print("VISION-LANGS fast=\(fast.joined(separator: ","))")
        #expect(fast.contains("en-US"),
                "車號本體是拉丁字母加數字，en-US 不在清單裡整個 P0 就壞了：\(fast)")

        // `PlateGrammar.normalize` keeps only A–Z/0–9, which means Chinese is dropped rather
        // than rejected.  Two things have to be true for that to be safe: Chinese noise must
        // not turn into a plate, and the digits left behind must still fail the layouts.
        for noise in ["台北市中正區", "小客車出租", "營業中 0800-123-456", "汽修 0412345678 換油"] {
            let candidate = PlateGrammar.canonical(noise)
            #expect(candidate == nil, "中文雜訊被判成車牌：\(noise) → \(candidate ?? "-")")
        }
        // The one case where dropping Chinese is deliberate: Vision merged the label line and
        // the plate into a single row, and recovering `ADF1101` beats throwing the frame away.
        #expect(PlateGrammar.canonical("台灣 ADF1101") == "ADF-1101")
    }
}
#endif
