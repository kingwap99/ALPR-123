// `swift run vision-probe Tests/WhoseCarKitTests/Fixtures` — the harness behind the accuracy
// and geometry numbers quoted in docs/IOS_APP_SPEC.zh-TW.md §4.1.  Nothing is asserted here;
// it prints what Apple Vision actually does so the gates can be set from measurements.
import Foundation
import WhoseCarKit

struct Case: Decodable {
    let file: String
    let expected: String
    let kind: String
    let plateWidthPx: Int
    let tag: String
}
struct Manifest: Decodable { let cases: [Case] }

let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1] : "Tests/WhoseCarKitTests/Fixtures")
let manifest = try JSONDecoder().decode(Manifest.self,
                                        from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))

func percentile(_ xs: [Double], _ q: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let sorted = xs.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))]
}

/// One measurement pass.  `cropWidthPx` > 0 means the shutter path: cut the box out and
/// stretch it, which is what the two-stage capture (spec §6.1) does to a small plate.
func run(label: String, scale: Double, level: VisionLevel, cropWidthPx: Int = 0) {
    var legal = 0, repairedOK = 0, wrong = 0, rejected = 0
    var latencies: [Double] = []
    var widthRatio: [Double] = []
    var aspectRatio: [Double] = []
    var heightScale: [Double] = []
    var wholeSharp: [Double] = []
    var plateSharp: [Double] = []
    var rows: [String] = []

    for c in manifest.cases {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(c.file)),
              let decoded = PixelBufferFactory.decode(data) else {
            rows.append("  LOAD FAIL \(c.file)"); continue
        }
        var frame = decoded
        if scale != 1.0, let image = PixelBufferFactory.pixelBufferImage(decoded),
           let big = PixelBufferFactory.draw(image, scale: scale) { frame = big }

        let ocr = VisionOCR(level: level)
        var hit: VisionLine?
        var callMs = 0.0
        for _ in 0..<3 {                       // median of 3 to damp first-call noise
            let start = Date()
            let lines = ocr.lines(in: frame)
            callMs = max(callMs, Date().timeIntervalSince(start) * 1000)
            hit = lines.first(where: { PlateReader.evaluate(raw: $0.text).isAccepted }) ?? lines.first
        }
        latencies.append(callMs)

        let box = hit?.box ?? .zero
        // Shutter path: re-OCR an upscaled crop of the box the scan pass found.
        if cropWidthPx > 0, box.width > 4,
           let image = PixelBufferFactory.pixelBufferImage(frame),
           let cut = image.cropping(to: box.integral) {
            let upscale = Double(cropWidthPx) / max(1, Double(box.width))
            if let big = PixelBufferFactory.draw(cut, scale: upscale) {
                let start = Date()
                let lines = ocr.lines(in: big)
                latencies.append(Date().timeIntervalSince(start) * 1000)
                hit = lines.first(where: { PlateReader.evaluate(raw: $0.text).isAccepted }) ?? lines.first
            }
        }

        let reading = PlateReader.evaluate(raw: hit?.text ?? "")
        guard let kind = PlateKind(rawValue: c.kind) else { continue }
        let expected = PlateGrammar.display(PlateGrammar.normalize(c.expected), kind: kind)
        // Focus has to be judged where the characters are, not over the whole frame: a sharp
        // plate in a flat background is the normal case at a doorway.  These two columns are
        // what `minSharpness` is set from (spec §4.2).
        var sharpNote = ""
        if cropWidthPx == 0, box.width > 0 {
            let calibration = level == .fast ? BoxCalibration.visionFast : BoxCalibration.visionAccurate
            let plate = calibration.plateRect(from: box)
            // Both numbers come from the shipped code path: `grayscale(croppedTo:)` for the
            // plate (what the gate reads) and the full-frame walk for comparison only.
            if let g = PixelBufferFactory.grayscale(frame) {
                wholeSharp.append(SharpnessEstimator.normalized(g.gray, width: g.width, height: g.height))
            }
            if let cut = PixelBufferFactory.grayscale(frame, croppedTo: plate) {
                let region = SharpnessEstimator.normalized(cut.gray, width: cut.width, height: cut.height)
                plateSharp.append(region)
                sharpNote = String(format: " s_plate=%.3f", region)
            }
            if let whole = wholeSharp.last { sharpNote += String(format: " s_frame=%.3f", whole) }
        }
        if cropWidthPx == 0, box.width > 0 {
            widthRatio.append(Double(box.width) / Double(max(1, c.plateWidthPx)))
            let aspect = Double(box.width) / max(1, Double(box.height))
            aspectRatio.append(aspect)
            heightScale.append((Double(box.width) / Double(max(1, c.plateWidthPx))) * 2.37 / max(0.0001, aspect))
        }
        switch (reading.isAccepted, reading.plate == expected) {
        case (true, true):  if reading.status == .legal { legal += 1 } else { repairedOK += 1 }
        case (true, false): wrong += 1
        default:            rejected += 1
        }
        rows.append(String(format: "  w=%4d boxw=%4d %-7@ %@@ -> %@ %@",
                           c.plateWidthPx, Int(hit?.box.width ?? 0), c.tag as NSString,
                           (hit?.text ?? "-") as NSString, reading.plate ?? "REJECT" as NSString,
                           reading.repairs.isEmpty ? "" : "(repaired)") + sharpNote)
    }

    print("\n== \(label) ==")
    rows.forEach { print($0) }
    let usable = legal + repairedOK
    print(String(format: "  legal=%d repaired-correct=%d wrong=%d rejected=%d / %d (%.0f%% usable)",
                 legal, repairedOK, wrong, rejected, manifest.cases.count,
                 Double(usable) * 100 / Double(max(1, manifest.cases.count))))
    print(String(format: "  ocr ms p50=%.1f p95=%.1f", percentile(latencies, 0.5), percentile(latencies, 0.95)))
    if !wholeSharp.isEmpty {
        print(String(format: "  sharpness frame p50=%.3f min=%.3f | plate-region p50=%.3f min=%.3f max=%.3f",
                     percentile(wholeSharp, 0.5), wholeSharp.min() ?? 0,
                     percentile(plateSharp, 0.5), plateSharp.min() ?? 0, plateSharp.max() ?? 0))
    }
    if !widthRatio.isEmpty {
        print(String(format: "  boxW/plateW p50=%.2f min=%.2f max=%.2f   boxAspect(W/H) p50=%.2f min=%.2f max=%.2f",
                     percentile(widthRatio, 0.5), widthRatio.min() ?? 0, widthRatio.max() ?? 0,
                     percentile(aspectRatio, 0.5), aspectRatio.min() ?? 0, aspectRatio.max() ?? 0))
        // A Vision text box is narrower *and* shorter than the plate.  Undoing both scales
        // has to land on the real plate aspect (2.37); `heightScale` clustering tightly is
        // what makes a single per-engine calibration defensible.
        print(String(format: "  heightScale(boxH/plateH) p50=%.2f min=%.2f max=%.2f  (plateW/boxW=%.2f)",
                     percentile(heightScale, 0.5), heightScale.min() ?? 0, heightScale.max() ?? 0,
                     1.0 / max(0.0001, percentile(widthRatio, 0.5))))
    }
}

print("Vision OCR on \(manifest.cases.count) synthetic 1280x720 fixtures")
run(label: "video path 1.0x .fast", scale: 1.0, level: .fast)
run(label: "video path 1.0x .accurate", scale: 1.0, level: .accurate)
run(label: "shutter path crop->512px .accurate", scale: 1.0, level: .accurate, cropWidthPx: 512)
run(label: "shutter path crop->512px .fast", scale: 1.0, level: .fast, cropWidthPx: 512)
run(label: "4.0x frame (full-res stand-in) .fast", scale: 2.0, level: .fast)
run(label: "4.0x frame (full-res stand-in) .accurate", scale: 2.0, level: .accurate)
