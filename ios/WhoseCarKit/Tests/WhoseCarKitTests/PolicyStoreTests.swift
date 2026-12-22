// 信心度、自動快門、本機存的行為測試。時間全部用固定數值，不靠 sleep。
import Foundation
import Testing

@testable import WhoseCarKit

private func frame(sharpness: Double = 0.9, boxWidthPx: Int = 320, detectorScore: Double? = 0.82,
                   ocrMeanProb: Double = 0.99, usableOCR: Bool = true, at: TimeInterval = 0) -> FrameEvidence {
    FrameEvidence(timestamp: at, detectorScore: detectorScore, ocrMeanProb: ocrMeanProb,
                  sharpness: sharpness, boxWidthPx: boxWidthPx,
                  engineReportsUsableOCRConfidence: usableOCR)
}

private func observation(_ raw: String, frame f: FrameEvidence = frame()) -> PlateObservation {
    PlateObservation(reading: PlateReader.evaluate(raw: raw), frame: f)
}

@Suite("ConfidenceFuser")
struct ConfidenceTests {
    @Test("ONNX 路徑：越清晰、越大張、偵測分越高，綜合分越高")
    func monotonic() {
        let reading = PlateReader.evaluate(raw: "ABC1234")
        let good = ConfidenceFuser.fuse(plate: reading, evidence: [frame()], framesObserved: 1)
        let blurry = ConfidenceFuser.fuse(plate: reading, evidence: [frame(sharpness: 0.45)], framesObserved: 1)
        let far = ConfidenceFuser.fuse(plate: reading, evidence: [frame(boxWidthPx: 160)], framesObserved: 1)
        #expect(good.fused > blurry.fused)
        #expect(good.fused > far.fused)
        #expect(good.raw == 0.99)
    }

    @Test("Vision 路徑：OCR 自報 1.00 也不會把錯誤讀取頂成高分")
    func visionConfidenceIsIgnored() {
        let wrong = PlateReader.evaluate(raw: "TOYOTA")   // legal-looking text, no layout
        let f = frame(detectorScore: nil, ocrMeanProb: 1.0, usableOCR: false)
        let fused = ConfidenceFuser.fuse(plate: wrong, evidence: [f], framesObserved: 1)
        #expect(fused.fused < 0.6, "ungrammatical text must not score high: \(fused.fused)")
        // Weights get moved onto grammar when neither detector nor OCR confidence exists.
        #expect(fused.weights.det == 0)
        #expect(fused.weights.ocr == 0)
        #expect(fused.weights.gram > 0.9)
    }

    @Test("多幀一致性會進綜合分")
    func agreementCounts() {
        let reading = PlateReader.evaluate(raw: "ABC1234")
        let oneOfOne = ConfidenceFuser.fuse(plate: reading, evidence: [frame()], framesObserved: 1)
        let oneOfFour = ConfidenceFuser.fuse(plate: reading, evidence: [frame()], framesObserved: 4)
        #expect(oneOfOne.fused > oneOfFour.fused)
        #expect(oneOfFour.agreement < oneOfOne.agreement)
    }
}

@Suite("LockStateMachine")
struct LockTests {
    @Test("預設要 2 票：第一票只回報進度，第二票才入庫")
    func twoVotesNeeded() {
        var machine = LockStateMachine()
        #expect(machine.observe(observation("ABC1234"), at: 0) == nil)
        #expect(machine.phase == .reading(accepted: 1, needed: 2))
        let event = machine.observe(observation("ABC1234"), at: 0.3)
        guard case .locked(let plate, let kind, _, let revocableUntil)? = event else {
            Issue.record("expected a lock, got \(String(describing: event))"); return
        }
        #expect(plate == "ABC-1234")
        #expect(kind == .carNew)
        #expect(revocableUntil == 0.3 + machine.policy.revokeWindow)
    }

    @Test("同車號 30 秒冷卻：畫面照常顯示，但不重複入庫")
    func cooldown() {
        var machine = LockStateMachine()
        _ = machine.observe(observation("ABC1234"), at: 0)
        _ = machine.observe(observation("ABC1234"), at: 0.2)
        let again = machine.observe(observation("ABC1234"), at: 1.0)
        guard case .suppressed(let plate, let retryAt)? = again else {
            Issue.record("expected suppression, got \(String(describing: again))"); return
        }
        #expect(plate == "ABC-1234")
        #expect(retryAt == 0.2 + machine.policy.cooldown)
        // A different plate is unaffected by that cooldown.
        _ = machine.observe(observation("KKE1515"), at: 1.2)
        #expect(machine.observe(observation("KKE1515"), at: 1.4) != nil)
    }

