// 使用者可調的掃描參數。預設值全部來自規格，不是憑感覺填的。
import Foundation
import Observation
import WhoseCarKit

@Observable
final class AppSettings {
    private let defaults: UserDefaults

    /// 自動入庫總開關（規格 §6.4 點 4：給不想累積紀錄的人）。
    var autoLockEnabled: Bool { didSet { defaults.set(autoLockEnabled, forKey: "autoLock") } }
    /// 同車號冷卻秒數（§6.4 點 2，對應服務端 dedupe_seconds）。
    var cooldownSeconds: Double { didSet { defaults.set(cooldownSeconds, forKey: "cooldown") } }
    /// D-6：是否存定位。關掉之後新紀錄的 geocodeState 就是 off。
    var saveLocation: Bool { didSet { defaults.set(saveLocation, forKey: "saveLocation") } }
    /// 掃描用 OCR 等級，**預設 .fast**。這不是抄近路，是三筆實測（§4.1、§4.3）：
    /// 1) 14 張 fixture 修補後可用率 .fast 93% vs .accurate 100%，但
    /// 2) 延遲 .fast p50 ≈14 ms vs .accurate ≈110 ms（Mac）／590 ms（iOS 模擬器），
    /// 3) iOS 27.3 模擬器上 .accurate 對其中一張 fixture **完全沒回框**。
    /// 手持掃描要的是每幀都穩定出結果，所以預設走 .fast，`.accurate` 留給靜態補拍。
    var fastScan: Bool { didSet { defaults.set(fastScan, forKey: "fastScan") } }
    /// 除錯疊層：把 Vision 所有文字框都畫出來，用來判定是不是框太緊。
    var showAllBoxes: Bool { didSet { defaults.set(showAllBoxes, forKey: "showAllBoxes") } }
    /// 掃描幀率上限。
    var scanFPS: Double { didSet { defaults.set(scanFPS, forKey: "scanFPS") } }
    /// 保留天數（設定頁 §8.4）。**0 = 永久**：手持掃描器最容易踩的地雷是「昨天的紀錄不見了」，
    /// 所以預設給 90 天而不是自動清。裁剪永遠放過標星的列（`PlateStore.prune`）。
    var retentionDays: Int { didSet { defaults.set(retentionDays, forKey: "retentionDays") } }
    /// 監控名單命中時要不要發本地通知（P0 #5）。關掉只是不響，名單仍然過濾紀錄。
    var notifyWatched: Bool { didSet { defaults.set(notifyWatched, forKey: "notifyWatched") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "autoLock": true, "cooldown": 30.0, "saveLocation": true,
            "fastScan": true, "showAllBoxes": false, "scanFPS": 8.0,
            "retentionDays": 90, "notifyWatched": true,
        ])
        autoLockEnabled = defaults.bool(forKey: "autoLock")
        cooldownSeconds = defaults.double(forKey: "cooldown")
        saveLocation = defaults.bool(forKey: "saveLocation")
        fastScan = defaults.bool(forKey: "fastScan")
        showAllBoxes = defaults.bool(forKey: "showAllBoxes")
        scanFPS = defaults.double(forKey: "scanFPS")
        retentionDays = defaults.integer(forKey: "retentionDays")
        notifyWatched = defaults.bool(forKey: "notifyWatched")
    }

    /// Translate settings into the kit's policy object; single place where a user choice
    /// becomes a scanning rule.
    var lockPolicy: LockPolicy {
        var policy = LockPolicy()
        policy.cooldown = cooldownSeconds
        policy.tuning.minPlateWidthPx = 120            // probe2: detector stops emitting boxes below this
        policy.tuning.comfortablePlateWidthPx = 260    // probe2: score jumps to 0.8+ around here
        // Kit 的 minSharpness = 0.15 是從 §4.2 的車牌區域實測來的（清晰 0.66–0.96／失焦 0.009），
        // 這裡不覆寫，改成要在裝置上 sweep 時才動。
        policy.tuning.minSharpness = 0.15
        return policy
    }
}
