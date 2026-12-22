// 引擎健康規則。放在 Kit 是因為這幾條都是「用數字判斷 App 有沒有壞掉」，
// 必須能被 `swift test` 打，不能埋在 UI 層靠肉眼。
import Foundation

/// Something the scan loop should tell the user instead of silently showing 搜尋中….
public enum EngineHint: Equatable, Sendable {
    /// `frames` consecutive frames produced not one text box.  On a doorway camera that is
    /// almost never "no cars"; it is usually the engine producing nothing.
    case silent(frames: Int)
    /// The slowest frame we have seen, in ms — feeds the "換 .fast" 建議（§6.3）。
    case slow(slowestMs: Double)
    /// The OS said no.  Words come from Vision itself; a silent `[]` would have hidden it.
    case failed(String)
}

/// Pure rules over `EngineHealth`-shaped counters.
public enum EngineWatchdog {
    /// 40 frames at the 8 fps scan budget is ~5 s of nothing — long enough that a real gap in
    /// traffic is unlikely at a door, short enough to notice before the user gives up.
    // `nonisolated(unsafe)` because the sweep needs to retune them at runtime and they are
    // plain value types read by a pure function — no shared mutation to protect.
    nonisolated(unsafe) public static var silentFrameThreshold = 40
    /// One OCR pass over 400 ms means the loop cannot hold even 2.5 fps (measured `.accurate`
    /// p50 on the iOS simulator: 590 ms, §4.3), so the shutter stops feeling instant.
    nonisolated(unsafe) public static var slowMsThreshold = 400.0

    /// Priority: a hard error beats a silence hint, which beats a latency hint.
    public static func hint(frames: Int, emptyStreak: Int, slowestMs: Double,
                            lastError: String?) -> EngineHint? {
        if let lastError { return .failed(lastError) }
        if emptyStreak >= silentFrameThreshold { return .silent(frames: emptyStreak) }
        if slowestMs >= slowMsThreshold { return .slow(slowestMs: (slowestMs * 10).rounded() / 10) }
        return nil
    }
}
