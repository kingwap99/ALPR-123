// 真機自證的地基：把「啟動參數/環境變數」和「診斷落盤」變成可在 macOS 上測的純邏輯。
//
// 為什麼需要這一個檔案：方向缺陷（`FrameOrientation`）只在真機上暴露，而真機的 log 要嘛
// 要靠 `pymobiledevice3`＋USB（SE3 才有接 USB，13 Pro 走無線），要嘛要靠使用者自己形容。
// 這兩個都不能回答「那一幀到底進 Vision 時是不是正的」。所以 App 自己把每一幀的條件與
// 結果寫進 container 裡的 JSONL，再用 `xcrun devicectl device copy from` 收回來讀——
// 不需要 root、不需要 USB、也不需要請使用者轉述螢幕上的字。
import Foundation

/// 一次離線自證（replay）的設定。
///
/// 觸發方式（三者擇一， precedence 由上而下）：
/// 1. 啟動參數 `-WhoseCarReplay <path>`（`xcrun devicectl device process launch -- -WhoseCarReplay <path>`）
/// 2. 環境變數 `WHOCAR_REPLAY=<path>`（`--environment-variables '{"WHOCAR_REPLAY":"..."}'`）
/// 3. `-WhoseCarProbe`／`WHOCAR_PROBE=1` ＋ 預設路徑 `Application Support/WhoseCar/probe/input.mov`
///
/// 一般使用者永遠不會走到這條路：沒有任何參數時 `configured(...)` 回 `nil`。
public struct ProbeConfig: Equatable, Sendable {
    /// 要重放的影片（通常就是使用者自己錄的那段）。
    public var replayURL: URL
    /// 逐幀證據落盤位置（JSONL）。
    public var diagnosticURL: URL
    /// 餵幀速率；`0` 代表「管線吃多快就餵多快」（自證要的是覆蓋率，不是即時性）。
    public var fps: Double
    /// 同一部片重播幾輪。冷啟動的 Vision 第一次呼叫很慢，多跑一輪可以把暖機差異攤開。
    public var rounds: Int

    public enum Source: String, Sendable {
        case argument     // -WhoseCarReplay <path>
        case environment  // WHOCAR_REPLAY=<path>
        case defaultPath  // -WhoseCarProbe ＋ 預設路徑
    }

    /// How the probe was asked for.  Kept separate from the URL so the evidence file can say
    /// which door was used — a TestFlight session and a `devicectl` launch are not the same run.
    public var source: Source

    public init(replayURL: URL, diagnosticURL: URL, fps: Double = 0, rounds: Int = 1,
                source: Source = .defaultPath) {
        self.replayURL = replayURL
        self.diagnosticURL = diagnosticURL
        self.fps = fps
        self.rounds = rounds
        self.source = source
    }

    /// Parse the process environment.  Pure on purpose: `arguments`/`environment`/`supportRoot`
    /// are injected so the rules are covered by `swift test` instead of only on a phone.
    public static func configured(arguments: [String] = CommandLine.arguments,
                                  environment: [String: String] = ProcessInfo.processInfo.environment,
                                  supportRoot: URL = defaultSupportRoot) -> ProbeConfig? {
        let fileManager = FileManager.default
        func numeric(_ key: String, fallback: Double) -> Double? {
            if let raw = environment[key], let value = Double(raw) { return value }
            guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count,
                  let value = Double(arguments[index + 1]) else { return nil }
            return value
        }

        var url: URL?
        var source: Source = .defaultPath
        if let index = arguments.firstIndex(of: "-WhoseCarReplay"), index + 1 < arguments.count {
            url = URL(fileURLWithPath: arguments[index + 1]); source = .argument
        } else if let raw = environment["WHOCAR_REPLAY"], !raw.isEmpty {
            url = URL(fileURLWithPath: raw); source = .environment
        } else if arguments.contains("-WhoseCarProbe") || environment["WHOCAR_PROBE"] == "1" {
            // Both layouts are accepted because `devicectl device copy to` flattens a copied
            // folder: measured on the iPhone 13 Pro, pushing `probe/` into
            // `Application Support/WhoseCar` lands the film at `WhoseCar/input.mov`, not
            // `WhoseCar/probe/input.mov`.  Requiring the nested spelling would mean "the film
            // is not there" for a file that is plainly on the device.
            url = [supportRoot.appendingPathComponent("probe/input.mov"),
                   supportRoot.appendingPathComponent("input.mov")]
                .first { fileManager.fileExists(atPath: $0.path) }
            source = .defaultPath
        }
        guard let replayURL = url else { return nil }

        // The diagnostic file sits next to the input, so one `copy from` of the folder returns
        // both the stimulus and the answer.
        let diagnosticURL = replayURL.deletingLastPathComponent()
            .appendingPathComponent("diagnostics/run.jsonl")
        let fps = numeric("-WhoseCarReplayFPS", fallback: 0) ?? numeric("WHOCAR_REPLAY_FPS", fallback: 0) ?? 0
        let rounds = Int(numeric("-WhoseCarReplayRounds", fallback: 1)
            ?? numeric("WHOCAR_REPLAY_ROUNDS", fallback: 1) ?? 1)
        guard fileManager.fileExists(atPath: replayURL.path) else { return nil }
        return ProbeConfig(replayURL: replayURL, diagnosticURL: diagnosticURL,
                           fps: max(0, fps), rounds: max(1, rounds), source: source)
    }