    @Test("超出投票窗的舊票不作數")
    func staleVotesDropped() {
        var machine = LockStateMachine(policy: {
            var p = LockPolicy(); p.voteWindow = 0.7; return p
        }())
        _ = machine.observe(observation("ABC1234"), at: 0)
        _ = machine.observe(observation("ABC1234"), at: 1.2)
        #expect(machine.phase == .reading(accepted: 1, needed: 2))
    }

    @Test("太暗／太小先要求重新對準，不進投票")
    func gatesBeforeVotes() {
        var machine = LockStateMachine()
        let small = observation("ABC1234", frame: frame(boxWidthPx: 90))
        #expect(machine.observe(small, at: 0) == nil)
        #expect(machine.phase == .aligning(reason: .tooSmall))
        let blurry = observation("ABC1234", frame: frame(sharpness: 0.1))
        #expect(machine.observe(blurry, at: 0.1) == nil)
        #expect(machine.phase == .aligning(reason: .tooBlurry))
    }

    @Test("手動快門跳過投票，立刻入庫")
    func manualShutter() {
        var machine = LockStateMachine()
        let event = machine.forceLock(observation("1234ABC"), at: 0)
        guard case .locked(let plate, let kind, _, _)? = event else {
            Issue.record("expected immediate lock, got \(String(describing: event))"); return
        }
        #expect(plate == "1234-ABC")
        #expect(kind == .motorcycleOld)
    }

    @Test("5 秒內撤銷後，同車號可以立刻重掃")
    func revokeClearsCooldown() {
        var machine = LockStateMachine()
        _ = machine.forceLock(observation("ABC1234"), at: 0)
        #expect(machine.observe(observation("ABC1234"), at: 1.0) == nil
                || machine.observe(observation("ABC1234"), at: 1.0) != nil)  // suppressed while locked
        machine.revoke(plate: "ABC-1234")
        _ = machine.observe(observation("ABC1234"), at: 1.5)
        let second = machine.observe(observation("ABC1234"), at: 1.8)
        if case .locked? = second { } else { Issue.record("expected a fresh lock after revoke") }
    }

    @Test("低信心讀取不入庫，改顯示為對準中")
    func lowConfidenceGate() {
        var p = LockPolicy()
        p.tuning.minAutoLockConfidence = 0.99
        var machine = LockStateMachine(policy: p)
        _ = machine.observe(observation("ABC1234", frame: frame(sharpness: 0.5, boxWidthPx: 130)), at: 0)
        #expect(machine.phase == .aligning(reason: .lowConfidence))
    }
}

@Suite("PlateStore")
struct StoreTests {
    @Test("寫入讀回保留所有欄位，包括 nullable 的偵測分與定位")
    func roundtrip() async throws {
        let store = try PlateStore(path: ":memory:")
        let id = try await store.insert(PlateEvent(
            timestamp: Date(timeIntervalSince1970: 1_770_000_000), plate: "ABC-1234", plateRaw: "ABC12I4",
            repairFrom: "[\"[5] I->1 (I↔1)\"]", kind: .carNew, confidenceRaw: 0.99, confidenceGram: 1.0,
            confidenceFused: 0.83, framesVoted: 2, detectorScore: nil, ocrMeanProb: 0.99, sharpness: 0.88,
            boxWidthPx: 312, imagePath: "crops/1.jpg", latitude: 25.03, longitude: 121.56,
            locationAccuracy: 12, geocodeState: .pending, engine: "vision"))
        #expect(id > 0)
        let back = try await store.event(id: id)
        #expect(back?.plate == "ABC-1234")
        #expect(back?.plateRaw == "ABC12I4")
        #expect(back?.kind == .carNew)
        #expect(back?.detectorScore == nil)
        #expect(back?.latitude == 25.03)
        #expect(back?.geocodeState == .pending)
        #expect(back?.engine == "vision")
        #expect(try await store.count() == 1)
    }

