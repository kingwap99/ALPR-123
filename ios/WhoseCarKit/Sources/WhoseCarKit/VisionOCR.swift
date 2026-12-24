// Apple Vision OCR 進 Kit，而不是留在 app target：規格 §4.1 的準確度必須能用真實圖在
// `swift test` 裡重跑，不然「P0 用 Vision」只是一句沒有證據的選擇。
import CoreGraphics
import Foundation

/// OCR quality level.  Declared here, outside the `canImport(Vision)` gate, because the
/// geometry gates (`BoxCalibration`, `PlateBoxFilter.vision`) are keyed by level and have to
/// be reachable from code that never links Vision — measured apart: `.fast` boxes are
/// 0.66/0.42 of the plate, `.accurate` 0.70/0.46.
public enum VisionLevel: String, CaseIterable, Sendable {
    case fast
    case accurate
}

#if canImport(Vision)
import CoreImage
import CoreVideo
import ImageIO
import Vision

/// One text line out of Vision, converted to top-left pixel space.
public struct VisionLine: Sendable {
    public let text: String
    /// Mean per-character probability.  Measured caveat (spec §9): Vision happily reports
    /// ~1.0 on a wrong read, so this gates nothing on its own — `PlateReader` decides.
    public let confidence: Double
    /// Pixels, top-left origin, of the buffer that was passed in.
    public let box: CGRect

    public init(text: String, confidence: Double, box: CGRect) {
        self.text = text
        self.confidence = confidence
        self.box = box
    }

    public var widthPx: Int { Int(box.width.rounded()) }
}

/// Thin, testable wrapper over `VNRecognizeTextRequest`.
///
/// A struct on purpose: the request is created per call, which is what Vision costs anyway
/// (measured below in VisionOCRTests) and it removes the actor hop from the scan loop.
public struct VisionOCR: Sendable {
    public var level: VisionLevel
    /// `en-US` is the load-bearing entry: plate bodies are Latin letters plus digits.
    /// `zh-Hant` is there for the label lines a plate can carry (台灣 / 營業車), but measured
    /// on 27.3 (`shot-ocr`, SHOT_OCR_SUPPORTED=1) **`.fast` supports no Chinese at all**
    /// (en-US,fr-FR,it-IT,de-DE,es-ES,pt-BR), so at the default level those rows never appear
    /// and only `.accurate` — offered in settings — can read them.  Nothing may depend on it:
    /// `PlateGrammar.normalize` keeps A–Z/0–9 only, so Chinese in a line is dropped, and
    /// `VisionRealityTests.languageSupportIsHonest` pins both halves of that behaviour.
    public var languages: [String]
    /// Drop readings Vision itself is sure are noise before the grammar check.
    public var minConfidence: Double

    public init(level: VisionLevel = .accurate,
                languages: [String] = ["en-US", "zh-Hant"],
                minConfidence: Double = 0.1) {
        self.level = level
        self.languages = languages
        self.minConfidence = minConfidence
    }

    public func lines(in buffer: CVPixelBuffer) -> [VisionLine] { attempt(in: buffer).lines }

    /// `lines(in:)` plus the OS error string when the request itself fails.
    ///
    /// This exists because a silent `[]` is indistinguishable from "no text in this frame",
    /// and we measured a case where the difference mattered (spec §4.3): on an iOS 27.3
    /// simulator `.accurate` returned no observation at all for one fixture while `.fast`
    /// read every one of them.  A scanner that sits there saying "搜尋車牌中…" forever is far
    /// harder to debug than one that can say which engine went quiet.
    public func attempt(in buffer: CVPixelBuffer) -> (lines: [VisionLine], error: String?) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level == .fast ? .fast : .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = languages
        // `VNRecognizeTextRequest` has no minimum-confidence input; only `minimumTextHeight`.
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return ([], "\(error)") }
        let width = CGFloat(CVPixelBufferGetWidth(buffer))
        let height = CGFloat(CVPixelBufferGetHeight(buffer))
        let lines = (request.results ?? []).compactMap { observation -> VisionLine? in
            guard let best = observation.topCandidates(1).first else { return nil }
            let confidence = Double(best.confidence)      // VNConfidence is a Float
            guard confidence >= minConfidence else { return nil }
            let box = observation.boundingBox      // normalized, bottom-left origin
            let pixels = CGRect(x: box.origin.x * width,
                                y: (1 - box.origin.y - box.height) * height,
                                width: box.width * width,
                                height: box.height * height)
            return VisionLine(text: best.string, confidence: confidence, box: pixels)
        }
        return (lines, nil)
    }
}

