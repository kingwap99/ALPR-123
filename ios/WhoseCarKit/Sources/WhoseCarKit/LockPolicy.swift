// 自動快門狀態機（規格 §6.4，建議方案 (3)）。
//
// Pure state machine on purpose: the camera layer feeds observations, this decides when a
// read becomes a stored record.  "When does it count as one event?" then has a test
// instead of an opinion (spec §6.4 points 1–3: state machine, per-plate cooldown, and a
// manual shutter that skips the vote).
import Foundation

/// One candidate read for a single plate box, plus the frames behind it.
public struct PlateObservation: Equatable, Sendable {
    public var reading: PlateReading
    /// The frame this observation came from.
    public var frame: FrameEvidence
    /// Every frame accumulated for this box, including `frame`; feeds the vote and the
    /// agreement term in `ConfidenceFuser`.
    public var history: [FrameEvidence]

    public init(reading: PlateReading, frame: FrameEvidence, history: [FrameEvidence]? = nil) {
        self.reading = reading
        self.frame = frame
        self.history = history ?? [frame]
    }

    public var plate: String? { reading.plate }
}

public enum ScanPhase: Equatable, Sendable {
    /// No usable box at all.
    case searching
    /// A box exists but is too small / blurry / low-confidence to read from.
    case aligning(reason: AlignReason)
    /// Collecting votes: accepted / needed.
    case reading(accepted: Int, needed: Int)

    public enum AlignReason: String, Sendable {
        case tooSmall, tooBlurry, lowConfidence
    }
}

public enum LockEvent: Equatable, Sendable {
    /// Store this plate.  `revocableUntil` drives the "5 秒內可撤銷" affordance (spec §6.4).
    case locked(plate: String, kind: PlateKind?, confidence: FusedConfidence, revocableUntil: TimeInterval)
    /// Same plate inside the cooldown window: shown on screen, not stored again.
    case suppressed(plate: String, retryAt: TimeInterval)
}

/// Vote window + per-plate cooldown.  Defaults follow spec §6.4 (2/3 within 700 ms,
/// 30 s cooldown); every knob is settable because the field sweep has to retune them.
public struct LockPolicy: Equatable, Sendable {
    public var votesNeeded: Int = 2
    /// Votes must fall inside this window to count.
    public var voteWindow: TimeInterval = 0.70
    /// The same plate will not be stored twice within this span — mirrors the server's
    /// `dedupe_seconds`, which exists so one car cannot write ten rows.
    public var cooldown: TimeInterval = 30
    /// How long a lock stays user-revocable.
    public var revokeWindow: TimeInterval = 5
    /// Vote buckets older than this are dropped.
    public var staleAfter: TimeInterval = 1.5
    public var tuning: ScanTuning = ScanTuning()

    public init() {}
}

public struct LockStateMachine: Sendable {
    public var policy: LockPolicy

    private struct Vote: Equatable { var confidence: Double; var at: TimeInterval }

    private var votes: [String: [Vote]] = [:]
    private var lastLockedAt: [String: TimeInterval] = [:]
    /// Frames that produced any read for a plate; denominator of the agreement term.
    private var framesSeen: [String: Int] = [:]
    public private(set) var phase: ScanPhase = .searching

    public init(policy: LockPolicy = LockPolicy()) {
        self.policy = policy
    }

    /// Feed one observation; returns an event only when something should be stored.
    public mutating func observe(_ observation: PlateObservation, at now: TimeInterval) -> LockEvent? {
        guard let plate = observation.plate, let kind = observation.reading.kind else {
            phase = .searching
            return nil
        }
        prune(olderThan: now - policy.staleAfter)
        framesSeen[plate, default: 0] += 1

        // Gate 1 — working distance.  probe2 saw the detector stop emitting boxes below
        // ~120px entirely, so no amount of OCR can rescue those frames (spec §6.1).
        guard observation.frame.boxWidthPx >= policy.tuning.minPlateWidthPx else {
            phase = .aligning(reason: .tooSmall)
            return nil
        }
        // Gate 2 — focus.  In handheld mode this, not the model, is the #1 risk (spec §12.2).
        guard observation.frame.sharpness >= policy.tuning.minSharpness else {
            phase = .aligning(reason: .tooBlurry)
            return nil
        }

        let fused = ConfidenceFuser.fuse(plate: observation.reading, evidence: observation.history,
                                         framesObserved: framesSeen[plate] ?? 1, tuning: policy.tuning)
        guard fused.fused >= policy.tuning.minAutoLockConfidence else {
            phase = .aligning(reason: .lowConfidence)
            return nil
        }

        if let since = lastLockedAt[plate], policy.cooldown > 0, now - since < policy.cooldown {
            phase = .searching
            return .suppressed(plate: plate, retryAt: since + policy.cooldown)
        }

        var bucket = (votes[plate] ?? []).filter { now - $0.at <= policy.voteWindow }
        bucket.append(Vote(confidence: fused.fused, at: now))
        votes[plate] = bucket
        let accepted = bucket.count

        guard accepted >= policy.votesNeeded else {
            phase = .reading(accepted: accepted, needed: policy.votesNeeded)
            return nil
        }

        lastLockedAt[plate] = now
        votes[plate] = nil
        framesSeen[plate] = 0
        phase = .searching
        return .locked(plate: plate, kind: kind, confidence: fused, revocableUntil: now + policy.revokeWindow)
    }

    /// Manual shutter: skip the vote entirely (spec §6.4 point 3 keeps a physical shutter
    /// for low light, moving cars, and the "I pressed it so it counts" case).
    public mutating func forceLock(_ observation: PlateObservation, at now: TimeInterval) -> LockEvent? {
        guard let plate = observation.plate, let kind = observation.reading.kind else { return nil }
        let fused = ConfidenceFuser.fuse(plate: observation.reading, evidence: observation.history,
                                         framesObserved: max(observation.history.count, 1),
                                         tuning: policy.tuning)
        lastLockedAt[plate] = now
        votes[plate] = nil
        framesSeen[plate] = 0
        phase = .searching
        return .locked(plate: plate, kind: kind, confidence: fused, revocableUntil: now + policy.revokeWindow)
    }

    /// User undid the lock inside the revoke window: forget the cooldown so a re-scan works.
    public mutating func revoke(plate: String) {
        lastLockedAt.removeValue(forKey: plate)
        votes[plate] = nil
    }

    public mutating func reset() {
        votes.removeAll()
        framesSeen.removeAll()
        phase = .searching
    }

    /// Cooldown timestamps, exposed for tests and for a "when can I rescan" hint.
    public var cooldownUntil: [String: TimeInterval] {
        lastLockedAt.mapValues { $0 + policy.cooldown }
    }

    private mutating func prune(olderThan cutoff: TimeInterval) {
        for (plate, bucket) in votes {
            let kept = bucket.filter { $0.at >= cutoff }
            if kept.isEmpty { votes.removeValue(forKey: plate) } else { votes[plate] = kept }
        }
    }
}