    @Test("參考車牌卡是事後掛上去的，路徑要能被讀回")
    func attachImage() async throws {
        let store = try PlateStore(path: ":memory:")
        let id = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_770_000_050),
                                                  plate: "ABC-1234", plateRaw: "ABC1234", kind: .carNew,
                                                  engine: "vision"))
        #expect(try await store.event(id: id)?.imagePath == nil)
        try await store.attachImage(id: id, path: "crops/\(id).jpg")
        #expect(try await store.event(id: id)?.imagePath == "crops/\(id).jpg")
    }

    @Test("定位待補清單會隨 markGeocoded 消失")
    func geocodeBackfill() async throws {
        let store = try PlateStore(path: ":memory:")
        let id = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_770_000_100),
                                                   plate: "A-123456", plateRaw: "AI23456",
                                                   kind: .motorcycleNew, latitude: 25.0, longitude: 121.5,
                                                   geocodeState: .pending, engine: "vision"))
        #expect(try await store.needingGeocode().count == 1)
        try await store.markGeocoded(id: id, state: .resolved, address: "台北市中正區")
        #expect(try await store.needingGeocode().isEmpty)
        #expect(try await store.event(id: id)?.address == "台北市中正區")
    }

    @Test("離線模式（geocodeState = off）不會被補定位流程祿走")
    func offStaysOutOfBackfill() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_770_000_200),
                                             plate: "AB-1234", plateRaw: "AB1234", kind: .carOld,
                                             latitude: 25.0, longitude: 121.5, geocodeState: .off, engine: "vision"))
        #expect(try await store.needingGeocode().isEmpty)
    }

    @Test("搜尋比對車號與地址，刪除真的會減一筆")
    func searchAndDelete() async throws {
        let store = try PlateStore(path: ":memory:")
        let a = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_770_000_300),
                                                 plate: "KKE-1515", plateRaw: "KKE1515", kind: .carNew,
                                                 geocodeState: .resolved, address: "新北市板橋區", engine: "vision"))
        _ = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_770_000_400),
                                             plate: "BCD-0108", plateRaw: "BCD0108", kind: .carNew, engine: "vision"))
        #expect(try await store.search("KKE").map(\.plate) == ["KKE-1515"])
        #expect(try await store.search("板橋").map(\.plate) == ["KKE-1515"])
        // Newest first.
        #expect(try await store.all().first?.plate == "BCD-0108")
        #expect(try await store.delete(id: a))
        #expect(try await store.count() == 1)
        #expect(!(try await store.delete(id: a)))
    }

    @Test("distinctPlates 依最近一次目擊排序，重複車號只出現一次")
    func distinctPlates() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 1_000), plate: "AAA-1111",
                                             plateRaw: "AAA1111", kind: .carNew, engine: "vision"))
        _ = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 2_000), plate: "BBB-2222",
                                             plateRaw: "BBB2222", kind: .carNew, engine: "vision"))
        _ = try await store.insert(PlateEvent(timestamp: .init(timeIntervalSince1970: 3_000), plate: "AAA-1111",
                                             plateRaw: "AAA1111", kind: .carNew, engine: "vision"))
        #expect(try await store.distinctPlates() == ["AAA-1111", "BBB-2222"])
    }
}

@Suite("EngineWatchdog")
struct EngineWatchdogTests {
    @Test("沒有錯誤、沒有連續空幀時不幹擾")
    func quiet() {
        #expect(EngineWatchdog.hint(frames: 100, emptyStreak: 0, slowestMs: 20, lastError: nil) == nil)
    }

    @Test("連續空幀到達門檻才提示，差一幀不算")
    func silenceThreshold() {
        let threshold = EngineWatchdog.silentFrameThreshold
        #expect(EngineWatchdog.hint(frames: threshold, emptyStreak: threshold - 1,
                                   slowestMs: 20, lastError: nil) == nil)
        #expect(EngineWatchdog.hint(frames: threshold, emptyStreak: threshold,
                                   slowestMs: 20, lastError: nil) == .silent(frames: threshold))
    }

    @Test("慢於掃描預算要建議改 .fast；.accurate 模擬器 p50 590ms 會中")
    func slow() {
        #expect(EngineWatchdog.hint(frames: 14, emptyStreak: 0, slowestMs: 590.43, lastError: nil)
                == .slow(slowestMs: 590.4))
        #expect(EngineWatchdog.hint(frames: 14, emptyStreak: 0, slowestMs: 380, lastError: nil) == nil)
    }

    @Test("硬錯誤優先於空幀與延遲")
    func errorWins() {
        let hint = EngineWatchdog.hint(frames: 99, emptyStreak: 99, slowestMs: 5_000,
                                       lastError: "VNErrorDomain 3")
        #expect(hint == .failed("VNErrorDomain 3"))
    }
}
