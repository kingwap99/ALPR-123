// 掃描流程的中樞：相機幀 → 引擎 → 文法/框過濾 → Kit 的投票與冷卻 → 入庫。
//
// Deliberately thin on judgement calls of its own: every "is this a plate / is it worth
// storing" decision is delegated to WhoseCarKit so it stays unit-tested on macOS
// (`ios/WhoseCarKit`), and this file only moves pixels, files and permissions.
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Observation
import UIKit
import WhoseCarKit

@MainActor
@Observable
final class ScanViewModel {
    // MARK: published state (spec §8 scanner screen)

    var phase: ScanPhase = .searching
    var overlayBoxes: [OverlayBox] = []
    var lastLock: LockedInfo?
    var records: [PlateEvent] = []
    var engineName: String = ""
    var statusMessage: String?
    var isScanning = false
    var lastSharpness: Double = 0
    /// Engine counters for the current engine, for the debug UI and the tests.
    var engineHealthSnapshot: (frames: Int, emptyStreak: Int, slowestMs: Double, lastError: String?) {
        engine.health.snapshot
    }

    /// Pixel size of the frame the overlay boxes are expressed in.  The preview layer is
    /// `.resizeAspectFill`, so the overlay has to know the real buffer size (not a 1264x720
    /// constant) to keep its crop math identical to the preview's.
    var frameSize: CGSize = CGSize(width: 1280, height: 720)

    struct OverlayBox: Identifiable, Equatable {
        let id = UUID()
        var rect: CGRect
        /// Focus measured inside `rect`; the gate value, not decoration.
        var sharpness: Double = 0
        /// Legible but judged too far away.  Shown even with the debug overlay off, because
        /// "太遠，靠近一點" with nothing on screen to point at is advice the user cannot follow.
        var tooFar: Bool = false
        var label: String
        var accepted: Bool
    }

    struct LockedInfo: Equatable {
        var plate: String
        var kindLabel: String
        var confidence: Double
        var revocableUntil: Date
    }

    // MARK: collaborators

    let settings: AppSettings
    /// Exposed for the preview layer; everything else stays internal.
    let camera = CameraService()
    private let location = LocationService()
    private let store: PlateStore
    private var engine: any PlateEngine
    private var lockMachine: LockStateMachine
    private var history: [String: [FrameEvidence]] = [:]
    private var scanTask: Task<Void, Never>?
    private var revokeTask: Task<Void, Never>?
    private var boxFilter: PlateBoxFilter
    private let calendar = Calendar.current

    init(store: PlateStore, settings: AppSettings = AppSettings()) {
        self.store = store
        self.settings = settings
        let started = VisionPlateEngine(level: settings.fastScan ? .fast : .accurate)
        self.engine = started
        self.engineName = started.name
        self.boxFilter = Self.boxFilter(for: started)
        self.lockMachine = LockStateMachine(policy: settings.lockPolicy)
    }

    /// Geometry gates in plate terms, seeded from whatever the engine actually reports.
    private static func boxFilter(for engine: any PlateEngine) -> PlateBoxFilter {
        var filter = PlateBoxFilter()
        filter.calibration = engine.boxCalibration
        return filter
    }

    // MARK: lifecycle

    func start() async {
        do {
            if settings.saveLocation { location.start() }
            camera.preferredFPS = settings.scanFPS
            try camera.start()
            isScanning = true
            await reloadRecords()
            scanTask?.cancel()
            scanTask = Task { [weak self] in await self?.scanLoop() }
        } catch {
            statusMessage = "相機啟動失敗：\(error.localizedDescription)"
        }
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        camera.stop()
        isScanning = false
    }

    /// Push the current settings into the kit's policy (cooldown changes take effect here).
    func applyPolicy() {
        lockMachine.policy = settings.lockPolicy
    }

    /// Switch OCR level live; spec §6.3 wants both levels measurable on one device.
    func applyEnginePreference() {
        engine = VisionPlateEngine(level: settings.fastScan ? .fast : .accurate)
        engineName = engine.name
        // `.fast` and `.accurate` report different box geometry (measured 0.66/0.42 vs
        // 0.70/0.46 of the plate), so flipping the level has to swap the calibration too.
        boxFilter = Self.boxFilter(for: engine)
    }

    // MARK: scan loop

    private func scanLoop() async {
        for await frame in camera.frames {
            guard !Task.isCancelled else { break }
            await processFrame(frame)
        }
    }

