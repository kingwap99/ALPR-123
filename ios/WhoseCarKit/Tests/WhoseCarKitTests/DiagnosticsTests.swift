// 真機自證的兩塊地基：啟動參數解析、診斷落盤。
//
// 這兩件事在手機上很難直接觀察（要嘛接 USB、要嘛請使用者轉述），所以把規則全部做成純函式
// 在這裡釘死：真機上只要「沒有按到開關」或「路徑拼錯」，這裡就會紅，而不是在現場又變成
// 「我們看不到任何東西」。
import Foundation
import Testing
@testable import WhoseCarKit

private func temporaryRoot(withFilm named: String = "input.mov") throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("whoscar-probe-\(UUID().uuidString)", isDirectory: true)
    let probe = root.appendingPathComponent("probe", isDirectory: true)
    try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: probe.appendingPathComponent(named).path, contents: Data())
    return root
}

@Suite("離線重播的啟動開關")
struct ProbeConfigTests {
    @Test("沒有任何參數與環境變數時不啟動")
    func staysOffByDefault() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ProbeConfig.configured(arguments: [], environment: [:], supportRoot: root) == nil)
    }

    @Test("`-WhoseCarReplay <path>` 走參數這條門，且證據檔落在影片旁邊")
    func argumentDoor() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = root.appendingPathComponent("probe/input.mov")
        let config = try #require(ProbeConfig.configured(arguments: ["-WhoseCarReplay", film.path],
                                                         environment: [:], supportRoot: root))
        #expect(config.source == .argument)
        #expect(config.replayURL == film)
        #expect(config.diagnosticURL.path == film.deletingLastPathComponent()
            .appendingPathComponent("diagnostics/run.jsonl").path)
    }

    @Test("環境變數優先於預設路徑；參數優先於環境變數")
    func precedence() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("probe/other.mov")
        FileManager.default.createFile(atPath: other.path, contents: Data())
        let viaEnv = try #require(ProbeConfig.configured(arguments: ["-WhoseCarProbe"],
                                                         environment: ["WHOCAR_REPLAY": other.path],
                                                         supportRoot: root))
        #expect(viaEnv.source == .environment)
        #expect(viaEnv.replayURL == other)

        let viaArg = try #require(ProbeConfig.configured(arguments: ["-WhoseCarReplay", other.path],
                                                         environment: ["WHOCAR_REPLAY": root.appendingPathComponent("probe/input.mov").path],
                                                         supportRoot: root))
        #expect(viaArg.source == .argument)
        #expect(viaArg.replayURL == other)
    }

    @Test("預設路徑要檔案真的存在才啟動；不存在時回 nil 而不是執行時才炸")
    func defaultPathNeedsTheFilm() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ProbeConfig.configured(arguments: ["-WhoseCarProbe"], environment: [:],
                                       supportRoot: root) != nil)
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-empty-\(UUID().uuidString)", isDirectory: true)
        #expect(ProbeConfig.configured(arguments: ["-WhoseCarProbe"], environment: [:],
                                       supportRoot: empty) == nil)
    }

    /// `devicectl device copy to` 會把整個資料夾攤平：實測把 `probe/` 推進
    /// `Application Support/WhoseCar` 後，影片落在 `WhoseCar/input.mov`。
    /// 只認巢狀路徑的話，會出現「檔案明明在手機上、App 卻說找不到」。
    @Test("預設路徑也接受被 devicectl 攤平後的落點")
    func flattenedDefaultPath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-flat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        FileManager.default.createFile(atPath: root.appendingPathComponent("input.mov").path,
                                       contents: Data())
        let config = try #require(ProbeConfig.configured(arguments: ["-WhoseCarProbe"],
                                                         environment: [:], supportRoot: root))
        #expect(config.replayURL == root.appendingPathComponent("input.mov"))
        // 證據檔仍然固定在支援目錄下的 diagnostics/，不跟著攤平跑。
        #expect(config.diagnosticURL.path.hasSuffix("diagnostics/run.jsonl"))
    }

    @Test("速率與輪次可用環境變數或參數覆蓋，且不會變成 0 輪")
    func tunables() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = root.appendingPathComponent("probe/input.mov").path
        let env = try #require(ProbeConfig.configured(arguments: ["-WhoseCarReplay", film],
                                                      environment: ["WHOCAR_REPLAY_FPS": "8",
                                                                    "WHOCAR_REPLAY_ROUNDS": "3"],
                                                      supportRoot: root))
        #expect(env.fps == 8)
        #expect(env.rounds == 3)
        let arg = try #require(ProbeConfig.configured(arguments: ["-WhoseCarReplay", film,
                                                                  "-WhoseCarReplayRounds", "0"],
                                                      environment: [:], supportRoot: root))
        #expect(arg.rounds == 1, "0 輪會整場不跑")
    }
}

