// 信心度合成（規格 §9）。
//
// Why this exists instead of "just show the model confidence": measured Apple Vision
// behaviour is `confidence = 1.00` on a *wrong* plate (docs/IOS_APP_SPEC.zh-TW.md §4),
// and the CCT-XS head outputs probabilities that average 1.000 on clean crops too
// (tools/out/m0_probe2.json §6).  Absolute model confidence therefore cannot be a gate
// on its own; grammar fit and multi-frame agreement have to carry the decision.
import Foundation

/// What one frame contributed, before any voting.
public struct FrameEvidence: Equatable, Sendable {
    /// Seconds since reference; only differences are used.
    public var timestamp: TimeInterval
    /// Plate detector score.  `nil` on the Vision-only path, which has no detector —
    /// weights get renormalised instead of silently treating it as 0.
    public var detectorScore: Double?
    /// Mean per-slot probability from the OCR head (already softmax; do not re-softmax).
    public var ocrMeanProb: Double
    /// Normalised focus/sharpness metric in 0...1 from the camera layer.
    public var sharpness: Double
    /// Plate box width in source-frame pixels; drives the working-distance gate.
    public var boxWidthPx: Int
    /// Whether `ocrMeanProb` is trustworthy.  Vision is `false` (measured 1.00 when wrong);
    /// the CCT-XS ONNX path is `true` on clean crops.
    public var engineReportsUsableOCRConfidence: Bool

    public init(timestamp: TimeInterval, detectorScore: Double?, ocrMeanProb: Double,
                sharpness: Double, boxWidthPx: Int, engineReportsUsableOCRConfidence: Bool) {
        self.timestamp = timestamp
        self.detectorScore = detectorScore
        self.ocrMeanProb = ocrMeanProb
        self.sharpness = sharpness
        self.boxWidthPx = boxWidthPx
        self.engineReportsUsableOCRConfidence = engineReportsUsableOCRConfidence
    }
}

/// Loosest floor any of the tuning knobs may take, exposed so a test can assert that a
/// measured value really does clear the gate instead of hard-coding today's number twice.
public enum EngineTuning {
    /// Anything under this in the plate region is treated as out of focus (§4.2).
    public static let minSharpnessFloor = 0.15
}

/// Tunables with the measurement that justified each default (probe1/probe2, M1 Pro CPU,
/// 1280x720 scenes).  Everything is a parameter so a device sweep can retune without
/// touching call sites.
public struct ScanTuning: Equatable, Sendable {
    /// Below this plate width the detector stops firing at all in probe2 (90px: 0/8 rows
    /// above 0.05), so frames narrower than this are never even read.
    public var minPlateWidthPx: Int = 120
    /// Width at which detector scores jump into the 0.8+ band (320px).  Auto-lock wants
    /// this; between `minPlateWidthPx` and here the read is allowed but flagged.
    public var comfortablePlateWidthPx: Int = 260
    /// Focus gate for the auto shutter, measured on the **plate region** (spec §4.2).
    /// `vision-probe` over the 14 fixtures at 1280x720: clean plates score 0.658–0.964,
    /// the deliberately defocused one 0.009.  0.15 keeps a >4x margin under the worst clean
    /// case and >16x above the blur, so it refuses only genuinely unusable focus.
    /// The old 0.35 whole-frame default would have failed *every* clean frame (they measure
    /// 0.18–0.22 full-frame because most of the picture is out-of-focus background), which is
    /// exactly the "對不上焦" message that never goes away.
    public var minSharpness: Double = 0.15
    /// Fused confidence needed to auto-store a record (spec §9).
    ///
    /// Was 0.65, which on the user's own handheld recordings meant "never": on the Vision path
    /// the OCR weight is 0 (its confidence is not calibrated), so the score collapses to
    /// `(0.75·grammar + 0.25·agreement) × (1 − blurPenaltyScale·(1 − sharpness))`.  With the old
    /// 0.5 scale and a 0.65 floor a perfect, unanimously agreed plate still needed
    /// **sharpness ≥ 0.30**.  Measured on `IMG_8336.MOV` (2026-12-24, iPhone 13 Pro, handheld):
    /// the plate `BLB-1112` was read correctly 50 times, at plate-text sharpness p50 0.23 — so
    /// every one of those frames was refused and the app looked deaf.  0.60 with a 0.35 scale
    /// puts the requirement at sharpness ≈0.0 for a legal unanimous read, which is where the
    /// data actually separates correct reads (≥0.06) from unreadable ones (`IMG_8337.MOV`:
    /// grammar accepted 0 of 71 frames).  Grammar still bites: a 0.5-grammar read at sharpness
    /// 0.23 fuses to 0.46 and is refused.
    public var minAutoLockConfidence: Double = 0.60