    /// `Application Support/WhoseCar`, the same root the database lives under.
    public static var defaultSupportRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhoseCar", isDirectory: true)
    }

    /// The switch for logging a **live** (camera) session, where there is no film to point at:
    /// `-WhoseCarDiagnosticLog` or `WHOCAR_DIAG=1`.  A replay implies this on its own, so the
    /// two switches never disagree about whether a file should exist.
    public static func requested(arguments: [String] = CommandLine.arguments,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        arguments.contains("-WhoseCarDiagnosticLog") || environment["WHOCAR_DIAG"] == "1"
    }
}

/// Append-only JSONL writer.
///
/// Lines are flushed per record on purpose: the whole point is to be able to pull the file
/// while (or right after) a run that may have crashed, so a buffered tail would hide exactly
/// the frames that mattered.
public final class DiagnosticSink: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kingwap99.whosecar.diagnostic")
    private var handle: FileHandle?
    private let url: URL
    /// Rotated once past this size so a long field session cannot fill the device.
    private let rotateAfterBytes: Int
    public private(set) var linesWritten = 0

    public init(url: URL, rotateAfterBytes: Int = 8 * 1024 * 1024) throws {
        self.url = url
        self.rotateAfterBytes = rotateAfterBytes
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        // A fresh session starts a fresh file, but nothing is ever deleted: the previous run is
        // archived next to it (「上一次還能讀、這一次不能」是實地排障最常用的一條線索).
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
           size > 0 {
            archive()
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        self.handle = handle
    }

    public var fileURL: URL { url }

    /// Move the current file aside as `run-<epoch>.jsonl`.
    ///
    /// Timestamped generations rather than one `.prev` slot: a single slot means the second
    /// rotation of a long field session silently throws away the first, which is exactly the
    /// kind of evidence you only learn you needed afterwards.
    private func archive(now: Date = Date()) {
        let stamp = Int(now.timeIntervalSince1970 * 1_000)
        let base = url.deletingPathExtension().lastPathComponent
        let directory = url.deletingLastPathComponent()
        var candidate = directory.appendingPathComponent("\(base)-\(stamp).jsonl")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)-\(stamp)-\(suffix).jsonl")
            suffix += 1
        }
        try? FileManager.default.moveItem(at: url, to: candidate)
    }

    /// Write one record.  Never throws: a diagnostic must not be able to break a scan.
    @discardableResult
    public func write(_ fields: [String: Any]) -> Bool {
        var payload = fields
        payload["ts"] = Date().timeIntervalSince1970
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else { return false }
        return queue.sync {
            guard var handle = self.handle else { return false }
            // Rotate *before* the write, so the newest frame is always in `run.jsonl`.  Rotating
            // after would move the record you just wrote into an archived file, and a field pull
            // of the live path would come back missing the frames that mattered.
            if handle.offsetInFile > rotateAfterBytes {
                handle.closeFile()
                archive(now: Date())
                FileManager.default.createFile(atPath: url.path, contents: nil)
                guard let reopened = FileHandle(forWritingAtPath: url.path) else {
                    self.handle = nil
                    return false
                }
                self.handle = reopened
                handle = reopened
            }
            handle.write(data)
            handle.write(Data("\n".utf8))
            linesWritten += 1
            return true
        }
    }

    public func close() {
        queue.sync { handle?.closeFile(); handle = nil }
    }
}


extension Double {
    /// Round for an evidence file.  `0.30000000000000004` in a log nobody reads at 2 a.m. is
    /// noise; three decimal places is more precision than a sharpness score ever carries.
    public func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}
