// 疊層座標對應：把「相機圖框的像素框」換算成「SwiftUI 畫面裡的點」。
//
// 這段幾何以前直接寫死在 ScannerView 的 GeometryReader 裡，所以它同時踩了兩個只有真機才看得
// 出來的錯（使用者 2026-12-25 的手機截圖，規格 §4.5）：
//   1. 疊層量到的尺寸是「導航列以下」的區域（390x760），取景層卻是整屏（390x844）。兩者的
//      aspect-fill 比例差 1.078 倍，於是框永遠比車牌小一成、整體往下滑一個導航列的高度。
//   2. 標註疊在框內的左上角，框窄過「DL-7068」就換行成「DL／7068」，看起來像版壞掉。
// 換算搬到 Kit 是因為這裡的每一個決定都能用數字驗，不必等截圖。
import CoreGraphics

/// Where camera-frame pixels land inside a view that shows the frame with
/// `AVCaptureVideoPreviewLayer.VideoGravity.resizeAspectFill`.
public struct ViewportMapping: Equatable, Sendable {
    /// View points per frame pixel.  One number for both axes — that is what "aspect" means.
    public var scale: Double
    /// Where frame (0,0) lands after the fill is centered.  Negative when the frame is cropped,
    /// which is the normal case: portrait 720x1280 in a 390x844 view crops the sides.
    public var offsetX: Double
    public var offsetY: Double

    public init(scale: Double, offsetX: Double, offsetY: Double) {
        self.scale = scale
        self.offsetX = offsetX
        self.offsetY = offsetY
    }

    /// The one mapping that matches the preview layer.  `viewSize` has to be the **preview's**
    /// own size; measuring a view that sits inside the navigation bar's safe area is what made
    /// every box 7.8% small and ~50 pt too low on an iPhone 13 Pro.
    public static func aspectFill(frameSize: CGSize, into viewSize: CGSize) -> ViewportMapping {
        let width = max(1, Double(frameSize.width))
        let height = max(1, Double(frameSize.height))
        let viewWidth = max(1, Double(viewSize.width))
        let viewHeight = max(1, Double(viewSize.height))
        let scale = max(viewWidth / width, viewHeight / height)
        return ViewportMapping(scale: scale,
                               offsetX: (viewWidth - width * scale) / 2,
                               offsetY: (viewHeight - height * scale) / 2)
    }

    /// Frame pixels → view points.
    public func point(_ point: CGPoint) -> CGPoint {
        CGPoint(x: offsetX + Double(point.x) * scale, y: offsetY + Double(point.y) * scale)
    }

    /// A frame-space rectangle in view points, grown to `minimumSize` around its own centre so a
    /// far-away plate stays clickable-looking instead of turning into a hairline.
    public func project(_ rect: CGRect,
                        minimumSize: CGSize = CGSize(width: 24, height: 14)) -> CGRect {
        let width = max(Double(minimumSize.width), Double(rect.width) * scale)
        let height = max(Double(minimumSize.height), Double(rect.height) * scale)
        let centre = point(CGPoint(x: rect.midX, y: rect.midY))
        return CGRect(x: centre.x - width / 2, y: centre.y - height / 2, width: width, height: height)
    }
}

/// Which side of a box the label goes on.
public enum LabelEdge: Equatable, Sendable {
    case above, below
}

public enum OverlayLabel {
    /// Default: as much room as the label needs, but a raw OCR miss like `•FBLBIIIZ` must not
    /// run across the whole view.  Plates are 8 characters, so 12 never cuts a real read.
    public static let maxCharacters = 12

    /// One-line label text.  Wrapping is the thing the user saw as "文字框比例怪怪的" — a plate
    /// label split over two lines inside a narrow box looks like a broken frame, not like text.
    public static func text(_ raw: String, limit: Int = maxCharacters) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }

    /// Above the box when there is room, below when the plate is against the top edge.  Never
    /// inside: the label would cover the plate it is naming.
    public static func edge(for boxInView: CGRect, labelHeight: Double, safeTop: Double = 8) -> LabelEdge {
        boxInView.minY - labelHeight >= safeTop ? .above : .below
    }

    /// Rough rendered height of the caption used on the scanner, so placement can be decided
    /// from geometry alone.  Measured: `.caption2` line + 4 pt padding ≈ 20 pt on an iPhone.
    public static let labelHeight: Double = 20

    /// 聯絡人那一行（第二行）加的高度：字級同為 `.caption2`，行距壓到 1pt。20+16=36 是
    /// 兩行標註的安全上限（實際量到 ≈31）。這個數字不是裝飾——標註翻邊的判斷要用
    /// 「標註真的有多高」，兩行的時候還拿 20 去算，車牌貼在畫面上緣時第二行就會溢出螢幕
    /// 或壓進框裡蓋住車牌，正是 §4.7 那種會被當成 bug 的畫面（IMG_8342 右上角綠框就貼邊）。
    public static let detailHeight: Double = 16

    /// 有聯絡人時標註是兩行。翻邊判斷一律經這裡取高度，不要在任何地方寫死 20。
    public static func labelHeight(withDetail: Bool) -> Double {
        withDetail ? labelHeight + detailHeight : labelHeight
    }

    /// 聯絡人那一行的上限（含省略號）。姓名與電話是「站在車位前要看的東西」，必須留得住；
    /// `ScanViewModel.contactLine` 排的順序是姓名・電話・備註，所以被截掉的永遠是備註的尾巴。
    public static let maxDetailCharacters = 26

    /// 框上的聯絡人第二行。沒有內容（nil／空字串／全空白）回 `nil`，呼叫端就不畫那一行——
    /// 未監控的車牌不該看到一條空白。
    public static func detail(_ raw: String?, limit: Int = maxDetailCharacters) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }
}