    /// How hard blur cuts the score: `fused *= 1 - blurPenaltyScale·(1 - sharpness)`.
    /// 0.5 → 0.35 for the reason above; the floor in `minSharpness` (measured on the text box
    /// now, not the inflated plate rect) is what refuses blurry frames outright, so this term is
    /// meant to *rank* clarity, not to double-punish it.
    public var blurPenaltyScale: Double = 0.35

    /// OCR weight is only worth paying if the engine's confidence means something.
    public var ocrWeight: Double = 0.35
    public var detectorWeight: Double = 0.30
    public var grammarWeight: Double = 0.35

    public init() {}

    /// Effective weights after dropping signals the engine cannot supply.
    public func effectiveWeights(hasDetector: Bool, usableOCRConfidence: Bool) -> ConfidenceWeights {
        let det = hasDetector ? detectorWeight : 0
        let ocr = usableOCRConfidence ? ocrWeight : 0
        var gram = grammarWeight
        // Reallocate the dropped mass to grammar, which is always computable.
        let missing = (hasDetector ? 0 : detectorWeight) + (usableOCRConfidence ? 0 : ocrWeight)
        gram += missing
        let total = det + ocr + gram
        return ConfidenceWeights(det: det / total, ocr: ocr / total, gram: gram / total)
    }
}

/// The three numbers the record UI and the export both show (spec §7.1 columns
/// `confidence_raw` / `confidence_gram` / `confidence_fused`).
public struct FusedConfidence: Equatable, Sendable {
    public var raw: Double          // best model-side signal of the winning frame
    public var grammar: Double      // grammar fit of the final string (1.0 when legal)
    public var agreement: Double    // agreeing frames / frames observed for this plate
    public var fused: Double        // weighted, sharpness-penalised
    public var weights: ConfidenceWeights
}

/// How much each signal contributed.  A struct rather than a tuple so the whole
/// `FusedConfidence` can be Equatable/Codable and shipped to the record UI.
public struct ConfidenceWeights: Equatable, Sendable, Codable {
    public var det: Double
    public var ocr: Double
    public var gram: Double

    public init(det: Double, ocr: Double, gram: Double) {
        self.det = det
        self.ocr = ocr
        self.gram = gram
    }
}

public enum ConfidenceFuser {
    /// Fuse one winning plate's evidence.  `framesObserved` counts every frame that
    /// produced *any* read while the tracker was focused on this plate.
    public static func fuse(plate: PlateReading, evidence: [FrameEvidence], framesObserved: Int,
                            tuning: ScanTuning = ScanTuning()) -> FusedConfidence {
        precondition(!evidence.isEmpty, "fuse needs at least one frame")
        let best = evidence.max(by: { $0.sharpness < $1.sharpness })!
        let hasDetector = evidence.contains { $0.detectorScore != nil }
        let usableOCR = evidence.allSatisfy(\.engineReportsUsableOCRConfidence)
        let w = tuning.effectiveWeights(hasDetector: hasDetector, usableOCRConfidence: usableOCR)

        let det = evidence.compactMap(\.detectorScore).max() ?? 0
        // A Vision read contributes "some text came out", not a calibrated probability.
        let ocr = usableOCR ? evidence.map(\.ocrMeanProb).max() ?? 0 : min(1, best.sharpness)
        let gram = plate.grammarScore
        let agreement = Double(evidence.count) / Double(max(framesObserved, 1))

        var fused = w.det * det + w.ocr * ocr + w.gram * (0.75 * gram + 0.25 * agreement)
        // Blurry or too-small plates lose proportionally; sharpness 0.5 costs 25%.
        // (That sentence was written when the scale was 0.5; it is now `blurPenaltyScale`, and at
        // 0.35 a sharpness of 0.5 costs 17.5%.)
        let blurPenalty = max(0, (1 - best.sharpness)) * tuning.blurPenaltyScale
        let sizePenalty = best.boxWidthPx < tuning.comfortablePlateWidthPx
            ? 0.25 * (1 - Double(best.boxWidthPx) / Double(tuning.comfortablePlateWidthPx))
            : 0
        fused *= (1 - blurPenalty) * (1 - sizePenalty)

        return FusedConfidence(raw: usableOCR ? ocr : det, grammar: gram, agreement: agreement,
                               fused: min(1, max(0, fused)), weights: w)
    }
}