/// Image bytes / CGImage -> BGRA `CVPixelBuffer`, so a test can feed real files to Vision
/// and the shutter path can reuse the same layout as live camera frames.
public enum PixelBufferFactory {
    public static func make(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                                         &buffer)
        guard status == kCVReturnSuccess, let buffer else { return nil }
        return buffer
    }

    /// Decode JPEG/PNG bytes and draw them into a fresh BGRA buffer (same format the camera
    /// emits, so measured numbers transfer).
    ///
    /// EXIF orientation is honoured here because the shutter path feeds `AVCapturePhotoOutput`
    /// JPEGs straight in, and `CGContext.draw` ignores the orientation tag: a photo saved
    /// sideways would be OCR-ed sideways, the same class of bug the live path just hit
    /// (`FrameOrientation`).  When no tag is present the pixels are taken as upright — that is
    /// what the fixtures are, and guessing `.right` here would silently rotate every test image.
    public static func decode(_ data: Data) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = FrameOrientation(attribute: properties?[kCGImagePropertyOrientation] as Any,
                                          fallback: .up)
        guard let drawn = draw(image) else { return nil }
        return FrameNormalizer.rotate(drawn, by: orientation)
    }

    public static func draw(_ image: CGImage, scale: Double = 1.0) -> CVPixelBuffer? {
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let buffer = make(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: space, bitmapInfo: bitmapInfo) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    /// Crop one box out of a buffer and redraw it at `scale` — the shutter path's
    /// "detect small, OCR a big crop" step (spec §6.1), measured in VisionOCRTests.
    public static func cropped(_ buffer: CVPixelBuffer, box: CGRect, scale: Double = 2.0) -> CVPixelBuffer? {
        guard let full = pixelBufferImage(buffer) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                           height: CVPixelBufferGetHeight(buffer))
        let rect = box.integral.intersection(bounds)
        guard rect.width >= 4, rect.height >= 2, let cropped = full.cropping(to: rect) else { return nil }
        return draw(cropped, scale: scale)
    }

    /// Grayscale copy of a pixel buffer, shared by the sharpness gate and the probes so the
    /// numbers measured in spec §4.2 are produced by the same code that runs on device.
    ///
    /// Two paths, deliberately: camera output and `draw`-produced buffers are 32BGRA, so they
    /// get a direct byte walk.  Going through `CIContext` for those cost ~115 ms of the ~130 ms
    /// per-frame budget measured in the scan loop (the OCR itself is 14 ms), which at 8 fps is
    /// the difference between a warm phone and a hot one.  Anything else (bi-planar camera
    /// formats, HDR) still takes the CoreImage round trip.
    public static func grayscale(_ buffer: CVPixelBuffer) -> (gray: [UInt8], width: Int, height: Int)? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
           let direct = grayscaleFromBGRAPlanar(buffer, rect: CGRect(x: 0, y: 0, width: width, height: height),
                                                width: width, height: height, stride: 1) {
            return direct
        }
        return grayscaleThroughCoreImage(buffer, width: width, height: height)
    }

    /// Grayscale of one rectangle — the way the focus gate is supposed to be paid for.
    ///
    /// Measured on the iPhone 17 simulator (spec §4.4): converting the whole 1280x720 frame
    /// costs ~90 ms, which is six times the OCR itself (15 ms) and puts the loop under 8 fps
    /// before the shutter is even involved.  A plate box is ~270x140, i.e. ~3 ms.  Since focus
    /// only has to be right on the plate (§4.2), converting the rest of the frame was paying
    /// 90 ms to compute a number nothing reads.
    ///
    /// - Parameter rect: pixels in buffer space; clamped to the buffer.
    /// - Parameter stride: sample every n-th pixel (1 = exact).  The gate uses 1; anything
    ///   coarser changes the Laplacian's frequency band, so it changes the calibration.
    public static func grayscale(_ buffer: CVPixelBuffer, croppedTo rect: CGRect, stride: Int = 1)
        -> (gray: [UInt8], width: Int, height: Int)? {
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer),
                            height: CVPixelBufferGetHeight(buffer))
        let area = rect.intersection(bounds)
        guard area.width >= 4, area.height >= 4 else { return nil }
        let step = max(1, stride)
        let outWidth = Int(area.width) / step
        let outHeight = Int(area.height) / step
        guard outWidth > 2, outHeight > 2 else { return nil }
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
           let direct = grayscaleFromBGRAPlanar(buffer, rect: area, width: outWidth, height: outHeight,
                                                stride: step) {
            return direct
        }
        guard let full = grayscaleThroughCoreImage(buffer, width: Int(bounds.width), height: Int(bounds.height))
        else { return nil }
        // Fallback: slice the already-converted frame.  Slower, but only for exotic formats.
        var out = [UInt8](repeating: 0, count: outWidth * outHeight)
        let x0 = Int(area.minX), y0 = Int(area.minY)
        for row in 0..<outHeight {
            let source = (y0 + row * step) * Int(bounds.width) + x0
            for column in 0..<outWidth {
                let index = source + column * step
                if index < full.gray.count { out[row * outWidth + column] = full.gray[index] }
            }
        }
        return (out, outWidth, outHeight)
    }

    /// 32BGRA is B,G,R,X in memory on arm64; Rec.601 luma keeps the same weights as
    /// `SharpnessEstimator.grayscale(fromBGRA:)` so both paths agree to within rounding.
    private static func grayscaleFromBGRAPlanar(_ buffer: CVPixelBuffer, rect: CGRect,
                                                width: Int, height: Int, stride: Int)
        -> (gray: [UInt8], width: Int, height: Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let source = base.assumingMemoryBound(to: UInt8.self)
        var gray = [UInt8](repeating: 0, count: width * height)
        let x0 = Int(rect.minX), y0 = Int(rect.minY)
        for row in 0..<height {
            var from = (y0 + row * stride) * bytesPerRow + x0 * stride * 4
            var to = row * width
            for _ in 0..<width {
                // 32BGRA is B,G,R,X in memory on arm64; weights match
                // `SharpnessEstimator.grayscale(fromBGRA:)` so both paths agree.
                let blue = Int(source[from])
                let green = Int(source[from + 1])
                let red = Int(source[from + 2])
                gray[to] = UInt8((red * 299 + green * 587 + blue * 114) / 1_000)
                from += stride * 4
                to += 1
            }
        }
        return (gray, width, height)
    }

    private static func grayscaleThroughCoreImage(_ buffer: CVPixelBuffer, width: Int, height: Int)
        -> (gray: [UInt8], width: Int, height: Int)? {
        guard let image = pixelBufferImage(buffer) else { return nil }
        let width = image.width
        let height = image.height
        var gray = [UInt8](repeating: 0, count: width * height)
        let space = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(data: &gray, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: space,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (gray, width, height)
    }

    public static func pixelBufferImage(_ buffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: buffer)
        return CIContext().createCGImage(ci, from: ci.extent)
    }
}
#endif
