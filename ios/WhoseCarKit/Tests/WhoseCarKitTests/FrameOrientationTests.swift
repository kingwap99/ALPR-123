// 方向正規化的測試。會紅的時候代表的不是「風格跑了」，而是手機上「取景看得到、辨識不到」
// 那類缺陷回來了：真機實測（2026-12-24，iPhone 13 Pro 直立握持）顯示未正規化的幀讓 Vision
// 只吐出 `41IF:I` 這類雜訊，轉正後才讀出 `MQB-9003`／`BLB-1112`；而轉錯方向（逆時針）會
// 讀出 `5006-BBN` 這種「合法但錯」的車牌，所以方向也要被測試釘住。
#if canImport(Vision)
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
import WhoseCarKit

struct FrameOrientationTests {
    /// Every pixel carries its own coordinate, so a wrong mapping is visible per pixel.
    private func pattern(width: Int, height: Int) -> CVPixelBuffer {
        let buffer = PixelBufferFactory.make(width: width, height: height)!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                base.storeBytes(of: UInt32(y * 10_000 + x),
                                toByteOffset: y * stride + x * 4, as: UInt32.self)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func pixel(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> UInt32 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        return base.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(buffer) + x * 4, as: UInt32.self)
    }

    private func dimensions(_ buffer: CVPixelBuffer) -> (Int, Int) {
        (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
    }

    /// `.right` means "rotate 90° clockwise to display", so the top-left pixel has to end up
    /// top-right.  Pinning the direction is the point: the wrong way round still OCRs a plate,
    /// just the wrong one (`MQB-9003` becomes `5006-BBN`).
    @Test func clockwiseMovesTopLeftToTopRight() throws {
        let source = pattern(width: 40, height: 24)
        let rotated = try #require(FrameNormalizer.rotate(source, by: .right))
        #expect(dimensions(rotated) == (24, 40))
        #expect(pixel(rotated, 23, 0) == 0)                       // src(0,0) -> dst(H-1, 0)
        #expect(pixel(rotated, 0, 39) == 230_039)                 // src(39,23) -> dst(0, W-1)
        #expect(pixel(rotated, 22, 1) == 10_001)                  // src(1,1) -> dst(H-2, 1)
    }

    @Test func counterClockwiseIsTheInverse() throws {
        let source = pattern(width: 40, height: 24)
        let left = try #require(FrameNormalizer.rotate(source, by: .left))
        #expect(dimensions(left) == (24, 40))
        #expect(pixel(left, 0, 0) == 39)                          // src(39,0) -> dst(0,0)
        let back = try #require(FrameNormalizer.upright(left, orientation: .right))
        for y in 0..<24 {
            for x in 0..<40 where pixel(back, x, y) != pixel(source, x, y) {
                Issue.record("pixel (\(x),\(y)) changed through a left/right round trip")
            }
        }
    }

    @Test func flip180KeepsDimensions() throws {
        let source = pattern(width: 40, height: 24)
        let flipped = try #require(FrameNormalizer.rotate(source, by: .down))
        #expect(dimensions(flipped) == (40, 24))
        #expect(pixel(flipped, 39, 23) == 0)
        #expect(pixel(flipped, 0, 0) == 230_039)
    }

    /// An upright buffer must be handed straight back: rotating a frame that is already right
    /// would cost a copy and — worse for the camera path — point the overlay at a stale box.
    @Test func uprightIsANoOp() {
        let source = pattern(width: 16, height: 8)
        #expect(FrameNormalizer.upright(source, orientation: .up) == nil)
    }

    @Test func attachmentFallsBackToPortraitRight() {
        #expect(FrameOrientation(attribute: NSNumber(value: 1)) == .up)
        #expect(FrameOrientation(attribute: NSNumber(value: 8)) == .left)
        #expect(FrameOrientation(attribute: NSNumber(value: 6)) == .right)
        #expect(FrameOrientation(attribute: NSNumber(value: 3)) == .down)
        // No attachment is the normal AVCaptureVideoDataOutput case on a portrait-locked app.
        #expect(FrameOrientation(attribute: nil as Any?) == .right)
    }

    /// The defect this file exists for, end to end on a real fixture: a sideways frame is not
    /// readable, and normalizing it recovers the plate the manifest expects.
    @Test func sidewaysFixtureNeedsNormalization() throws {
        let dir = try #require(Bundle.module.url(forResource: "manifest", withExtension: "json",
                                                 subdirectory: "Fixtures"))
            .deletingLastPathComponent()
        let data = try Data(contentsOf: dir.appendingPathComponent("00_carNew_ABC1234_380px_clean.jpg"))
        let upright = try #require(PixelBufferFactory.decode(data))
        // Simulate the portrait-held sensor: pixels stored rotated counter-clockwise.
        let sideways = try #require(FrameNormalizer.rotate(upright, by: .left))
        #expect(dimensions(sideways) != dimensions(upright))

