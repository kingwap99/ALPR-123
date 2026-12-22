import Foundation
import Vision
import AppKit
import CoreText
import CoreImage
import CoreImage.CIFilterBuiltins

let fontURL = URL(fileURLWithPath: "/Users/yangqingyuan/Documents/ChatGPT/車牌/assets/fonts/TWPlateSans-Bold.ttf")
guard let data = try? Data(contentsOf: fontURL),
      let provider = CGDataProvider(data: data as CFData),
      let cgFont = CGFont(provider) else { fatalError("font load failed") }
CTFontManagerRegisterGraphicsFont(cgFont, nil)

func renderPlate(_ text: String, width pxW: Int, blur: CGFloat = 0) -> CGImage {
    let w = pxW
    let h = Int(Double(w) / 2.37)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.97, green: 0.98, blue: 1.0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let size = CGFloat(Int(Double(h) * 0.60))
    var font = CTFontCreateWithGraphicsFont(cgFont, size, nil, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
    ]
    let line = NSAttributedString(string: text, attributes: attrs)
    let lsize = line.size()
    let gctx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    line.draw(at: NSPoint(x: (CGFloat(w) - lsize.width)/2, y: (CGFloat(h) - lsize.height)/2))
    gctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    guard let raw = ctx.makeImage() else { fatalError("no image") }
    if blur <= 0 { return raw }
    let ci = CIImage(cgImage: raw).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur])
    let out = CIContext().createCGImage(ci, from: CGRect(x: 0, y: 0, width: w, height: h))!
    return out
}

func ocr(_ image: CGImage, levels: VNRequestTextRecognitionLevel = .accurate) -> [(String, Double)] {
    var out: [(String, Double)] = []
    let sem = DispatchSemaphore(value: 0)
    let req = VNRecognizeTextRequest { request, error in
        defer { sem.signal() }
        if let error = error { print("  ERR \(error.localizedDescription)"); return }
        for obs in (request.results as? [VNRecognizedTextObservation]) ?? [] {
            for c in obs.topCandidates(3) {
                out.append((c.string, Double(c.confidence)))
            }
        }
    }
    req.recognitionLevel = levels
    req.usesLanguageCorrection = false
    req.recognitionLanguages = ["en-US"]
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do { try handler.perform([req]) } catch { print("  perform error \(error)") }
    sem.wait()
    return out
}

let plates = ["ABC-1234", "AB-1234", "ADF-6789", "ZAS-9012", "KKE-3456"]
print("=== Vision .accurate on TW Plate Sans renders ===")
for px in [64, 96, 160, 240, 400] {
    for p in plates.prefix(3) {
        let img = renderPlate(p, width: px)
        let res = ocr(img)
        let joined = res.map { "\($0.0):\($0.1)" }.joined(separator: " | ")
        let exact = res.contains { $0.0.replacingOccurrences(of: "-", with: "").uppercased() == p.replacingOccurrences(of: "-", with: "") }
        print(String(format: "px=%3d want=%@ exact=%@ -> %@", px, p, exact ? "Y" : "N", joined.isEmpty ? "(nothing)" : joined))
    }
}
print("=== blur 1.0 (motion/defocus proxy) ===")
for px in [160, 240, 400] {
    let p = "ADF-6789"
    let img = renderPlate(p, width: px, blur: 1.0)
    let res = ocr(img)
    print(String(format: "px=%3d want=%@ -> %@", px, p, res.map { "\($0.0):\($0.1)" }.joined(separator: " | ")))
}
print("=== real photo work/sample.jpg ===")
if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: "/Users/yangqingyuan/Documents/ChatGPT/車牌/work/sample.jpg") as CFURL, nil),
   let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
    for c in ocr(img) { print(String(format: "%@ (%.2f)", c.0, c.1)) }
}