@Suite("診斷落盤")
struct DiagnosticSinkTests {
    private func lines(_ url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
    }

    /// Archived generations sitting next to the live file (`run-<epoch>.jsonl`).
    private func archived(_ directory: URL) throws -> [[String: Any]] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("run-") && $0.hasSuffix(".jsonl") }
            .sorted()
        return try names.flatMap { try lines(directory.appendingPathComponent($0)) }
    }

    @Test("每一列都是可解析的 JSON，並自動補上時間戳")
    func writesJsonl() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-sink-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("run.jsonl")
        let sink = try DiagnosticSink(url: url)
        #expect(sink.write(["kind": "frame", "seq": 1, "exif": 6]))
        #expect(sink.write(["kind": "scan", "lines": 0]))
        sink.close()
        let read = try lines(url)
        #expect(read.count == 2)
        #expect(read[0]["kind"] as? String == "frame")
        #expect(read[0]["exif"] as? Int == 6)
        #expect(read[1]["ts"] != nil, "沒有時間戳的證據無法跟其他來源對時")
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("不可序列化的值回 false，不拋錯、不中斷掃描")
    func neverThrows() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-sink-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("run.jsonl")
        let sink = try DiagnosticSink(url: url)
        #expect(!sink.write(["nan": Double.nan]))
        #expect(sink.linesWritten == 0)
        #expect(sink.write(["kind": "ok"]))
        sink.close()
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("超過上限就輪轉：最新一幀留在活頁，舊的存成帶時間戳的歸檔")
    func rotates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-sink-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("run.jsonl")
        let sink = try DiagnosticSink(url: url, rotateAfterBytes: 120)
        for index in 0..<40 {
            #expect(sink.write(["kind": "frame", "seq": index, "pad": String(repeating: "x", count: 40)]))
        }
        sink.close()
        let archivedFrames = try archived(dir)
        #expect(!archivedFrames.isEmpty, "輪轉不該把舊紀錄直接吃掉")
        let kept = try lines(url)
        #expect(kept.count < 40)
        #expect(kept.last?["seq"] as? Int == 39, "最後一幀不能因為輪轉被吃掉")
        // Nothing may vanish between the two files: 40 writes, 40 frames accounted for.
        let seqs = Set(archivedFrames.compactMap { $0["seq"] as? Int }
            + kept.compactMap { $0["seq"] as? Int })
        #expect(seqs.count == 40, "輪轉前後合計必須是完整的 40 幀，實得 \(seqs.count)")
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("重新啟動把上一份歸檔，不會把兩場混在同一個檔案")
    func freshRunStartsClean() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-sink-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("run.jsonl")
        let first = try DiagnosticSink(url: url)
        #expect(first.write(["kind": "run1"]))
        first.close()
        let second = try DiagnosticSink(url: url)
        #expect(try lines(url).isEmpty, "新的一場必須從空的開始")
        #expect(second.write(["kind": "run2"]))
        second.close()
        #expect(try lines(url).first?["kind"] as? String == "run2")
        #expect(try archived(dir).first?["kind"] as? String == "run1")
        try? FileManager.default.removeItem(at: dir)
    }
}