    /// One frame through the whole pipeline.  Internal (not `private`) so the iOS test host
    /// can feed real fixture frames without a camera — that is what proves the frame→SQLite
    /// path on the platform we actually ship, instead of only on macOS.
    func processFrame(_ frame: FrameRef) async {
        let buffer = frame.buffer
        frameSize = CGSize(width: frame.width, height: frame.height)
        let now = uptime
        // No whole-frame grayscale any more.  Measured on the iPhone 17 simulator (spec §4.4):
        // converting all of 1280x720 costs ~89 ms while the OCR itself is ~15 ms, and §4.2
        // showed the whole-frame focus number is not even a number we could gate on (clean
        // plates score 0.18–0.22 there, below any sane threshold).  Focus is now converted and
        // measured per candidate box — ~270x140, i.e. a few milliseconds.

        let candidates = await engine.recognize(frame)
        let calibration = engine.boxCalibration
        struct Pending {
            let candidate: EngineCandidate
            let reading: PlateReading
            let plateBox: CGRect
            let verdict: PlateBoxFilter.Verdict
        }
        var pending: [Pending] = []
        for candidate in candidates {
            let reading = PlateReader.evaluate(raw: candidate.text)
            let verdict = boxFilter.verdict(width: candidate.widthPx, height: candidate.heightPx)
            pending.append(Pending(candidate: candidate, reading: reading,
                                   plateBox: candidate.plateRect(using: calibration), verdict: verdict))
        }
        // Focus is judged on the plate, because that is the only place it has to be right
        // (spec §4.2) — and only that rectangle is converted out of the frame.  Boxes whose text
        // already looks like a plate are measured first: a frame of shop signage must not spend
        // the whole budget on text that the grammar gate was going to throw away anyway.
        let order = pending.indices.sorted {
            (pending[$0].reading.isAccepted ? 0 : 1, $0) < (pending[$1].reading.isAccepted ? 0 : 1, $1)
        }
        var measured: [Int: Double] = [:]
        for index in order.prefix(Self.sharpnessBudgetPerFrame) {
            measured[index] = Self.measureSharpness(buffer: buffer, plateBox: pending[index].plateBox)
        }

        var boxes: [OverlayBox] = []
        var tooFarInView = false
        for (index, item) in pending.enumerated() {
            let candidate = item.candidate
            let reading = item.reading
            let plateBox = item.plateBox
            let sharpness = measured[index] ?? 0
            // Both gates below are stated in *plate* geometry: `PlateBoxFilter` maps the raw
            // box internally, and `FrameEvidence.boxWidthPx` must already be plate width or
            // LockPolicy's 120px working-distance gate rejects every Vision read.
            let verdict = item.verdict
            let accepted = reading.isAccepted && verdict == .plausible
            // "Reads fine but too far" is the most useful hint this screen can give, and it
            // only exists here: the box filter drops the candidate before `LockStateMachine`
            // ever sees it, so without this the phase would keep saying 搜尋車牌中… while a
            // legible plate sits in frame (measured on the 110px fixture).
            let tooFar = reading.isAccepted && { if case .tooSmall = verdict { return true }; return false }()
            if tooFar { tooFarInView = true }
            boxes.append(OverlayBox(rect: plateBox, sharpness: sharpness, tooFar: tooFar,
                                    label: accepted || tooFar ? (reading.plate ?? reading.normalized) : candidate.text,
                                    accepted: accepted))
            guard accepted, settings.autoLockEnabled else { continue }

            let evidence = FrameEvidence(
                timestamp: now,
                detectorScore: candidate.detectorScore,
                ocrMeanProb: candidate.ocrMeanProb,
                // This frame's own number, not `max(…, lastSharpness)`: leaking the previous
                // frame's focus through would let a blurred frame ride on a sharp one and vote.
                sharpness: sharpness,
                boxWidthPx: candidate.plateWidthPx(using: calibration),
                engineReportsUsableOCRConfidence: engine.reportsUsableOCRConfidence)
            var past = history[reading.normalized] ?? []
            past.append(evidence)
            if past.count > 5 { past.removeFirst(past.count - 5) }
            history[reading.normalized] = past

            let observation = PlateObservation(reading: reading, frame: evidence, history: past)
            switch lockMachine.observe(observation, at: now) {
            case .locked(let plate, let kind, let confidence, let revocableUntil):
                await commit(plate: plate, kind: kind, confidence: confidence, reading: reading,
                            candidate: candidate, buffer: buffer,
                            revocableUntil: Date().addingTimeInterval(revocableUntil - now),
                            evidence: past)
            case .suppressed(let plate, let retryAt):
                statusMessage = "\(plate) 冷卻中（再 \(Int(max(0, retryAt - now)) + 1) 秒）"
            case nil:
                break
            }
        }
        // The displayed focus number is the plate's, not the frame's, or the chip would tell
        // the user to focus harder on a frame that is already sharp where it counts.
        lastSharpness = boxes.map(\.sharpness).max() ?? 0
        overlayBoxes = settings.showAllBoxes ? boxes : boxes.filter { $0.accepted || $0.tooFar }
        phase = lockMachine.phase
        if case .searching = phase, tooFarInView { phase = .aligning(reason: .tooSmall) }
        // An engine that goes quiet looks exactly like an empty street, so say it out loud
        // instead of letting the user wave the phone at a wall (spec §4.3).
        if let hint = EngineWatchdog.hint(frames: engine.health.snapshot.frames,
                                         emptyStreak: engine.health.snapshot.emptyStreak,
                                         slowestMs: engine.health.snapshot.slowestMs,
                                         lastError: engine.health.snapshot.lastError) {
            statusMessage = Self.describe(hint)
        }
    }

