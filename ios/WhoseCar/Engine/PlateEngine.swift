// 辨識引擎抽象層。P0 先上 Apple Vision（零第三方二進位），fast-alpr 的 ONNX 權重走
// `OnnxPlateEngine`，兩者對 ScanViewModel 暴露同一個介面——因為規格 §9 的信心度公式
// 對兩者的信任程度不同（Vision 讀錯時也回報 1.00）。
import CoreVideo
import CoreGraphics
import Foundation
import WhoseCarKit

/// One candidate box coming out of an engine, before grammar filtering.
struct EngineCandidate: Sendable {
    /// Raw OCR text, unpunctuated by us; `PlateReader` decides whether it is a plate.
    let text: String
    /// Mean per-slot probability.  Only meaningful when the engine says so below.
    let ocrMeanProb: Double
    /// `nil` when the engine has no detector (Vision path).
    let detectorScore: Double?
    /// Box in *pixel* coordinates of the sample buffer handed to `recognize`.
    let box: CGRect

    var widthPx: Int { Int(box.width.rounded()) }
    var heightPx: Int { Int(box.height.rounded()) }

    /// Plate width in pixels — the number every size gate in WhoseCarKit is expressed in.
    /// Handing the raw box width to `FrameEvidence` instead would make the "太遠" rule fire
    /// on every Vision read, because a Vision box is only 0.66 of the plate (spec §4.1).
    func plateWidthPx(using calibration: BoxCalibration) -> Int {
        Int(calibration.plateSize(boxWidthPx: widthPx, boxHeightPx: heightPx).width.rounded())
    }

    func plateRect(using calibration: BoxCalibration) -> CGRect {
        calibration.plateRect(from: box)
    }
}

/// Recognizer contract.  Implementations must be safe to call from a background queue.
protocol PlateEngine: AnyObject, Sendable {
    var name: String { get }
    /// True only for engines whose confidence is calibrated (the CCT-XS ONNX head).
    var reportsUsableOCRConfidence: Bool { get }
    /// How this engine's reported box maps onto the real plate rectangle.  The two engines
    /// genuinely differ here (Vision = measured text-line inset, ONNX detector = plate box),
    /// so the value belongs to the engine and not to a global constant.
    var boxCalibration: BoxCalibration { get }
    /// Recognize one frame.  Must not throw away candidates on grammar grounds — that is
    /// the view model's job, so the UI can show what was rejected and why.
    func recognize(_ frame: FrameRef) async -> [EngineCandidate]
    /// Frame/error counters for this engine instance; `EngineWatchdog` turns them into hints.
    var health: EngineHealth { get }
}

/// One camera frame handed to an engine.
///
/// `CVPixelBuffer` is not `Sendable`, so it cannot cross the actor boundary that sits between
/// the main-actor view model and the recognizer. The invariant that makes this safe lives
/// here: AVFoundation hands each sample buffer to exactly one consumer, and nothing in this
/// app writes into the pixels after `captureOutput` yields the frame — readers only
/// (`VNImageRequestHandler`, the sharpness estimator, the JPEG cropper).
struct FrameRef: @unchecked Sendable {
    let buffer: CVPixelBuffer

    var width: Int { CVPixelBufferGetWidth(buffer) }
    var height: Int { CVPixelBufferGetHeight(buffer) }
}

enum EngineError: LocalizedError {
    case weightsMissing(names: [String])
    case runtimeUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .weightsMissing(let names):
            return "找不到模型權重 \(names.joined(separator: ", "))。授權狀態未確認（規格 §12.3），請把 .onnx 放进 App 的 Documents/Models/。"
        case .runtimeUnavailable(let detail):
            return "ONNX Runtime 未連結：\(detail)"
        }
    }
}
