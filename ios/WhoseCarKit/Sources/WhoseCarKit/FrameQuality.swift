// 取景品質閘門。手持模式下「對不到焦」才是頭號風險（規格 §12.2），所以清晰度和車牌框
// 合理性都要能被測試，不能只寫在相機層裡靠肉眼判斷。
import CoreGraphics
import Foundation

/// Focus metric over an 8-bit grayscale buffer: variance of a 4-neighbour Laplacian.
/// Standard trick, deliberately dependency-free so it runs identically on device and in
/// `swift test`.
public enum SharpnessEstimator {
    /// 0...1 via `1 - exp(-variance / edgeScale)`, which is strictly monotone: a sharper
    /// frame can never tie with a blurrier one (that property is asserted in the tests).
    /// The absolute value still depends on scene contrast, so `minSharpness` is a tuning
    /// knob to sweep on device, not physics.
    public static func normalized(_ gray: [UInt8], width: Int, height: Int, edgeScale: Double = 3_000) -> Double {
        normalized(gray, width: width, height: height, region: nil, edgeScale: edgeScale)
    }

    /// Same metric restricted to a rectangle — and for a scanner that rectangle is the whole
    /// point.  Measured on the fixtures (`vision-probe`, spec §4.2): a perfectly sharp plate
    /// in an otherwise flat background scores **0.18–0.22** whole-frame but **0.66–0.96**
    /// inside the plate box, and the deliberately defocused fixture falls to 0.009 there.
    /// A whole-frame gate of 0.35 would therefore have answered "對不上焦" on *every* usable
    /// frame.  Focus only has to be right where the characters are.
    ///
    /// - Parameter region: pixel rectangle in the same space as `gray`; `nil` = whole frame.
    public static func normalized(_ gray: [UInt8], width: Int, height: Int, region: CGRect?,
                                  edgeScale: Double = 3_000) -> Double {
        guard width > 2, height > 2, gray.count >= width * height else { return 0 }
        // Clamp to the buffer, then keep one pixel of margin so the Laplacian stays in range.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let area = (region ?? bounds).intersection(bounds)
        let x0 = max(1, Int(area.minX.rounded(.down)))
        let y0 = max(1, Int(area.minY.rounded(.down)))
        let x1 = min(width - 1, Int(area.maxX.rounded(.up)))
        let y1 = min(height - 1, Int(area.maxY.rounded(.up)))
        guard x1 - x0 > 2, y1 - y0 > 2 else { return 0 }
        var sum = 0.0
        var sumSq = 0.0
        var n = 0
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                let i = row + x
                let lap = Double(Int(gray[i]) * 4 - Int(gray[i - 1]) - Int(gray[i + 1])
                    - Int(gray[i - width]) - Int(gray[i + width]))
                sum += lap
                sumSq += lap * lap
                n += 1
            }
        }
        guard n > 0 else { return 0 }
        let mean = sum / Double(n)
        let variance = max(0, sumSq / Double(n) - mean * mean)
        // edgeScale ~3000 puts a well-focused plate crop around 0.9 and a defocused one
        // under 0.3 on the synthetic pair in FrameQualityTests.
        return min(1, max(0, 1 - Foundation.exp(-variance / edgeScale)))
    }

    /// Downsample BGRA camera output to grayscale.  Weights match `kCIFormatRGBA8` order
    /// used by AVFoundation's pixel buffers.
    public static func grayscale(fromBGRA bgra: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let r = Int(bgra[i * 4])
            let g = Int(bgra[i * 4 + 1])
            let b = Int(bgra[i * 4 + 2])
            out[i] = UInt8(min(255, (r * 299 + g * 587 + b * 114) / 1000))
        }
        return out
    }
}

/// The issued Taiwanese plate is 30cm x 12.7cm → 2.37:1 (spec §4 rendering note, and what
/// `assets/fonts` mocks use).  One number for the whole app: the geometry gate, the drawn
/// overlay box, and the redrawn plate card must not each carry their own copy.
public enum PlateGeometry {
    public static let aspect: Double = 2.37
}

/// Turns an engine's reported box into the plate rectangle it came from.
///
/// This exists because the two engines do not report the same geometry, and the difference
/// is fatal if ignored: measured on the fixtures (`swift run vision-probe`, spec §4.1),
/// Apple Vision's text-line box is `boxW/plateW = 0.66` and `boxH/plateH = 0.42`, so its
/// aspect is **3.76**, not the plate's 2.37.  Filtering Vision boxes against 2.37 ±25%
/// rejects every single one of them — i.e. the scanner would never lock at all.
public struct BoxCalibration: Equatable, Sendable {
    /// boxW = plateW * widthRatio
    public var widthRatio: Double
    /// boxH = plateH * heightRatio
    public var heightRatio: Double
    /// What a plate is actually shaped like.  `plateRect` will not draw anything skinnier than
    /// this, no matter what `heightRatio` says (see `plateRect`).
    public var plateAspect: Double = PlateGeometry.aspect

    public init(widthRatio: Double, heightRatio: Double, plateAspect: Double = PlateGeometry.aspect) {
        self.widthRatio = widthRatio
        self.heightRatio = heightRatio
        self.plateAspect = plateAspect
    }

    /// The fast-alpr YOLO detector is trained on plate rectangles: box == plate.
    public static let detector = BoxCalibration(widthRatio: 1.0, heightRatio: 1.0)

    /// Measured Vision `.fast` medians (min 0.55/0.41, max 0.75/0.43 over 14 fixtures).
    public static let visionFast = BoxCalibration(widthRatio: 0.66, heightRatio: 0.42)
    /// Measured Vision `.accurate` medians (min 0.58/0.44, max 0.78/0.53).
    public static let visionAccurate = BoxCalibration(widthRatio: 0.70, heightRatio: 0.46)

