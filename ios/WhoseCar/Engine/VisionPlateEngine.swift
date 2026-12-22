// Apple Vision OCR 引擎：P0 唯一不需要第三方二進位就能上線的辨識路徑。
//
// Measured behaviour this implementation is built around (`swift run vision-probe` on the
// 14 fixtures in Tests/WhoseCarKitTests/Fixtures, recorded in 規格 §4.1):
//   - 93% usable with `.fast` (OCR p50 9.8 ms) and 100% with `.accurate` (p50 110 ms), but
//     only *after* the grammar + slot-class repair layer in WhoseCarKit — the repair layer is
//     not optional garnish, it is most of the accuracy (raw top-1 legal: 12/14 and 5/14)
//   - Vision systematically writes `1 -> I` and `0 -> O` (`ADF1101` -> `ADFIIOI`)
//   - `confidence` reads 1.00 even when the plate is wrong -> never a gate on its own
//   - top-4 candidates are identical to top-1 -> no voting over Vision's own shortlist
//   - the reported box is the *text line*, not the plate: on `.fast` boxW/plateW = 0.66 and
//     boxH/plateH = 0.42, i.e. aspect 3.76 instead of the plate's 2.37 -> `boxCalibration`
//     is what keeps the size/aspect gates from rejecting every single read
//   - `usesLanguageCorrection` must stay off or word lists mangle alphanumerics
//   - cropping before OCR measurably *hurts* `.fast` (7% usable vs 93% full-frame, §6.1) ->
//     the shutter path feeds the full frame, not a tight crop
import CoreGraphics
import CoreVideo
import Foundation
import WhoseCarKit

/// Health counters for one engine, so "the scanner never locks" can be answered with numbers
/// instead of a shrug.  The measurement that made this mandatory (spec §4.3): on an iOS 27.3
/// simulator `.accurate` returned zero observations for one fixture and p50 590 ms elsewhere,
/// while `.fast` read 14/14 at p50 14 ms.  A frame that yields nothing is otherwise silent —
/// indistinguishable from "no car in view" — and the UI keeps saying 搜尋車牌中… forever.
final class EngineHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var emptyStreak = 0
    private var slowestMs = 0.0
    private var error: String?

    /// Feed one OCR call.  `reads` is what the engine handed back, `error` the OS's own words.
    func record(reads: Int, ms: Double, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        frames += 1
        emptyStreak = reads == 0 ? emptyStreak + 1 : 0
        slowestMs = max(slowestMs, ms)
        if let error { self.error = error }
    }

    var snapshot: (frames: Int, emptyStreak: Int, slowestMs: Double, lastError: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (frames, emptyStreak, slowestMs, error)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        frames = 0; emptyStreak = 0; slowestMs = 0; error = nil
    }
}

final class VisionPlateEngine: PlateEngine, @unchecked Sendable {
    let level: VisionLevel
    let health = EngineHealth()
    private let ocr: VisionOCR

    init(level: VisionLevel = .accurate) {
        self.level = level
        // One request per call, which is what Vision costs anyway; it also means the scan
        // loop and the manual shutter can never share a mutable `VNRecognizeTextRequest`.
        self.ocr = VisionOCR(level: level)
    }

    var name: String { "vision-\(level.rawValue)" }
    /// Vision's confidence is not calibrated for plates (see header comment).
    var reportsUsableOCRConfidence: Bool { false }
    /// Measured medians per level, so the gates stay honest when the user flips to `.fast`.
    var boxCalibration: BoxCalibration { level == .fast ? .visionFast : .visionAccurate }

    func recognize(_ frame: FrameRef) async -> [EngineCandidate] {
        // `VisionOCR.attempt` already converts Vision's normalized bottom-left boxes into the
        // top-left pixel space that the overlay, the crop code, and the ONNX path all use.
        let started = Date()
        let outcome = ocr.attempt(in: frame.buffer)
        let candidates = outcome.lines.map { line in
            EngineCandidate(text: line.text, ocrMeanProb: line.confidence,
                            detectorScore: nil, box: line.box)
        }
        health.record(reads: candidates.count, ms: Date().timeIntervalSince(started) * 1_000,
                      error: outcome.error)
        return candidates
    }
}
