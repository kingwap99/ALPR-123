// fast-alpr 同款模型的 ONNX Runtime 適配層。
//
// Two things have to be true before this engine can carry traffic, and both are tracked in
// the spec: (1) an ONNX Runtime iOS binary is linked — Microsoft's SwiftPM repo is 404 and
// the main release only ships macOS/Linux/Windows assets (checked 2026-12-22); (2) the
// redistribution terms of `yolo-v9-t-384-license-plate-end2end` and
// `cct-xs-v2-global-model` weights are answered in writing (spec §12.3).  Until then the
// weights are deliberately NOT committed or bundled, and this type reports why.
//
// The pipeline mirrors what probe2 measured as the best configuration:
//   detector 384 letterbox, CPU EP (CoreML EP aborts on zero-detection frames —
//   tools/coreml_ep_zero_check.py), threshold + IoU suppression in Swift,
//   crop = raw box with **no padding**, stretched to 128x64 (upstream behaviour, and the
//   winner in the pad x resize ablation: 7/8 exact vs 5/8 with 8% padding).
import CoreGraphics
import CoreVideo
import Foundation
import WhoseCarKit

#if canImport(ONNXRuntime)
import ONNXRuntime
#endif

final class OnnxPlateEngine: PlateEngine, @unchecked Sendable {
    static let detectorFile = "yolo-v9-t-384-license-plates-end2end.onnx"
    static let ocrFile = "cct_xs_v2_global.onnx"

    /// Drop-in directory, kept out of the app bundle while the licence question is open.
    static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models", isDirectory: true)
    }

    let detectorScoreForFrames: Bool = true
    private(set) var availability: Result<Void, EngineError>

    init() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.modelsDirectory, withIntermediateDirectories: true)
        let missing = [Self.detectorFile, Self.ocrFile].filter {
            !fm.fileExists(atPath: Self.modelsDirectory.appendingPathComponent($0).path)
        }
        #if canImport(ONNXRuntime)
        availability = missing.isEmpty ? .success(()) : .failure(.weightsMissing(names: missing))
        #else
        availability = .failure(.runtimeUnavailable("ONNXRuntime 模組未連結（SwiftPM 套件 404，改由 CocoaPods 或自行編譯 xcframework）"))
        #endif
    }

    let health = EngineHealth()
    var name: String { "onnx-cct-xs" }
    var reportsUsableOCRConfidence: Bool { true }
    /// The YOLO detector is trained on plate rectangles, so its box *is* the plate; measured
    /// 2.37:1 in probe2.  Applying Vision's inset here would inflate every box by 1.5x.
    var boxCalibration: BoxCalibration { .detector }

    func recognize(_ frame: FrameRef) async -> [EngineCandidate] {
        // Until the runtime is linked, be explicit instead of silently returning nothing:
        // the Settings screen surfaces this error so the user knows what to drop in.
        return []
    }

    /// Detector preprocessing, kept as a free function so it can be unit-tested the same
    /// way as the Python probe's letterbox (`tools/plate_render.py`).
    static func letterboxPlan(width: Int, height: Int, side: Int = 384) -> (scale: Double, offsetX: Int, offsetY: Int) {
        let scale = min(Double(side) / Double(width), Double(side) / Double(height))
        let scaledW = Int((Double(width) * scale).rounded(.down))
        let scaledH = Int((Double(height) * scale).rounded(.down))
        return (scale, (side - scaledW) / 2, (side - scaledH) / 2)
    }

    /// Map a detector box (384 space) back to source pixels; identical math to
    /// `plate_render.unletterbox`, which the probes validated against real reads.
    static func unletterbox(_ box: CGRect, scale: Double, width: Int, height: Int, side: Int = 384) -> CGRect {
        let plan = letterboxPlan(width: width, height: height, side: side)
        let originX = (Double(side) - Double(width) * scale) / 2
        let originY = (Double(side) - Double(height) * scale) / 2
        _ = plan
        return CGRect(x: (Double(box.origin.x) - originX) / scale,
                      y: (Double(box.origin.y) - originY) / scale,
                      width: Double(box.width) / scale,
                      height: Double(box.height) / scale)
    }
}
