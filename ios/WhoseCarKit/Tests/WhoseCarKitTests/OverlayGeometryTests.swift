// 疊層框的位置與標註位置。這兩件事只能用真的數字驗：使用者在 iPhone 13 Pro 上拍的截圖
// （2026-12-25）裡，框畫在車牌左下方一大段、標註還在窄框裡換行，光看程式碼是看不出來的。
//
// iPhone 13 Pro: 390x844 pt 視窗、直式握持轉正後的圖框是 720x1280 px。
import CoreGraphics
import Testing

@testable import WhoseCarKit

@Suite("疊層座標對應")
struct ViewportMappingTests {
    private let phone = CGSize(width: 390, height: 844)
    private let portraitFrame = CGSize(width: 720, height: 1280)

    @Test("aspect-fill 用較大的那個比例，左右被裁掉所以 offsetX 是負的")
    func aspectFillCropsSides() {
        let map = ViewportMapping.aspectFill(frameSize: portraitFrame, into: phone)
        #expect(abs(map.scale - 844.0 / 1280.0) < 0.0001, "必須和 AVCaptureVideoPreviewLayer 的 fill 一致")
        #expect(map.offsetX < 0, "720x1280 填滿 390x844 會切掉左右兩側")
        #expect(abs(map.offsetY) < 0.001, "上下剛好填滿，不該有位移")
    }

    @Test("圖框中心等於畫面中心，四角對稱裁切")
    func centreIsShared() {
        let map = ViewportMapping.aspectFill(frameSize: portraitFrame, into: phone)
        let centre = map.point(CGPoint(x: 360, y: 640))
        #expect(abs(centre.x - phone.width / 2) < 0.01)
        #expect(abs(centre.y - phone.height / 2) < 0.01)
    }

    /// The bug this test exists for: the overlay used to be laid out under the navigation bar,
    /// so it measured 390x760 while the preview filled 390x844.
    @Test("量到導航列以下的尺寸就會把所有框縮小並往下推（截圖裡那個偏移）")
    func safeAreaInsetShiftsEveryBox() {
        let correct = ViewportMapping.aspectFill(frameSize: portraitFrame, into: phone)
        let inset = ViewportMapping.aspectFill(frameSize: portraitFrame,
                                               into: CGSize(width: 390, height: 760))
        let plate = CGRect(x: 261, y: 548, width: 298, height: 126)   // IMG_8335 measured plate
        let good = correct.project(plate)
        let bad = inset.project(plate)
        // 縮小的比例：同一塊車牌在畫面上差了一成以上 —— 使用者看到「框比車牌小一圈」。
        #expect(bad.width / good.width < 0.93)
        // 往下滑：36 pt，約¾ 個導航列高度（實算 844 與 760 兩種 fill 的差）。
        #expect(good.minY - bad.minY > 30)
        #expect(good.minY - bad.minY < 50, "這個偏移就該是導航列等級，不是螢幕等級")
    }

    @Test("越遠的車牌仍以最小尺寸呈現，且是以自身中心擴大")
    func minimumSizeGrowsFromCentre() {
        let map = ViewportMapping.aspectFill(frameSize: portraitFrame, into: phone)
        let tiny = CGRect(x: 100, y: 100, width: 4, height: 2)
        let drawn = map.project(tiny, minimumSize: CGSize(width: 24, height: 14))
        #expect(abs(drawn.width - 24) < 0.001)
        #expect(abs(drawn.midX - map.point(CGPoint(x: tiny.midX, y: tiny.midY)).x) < 0.001)
        #expect(abs(drawn.midY - map.point(CGPoint(x: tiny.midX, y: tiny.midY)).y) < 0.001)
    }

    /// Worth stating out loud because it is the shape of the other failure mode: if a frame ever
    /// reaches the overlay un-rotated, the same math fills the *height* and shreds the sides, so
    /// every box lands ~1.8x too far from where the user sees the plate.
    @Test("橫向圖框在直立畫面裡會以高度填滿、把兩側裁掉")
    func landscapeFrame() {
        let map = ViewportMapping.aspectFill(frameSize: CGSize(width: 1280, height: 720), into: phone)
        #expect(abs(map.scale - 844.0 / 720.0) < 0.0001)
        #expect(map.offsetY == 0)
        #expect(map.offsetX < -500, "1280x720 填進 390x844 只剩中間 1/3 寬度")
    }
}

@Suite("標註文字與擺位")
struct OverlayLabelTests {
    @Test("車牌標註不換行：超長的一律截短")
    func singleLine() {
        #expect(OverlayLabel.text("DL-7068") == "DL-7068")
        #expect(OverlayLabel.text("  BLB-1112 ") == "BLB-1112")
        #expect(OverlayLabel.text("•FBLBIIIZ••") == "•FBLBIIIZ••", "車牌長度以內不動它")
        #expect(OverlayLabel.text("•FBLBIIIZ••x¥lqp").count == OverlayLabel.maxCharacters + 1)
        #expect(OverlayLabel.text("•FBLBIIIZ••x¥lqp").hasSuffix("…"))
    }

    @Test("標註預設放框上方；貼著畫面上緣時改放下方")
    func labelAvoidsThePlate() {
        let box = CGRect(x: 40, y: 300, width: 200, height: 84)
        #expect(OverlayLabel.edge(for: box, labelHeight: OverlayLabel.labelHeight) == .above)
        let atTop = CGRect(x: 40, y: 12, width: 200, height: 84)
        #expect(OverlayLabel.edge(for: atTop, labelHeight: OverlayLabel.labelHeight) == .below)
    }

    @Test("聯絡人那行只在有內容時出現，超長只砍備註的尾巴")
    func detailLineOnlyWhenWatched() {
        #expect(OverlayLabel.detail(nil) == nil, "未監控的車牌不該看到一條空白")
        #expect(OverlayLabel.detail("") == nil)
        #expect(OverlayLabel.detail("   ") == nil, "全空白視同沒有")
        #expect(OverlayLabel.detail("陳大文・0912345678") == "陳大文・0912345678")
        let long = OverlayLabel.detail("陳大文・0912345678・" + String(repeating: "備", count: 40))!
        #expect(long.count == OverlayLabel.maxDetailCharacters)
        #expect(long.hasSuffix("…"))
        #expect(long.hasPrefix("陳大文・0912345678"), "姓名與電話必須留得住，被截的只能是備註")
    }

    @Test("兩行標註的翻邊用真高度：單行放得下、兩行會壓框的位置要翻到下方")
    func twoLineLabelFlipsEarlier() {
        // 框上緣距安全區 25pt：一行（20pt）放得下，兩行（20+16=36pt）放不下。
        let box = CGRect(x: 40, y: 33, width: 200, height: 84)
        #expect(OverlayLabel.edge(for: box, labelHeight: OverlayLabel.labelHeight(withDetail: false)) == .above)
        #expect(OverlayLabel.edge(for: box, labelHeight: OverlayLabel.labelHeight(withDetail: true)) == .below)
        #expect(OverlayLabel.labelHeight(withDetail: true) == OverlayLabel.labelHeight + OverlayLabel.detailHeight)
    }
}
