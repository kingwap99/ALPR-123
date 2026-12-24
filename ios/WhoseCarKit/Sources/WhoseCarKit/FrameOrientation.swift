// 相機緩衝的方向正規化。§6.1 的 OCR、框幾何、對焦閘門全部假設「影像素正」，可是直立握持
// iPhone 時 AVCaptureVideoDataOutput 交出來的是橫向緩衝（1280x720），真正正的畫面要順時針
// 轉 90°。取景層（AVCaptureVideoPreviewLayer）自己會轉，所以使用者看到正的畫面、卻永遠
// 辨識不到車牌——這是第一條在真機上被抓到的 P0 缺陷。
//
// Measured on the user's own recordings (2026-12-24, iPhone 13 Pro, portrait-held):
//   raw sideways frame   -> Vision reads garbage (`41IF:I`), grammar accepts nothing
//   rotated 90° CW       -> `MQB-9003` (legal), `BLB-1112` (repaired I->1, Z<-2)
//   rotated 90° CCW      -> `S006.8BN` -> "5006-BBN", `zi I1.818` -> "Z11-1818"
// The counter-clockwise case is the dangerous one: Vision still returns a *plausible* plate,
// so picking the wrong direction would silently store wrong records instead of failing loudly.
import CoreVideo
import Foundation

/// The `CGImagePropertyOrientation` values this app can meet at the camera boundary.
///
/// Raw values are Apple's own numbers — `up 1 / down 3 / right 6 / left 8` — so an attachment
/// maps with no lookup table that could drift.  Mirrored variants are deliberately absent: the
/// back camera is never mirrored in this app, and an unmapped value falls back to `.right`.
public enum FrameOrientation: Int32, Sendable, CaseIterable {
    case up = 1
    /// Upside down: rotate 180° to display.
    case down = 3
    /// Portrait-held back camera: rotate 90° clockwise to display.
    case right = 6
    /// Rotate 90° counter-clockwise to display.
    case left = 8

    /// Map a `kCGImagePropertyOrientation` attachment value, falling back to `default`.
    ///
    /// The fallback is not decoration: `AVCaptureVideoDataOutput` only writes the attachment
    /// when the connection carries a rotation, so "absent" is normal and must still produce an
    /// upright frame.  The app is portrait-locked (`UISupportedInterfaceOrientations`), which
    /// makes `.right` the correct answer for the back camera.
    public init(attribute value: Any?, fallback: FrameOrientation = .right) {
        let number = (value as? NSNumber)?.int32Value ?? (value as? Int32) ?? (value as? Int).map(Int32.init)
        self = number.flatMap(FrameOrientation.init(rawValue:)) ?? fallback
    }

    /// The turn this buffer actually needs, given how it was captured **and** how it arrived.
    ///
    /// Two sources can disagree, and the disagreement is not hypothetical: a camera buffer from a
    /// portrait-locked app arrives sideways (`1280x720`, tag absent → `.right`), while the same
    /// footage read back out of a `.mov` by `AVAssetReader` may already have had the container's
    /// rotation applied and arrives as `720x1280`.  Turning that one again is how a self-test
    /// ends up feeding Vision something 90° off and then blaming the OCR.
    ///
    /// So the geometry wins: a buffer that is already taller than wide has nowhere left to turn.
    /// An explicit tag is still trusted over the portrait-camera fallback, which is what keeps
    /// the shutter path (`PixelBufferFactory.decode`) honest for files saved sideways.
    public static func uprightTurn(attribute: Any?, width: Int, height: Int) -> FrameOrientation {
        guard width > height else { return .up }
        guard let attribute else { return .right }
        return FrameOrientation(attribute: attribute)
    }
}

/// Rotate camera buffers into upright pixels so every downstream consumer — Vision (which is
/// called with `.up`), the box gates, the sharpness crop, and the SwiftUI overlay — works in
/// one coordinate space, the same one the preview layer shows.
public enum FrameNormalizer {
    /// Upright copy of `buffer`, or nil when it is already upright (caller keeps its own buffer).
    public static func upright(_ buffer: CVPixelBuffer, orientation: FrameOrientation) -> CVPixelBuffer? {
        orientation == .up ? nil : rotate(buffer, by: orientation)
    }