    /// Convert one plate rectangle to grayscale and score its focus.
    ///
    /// Returns `nil` when the rectangle is too small or the format cannot be walked, which the
    /// caller treats as "no focus reading" rather than "out of focus": a missing measurement
    /// must not be reported to the user as 對不上焦.
    static func measureSharpness(buffer: CVPixelBuffer, plateBox: CGRect) -> Double? {
        guard let crop = PixelBufferFactory.grayscale(buffer, croppedTo: plateBox) else { return nil }
        return SharpnessEstimator.normalized(crop.gray, width: crop.width, height: crop.height)
    }

    /// How many boxes get a focus measurement per frame.  Measured ~3 ms each (a plate crop is
    /// ~270x140 px), so eight of them stay far inside the 8 fps budget (spec §6.1) even on a
    /// frame dense with text.
    static let sharpnessBudgetPerFrame = 8

    private static func describe(_ hint: EngineHint) -> String {
        switch hint {
        case .failed(let message): return "辨識引擎回報：\(message)"
        case .silent(let frames):
            return "已 \(frames) 幀沒有任何文字框；部分環境（例：iOS 模擬器的 .accurate）會整段不輸出，可改用 .fast"
        case .slow(let ms):
            return "引擎最慢一幀 \(ms) ms，掃描會變頓；建議改用 .fast（實測 p50 ≈14 ms）"
        }
    }

    // MARK: manual shutter (spec §6.4 point 3)

    func shutter() async {
        do {
            let data = try await camera.captureJPEG()
            guard let image = UIImage(data: data), let buffer = Self.pixelBuffer(from: image) else {
                statusMessage = "快門影像解析失敗"
                return
            }
            let now = uptime
            let candidates = await engine.recognize(FrameRef(buffer: buffer))
            let calibration = engine.boxCalibration
            // Deliberately OCRs the whole shutter frame rather than a tight crop: measured,
            // pre-cropping to the detected box drops `.fast` from 93% to 7% usable (spec §6.1),
            // because Vision's own line box is already tighter than the plate.
            let reads = candidates.map {
                ($0, PlateReader.evaluate(raw: $0.text),
                 boxFilter.isPlausible(width: $0.widthPx, height: $0.heightPx))
            }
            // Prefer a read that also looks like a plate rectangle, but fall back to
            // grammar-only: the shutter is explicit user intent (spec §6.4 point 3), so a
            // slightly off aspect should not throw the press away.
            guard let best = reads.first(where: { $0.1.isAccepted && $0.2 })
                    ?? reads.first(where: { $0.1.isAccepted }) else {
                statusMessage = "這張圖裡沒有可用的車牌"
                return
            }
            let candidate = best.0
            let reading = best.1
            if !best.2 { statusMessage = "框型不太像車牌，仍以快門結果為準" }
            // Same plate-region rule as the scan loop.  Here the saving matters far more than in
            // the loop: the shutter frame is the sensor's full size (4032x3024 on an iPhone 17),
            // so a whole-frame conversion would be ~35x the 720p cost — on the press that is
            // supposed to feel instant.
            let shutterSharpness = Self.measureSharpness(buffer: buffer,
                                                         plateBox: candidate.plateRect(using: calibration))
                ?? lastSharpness
            let evidence = FrameEvidence(timestamp: now, detectorScore: candidate.detectorScore,
                                         ocrMeanProb: candidate.ocrMeanProb, sharpness: shutterSharpness,
                                         boxWidthPx: candidate.plateWidthPx(using: calibration),
                                         engineReportsUsableOCRConfidence: engine.reportsUsableOCRConfidence)
            let event = lockMachine.forceLock(PlateObservation(reading: reading, frame: evidence), at: now)
            if case .locked(let plate, let kind, let confidence, let revocableUntil)? = event {
                await commit(plate: plate, kind: kind, confidence: confidence, reading: reading,
                            candidate: candidate, buffer: buffer,
                            revocableUntil: Date().addingTimeInterval(revocableUntil - now),
                            evidence: [evidence], jpeg: data)
            }
        } catch {
            statusMessage = "拍照失敗：\(error.localizedDescription)"
        }
    }

