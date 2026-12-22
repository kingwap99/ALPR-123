import Foundation
import Vision
import AppKit
import CoreText
import CoreImage

let fontURL = URL(fileURLWithPath: "/Users/yangqingyuan/Documents/ChatGPT/車牌/assets/fonts/TWPlateSans-Bold.ttf")
guard let data = try? Data(contentsOf: fontURL), let provider = CGDataProvider(data: data as CFData),
      let cgFont = CGFont(provider) else { fatalError("font") }
CTFontManagerRegisterGraphicsFont(cgFont, nil)
let ciCtx = CIContext()

func render(_ text: String, width w0: Int) -> CGImage {
    let h = max(8, Int(Double(w0) / 2.37))
    let ctx = CGContext(data: nil, width: w0, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w0, height: h))
    let attrs: [NSAttributedString.Key: Any] = [
        .font: CTFontCreateWithGraphicsFont(cgFont, CGFloat(max(4, Int(Double(h) * 0.60))), nil, nil),
        .foregroundColor: NSColor.black,
    ]
    let line = NSAttributedString(string: text, attributes: attrs)
    let ls = line.size()
    let g = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = g
    line.draw(at: NSPoint(x: (CGFloat(w0) - ls.width)/2, y: (CGFloat(h) - ls.height)/2))
    g.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func resize(_ img: CGImage, _ scale: CGFloat) -> CGImage {
    let ci = CIImage(cgImage: img)
    let out = ci.applyingFilter("CILanczosScaleTransform",
        parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
    return ciCtx.createCGImage(out, from: CGRect(x: 0, y: 0, width: Int(CGFloat(img.width)*scale), height: Int(CGFloat(img.height)*scale)))!
}

struct Cand: Codable { var s: String; var c: Double }
struct Rec: Codable { var want: String; var px: Int; var up: Double; var acc: Bool; var cands: [Cand] }
func ocr(_ image: CGImage, accurate: Bool) -> [Cand] {
    var out: [Cand] = []
    let sem = DispatchSemaphore(value: 0)
    let req = VNRecognizeTextRequest { r, e in
        defer { sem.signal() }
        guard e == nil else { return }
        for obs in (r.results as? [VNRecognizedTextObservation]) ?? [] {
            for c in obs.topCandidates(4) { out.append(Cand(s: c.string, c: Double(c.confidence))) }
        }
    }
    req.recognitionLevel = accurate ? .accurate : .fast
    req.usesLanguageCorrection = false
    req.recognitionLanguages = ["en-US"]
    try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    sem.wait()
    return out
}

let wants = ["ABC1234","AB1234","ADF1101","KKE1515","BCD0108","JAN5080","RDE6789","QFA1010"]
let enc = JSONEncoder()
for accurate in [true, false] {
  for px in [56, 64, 80, 96, 128, 200] {
    for up in [1.0, 2.0, 3.0] {
      for w in wants {
        let shown = w.count > 4 ? String(w.prefix(3)) + "-" + String(w.suffix(4)) : w
        var img = render(shown, width: px)
        if up != 1.0 { img = resize(img, CGFloat(up)) }
        let cands = ocr(img, accurate: accurate)
        let rec = Rec(want: w, px: px, up: up, acc: accurate, cands: cands)
        print(String(data: (try? enc.encode(rec)) ?? Data(), encoding: .utf8)!)
      }
    }
  }
}
