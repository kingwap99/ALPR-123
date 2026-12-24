// `swift run -c release feed-probe /tmp/feedp/src1.mov` — replay a real recording through the
// *whole* scanner chain and print which gate rejected each frame.
//
// Why this exists: the first device build read nothing at all ("完全無法偵測到車牌"), and after
// the rotation fix the honest answer was still "unknown, maybe it works now".  OCR text alone
// cannot distinguish "the engine is blind" from "the engine read it and a size gate threw it
// away", because `PlateBoxFilter` and `LockStateMachine` sit *between* OCR and the UI, and every
// rejection there is silent on screen.  This harness runs the same `VisionOCR`,
// `PlateReader`, `BoxCalibration`, `SharpnessEstimator` and `LockStateMachine` the app runs, on
// frames extracted the way the sensor delivers them (landscape 1280x720, rotation stripped), so
// a gate that would fire on the phone fires here too.
//
// Not asserted — a measurement harness.  Frames come from `AVAssetReader`; anything the reader
// itself rotates is reported in the header so the geometry claim cannot be quietly wrong.
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import WhoseCarKit

// Unbuffered: if the harness traps mid-frame, the lines about the frames that *did* run have to
// survive — a silent SIGSEGV with the report still in the stdio buffer teaches nobody anything.
setbuf(stdout, nil)

let arguments = Array(CommandLine.arguments.dropFirst())
guard let path = arguments.first(where: { !$0.hasPrefix("--") }) else {
    FileHandle.standardError.write("""
    usage: feed-probe <video> [--level fast|accurate] [--width N] [--height N]
                      [--no-rotate] [--max N] [--json <file>]
      --width/--height  scale frames to the camera geometry the app really runs at (1280x720)
      --no-rotate       feed buffers to Vision exactly as the reader produced them
      --max N           stop after N frames (default: all)
    """.data(using: .utf8)!)
    exit(2)
}

func optionValue(_ flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let level: VisionLevel = optionValue("--level") == "accurate" ? .accurate : .fast
let rotate = !arguments.contains("--no-rotate")
let maxFrames = optionValue("--max").flatMap(Int.init) ?? Int.max
let jsonPath = optionValue("--json")
// The app's camera runs 1280x720 (spec §6.1); a 1920x1080 file at native size would flatter
// every pixel gate by 1.5x, so scaling is the default and the number is printed either way.
let targetWidth = optionValue("--width").flatMap(Int.init) ?? 1_280
let targetHeight = optionValue("--height").flatMap(Int.init) ?? 720
/// Gate overrides, so a retune can be *measured* on the user's footage instead of argued about.
/// With no flags every number comes from `ScanTuning` / `PlateBoxFilter` themselves, which is
/// what keeps "the harness said it locks" meaningful for the shipped app.
let minSharpness = optionValue("--min-sharpness").flatMap(Double.init) ?? ScanTuning().minSharpness
let aspectTolerance = optionValue("--aspect-tol").flatMap(Double.init) ?? PlateBoxFilter().aspectTolerance
let minConfidence = optionValue("--min-conf").flatMap(Double.init) ?? ScanTuning().minAutoLockConfidence
/// `tight` measures focus on Vision's own text box — what the app does; `plate` is the old
/// behaviour, the calibrated rectangle that sits 2.4x taller than the text and averages in bumper
/// and background on a close-up plate.  Kept because the difference is the finding (p50 0.228 vs
/// 0.104 on `IMG_8336.MOV`), and a reviewer should be able to re-measure it.
let sharpSource = optionValue("--sharp-source") ?? "tight"

let url = URL(fileURLWithPath: path)
guard FileManager.default.fileExists(atPath: path) else {
    print("no such file: \(path)")
    exit(1)
}

let asset = AVURLAsset(url: url)
guard let track = asset.tracks(withMediaType: .video).first else {
    print("no video track in \(path)")
    exit(1)
}
let native = track.naturalSize.applying(track.preferredTransform)
let storage = track.naturalSize
print("video=\(url.lastPathComponent) storage=\(Int(storage.width))x\(Int(storage.height)) "
    + "natural(after transform)=\(Int(abs(native.width)))x\(Int(abs(native.height))) "
    + "transform.a=\(track.preferredTransform.a) b=\(track.preferredTransform.b)")

let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                               kCVPixelBufferWidthKey as String: targetWidth,
                               kCVPixelBufferHeightKey as String: targetHeight]
