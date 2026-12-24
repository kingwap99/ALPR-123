// 離線重播：把一段影片當成「相機」餵進正式的掃描管線。
//
// 存在理由：真機上「完全無法偵測到車牌」這類缺陷，光靠模擬器與 Mac 側的 `shot-ocr` 都只能
// *推測*，因為出問題的是裝置上那一條 AVCaptureSession → Vision 的路徑。把使用者自己錄的
// 影片推進 container 重播，就能在真機上用**已知輸入**驗收：同一支 App、同一個 Vision 引擎、
// 同一套閘門與投票，差別只有輸入從相機換成檔案。
//
// 方向處理刻意跟 `CameraService` 一致：AVAssetReader 交出來的是**SENSOR 方向**的緩衝
// （實測直立拍的影片是 1280x720 橫向），所以一律套 `FrameNormalizer.rotate(.right)`，
// 這樣「重播讀到」才等號「相機也該讀到」。
import AVFoundation
import Foundation
import WhoseCarKit

final class FrameReplay: @unchecked Sendable {
    /// 重播自己的錯誤，不要借相機的：把影片推進去卻回「找不到可用相機」是會把人帶錯方向的。
    enum ReplayError: LocalizedError {
        case filmMissing(String)
        case noVideoTrack(String)

        var errorDescription: String? {
            switch self {
            case .filmMissing(let path): return "找不到重播影片：\(path)"
            case .noVideoTrack(let why): return "重播影片讀不起來：\(why)"
            }
        }
    }

    let frames: AsyncStream<FrameRef>
    private let continuation: AsyncStream<FrameRef>.Continuation
    private let url: URL
    private let rounds: Int
    /// 每幀間隔（秒）；`0` = 全速。管線比 15fps 慢時，`bufferingNewest(1)` 會自動丟幀。
    private let interval: Double
    private var task: Task<Void, Never>?
    /// Container 內的證據檔。自己寫、不繞閉包：重播的條件（尺寸、容器有沒有帶旋轉）只有
    /// 解碼當場才知道，事後從 scan 列反推就又變成猜測了。
    var diagnostics: DiagnosticSink?
    /// 相機那一條路是 1280x720（`CameraService.configure`），重播必須用同一個尺寸，
    /// 否則框寬閘門（`minPlateWidthPx` 是在 720p 下標定的）就不是同一件事了。
    static let cameraSize = CGSize(width: 1280, height: 720)
    private var warnedAboutSize = false

    init(url: URL, rounds: Int = 1, fps: Double = 0) {
        self.url = url
        self.rounds = max(1, rounds)
        self.interval = fps > 0 ? 1.0 / fps : 0
        var cont: AsyncStream<FrameRef>.Continuation!
        self.frames = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.continuation = cont
    }

    /// Decode errors are reported rather than swallowed: a container that is missing the film
    /// must say so, or the run looks like "Vision read nothing" again.
    func start() throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ReplayError.filmMissing(url.path)
        }
        // 一定要離開 main actor：`start()` 是從 `ScanViewModel.start()`（@MainActor）叫進來的，
        // 用 `Task {}` 會繼承 main actor，於是 `copyNextSampleBuffer()` 同步解碼就把整個 UI
        // 卡住——在模擬器上實測就是「replay_round 之後再也沒有下一列」。
        task = Task.detached(priority: .userInitiated) { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        continuation.finish()
    }

    private func run() async {
        for round in 1...rounds {
            do {
                try await playRound(round: round)
            } catch {
                onFrameError?("round \(round): \(error.localizedDescription)")
            }
        }
        continuation.finish()
    }

    var onFrameError: ((String) -> Void)?

    private func playRound(round: Int) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let track = tracks.first else {
            throw ReplayError.noVideoTrack("影片沒有視訊軌")
        }
        let transform = track.preferredTransform
        diagnostics?.write(["kind": "replay_round", "round": round,
                            "stored": "\(Int(track.naturalSize.width))x\(Int(track.naturalSize.height))",
                            "carriesRotation": !transform.isIdentity])
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferOpenGLESCompatibilityKey as String: true,
        ])
        guard reader.canAdd(output) else {
            throw ReplayError.noVideoTrack("無法掛上讀取軌")
        }
        // `canAdd` 只是問「能不能」，不會真的掛上去。漏掉這行時 `copyNextSampleBuffer()`
        // 直接丟 NSException（實測：模擬器跑到 replay_reader_started 就沒下文），
        // 而 NSObjectException 在 Swift 裡不是 catchable error——整個 App 會當掉。
        reader.add(output)
        guard reader.startReading() else {
            throw ReplayError.noVideoTrack(reader.error?.localizedDescription ?? "startReading 失敗")
        }
        // Bisect marker: 「重播沒動靜」可以是「取不到第一幀」，也可以是「取到但下游卡住」，
        // 這兩種的修法完全不同，所以要把分界寫進檔裡。
        diagnostics?.write(["kind": "replay_reader_started"])
        var index = 0
        while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
            guard let raw = CMSampleBufferGetImageBuffer(sample) else { continue }
            index += 1
            let width = CVPixelBufferGetWidth(raw)
            let height = CVPixelBufferGetHeight(raw)
            // A film whose stored size differs from the camera's changes what the width gates
            // mean, so say so in the file instead of letting a passing run look like proof.
            if !warnedAboutSize, CGSize(width: width, height: height) != Self.cameraSize {
                warnedAboutSize = true
                diagnostics?.write(["kind": "replay_size_warning", "raw": "\(width)x\(height)",
                                    "want": "\(Int(Self.cameraSize.width))x\(Int(Self.cameraSize.height))"])
            }
            let attachment = CMGetAttachment(sample, key: kCGImagePropertyOrientation,
                                             attachmentModeOut: nil)
            let turn = FrameOrientation.uprightTurn(attribute: attachment, width: width, height: height)
            let upright = FrameNormalizer.rotate(raw, by: turn) ?? raw
            diagnostics?.write(["kind": "replay_frame", "seq": index,
                                "raw": "\(width)x\(height)", "turn": turn.rawValue,
                                "handed": "\(CVPixelBufferGetWidth(upright))x\(CVPixelBufferGetHeight(upright))"])
            continuation.yield(FrameRef(buffer: upright))
            if index % 25 == 0 {
                // 長片要有中場心跳：只有開頭與結尾的話，卡在中間看起來就像跑完了。
                diagnostics?.write(["kind": "replay_progress", "round": round, "seq": index])
            }
            if interval > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
        diagnostics?.write(["kind": "replay_round_end", "round": round, "frames": index])
        if reader.status == .failed {
            throw ReplayError.noVideoTrack(reader.error?.localizedDescription ?? "讀取中失敗")
        }
    }
}