        let ocr = VisionOCR(level: .fast)
        let rawReads = ocr.lines(in: sideways).compactMap { PlateReader.evaluate(raw: $0.text).plate }
        let fixed = try #require(FrameNormalizer.upright(sideways, orientation: .right))
        let fixedReads = ocr.lines(in: fixed).compactMap { PlateReader.evaluate(raw: $0.text).plate }

        #expect(fixedReads.contains("ABC-1234"), "normalized frame must read the fixture plate, got \(fixedReads)")
        #expect(!rawReads.contains("ABC-1234"), "sideways frame accidentally still read \(rawReads)")
    }

    /// Shutter path: `AVCapturePhotoOutput` JPEGs carry an EXIF orientation and `CGContext.draw`
    /// ignores it, so `decode` has to apply it or the pressed-shutter read is sideways too.
    /// Written as PNG so the assertions compare geometry, not JPEG ringing.
    @Test func decodeHonoursExifOrientation() throws {
        let source = pattern(width: 40, height: 24)
        guard let image = PixelBufferFactory.pixelBufferImage(source) else { Issue.record("no CGImage"); return }
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
                                  [kCGImagePropertyOrientation: NSNumber(value: 6)] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))

        // Compare against `rotate(drawn, by: .right)` rather than hard-coded coordinates:
        // the CG round trip carries its own y-flip, and mixing the two conventions here would
        // make the assertion depend on a detail that is not what this test is about.
        let drawn = try #require(PixelBufferFactory.draw(image))
        let expected = try #require(FrameNormalizer.rotate(drawn, by: .right))
        let decoded = try #require(PixelBufferFactory.decode(out as Data))
        #expect(dimensions(decoded) == dimensions(expected))
        #expect(dimensions(decoded) != dimensions(drawn), "EXIF tag was ignored, frame stayed sideways")
        var mismatches = 0
        for y in 0..<(CVPixelBufferGetHeight(decoded)) {
            for x in 0..<CVPixelBufferGetWidth(decoded)
            where pixel(decoded, x, y) != pixel(expected, x, y) { mismatches += 1 }
        }
        #expect(mismatches == 0, "\(mismatches) px differ; decode must apply exactly the `.right` rotation")
    }

    /// Fixtures and camera frames arrive without an orientation tag; those must stay untouched,
    /// or every measured §4.1 number would be describing a rotated image.
    @Test func decodeLeavesUntaggedImagesAlone() throws {
        let dir = try #require(Bundle.module.url(forResource: "manifest", withExtension: "json",
                                                 subdirectory: "Fixtures"))
            .deletingLastPathComponent()
        let data = try Data(contentsOf: dir.appendingPathComponent("00_carNew_ABC1234_380px_clean.jpg"))
        let decoded = try #require(PixelBufferFactory.decode(data))
        #expect(dimensions(decoded) == (1280, 720))
    }
}

/// `uprightTurn` 是相機路徑與重播路徑共用的唯一判斷點，所以它的規則必須釘死在這裡：
/// 方向標記講「怎麼拍的」，幾何講「現在還需不需要轉」，兩者打架時以幾何為準。
/// 搞錯的後果不是讀不到，而是讀到另一張合法的車牌（見檔案開頭的 CCW 實測）。
@Suite("該不該轉：方向標記與實際幾何")
struct UprightTurnTests {
    @Test("橫向緩衝、沒有標記 → 順時針（直立後相機的預設）")
    func sidewaysWithoutTag() {
        #expect(FrameOrientation.uprightTurn(attribute: nil, width: 1280, height: 720) == .right)
    }

    @Test("已經是直立的緩衝 → 不動，再轉就變橫向")
    func portraitIsAlreadyUpright() {
        #expect(FrameOrientation.uprightTurn(attribute: nil, width: 720, height: 1280) == .up)
        // 容器自己已經轉過的影片會以直立尺寸進來；這時候標記還寫 6，也不能再轉。
        #expect(FrameOrientation.uprightTurn(attribute: NSNumber(value: 6),
                                            width: 720, height: 1280) == .up)
    }

    @Test("標記明確說「已經是正的」→ 相信它，哪怕緩衝是橫向")
    func explicitUpIsTrusted() {
        #expect(FrameOrientation.uprightTurn(attribute: NSNumber(value: 1),
                                            width: 1280, height: 720) == .up)
    }

    @Test("標記的 6/8/3 各自對應；認不得的值退回順時針")
    func mappedAndUnmapped() {
        #expect(FrameOrientation.uprightTurn(attribute: NSNumber(value: 6),
                                            width: 1280, height: 720) == .right)
        #expect(FrameOrientation.uprightTurn(attribute: NSNumber(value: 8),
                                            width: 1280, height: 720) == .left)
        #expect(FrameOrientation.uprightTurn(attribute: NSNumber(value: 3),
                                            width: 1280, height: 720) == .down)
        #expect(FrameOrientation.uprightTurn(attribute: "not a number",
                                            width: 1280, height: 720) == .right)
    }

    @Test("正方形緩衝不轉：無從判斷方向時寧可不動")
    func squareStays() {
        #expect(FrameOrientation.uprightTurn(attribute: nil, width: 512, height: 512) == .up)
    }
}
#endif