guard let reader = try? AVAssetReader(asset: asset) else {
    print("AVAssetReader could not open \(path)")
    exit(1)
}
let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
reader.add(output)
guard reader.startReading() else {
    print("reader failed: \(reader.error?.localizedDescription ?? "unknown")")
    exit(1)
}

let ocr = VisionOCR(level: level, languages: ["en-US", "zh-Hant"])
let calibration: BoxCalibration = level == .fast ? .visionFast : .visionAccurate
var boxFilter = PlateBoxFilter()
boxFilter.calibration = calibration
    boxFilter.aspectTolerance = aspectTolerance
var machine = LockStateMachine()
    machine.policy.tuning.minSharpness = minSharpness
    machine.policy.tuning.minAutoLockConfidence = minConfidence
var history: [String: [FrameEvidence]] = [:]
/// How many frames each plate has been observed in — the `framesObserved` denominator the app
/// hands `ConfidenceFuser`, which keeps counting after `history` caps at five.
var framesObserved: [String: Int] = [:]
// `uptime` in the app is `systemUptime`; here a monotonic frame clock is closer to what the
// vote window actually sees, because the harness decodes faster than 8 fps.
var clock: TimeInterval = 0
let frameStep = 1.0 / 8.0

struct GateTally {
    var frames = 0
    var framesWithText = 0
    var grammarAccepted = 0
    var tooSmall = 0            // PlateBoxFilter verdict, in plate pixels
    var badAspect = 0
    var tooNarrow = 0           // LockPolicy gate 1, minPlateWidthPx
    var tooBlurry = 0           // LockPolicy gate 2, minSharpness
    var lowConfidence = 0
    var voting = 0
    var locked = 0
    var suppressed = 0
    /// Locks the vote machine produced even though the app's `accepted` conjunction would have
    /// thrown the frame out first (`verdict != .plausible`) — i.e. what a gate retune would buy.
    var lockedButBoxRejected = 0
    /// Which plates actually reached a lock, so a retune can be checked for *correct* locks and
    /// not just more locks.
    var lockedPlates: [String: Int] = [:]
    var plateWidths: [Int] = []
    var sharpnesses: [Double] = []
    var timingsMs: [Double] = []
}
var tally = GateTally()
var jsonLines: [String] = []

func report(_ line: String) { print(line) }

