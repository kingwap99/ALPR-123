// 診斷頁（§8.5）與 §9 KPI 用的分位數。
//
// Why this is in the kit: the KPI table states p95 numbers, and a p95 computed three different
// ways in three screens is not a KPI.  Nearest-rank is what the spec's wording ("p95") means
// for a bounded sample, and it is stable enough to compare across builds.
import Foundation

public struct TimingSummary: Equatable, Sendable {
    public var frames: Int
    public var detectP50: Double
    public var detectP95: Double
    public var totalP50: Double
    public var totalP95: Double

    public init(frames: Int, detectP50: Double, detectP95: Double, totalP50: Double, totalP95: Double) {
        self.frames = frames
        self.detectP50 = detectP50
        self.detectP95 = detectP95
        self.totalP50 = totalP50
        self.totalP95 = totalP95
    }
}

public enum LatencyStats {
    /// Nearest-rank percentile over an unsorted sample.  Empty sample is 0, not `nil`: the
    /// diagnostic screen prints this before any frame has been measured.
    public static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = max(1, Int((Double(sorted.count) * fraction).rounded(.up)))
        return sorted[min(rank, sorted.count) - 1]
    }

    public static func summary(_ totals: [Double], detect: [Double] = []) -> TimingSummary {
        TimingSummary(frames: totals.count,
                      detectP50: percentile(detect, 0.5), detectP95: percentile(detect, 0.95),
                      totalP50: percentile(totals, 0.5), totalP95: percentile(totals, 0.95))
    }

    /// Round to one decimal for display; the raw number stays in the buffer.
    public static func milliseconds(_ value: Double) -> Double { (value * 10).rounded() / 10 }
}