    /// Rotate so that displaying `buffer` for `orientation` becomes a straight 1:1 blit.
    /// Only 32-bit packed formats are handled; anything else returns nil and the caller keeps
    /// the original, because a sideways frame is still recoverable by the user (move the phone)
    /// while a black one would not be.
    public static func rotate(_ buffer: CVPixelBuffer, by orientation: FrameOrientation) -> CVPixelBuffer? {
        guard orientation != .up else { return buffer }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_32ARGB else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 1, height > 1 else { return nil }
        let swapped = orientation == .right || orientation == .left
        guard let target = pooledBuffer(width: swapped ? height : width,
                                        height: swapped ? width : height,
                                        format: format) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        CVPixelBufferLockBaseAddress(target, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            CVPixelBufferUnlockBaseAddress(target, [])
        }
        guard let source = CVPixelBufferGetBaseAddress(buffer),
              let destination = CVPixelBufferGetBaseAddress(target) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(buffer)
        let dstStride = CVPixelBufferGetBytesPerRow(target)
        switch orientation {
        case .right: transposeClockwise(source, srcStride, width, height, destination, dstStride)
        case .left:  transposeCounterClockwise(source, srcStride, width, height, destination, dstStride)
        case .down:  flip180(source, srcStride, width, height, destination, dstStride)
        case .up:    return buffer
        }
        return target
    }

    /// 90° clockwise: `dst(X, Y) = src(Y, height-1-X)`, so a landscape source becomes portrait.
    ///
    /// Tiled because the naive loop touches a new cache line per pixel: 1280 destination rows
    /// x 720 strided reads is ~921k cache-line touches per frame, which measured slower than
    /// the OCR it is supposed to protect.  With 32x32 tiles both loops stay in L1.
    private static func transposeClockwise(_ src: UnsafeMutableRawPointer, _ srcStride: Int,
                                           _ width: Int, _ height: Int,
                                           _ dst: UnsafeMutableRawPointer, _ dstStride: Int) {
        tile(src, srcStride, width, height, dst, dstStride) { x, y in
            (height - 1 - y, x)          // src(x, y) -> dst(height-1-y, x)
        }
    }

    /// 90° counter-clockwise: `src(x, y) -> dst(y, width-1-x)`.
    private static func transposeCounterClockwise(_ src: UnsafeMutableRawPointer, _ srcStride: Int,
                                                  _ width: Int, _ height: Int,
                                                  _ dst: UnsafeMutableRawPointer, _ dstStride: Int) {
        tile(src, srcStride, width, height, dst, dstStride) { x, y in
            (y, width - 1 - x)
        }
    }

    private static func flip180(_ src: UnsafeMutableRawPointer, _ srcStride: Int,
                                _ width: Int, _ height: Int,
                                _ dst: UnsafeMutableRawPointer, _ dstStride: Int) {
        tile(src, srcStride, width, height, dst, dstStride) { x, y in
            (width - 1 - x, height - 1 - y)
        }
    }

    /// Copy every pixel of `src` to the place `place` maps it to, in cache-friendly tiles.
    private static func tile(_ src: UnsafeMutableRawPointer, _ srcStride: Int,
                             _ width: Int, _ height: Int,
                             _ dst: UnsafeMutableRawPointer, _ dstStride: Int,
                             place: (Int, Int) -> (Int, Int)) {
        let side = 32
        for tileY in stride(from: 0, to: height, by: side) {
            for tileX in stride(from: 0, to: width, by: side) {
                let maxX = min(tileX + side, width)
                let maxY = min(tileY + side, height)
                for y in tileY..<maxY {
                    let row = src + y * srcStride
                    for x in tileX..<maxX {
                        let (atX, atY) = place(x, y)
                        dst.storeBytes(of: row.load(fromByteOffset: x * 4, as: UInt32.self),
                                       toByteOffset: atY * dstStride + atX * 4, as: UInt32.self)
                    }
                }
            }
        }
    }

    /// Round-robin pool, because one shared destination would be overwritten while the scan
    /// loop is still OCR-ing it: `.fast` measured ~15 ms and the camera runs at up to 15 fps,
    /// so a single buffer races every few frames.  Four is enough to cover p95 OCR latency with
    /// the 15 fps cap; allocation happens once per (size, format), not per frame.
    private static let poolSize = 4
    private static let lock = NSLock()
    private nonisolated(unsafe) static var pool: [String: [CVPixelBuffer]] = [:]
    private nonisolated(unsafe) static var cursor: [String: Int] = [:]

    private static func pooledBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        let key = "\(width)x\(height)x\(format)"
        lock.lock()
        defer { lock.unlock() }
        if let buffers = pool[key] {
            let index = (cursor[key] ?? 0) + 1
            cursor[key] = index % poolSize
            return buffers[index % poolSize]
        }
        var buffers: [CVPixelBuffer] = []
        for _ in 0..<poolSize {
            guard let made = PixelBufferFactory.make(width: width, height: height) else { return nil }
            buffers.append(made)
        }
        pool[key] = buffers
        cursor[key] = 0
        return buffers[0]
    }

    /// Reset the pool.  Tests only: a rotated fixture at a different size must not be handed to
    /// the next test that happens to ask for the same key while a frame is still in flight.
    public static func resetPoolForTesting() {
        lock.lock()
        defer { lock.unlock() }
        pool.removeAll()
        cursor.removeAll()
    }
}