var frameIndex = 0
while let sample = output.copyNextSampleBuffer(), frameIndex < maxFrames {
    defer { frameIndex += 1; clock += frameStep }
    guard let pixel = CMSampleBufferGetImageBuffer(sample) else { continue }
    let rawWidth = CVPixelBufferGetWidth(pixel)
    let rawHeight = CVPixelBufferGetHeight(pixel)
    // stderr is unbuffered, so a trap inside one of the stages below still tells you which one.
    func trace(_ stage: String) {
        if ProcessInfo.processInfo.environment["FEED_TRACE"] != nil {
            FileHandle.standardError.write(Data("trace #\(frameIndex) \(stage)\n".utf8))
        }
    }
    trace("got-buffer \(rawWidth)x\(rawHeight) fmt=\(CVPixelBufferGetPixelFormatType(pixel))")
    // Same rule the camera path uses: geometry decides, so an already-portrait buffer is not
    // turned a second time.
    let turn = rotate ? FrameOrientation.uprightTurn(attribute: nil, width: rawWidth, height: rawHeight) : .up
    let frame = FrameNormalizer.upright(pixel, orientation: turn) ?? pixel
    let width = CVPixelBufferGetWidth(frame)
    let height = CVPixelBufferGetHeight(frame)
    trace("normalized \(width)x\(height)")

    let started = Date()
    let outcome = ocr.attempt(in: frame)
    let detectMs = Date().timeIntervalSince(started) * 1_000
    trace("ocr lines=\(outcome.lines.count) ms=\(Int(detectMs))")
    tally.frames += 1
    tally.timingsMs.append(detectMs)
    if !outcome.lines.isEmpty { tally.framesWithText += 1 }

    var notes: [String] = []
    var frameBest = "none"
    /// The number the geometry gate tripped on: plate width in px for `.tooSmall`, aspect x100
    /// for `.badAspect`.  Printing it is the whole point of this harness.
    var rejectedGateWidth = 0
    for line in outcome.lines {
        let reading = PlateReader.evaluate(raw: line.text)
        let plateSize = calibration.plateSize(boxWidthPx: line.widthPx, boxHeightPx: Int(line.box.height.rounded()))
        let plateWidth = Int(plateSize.width.rounded())
        let verdict = boxFilter.verdict(width: line.widthPx, height: Int(line.box.height.rounded()))
        let plateRect = calibration.plateRect(from: line.box)
        let sharpRect = sharpSource == "tight" ? line.box : plateRect
        var sharpness = Double.nan
        if let crop = PixelBufferFactory.grayscale(frame, croppedTo: sharpRect) {
            sharpness = SharpnessEstimator.normalized(crop.gray, width: crop.width, height: crop.height)
            tally.sharpnesses.append(sharpness)
        }
        trace("sharp \(String(format: "%.3f", sharpness)) box=\(line.widthPx)x\(Int(line.box.height.rounded()))")
        if reading.isAccepted { tally.grammarAccepted += 1 }
        switch verdict {
        case .tooSmall(let gateWidth): tally.tooSmall += 1; rejectedGateWidth = gateWidth
        case .badAspect(let aspect): tally.badAspect += 1; rejectedGateWidth = Int(aspect * 100)
        case .plausible: break
        }
        // The two numbers the phone gates on, in the units the gates use.
        var rejected: [String] = []
        if verdict != .plausible { rejected.append("box:\(verdict)") }
        if plateWidth < machine.policy.tuning.minPlateWidthPx {
            rejected.append("dist<\(machine.policy.tuning.minPlateWidthPx)")
            tally.tooNarrow += 1
        }
        if sharpness.isFinite && sharpness < machine.policy.tuning.minSharpness {
            rejected.append("blur<\(machine.policy.tuning.minSharpness)")
            tally.tooBlurry += 1
        }
        if reading.isAccepted {
            tally.plateWidths.append(plateWidth)
            let evidence = FrameEvidence(timestamp: clock, detectorScore: nil,
                                         ocrMeanProb: line.confidence,
                                         sharpness: sharpness.isFinite ? sharpness : 0,
                                         boxWidthPx: plateWidth,
                                         engineReportsUsableOCRConfidence: false)
            var past = history[reading.normalized] ?? []
            past.append(evidence)
            if past.count > 5 { past.removeFirst(past.count - 5) }
            history[reading.normalized] = past
            let observation = PlateObservation(reading: reading, frame: evidence, history: past)
            let seen = (framesObserved[reading.normalized] ?? 0) + 1
            framesObserved[reading.normalized] = seen
            let fusedNow = ConfidenceFuser.fuse(plate: reading, evidence: past,
                                                framesObserved: seen,
                                                tuning: machine.policy.tuning)
            // Every term of the score, because "why did 40 correct reads not lock" has to be
            // answerable: `ocr` is a sharpness proxy for Vision, and `blurPenalty` then charges
            // for the same blur a second time.
            notes.append(String(format: "    fuse det=%.2f ocr=%.2f gram=%.2f agree=%.2f → %.3f (need %.2f)",
                               fusedNow.weights.det, fusedNow.raw, fusedNow.grammar,
                               fusedNow.agreement, fusedNow.fused, minConfidence))
            let event = machine.observe(observation, at: clock)
            if reading.plate?.contains("9003") == true || reading.plate?.contains("1112") == true {
                // The clustering case: which bucket did this read land in, and what was already
                // locked?  `cooldownUntil` is the machine's own view, so this prints the state the
                // policy actually used rather than my reading of it.
                let cooldown = machine.cooldownUntil.map { "\($0.key)@\(String(format: "%.2f", $0.value))" }
                    .sorted().joined(separator: ",")
                print("    obs \(reading.plate ?? "-") clock=\(String(format: "%.3f", clock)) "
                    + "event=\(event.map { String(describing: $0) } ?? "nil") cooldown=[\(cooldown)]")
            }
            switch event {
            case .locked(let plate, let kind, let fused, _):
                tally.locked += 1
                tally.lockedPlates[plate, default: 0] += 1
                if verdict != .plausible { tally.lockedButBoxRejected += 1 }
                frameBest = "\(plate)/\(kind?.rawValue ?? "-") fused=\(String(format: "%.2f", fused.fused))"
                report("  ★ LOCK frame#\(frameIndex) \(plate) kind=\(kind?.rawValue ?? "-") "
                    + "raw=\"\(line.text)\" plateW=\(plateWidth)px sharp=\(String(format: "%.3f", sharpness)) "
                    + "boxOK=\(verdict == .plausible) "
                    + "votes→\(machine.phase)")
            case .suppressed(let plate, _):
                tally.suppressed += 1
                frameBest = "suppressed \(plate)"
            case nil:
                switch machine.phase {
                case .reading(let accepted, let needed):
                    tally.voting += 1
                    frameBest = "voting \(accepted)/\(needed) \(reading.plate ?? reading.normalized)"
                case .aligning(let reason):
                    if case .lowConfidence = reason { tally.lowConfidence += 1 }
                default: break
                }
            }
        }
        if !rejected.isEmpty || reading.isAccepted {
            notes.append("\"\(line.text)\"→\(reading.plate ?? reading.normalized) "
                + "box=\(line.widthPx)x\(Int(line.box.height.rounded())) plateW=\(plateWidth) "
                + "conf=\(String(format: "%.2f", line.confidence)) "
                + "sharp=\(sharpness.isFinite ? String(format: "%.3f", sharpness) : "n/a")"
                + (rejected.isEmpty ? "" : " REJECT[\(rejected.joined(separator: ",")) gate=\(rejectedGateWidth)]"))
        }
    }
    if !notes.isEmpty {
        // Swift values through `String(format:)` only for numerics: `%@` on a Swift enum traps in
        // `objc_opt_respondsToSelector` (measured — the harness SIGSEGVed on frame 0 that way), and
        // `\(x, privacy:)` interpolation cannot pad, so the padding is done by hand here.
        report("#\(String(format: "%03d", frameIndex)) \(width)x\(height) turn=\(turn.rawValue) "
            + "ocr=\(String(format: "%.0f", detectMs))ms lines=\(outcome.lines.count) phase=\(machine.phase)")
        for note in notes { report("      \(note)") }
    }
    if let jsonPath {
        let record = "{\"frame\":\(frameIndex),\"w\":\(width),\"h\":\(height),\"turn\":\(turn.rawValue),"
            + "\"ms\":\(String(format: "%.1f", detectMs)),\"lines\":\(outcome.lines.count),"
            + "\"best\":\"\(frameBest)\"}"
        jsonLines.append(record)
    }
}
if let error = reader.error { print("READER ERROR: \(error.localizedDescription)") }