    // MARK: persistence

    private func commit(plate: String, kind: PlateKind?, confidence: FusedConfidence,
                        reading: PlateReading, candidate: EngineCandidate, buffer: CVPixelBuffer,
                        revocableUntil: Date, evidence: [FrameEvidence], jpeg: Data? = nil) async {
        let stamp = settings.saveLocation ? location.stamp() : LocationService.Stamp.off
        let draft = PlateEvent(timestamp: Date(), plate: plate, plateRaw: reading.rawText,
                               repairFrom: RepairTrace.encode(reading.repairs), kind: kind,
                               confidenceRaw: confidence.raw, confidenceGram: confidence.grammar,
                               confidenceFused: confidence.fused, framesVoted: evidence.count,
                               detectorScore: evidence.compactMap(\.detectorScore).max(),
                               ocrMeanProb: evidence.map(\.ocrMeanProb).max(),
                               sharpness: evidence.map(\.sharpness).max(),
                               boxWidthPx: candidate.plateWidthPx(using: engine.boxCalibration), imagePath: nil,
                               latitude: stamp.lat, longitude: stamp.lon, locationAccuracy: stamp.accuracy,
                               geocodeState: stamp.state, engine: engineName)
        do {
            let id = try await store.insert(draft)
            // Crop the plate, not Vision's text line: the raw box cuts the top and bottom of
            // the metal plate off, which is exactly what a user wants to see as evidence.
            let path = try? Self.writeCrop(jpeg: jpeg, buffer: buffer,
                                           box: candidate.plateRect(using: engine.boxCalibration), id: id)
            if let path {
                try await store.attachImage(id: id, path: path)
            }
            lastLock = LockedInfo(plate: plate, kindLabel: kind?.label ?? "車牌",
                                  confidence: confidence.fused, revocableUntil: revocableUntil)
            statusMessage = nil
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            await reloadRecords()
            scheduleRevoke(for: plate, until: revocableUntil)
            if settings.saveLocation, stamp.lat != nil { await geocode(id: id) }
        } catch {
            statusMessage = "入庫失敗：\(error.localizedDescription)"
        }
    }

    /// Delete one record and its reference crop (used by the list's swipe-to-delete).
    func delete(_ event: PlateEvent) async {
        _ = try? await store.delete(id: event.id)
        Self.removeCrop(path: event.imagePath)
        await reloadRecords()
    }

    /// Wipe everything: rows and crop files.  No cloud, so this really is the whole copy.
    func deleteAllRecords() async {
        for event in records { await delete(event) }
    }

    func reloadRecords() async {
        records = (try? await store.all(limit: 200)) ?? []
    }

    /// Undo inside the revoke window: delete the row and clear the cooldown so a re-scan
    /// of the same car works immediately (spec §6.4 point 1).
    func revokeLastLock() async {
        guard let last = lastLock, let row = records.first(where: { $0.plate == last.plate }) else { return }
        lockMachine.revoke(plate: last.plate)
        _ = try? await store.delete(id: row.id)
        Self.removeCrop(path: row.imagePath)
        lastLock = nil
        await reloadRecords()
    }