    /// Undo the calibration so gates can be stated in real plate geometry.
    public func plateSize(boxWidthPx: Int, boxHeightPx: Int) -> CGSize {
        CGSize(width: Double(boxWidthPx) / max(0.05, widthRatio),
               height: Double(boxHeightPx) / max(0.05, heightRatio))
    }

    /// The plate rectangle a drawn box should take: full plate **width** from the measured
    /// width inset, but a height that is never more than that width allows.
    ///
    /// This is deliberately *not* `plateSize`.  `heightRatio` undoes Vision's tight text line,
    /// and it was measured on distant plates; used unclamped it draws boxes the user reads as
    /// broken.  Measured on the user's own footage (`feed-probe`, 2026-12-25, spec §4.1):
    ///   far  `IMG_8335.MOV`  real plate box 197x64  → unclamped height 152 vs 126 correct
    ///   near `IMG_8336.MOV`  real plate box 240x107 → unclamped height 255 vs 153 correct
    /// i.e. the box was 20% too tall at arm's length and **67% too tall** up close, which is
    /// exactly the "文字框比例怪怪的" in the screenshots on the iPhone.  Capping at `plateAspect`
    /// puts every real plate in both clips on 2.37:1 with one rule and no new thresholds.
    ///
    /// The gates keep using `plateSize`/`verdict`, which is the unclamped mapping: that is what
    /// still refuses a vertical shop sign (raw aspect 0.41) instead of redrawing it into a
    /// plate-shaped box and accepting it.
    public func plateRect(from box: CGRect) -> CGRect {
        let width = Double(box.width) / max(0.05, widthRatio)
        let fromRatio = Double(box.height) / max(0.05, heightRatio)
        let height = min(fromRatio, width / max(0.05, plateAspect))
        return CGRect(x: box.midX - width / 2, y: box.midY - height / 2,
                      width: width, height: height)
    }
}

/// Does a candidate box plausibly hold a Taiwanese plate?  The Vision-only path has no
/// detector, so this is what keeps a shop sign out of the record list.  Every threshold is
/// expressed in *plate* geometry; a `BoxCalibration` maps the engine's box into it.
public struct PlateBoxFilter: Equatable, Sendable {
    /// Issued plates are 2.37:1 — see `PlateGeometry`.
    public var targetAspect: Double = PlateGeometry.aspect
    /// OCR wants ≥128px wide crops, and probe2 showed the detector stops emitting boxes
    /// below ~120px in a 1280-wide frame; allow perspective to shrink the visible width.
    public var minWidthPx: Int = 120
    /// Beyond this the read is fine but the plate fills the frame; perspective distortion
    /// and clipping start to bite, so it stops being a reason to *reject*.
    public var maxWidthPx: Int = 4_096
    /// Tolerance on aspect, as a fraction of `targetAspect`.
    ///
    /// ±25% was a measured bound *for small distant plates*: mapping every fixture box through
    /// the calibration puts the calibrated aspect between 0.83 and 1.16 of the target.  It falls
    /// apart up close — `IMG_8336.MOV` (2026-12-24, iPhone 13 Pro, plate 374–782 px wide) came
    /// back at **0.56–0.67 of target on 87 boxes, every one of them the real plate `BLB-1112`**.
    /// The cause is the calibration, not the plate: `.visionFast` divides box height by 0.42 to
    /// undo Vision's tight text line, a ratio measured on distant plates.  At close range the text
    /// box already spans the plate's height, so the correction inflates it 2.4x and squashes the
    /// aspect.  ±55% accepts 0.45…1.55 of target: that admits the real close-up reads while still
    /// refusing the measured noise (`17` boxes at 0.23–0.40 of target).
    /// Follow-up owed: a size-dependent height ratio would tighten this further — two regimes is
    /// all the footage supports so far.  The *drawing* side no longer needs it, because
    /// `plateRect` caps the expansion at the plate's real aspect instead of trusting this ratio;
    /// what still needs it is a stricter gate, which would cost real close-up reads.
    public var aspectTolerance: Double = 0.55
    /// How the engine's box maps to the plate.
    public var calibration: BoxCalibration = .detector

    public init() {}

    /// Preset for the P0 Vision path (`minWidthPx` is still in *plate* pixels, so the same
    /// working-distance rule from probe2 applies after calibration).
    public static func vision(level: VisionLevel) -> PlateBoxFilter {
        var filter = PlateBoxFilter()
        filter.calibration = level == .accurate ? .visionAccurate : .visionFast
        return filter
    }

    public enum Verdict: Equatable, Sendable {
        case plausible
        case tooSmall(widthPx: Int)
        case badAspect(aspect: Double)
    }

    public func verdict(width: Int, height: Int) -> Verdict {
        guard height > 0 else { return .tooSmall(widthPx: width) }
        let plate = calibration.plateSize(boxWidthPx: width, boxHeightPx: height)
        let aspect = plate.width / max(1, plate.height)
        guard abs(aspect - targetAspect) / targetAspect <= aspectTolerance else {
            return .badAspect(aspect: (aspect * 100).rounded() / 100)
        }
        guard Int(plate.width) >= minWidthPx else { return .tooSmall(widthPx: Int(plate.width)) }
        guard plate.width <= Double(maxWidthPx) else { return .plausible }
        return .plausible
    }

    public func isPlausible(width: Int, height: Int) -> Bool {
        if case .plausible = verdict(width: width, height: height) { return true }
        return false
    }
}