func stats(_ values: [Double]) -> String {
    guard !values.isEmpty else { return "none" }
    let sorted = values.sorted()
    return "n=\(sorted.count) min=\(String(format: "%.3f", sorted.first ?? 0)) "
        + "p50=\(String(format: "%.3f", sorted[sorted.count / 2])) "
        + "max=\(String(format: "%.3f", sorted.last ?? 0))"
}

report("")
report("=== 閘門統計 \(url.lastPathComponent) level=\(level.rawValue) "
    + "minSharpness=\(minSharpness) aspectTol=\(aspectTolerance) sharpSource=\(sharpSource) "
    + "minConf=\(minConfidence) blurScale=\(machine.policy.tuning.blurPenaltyScale) ===")
report("frames                = \(tally.frames)")
report("frames_with_text      = \(tally.framesWithText)")
report("grammar_accepted      = \(tally.grammarAccepted)")
report("box_verdict_tooSmall  = \(tally.tooSmall)")
report("box_verdict_badAspect = \(tally.badAspect)")
report("gate1_dist_rejects    = \(tally.tooNarrow)  (minPlateWidthPx=\(machine.policy.tuning.minPlateWidthPx))")
report("gate2_blur_rejects    = \(tally.tooBlurry)  (minSharpness=\(machine.policy.tuning.minSharpness))")
report("gate3_lowConfidence   = \(tally.lowConfidence)")
report("voting                = \(tally.voting)")
report("locked                = \(tally.locked)   suppressed=\(tally.suppressed) "
    + "locked_but_box_rejected=\(tally.lockedButBoxRejected)")
report("plate_width_px        = \(stats(tally.plateWidths.map(Double.init)))")
let lockSummary = tally.lockedPlates.sorted { $0.value > $1.value }
    .map { "\($0.key)x\($0.value)" }
    .joined(separator: ", ")
report("locked_plates         = \(lockSummary.isEmpty ? "none" : lockSummary)")
report("sharpness             = \(stats(tally.sharpnesses))")
report("ocr_ms                = \(stats(tally.timingsMs))")

if let jsonPath, let data = (jsonLines.joined(separator: "\n") + "\n").data(using: .utf8) {
    try? data.write(to: URL(fileURLWithPath: jsonPath))
    print("json -> \(jsonPath)")
}