    private func scheduleRevoke(for plate: String, until date: Date) {
        revokeTask?.cancel()
        revokeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard let self, let last = self.lastLock, last.plate == plate else { return }
            // Window elapsed: the toast disappears, the record stays.
            self.lastLock = LockedInfo(plate: last.plate, kindLabel: last.kindLabel,
                                       confidence: last.confidence, revocableUntil: date)
        }
    }

    // MARK: location (spec §7.2)

    private func geocode(id: Int64) async {
        guard let fix = location.lastFix else { return }
        switch await location.address(for: fix) {
        case .success(let address):
            try? await store.markGeocoded(id: id, state: .resolved, address: address)
        case .failure:
            try? await store.markGeocoded(id: id, state: .failed, address: nil)
        }
        await reloadRecords()
    }

    /// One pass over rows that still owe an address; called when the network is back.
    func backfillAddresses() async {
        guard settings.saveLocation, let pending = try? await store.needingGeocode(limit: 20),
              !pending.isEmpty else { return }
        for row in pending where row.latitude != nil {
            let fix = LocationService.Fix(latitude: row.latitude!, longitude: row.longitude ?? 0,
                                          accuracy: row.locationAccuracy ?? 0, takenAt: row.timestamp)
            switch await location.address(for: fix) {
            case .success(let address):
                try? await store.markGeocoded(id: row.id, state: .resolved, address: address)
            case .failure(let failure):
                // Offline rows stay eligible; a real failure is marked so we do not retry forever.
                try? await store.markGeocoded(id: row.id,
                                              state: failure == .offline ? .pending : .failed, address: nil)
            }
        }
        await reloadRecords()
    }

    // MARK: image plumbing

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Crop the plate out of the frame for the record's reference image.  Falls back to a
    /// full-frame JPEG when the crop cannot be produced, so no record loses its evidence.
    private static func writeCrop(jpeg: Data?, buffer: CVPixelBuffer, box: CGRect, id: Int64) throws -> String? {
        let directory = try cropDirectory()
        let url = directory.appendingPathComponent("\(id).jpg")
        if let jpeg, let image = UIImage(data: jpeg) {
            let crop = scaledCrop(of: image, box: box, bufferSize: CGSize(
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
            guard let data = crop.jpegData(compressionQuality: 0.85) else { return nil }
            try data.write(to: url)
            return "crops/\(id).jpg"
        }
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext()
        // The calibrated plate rectangle can hang off the edge of the frame for a plate near
        // the border; an out-of-extent rect makes `createCGImage` return nil, so clamp first.
        let scaled = CGRect(x: box.minX, y: box.minY,
                            width: max(8, box.width), height: max(8, box.height))
            .intersection(ci.extent) ?? ci.extent
        if let cg = context.createCGImage(ci, from: scaled) {
            try UIImage(cgImage: cg).jpegData(compressionQuality: 0.85)?.write(to: url)
        } else {
            guard let full = context.createCGImage(ci, from: ci.extent) else { return nil }
            try UIImage(cgImage: full).jpegData(compressionQuality: 0.8)?.write(to: url)
        }
        return "crops/\(id).jpg"
    }

    private static func scaledCrop(of image: UIImage, box: CGRect, bufferSize: CGSize) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let scaleX = CGFloat(cg.width) / max(1, bufferSize.width)
        let scaleY = CGFloat(cg.height) / max(1, bufferSize.height)
        let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        let rect = CGRect(x: box.minX * scaleX, y: box.minY * scaleY,
                          width: max(8, box.width * scaleX), height: max(8, box.height * scaleY))
            .intersection(bounds) ?? bounds
        return UIImage(cgImage: cg.cropping(to: rect) ?? cg)
    }

    private static func cropDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("crops", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func removeCrop(path: String?) {
        guard let path else { return }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: base.appendingPathComponent(path))
    }

    static func cropURL(for event: PlateEvent) -> URL? {
        guard let path = event.imagePath else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(path)
    }

    private static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cg = image.cgImage else { return nil }
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true,
                     kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, cg.width, cg.height,
                                         kCVPixelFormatType_32ARGB, attrs, &buffer)
        guard status == kCVReturnSuccess, let created = buffer else { return nil }
        CVPixelBufferLockBaseAddress(created, [])
        defer { CVPixelBufferUnlockBaseAddress(created, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(created),
                                      width: cg.width, height: cg.height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(created),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return created
    }
}

/// Where the store lives.  One file, inside Application Support so it survives updates.
enum StoreLocation {
    static func open() throws -> PlateStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhoseCar", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return try PlateStore(path: base.appendingPathComponent("events.sqlite").path)
    }
}
