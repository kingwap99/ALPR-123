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
import os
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
    /// 診斷頁（§8.5）：最近 200 幀的分段耗時。用環狀緩衝而不是每幀都算 p95，
    /// 因為這一頁要在掃描進行中一直開著。
    private(set) var stageTimings: [StageTiming] = []
    struct StageTiming: Equatable, Sendable {
        var detectMs: Double
        var focusMs: Double
        var totalMs: Double
    }
    /// Field evidence for 「辨識不到」.  `pymobiledevice3 syslog live` on the connected iPhone
    /// answers, every 15 frames: how many text lines Vision returned, how many passed the
    /// gates, and what the pipeline called them.  Without this, the only symptom of a geometry
    /// or orientation bug is a silent screen — which is exactly how the sideways-frame defect
    /// reached TestFlight.
    private let scanLog = Logger(subsystem: "com.kingwap99.whosecar", category: "scan")
    private var scanFrames = 0
    /// 離線重播（真機自證）。一般啟動是 `nil`，那時候全部照舊走相機。
    /// `xcrun devicectl device process launch -- -WhoseCarReplay <path>` 才會起來。
    private let probe: ProbeConfig?
    /// Container 內的逐幀證據。`ProbeConfig` 生效、或 `-WhoseCarDiagnosticLog`／`WHOCAR_DIAG=1`
    /// 時才開；開了以後每一幀都寫，取樣會漏掉最關鍵的那一幀。
    private let diagnostics: DiagnosticSink?
    private var replay: FrameReplay?
    /// Engine counters for the current engine, for the debug UI and the tests.
    var engineHealthSnapshot: (frames: Int, emptyStreak: Int, slowestMs: Double, lastError: String?) {
        engine.health.snapshot
    }
    /// 分位數只在這裡算一次，UI 與測試讀同一個數字。
    var timingSummary: TimingSummary {
        LatencyStats.summary(stageTimings.map(\.totalMs), detect: stageTimings.map(\.detectMs))
    }

    /// Pixel size of the frame the overlay boxes are expressed in.  The preview layer is
    /// `.resizeAspectFill`, so the overlay has to know the real buffer size (not a 1264x720
    /// constant) to keep its crop math identical to the preview's.
    var frameSize: CGSize = CGSize(width: 1280, height: 720)

    /// 掃描頁「最近 N 筆」浮水印（§8.1）。空名單回空陣列，讓整個浮水印消失，
    /// 而不是在取景框上蓋一排「尚無紀錄」。
    ///
    /// - Parameter now: injectable so the wording can be tested against a fixed clock.
    func recentWatermark(now: Date = Date(), limit: Int = 5) -> [String] {
        PlateCard.recentWatermark(for: records.prefix(limit).map { $0 }, now: now, limit: limit)
    }

    struct OverlayBox: Identifiable, Equatable {
        let id = UUID()
        /// The calibrated **plate** rectangle — what the box looks like when the read is trusted.
        var rect: CGRect
        /// The engine's own text-line box, before calibration.  「顯示所有文字框」draws this for
        /// rejected candidates: while debugging "why didn't that box cover the plate", drawing our
        /// own expansion twice on top of the reader's error just hides the error.
        var rawRect: CGRect = .zero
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

    /// 名單命中時**畫面自己講的那一條**（規格 §8.3）。
    ///
    /// 系統橫幅不能是唯一的一條路：它的權限在系統那邊、App 改不了，而且模擬器根本不會把
    /// 橫幅渲染出來（同一次跑裡 `testDeliveredNotificationsContainTheSighting` 是 passed，
    /// 也就是系統確實收了那一條，UI 卻空著）。掃描當下手機就在手上，畫面自己講才算數。
    /// 標題沿用 `WatchPolicy.notificationText`，所以畫面和通知講的是同一句話，不會兩邊對不起來。
    struct WatchHit: Equatable {
        var plate: String
        var title: String
        var body: String
        var name: String?
        var phone: String?
    }

    private(set) var watchHit: WatchHit?
    private var watchHitTimer: Task<Void, Never>?

    // MARK: collaborators

    let settings: AppSettings
    /// Root for crop files.  An instance value (not `Application Support` hardcoded in three
    /// places) so a test can point the whole write/delete path at a temporary directory —
    /// otherwise "prune deleted the row but left the JPEG" is untestable.
    let storageRoot: URL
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

    static let defaultStorageRoot = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    init(store: PlateStore, settings: AppSettings = AppSettings(),
         storageRoot: URL = ScanViewModel.defaultStorageRoot,
         arguments: [String] = CommandLine.arguments,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.store = store
        self.settings = settings
        self.storageRoot = storageRoot
        let support = storageRoot.appendingPathComponent("WhoseCar", isDirectory: true)
        self.probe = ProbeConfig.configured(arguments: arguments, environment: environment,
                                            supportRoot: support)
        // `diagnostics` and `probe` must agree on one path, or the stimulus and its answer land
        // in different folders and a field pull returns half a story.
        let diagnosticURL = probe?.diagnosticURL
            ?? support.appendingPathComponent("probe/diagnostics/live.jsonl")
        let wantsLog = probe != nil || ProbeConfig.requested(arguments: arguments,
                                                             environment: environment)
        if wantsLog, let sink = try? DiagnosticSink(url: diagnosticURL) {
            self.diagnostics = sink
        } else {
            self.diagnostics = nil
        }
        let started = VisionPlateEngine(level: settings.fastScan ? .fast : .accurate)
        self.engine = started
        self.engineName = started.name
        self.boxFilter = Self.boxFilter(for: started)
        self.lockMachine = LockStateMachine(policy: settings.lockPolicy)
        camera.diagnostics = diagnostics
        open()
    }

    /// First record of the run: which switch was used, which build, which engine.  Everything
    /// else in the file is meaningless without this line.
    private func open() {
        guard let diagnostics else { return }
        var fields: [String: Any] = [
            "kind": "boot",
            "engine": engineName,
            "level": settings.fastScan ? "fast" : "accurate",
            // 開關已經拿掉（D-11：這支手機就是用來累積車號紀錄的），但這個欄位留著，
            // 否則一個月後翻這份檔案會看不出哪幾筆是哪個行為存的。
            "autostore": true,
            "scanFPS": settings.scanFPS,
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "probe": probe == nil ? "off" : (probe?.source.rawValue ?? "?"),
        ]
        if let probe {
            fields["replay"] = probe.replayURL.lastPathComponent
            fields["replayFPS"] = probe.fps
            fields["rounds"] = probe.rounds
        }
        diagnostics.write(fields)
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
            if let probe {
                // Replay replaces the camera as the *scanned* source, but the session still
                // runs (at 5 fps) so the live `camera` records keep proving what the real
                // sensor emits while the deterministic film answers what Vision does with it.
                // The camera is a supporting witness here, not a precondition: if it fails to
                // start (permission, another app holding it), the film still has to run, or a
                // self-test would die for the very reason it is being asked about.
                do {
                    camera.preferredFPS = 5
                    try camera.start()
                } catch {
                    diagnostics?.write(["kind": "camera_start_failed",
                                        "detail": error.localizedDescription])
                }
                let feed = FrameReplay(url: probe.replayURL, rounds: probe.rounds, fps: probe.fps)
                feed.diagnostics = diagnostics
                feed.onFrameError = { [weak self] message in
                    Task { @MainActor in
                        self?.diagnostics?.write(["kind": "replay_error", "detail": message])
                        self?.statusMessage = "重播失敗：\(message)"
                    }
                }
                replay = feed
                try feed.start()
                diagnostics?.write(["kind": "replay_start", "rounds": probe.rounds,
                                    "fps": probe.fps])
                scanTask?.cancel()
                scanTask = Task { [weak self] in await self?.scanLoop(feed.frames) }
            } else {
                camera.preferredFPS = settings.scanFPS
                try camera.start()
                // Take the stream outside the closure: `camera` is a property, and a weak-captured
                // `self?.camera.frames` would silently stop the loop when the model goes away
                // mid-frame instead of draining the stream it was given.
                let stream = camera.frames
                scanTask?.cancel()
                scanTask = Task { [weak self] in await self?.scanLoop(stream) }
            }
            isScanning = true
            await reloadRecords()
            // Retention runs once per launch, before the first frame: pruning while the
            // shutter is busy would make a lock stutter for no reason.
            let pruned = await pruneIfNeeded()
            if pruned > 0 { statusMessage = "已按保留天數清掉 \(pruned) 筆舊紀錄" }
        } catch {
            statusMessage = "相機啟動失敗：\(error.localizedDescription)"
            diagnostics?.write(["kind": "start_failed", "detail": error.localizedDescription])
        }
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        replay?.stop()
        replay = nil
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

    // MARK: 沒有相機也要能跑通知路徑（測試／QA 用）

    /// Launch argument that fires one watched-plate sighting at startup:
    /// `-WhoseCarSimulateHit ADF1101`.
    ///
    /// The simulator has no camera, so without a hook like this the whole notification path —
    /// permission, banner text, foreground presentation — has never once been executed on any
    /// machine in this repo.  A test-only argument, read once at launch, nothing about it runs
    /// when the flag is absent.
    static let simulateHitArgument = "-WhoseCarSimulateHit"

    static var simulatedHitPlate: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: simulateHitArgument),
              index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// `-WhoseCarSimulateHitDelay 6` — seconds to wait before the notice goes out.
    ///
    /// A UI test cannot assert a banner that landed while it was still waiting for the tab bar,
    /// so the delay is part of the hook rather than a `sleep` inside the test.
    static let simulateHitDelayArgument = "-WhoseCarSimulateHitDelay"

    static var simulatedHitDelaySeconds: Double {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: simulateHitDelayArgument),
              index + 1 < arguments.count, let value = Double(arguments[index + 1]) else { return 0 }
        return min(max(0, value), 60)
    }

    /// `-WhoseCarSeedRecord ADF1101` — 只存一筆紀錄，**不**進名單。
    ///
    /// 「點陌生車號要先問要不要監控」（D-10）在模擬器上沒有別的觸發方式：真實路徑要相機，而
    /// `-WhoseCarSimulateHit` 會順手把車號加進名單，剛好是這條路徑的反面。所以補一個只入庫的鉤子，
    /// 讓 UI 測試能按到那一列。測試專用；沒有這個參數時什麼都不跑。
    static let seedRecordArgument = "-WhoseCarSeedRecord"

    static var seededRecordPlate: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: seedRecordArgument),
              index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// `-WhoseCarWipeData` — 啟動前先把本機資料庫與裁切圖清乾淨，**只給 UI 測試用**。
    ///
    /// 為什麼需要：XCUITest 是重啟 App，不是重裝，容器會一路累積。實測（2026-12-25 的 UI 診斷
    /// 輸出）到第三輪時「最近幾筆」同時出現 `MQB-9003 剛剛`、`19 分鐘前`、`36 分鐘前` 三筆，
    /// 於是「點那一列」變成 *Multiple matching elements* — 紅的是殘留資料，不是 App。
    /// 沒有這個參數時什麼都不刪，正常啟動永遠不會動到使用者的紀錄。
    static let wipeDataArgument = "-WhoseCarWipeData"

    static var wipeDataRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(wipeDataArgument)
    }

    /// 存一筆「名單上沒有」的紀錄，走的是和掃描一樣寫進 SQLite 的那條路。
    func runSeededSighting(rawPlate: String) async {
        guard let plate = PlateGrammar.canonical(rawPlate) else {
            statusMessage = "模擬車號不可用：\(rawPlate)"
            return
        }
        let event = PlateEvent(timestamp: Date(), plate: plate, plateRaw: rawPlate,
                               kind: PlateGrammar.layout(of: plate), confidenceFused: 0.82,
                               engine: "seeded")
        guard (try? await store.insert(event)) != nil else {
            statusMessage = "模擬入庫失敗"
            return
        }
        await reloadRecords()
    }

    /// Put one sighting through the real path: make sure the plate is on the list, store the
    /// record, reload the lists, then take the same `notifyIfWatched` step a camera frame takes.
    /// It deliberately does not fake the notification — it calls the same `NotificationService`
    /// the scan loop calls, so what a UI test sees is what a doorway sighting produces.
    func runSimulatedSighting(rawPlate: String, notifyAfter delay: Double = 0) async {
        guard let plate = PlateGrammar.canonical(rawPlate) else {
            statusMessage = "模擬車號不可用：\(rawPlate)"
            return
        }
        do {
            if try await store.watched(plate: plate) == nil {
                _ = try await store.watch(WatchedPlate(plate: plate, note: "啟動參數模擬"))
            }
        } catch {
            statusMessage = "模擬寫名單失敗：\(error.localizedDescription)"
            return
        }
        let event = PlateEvent(timestamp: Date(), plate: plate, plateRaw: rawPlate, engine: "simulated")
        guard let id = try? await store.insert(event) else {
            statusMessage = "模擬入庫失敗"
            return
        }
        await reloadRecords()
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        await notifyIfWatched(id: id, plate: plate, kind: PlateGrammar.layout(of: plate))
    }

    // MARK: scan loop

    private func scanLoop(_ stream: AsyncStream<FrameRef>) async {
        for await frame in stream {
            guard !Task.isCancelled else { break }
            await processFrame(frame)
        }
        diagnostics?.write(["kind": "scan_loop_end", "frames": scanFrames])
    }

    /// Machine-readable phase for the evidence file.  The UI wording goes through copy review;
    /// these names must not, or a month of pulled logs stops being comparable.
    static func phaseName(_ phase: ScanPhase) -> String {
        switch phase {
        case .searching: return "searching"
        case .aligning(let reason): return "aligning:\(reason.rawValue)"
        case .reading(let accepted, let needed): return "reading:\(accepted)/\(needed)"
        }
    }

    /// One frame through the whole pipeline.  Internal (not `private`) so the iOS test host
    /// can feed real fixture frames without a camera — that is what proves the frame→SQLite
    /// path on the platform we actually ship, instead of only on macOS.
    func processFrame(_ frame: FrameRef) async {
        let buffer = frame.buffer
        frameSize = CGSize(width: frame.width, height: frame.height)
        let now = uptime
        // `uptime` is `systemUptime`: monotonic, in seconds, and already what the pipeline
        // stamps frames with, so a diagnostic number and a cooldown check cannot disagree.
        let frameStarted = uptime
        // No whole-frame grayscale any more.  Measured on the iPhone 17 simulator (spec §4.4):
        // converting all of 1280x720 costs ~89 ms while the OCR itself is ~15 ms, and §4.2
        // showed the whole-frame focus number is not even a number we could gate on (clean
        // plates score 0.18–0.22 there, below any sane threshold).  Focus is now converted and
        // measured per candidate box — ~270x140, i.e. a few milliseconds.

        let engineStarted = uptime
        let candidates = await engine.recognize(frame)
        let detectMs = (uptime - engineStarted) * 1_000
        var focusMs: Double = 0
        let calibration = engine.boxCalibration
        struct Pending {
            let candidate: EngineCandidate
            let reading: PlateReading
            let plateBox: CGRect
            /// Vision's own text box — what focus is judged on.  The calibrated `plateBox` is 2.4x
            /// taller (the height ratio undoes Vision's tight line) and at close range that extra
            /// area is bumper and background: on `IMG_8336.MOV` the same frames measured p50 0.104
            /// through the calibrated rectangle and 0.228 on the text, and only the latter is a
            /// statement about whether the *characters* are legible.
            let textRegion: CGRect
            let verdict: PlateBoxFilter.Verdict
        }
        var pending: [Pending] = []
        for candidate in candidates {
            let reading = PlateReader.evaluate(raw: candidate.text)
            let verdict = boxFilter.verdict(width: candidate.widthPx, height: candidate.heightPx)
            pending.append(Pending(candidate: candidate, reading: reading,
                                   plateBox: candidate.plateRect(using: calibration),
                                   textRegion: candidate.box, verdict: verdict))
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
            let focusStarted = uptime
            measured[index] = Self.measureSharpness(buffer: buffer, textRegion: pending[index].textRegion)
            focusMs += (uptime - focusStarted) * 1_000
        }
        stageTimings.append(StageTiming(detectMs: detectMs, focusMs: focusMs,
                                       totalMs: (uptime - frameStarted) * 1_000))
        if stageTimings.count > 200 { stageTimings.removeFirst(stageTimings.count - 200) }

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
            boxes.append(OverlayBox(rect: plateBox, rawRect: item.candidate.box,
                                    sharpness: sharpness, tooFar: tooFar,
                                    label: accepted || tooFar ? (reading.plate ?? reading.normalized) : candidate.text,
                                    accepted: accepted))
            // 過閘門就入庫，不再有「自動入庫」開關（D-11）。這支手機的用途就是把手機看到的車號
            // 記下來，開關只會讓人在隔天找不到紀錄時先懷疑 app。
            guard accepted else { continue }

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
        scanFrames += 1
        // The frame-by-frame answer to 「辨識不到」: input geometry, how many text lines the
        // engine returned, how many cleared the gates, and what they were called.  Written every
        // frame while a diagnostic session is open — the sampling that keeps the console quiet
        // would also be able to skip the only frame that worked.
        diagnostics?.write([
            "kind": "scan",
            "seq": scanFrames,
            "size": "\(Int(frameSize.width))x\(Int(frameSize.height))",
            "lines": candidates.count,
            "accepted": boxes.filter(\.accepted).count,
            "plates": Array(boxes.compactMap { $0.accepted ? $0.label : nil }.prefix(3)),
            "sharpness": (boxes.map(\.sharpness).max() ?? 0).rounded(toPlaces: 3),
            "detectMs": detectMs.rounded(toPlaces: 2),
            "phase": Self.phaseName(phase),
            "source": replay == nil ? "camera" : "replay",
        ])
        if scanFrames % 15 == 0 {
            let accepted = boxes.filter(\.accepted).count
            let labels = boxes.compactMap { $0.accepted ? $0.label : nil }.prefix(3).joined(separator: ",")
            scanLog.log("scan #\(self.scanFrames, privacy: .public) size=\(Int(self.frameSize.width), privacy: .public)x\(Int(self.frameSize.height), privacy: .public) lines=\(candidates.count, privacy: .public) accepted=\(accepted, privacy: .public) plate=\(labels.isEmpty ? "-" : labels, privacy: .public)")
        }
    }

    /// Convert one plate rectangle to grayscale and score its focus.
    ///
    /// Returns `nil` when the rectangle is too small or the format cannot be walked, which the
    /// caller treats as "no focus reading" rather than "out of focus": a missing measurement
    /// must not be reported to the user as 對不上焦.
    /// `textRegion` is the engine's text box, not the calibrated plate rectangle — see
    /// `Pending.textRegion` for the measurement that decided it.
    static func measureSharpness(buffer: CVPixelBuffer, textRegion: CGRect) -> Double? {
        guard let crop = PixelBufferFactory.grayscale(buffer, croppedTo: textRegion) else { return nil }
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
            let shutterSharpness = Self.measureSharpness(buffer: buffer, textRegion: candidate.box)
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
        diagnostics?.write([
            "kind": "event",
            "plate": plate,
            "raw": reading.rawText,
            "repairs": RepairTrace.encode(reading.repairs) ?? "",
            "votes": evidence.count,
            "fused": confidence.fused.rounded(toPlaces: 3),
            "source": replay == nil ? "camera" : "replay",
        ])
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
            let path = try? writeCrop(jpeg: jpeg, buffer: buffer,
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
            // The notice goes out after the geocode attempt so it can carry an address when
            // the device happens to be online; offline it says 地點待補 instead of nothing.
            await notifyIfWatched(id: id, plate: plate, kind: kind)
        } catch {
            statusMessage = "入庫失敗：\(error.localizedDescription)"
        }
    }

    // MARK: retention, correction, watch list, export (spec §8.2–§8.4)

    /// 依設定的保留天數裁剪，回傳刪掉的筆數。`retentionDays == 0` 是「永久」，直接回 0。
    @discardableResult
    func pruneIfNeeded() async -> Int {
        guard settings.retentionDays > 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(settings.retentionDays) * 86_400)
        guard let result = try? await store.prune(olderThan: cutoff) else { return 0 }
        for path in result.imagePaths { removeCrop(path: path) }
        if result.deleted > 0 { await reloadRecords() }
        return result.deleted
    }

    /// 標星。回傳更新後的列，讓呼叫端可以直接替換清單上的那一項。
    @discardableResult
    func setStarred(_ event: PlateEvent, _ starred: Bool) async -> PlateEvent? {
        let updated = try? await store.update(id: event.id, starred: starred)
        await reloadRecords()
        return updated
    }

    /// 手動修正車號／備註。回傳給使用者看的話，不回傳 Swift 錯誤。
    /// Grammar validation happens inside `PlateStore.update`, so a typo cannot be saved at all.
    func correct(id: Int64, plate: String, note: String?) async -> String? {
        do {
            _ = try await store.update(id: id, plate: plate, note: note)
            await reloadRecords()
            return nil
        } catch StoreError.invalidPlate(let bad) {
            return "「\(bad)」不是合法車號（例：ABC-1234、AB-1234、1234-ABC、A12-3456）"
        } catch {
            return "儲存失敗：\(error.localizedDescription)"
        }
    }

    func watchedPlates() async -> [WatchedPlate] {
        (try? await store.watched()) ?? []
    }

    /// 某一塊牌在名單上的那一筆（含聯絡人）。詳情頁要顯示「這塊牌已經登記了誰」。
    func watchedEntry(plate: String) async -> WatchedPlate? {
        try? await store.watched(plate: plate)
    }

    /// Notification permission, read for the settings/list screens.  The app never blocks on
    /// this: a denied permission means the record still exists, it just does not ring.
    var notificationStatusText: String { NotificationService.statusText }

    func refreshNotificationStatus() async {
        await NotificationService.refreshStatus()
    }

    func requestNotificationAuthorization() async {
        _ = await NotificationService.requestAuthorization()
    }

    /// 加入／更新監控名單。車號不合法時回傳給使用者看的話。
    ///
    /// `name`／`phone`／`note` 傳 `nil` 是「這次不改這個欄位」，不是「清空」。名單上那些小開關
    /// （通知、靜默時段）每按一次都走這裡，把它們寫成全覆蓋會讓「關掉通知」順手把住戶姓名和
    /// 電話刪掉 —— 而聯絡人才是這張名單對這支手機最有用的部分。要清空請傳空字串。
    func watch(plate: String, name: String? = nil, phone: String? = nil, note: String? = nil,
               notify: Bool = true, quiet: (Int, Int)? = nil) async -> String? {
        do {
            let stored = try await store.watched(plate: plate)
            _ = try await store.watch(WatchedPlate(
                plate: plate,
                name: name ?? stored?.name,
                phone: phone ?? stored?.phone,
                note: note ?? stored?.note,
                notify: notify,
                quietStartMinute: quiet?.0, quietEndMinute: quiet?.1))
            return nil
        } catch StoreError.invalidPlate(let bad) {
            return "「\(bad)」不是可監控的車號格式"
        } catch {
            return "寫入名單失敗：\(error.localizedDescription)"
        }
    }

    /// 表單專用的全寫路徑：三個欄位照使用者當下看到的存，留空就是清空。
    /// 通知開關與靜默時段沿用名單上已有的設定，改聯絡人不該把那些一起重置。
    func saveWatch(plate: String, name: String, phone: String, note: String) async -> String? {
        do {
            let stored = try await store.watched(plate: plate)
            _ = try await store.watch(WatchedPlate(plate: plate, name: name, phone: phone,
                                                   note: note, notify: stored?.notify ?? true,
                                                   quietStartMinute: stored?.quietStartMinute,
                                                   quietEndMinute: stored?.quietEndMinute))
            return nil
        } catch StoreError.invalidPlate(let bad) {
            return "「\(bad)」不是可監控的車號格式"
        } catch {
            return "寫入名單失敗：\(error.localizedDescription)"
        }
    }

    func unwatch(plate: String) async {
        _ = try? await store.unwatch(plate: plate)
        NotificationService.cancel(plate: plate)
    }

    /// Where a watched plate rang or stayed quiet, and why — the list page shows this so the
    /// rule is not invisible (quiet hours that silently swallow a buzz look like a bug).
    func watchDecision(plate: String) async -> WatchDecision {
        let entry = try? await store.watched(plate: plate)
        return WatchDecision.evaluate(entry: entry, plate: plate, now: Date(),
                                      enabled: settings.notifyWatched)
    }

    enum ExportFormat: String, CaseIterable, Identifiable {
        case csv, json
        var id: String { rawValue }
        var label: String { self == .csv ? "CSV" : "JSON" }
        var fileExtension: String { rawValue }
    }

    /// Write the whole record set next to the database and hand back a URL for the share sheet.
    /// `nil` means nothing to export or the write failed; the caller says so instead of
    /// presenting an empty sheet.
    func exportURL(format: ExportFormat) async -> URL? {
        let rows = (try? await store.all(limit: 100_000)) ?? []
        guard !rows.isEmpty else { return nil }
        let stamp = PlateExport.timestamp.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = "誰的車-\(stamp).\(format.fileExtension)"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            let data: Data
            switch format {
            case .csv: data = Data(PlateExport.csv(rows).utf8)
            case .json: data = try PlateExport.json(rows)
            }
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            statusMessage = "匯出失敗：\(error.localizedDescription)"
            return nil
        }
    }

    /// One record's share text (spec §8.2 「單筆分享」).
    func shareText(for event: PlateEvent) -> String { PlateExport.shareText(event) }

    private func notifyIfWatched(id: Int64, plate: String, kind: PlateKind?) async {
        guard settings.notifyWatched else { return }
        let decision = await watchDecision(plate: plate)
        guard decision.shouldNotify else { return }
        let row = (try? await store.event(id: id)) ?? PlateEvent(timestamp: Date(), plate: plate,
                                                                 plateRaw: plate, engine: engineName)
        let entry = try? await store.watched(plate: plate)
        let text = WatchPolicy.notificationText(plate: plate, kind: kind, address: row.address,
                                               at: Date(), name: entry?.name, phone: entry?.phone)
        // 畫面上那一條先講（§8.3）：它不靠任何權限，所以它一定要出現。
        presentWatchHit(WatchHit(plate: plate, title: text.title, body: text.body,
                                 name: entry?.name, phone: entry?.phone))
        await NotificationService.deliver(title: text.title, body: text.body, identifier: plate)
        // 送出去不等於看得見。權限被系統關掉時 `add()` 會成功、通知卻永遠不會出現，
        // 使用者手上就只剩「我掃到了卻沒反應」這一種感覺 —— 所以這句話在這裡講，不是等他去設定頁。
        if let blocked = NotificationService.deliveryBlockedReason {
            statusMessage = "已存入紀錄；\(blocked)"
        }
        // A second, harder buzz: the list is exactly the plates the user cares about, and at a
        // doorway the phone is usually in a pocket, not on screen.
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 1.0)
    }

    /// 顯示命中那一條，`seconds` 秒後自己收起來（掃到下一輛車不該被上一條佔著畫面）。
    /// 時間做成參數是因為 UI 測試要能在它消失之前抓得到畫面：真機 6 秒是禮貌，測試要的是確定性。
    @discardableResult
    func presentWatchHit(_ hit: WatchHit, seconds: Double = 6) -> WatchHit {
        watchHitTimer?.cancel()
        watchHit = hit
        diagnostics?.write(["kind": "watch_hit", "plate": hit.plate,
                            "contact": hit.name != nil || hit.phone != nil])
        watchHitTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.2, seconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.watchHit = nil
        }
        return hit
    }

    /// Delete one record and its reference crop (used by the list's swipe-to-delete).
    func delete(_ event: PlateEvent) async {
        _ = try? await store.delete(id: event.id)
        removeCrop(path: event.imagePath)
        await reloadRecords()
    }

    /// Wipe everything: rows and crop files.  No cloud, so this really is the whole copy.
    func deleteAllRecords() async {
        for event in records { await delete(event) }
    }

    func reloadRecords() async {
        records = (try? await store.all(limit: 200)) ?? []
    }

    /// Filtered list for the record screen.  This goes to SQLite instead of filtering the
    /// in-memory array so the query path the kit tests cover is the same one users hit —
    /// including the hyphen-insensitive plate match.
    func records(matching query: String, kinds: [PlateKind] = [],
                 starredOnly: Bool = false, limit: Int = 200) async -> [PlateEvent] {
        (try? await store.search(query, kinds: kinds, starredOnly: starredOnly, limit: limit)) ?? []
    }

    /// Single row for the detail screen, re-read after every edit so what is on screen is what
    /// is in the database.
    func record(id: Int64) async -> PlateEvent? {
        try? await store.event(id: id)
    }

    /// Undo inside the revoke window: delete the row and clear the cooldown so a re-scan
    /// of the same car works immediately (spec §6.4 point 1).
    func revokeLastLock() async {
        guard let last = lastLock, let row = records.first(where: { $0.plate == last.plate }) else { return }
        lockMachine.revoke(plate: last.plate)
        _ = try? await store.delete(id: row.id)
        removeCrop(path: row.imagePath)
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
    private func writeCrop(jpeg: Data?, buffer: CVPixelBuffer, box: CGRect, id: Int64) throws -> String? {
        let directory = try cropDirectory()
        let url = directory.appendingPathComponent("\(id).jpg")
        if let jpeg, let image = UIImage(data: jpeg) {
            let crop = Self.scaledCrop(of: image, box: box, bufferSize: CGSize(
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
            guard let data = crop.jpegData(compressionQuality: 0.85) else { return nil }
            try data.write(to: url)
            return "crops/\(id).jpg"
        }
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext()
        // The calibrated plate rectangle can hang off the edge of the frame for a plate near
        // the border; an out-of-extent rect makes `createCGImage` return nil.  `intersection`
        // is *not* optional — it returns `.null` when the boxes miss — so test for that
        // explicitly instead of writing a `??` fallback that could never fire.
        let clipped = CGRect(x: box.minX, y: box.minY,
                             width: max(8, box.width), height: max(8, box.height))
            .intersection(ci.extent)
        let scaled = (clipped.isNull || clipped.width < 8 || clipped.height < 8) ? ci.extent : clipped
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
        let clipped = CGRect(x: box.minX * scaleX, y: box.minY * scaleY,
                             width: max(8, box.width * scaleX), height: max(8, box.height * scaleY))
            .intersection(bounds)
        let rect = (clipped.isNull || clipped.width < 8 || clipped.height < 8) ? bounds : clipped
        return UIImage(cgImage: cg.cropping(to: rect) ?? cg)
    }

    private func cropDirectory() throws -> URL {
        let dir = storageRoot.appendingPathComponent("crops", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func removeCrop(path: String?) {
        guard let path else { return }
        try? FileManager.default.removeItem(at: storageRoot.appendingPathComponent(path))
    }

    func cropURL(for event: PlateEvent) -> URL? {
        guard let path = event.imagePath else { return nil }
        return storageRoot.appendingPathComponent(path)
    }

    /// 截圖比對卡（§3 之 4b）的資料：車號決定牌面，截圖決定明暗。
    ///
    /// Theme comes from the crop's own pixels — the same grayscale path the focus gate uses —
    /// so a night scan does not answer with a blinding white card that looks nothing like the
    /// photo underneath it.  Without a crop there is nothing to measure, and the card stays
    /// the neutral light variant rather than guessing dark from a missing reading.
    func card(for event: PlateEvent) -> PlateCardModel? {
        guard var card = PlateCard.model(plate: event.plate) else { return nil }
        if let url = cropURL(for: event), let data = try? Data(contentsOf: url),
           let buffer = PixelBufferFactory.decode(data),
           let gray = PixelBufferFactory.grayscale(buffer),
           let luma = PlateCard.meanLuma(ofGray: gray.gray, width: gray.width, height: gray.height) {
            card.theme = PlateCard.theme(meanLuma: luma)
        }
        return card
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

    /// 啟動前清空整個 App 自己的 Application Support/WhoseCar（資料庫、裁切圖、診斷檔）。
    /// 只在 `-WhoseCarWipeData` 時被叫（見 `ScanViewModel.wipeDataArgument`），刪的是 App 沙盒裡
    /// 自己那一個子目錄，不是 Documents、也不是別支 App 的東西。
    /// 回傳「實際刪掉了多少個檔案」：測試要看得見它有沒有生效，靜默成功和沒做是同一張臉。
    @discardableResult
    static func wipeForUITests() -> Int {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhoseCar", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        guard !names.isEmpty else { return 0 }
        var removed = 0
        for name in names where FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) {
            do {
                try FileManager.default.removeItem(at: base.appendingPathComponent(name))
                removed += 1
            } catch {
                NSLog("wipe failed for \(name): \(error.localizedDescription)")
            }
        }
        return removed
    }
}
