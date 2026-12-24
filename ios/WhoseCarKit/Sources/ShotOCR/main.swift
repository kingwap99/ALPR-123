// `swift run -c release shot-ocr /tmp/whosecar.png` — print every text line Apple Vision
// finds in an arbitrary screenshot, plus what the plate grammar makes of each line.
//
// Why this exists: the simulator has no camera, so checking what a build actually drew meant
// screenshotting it and reading the pixels back with something that does not share SwiftUI's
// assumptions.  Same engine and same grammar as the app, so a line printed here is the line
// `VisionPlateEngine` would have seen.  Not asserted — a measurement harness, like
// `vision-probe`, but for real pixels instead of plate fixtures.
//
// What it is good at, measured on an iPhone 17 / iOS 27.3 simulator screenshot of the running
// app: plate-sized high-contrast text and box geometry (the fixture plate comes back as
// `ADFIIOI` and the grammar repairs it into `ADF-1101`).  It is *not* a UI-string checker:
// `.fast` returned one line — the status-bar clock — and nothing else, `.accurate` found six
// boxes but rendered every Chinese row as Latin noise at conf 0.30, and swapping the language
// list (`zh-Hans`, `zh-Hant`, `en-US`, `ja`) changed none of that.  UI strings are therefore
// verified through the accessibility tree, in `WhoseCarUITests`, not here.
import Foundation
import ImageIO
import Vision
import WhoseCarKit

let environment = ProcessInfo.processInfo.environment
let arguments = Array(CommandLine.arguments.dropFirst())

if environment["SHOT_OCR_SUPPORTED"] != nil {
    // Spec §10.2 asks whether the language list behaves differently per device.  Record what
    // this OS offers first: an unsupported language is accepted silently and then ignored, so
    // "zh-Hant is in the list" can be true while Chinese text still comes back as noise.
    for requestLevel in [VNRequestTextRecognitionLevel.fast, .accurate] {
        let supported = (try? VNRecognizeTextRequest.supportedRecognitionLanguages(
            for: requestLevel, revision: 3)) ?? []
        print("supported[\(requestLevel == .fast ? "fast" : "accurate")] = \(supported.joined(separator: ","))")
    }
}

guard !arguments.isEmpty else {
    if environment["SHOT_OCR_SUPPORTED"] != nil { exit(0) }
    FileHandle.standardError.write(
        ("usage: shot-ocr <image> [image...]\n"
         + "       SHOT_OCR_ACCURATE=1      .accurate instead of the app's default .fast\n"
         + "       SHOT_OCR_LANGS=xx-YY,zz  override the list (app default: en-US,zh-Hant)\n"
         + "       SHOT_OCR_ORIENT=right     rotate that way first, through FrameNormalizer\n"
         + "       SHOT_OCR_NOEXIF=1         ignore EXIF, i.e. feed raw camera pixels\n"
         + "       SHOT_OCR_SUPPORTED=1     print what this OS says it can read\n").data(using: .utf8)!)
    exit(2)
}
// Default matches the app (spec §4.3: `.accurate` is 37x slower for nothing).
/// `right`/`left`/`down`/`up`, mirroring the EXIF numbers `FrameOrientation` is keyed by.
let orientationNames = ["up": 1, "down": 3, "right": 6, "left": 8]  // Apple's numbers
let forcedOrientation = environment["SHOT_OCR_ORIENT"]
    .flatMap { name in orientationNames[name.lowercased()].map(Int32.init) }
    .flatMap(FrameOrientation.init(rawValue:))
/// `SHOT_OCR_NOEXIF` stands in for the camera: pixels exactly as the sensor delivered them,
/// which is how the first device build saw every frame.
let ignoreExif = environment["SHOT_OCR_NOEXIF"] != nil
let level: VisionLevel = environment["SHOT_OCR_ACCURATE"] != nil ? .accurate : .fast
let languages = environment["SHOT_OCR_LANGS"].map { $0.split(separator: ",").map(String.init) }
    ?? ["en-US", "zh-Hant"]
let ocr = VisionOCR(level: level, languages: languages)
var failures = 0

for argument in arguments {
    let url = URL(fileURLWithPath: argument)
    guard let data = try? Data(contentsOf: url) else {
        print("LOAD FAIL \(argument)"); failures += 1; continue
    }
    var buffer: CVPixelBuffer?
    if ignoreExif, let source = CGImageSourceCreateWithData(data as CFData, nil),
       let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
        buffer = PixelBufferFactory.draw(image)
    } else {
        buffer = PixelBufferFactory.decode(data)
    }
    if let forced = forcedOrientation, let made = buffer,
       let rotated = FrameNormalizer.rotate(made, by: forced) {
        buffer = rotated
    }
    guard let buffer else {
        print("LOAD FAIL \(argument)"); failures += 1; continue
    }
    let start = Date()
    let lines = ocr.lines(in: buffer)
    let elapsed = Date().timeIntervalSince(start) * 1000
    print("## \(url.lastPathComponent)  level=\(level.rawValue)  langs=\(languages.joined(separator: "+"))  "
          + "\(String(format: "%.1f ms", elapsed))  \(lines.count) line(s)")
    for line in lines {
        let reading = PlateReader.evaluate(raw: line.text)
        let box = line.box
        var note = "accepted=\(reading.isAccepted) plate=\(reading.plate ?? "-") status=\(reading.status.rawValue)"
        if !reading.repairs.isEmpty {
            note += " repairs=" + reading.repairs.map(\.description).joined(separator: " ")
        }
        print("  \"\(line.text)\" conf=\(String(format: "%.2f", line.confidence)) "
              + "box=(\(String(format: "%.3f,%.3f,%.3f,%.3f", box.minX, box.minY, box.width, box.height))) \(note)")
    }
}
exit(failures == 0 ? 0 : 1)
