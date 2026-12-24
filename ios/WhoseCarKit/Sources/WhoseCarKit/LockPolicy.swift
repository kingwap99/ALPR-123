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
    /// Merge votes for plates that differ by at most this many characters (same length only).
    /// 1 is not theoretical: replaying the user's `IMG_8335.MOV` through the shipped gates locked
    /// **both** `MQB-9003` and `HQB-9003`, because one frame's `M` came back as `H` and those two
    /// frames voted in their own bucket.  Two records for one car, one of them wrong.
    /// Clustered votes let the majority string win instead (spec §9 "多數決").
    public var mergeDistance: Int = 1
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

    /// A vote carries the string it came from, so a cluster can be resolved by majority instead
    /// of by whichever misread happened to arrive first.
    private struct Vote: Equatable { var confidence: Double; var at: TimeInterval; var plate: String }

    private var votes: [String: [Vote]] = [:]
    private var lastLockedAt: [String: TimeInterval] = [:]
    /// Frames that produced any read for a plate; denominator of the agreement term.
    private var framesSeen: [String: Int] = [:]
    public private(set) var phase: ScanPhase = .searching

    public init(policy: LockPolicy = LockPolicy()) {
        self.policy = policy
    }

    /// Which bucket this plate's vote belongs in: its own, or an existing cluster it is within
    /// `mergeDistance` of — including a cluster that just locked and is in cooldown, so the frame
    /// after a lock reports the *stored* plate rather than its own near-miss spelling.
    /// Nearest match wins; equal lengths only, which is what makes `A12-3456` and `ABC-1234`
    /// different cars rather than one car with a noisy read.
    private func clusterKey(for plate: String, now: TimeInterval) -> String? {
        guard policy.mergeDistance > 0 else { return nil }
        // Rank by distance first, then by "already locked" over "still collecting votes": a locked
        // plate is ground truth, and two candidates at the same distance must not be decided by
        // dictionary iteration order (which is not stable).
        var best: (key: String, distance: Int, locked: Bool)?
        func consider(_ key: String) {
            guard let distance = PlateDistance.hamming(key, plate), distance <= policy.mergeDistance,
                  distance > 0 else { return }
            let locked = lastLockedAt.keys.contains(key)
            if best == nil || distance < best!.distance
                || (distance == best!.distance && locked && !best!.locked) {
                best = (key, distance, locked)
            }
        }
        for key in votes.keys where votes[key]?.isEmpty == false { consider(key) }
        for (key, at) in lastLockedAt
        where policy.cooldown <= 0 || now - at < policy.cooldown { consider(key) }
        return best?.key
    }

    /// The string that won the bucket: most votes, then highest summed confidence, then most recent.
    /// Tested through `observe`, because a bucket is only meaningful as part of a vote.
    private static func pluralityPlate(in bucket: [Vote], fallback: String) -> String {
        var counted: [String: (votes: Int, confidence: Double, last: TimeInterval)] = [:]
        for vote in bucket {
            var entry = counted[vote.plate] ?? (0, 0, 0)
            entry.votes += 1
            entry.confidence += vote.confidence
            entry.last = max(entry.last, vote.at)
            counted[vote.plate] = entry
        }
        return counted.max { lhs, rhs in
            if lhs.value.votes != rhs.value.votes { return lhs.value.votes < rhs.value.votes }
            if lhs.value.confidence != rhs.value.confidence { return lhs.value.confidence < rhs.value.confidence }
            return lhs.value.last < rhs.value.last
        }?.key ?? fallback
    }

    /// Feed one observation; returns an event only when something should be stored.
    public mutating func observe(_ observation: PlateObservation, at now: TimeInterval) -> LockEvent? {
        guard let plate = observation.plate, let kind = observation.reading.kind else {
            phase = .searching
            return nil
        }
        prune(olderThan: now - policy.staleAfter)
        // Everything below is per *cluster*, not per spelling.
        let key = clusterKey(for: plate, now: now) ?? plate
        framesSeen[key, default: 0] += 1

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
                                         framesObserved: framesSeen[key] ?? 1, tuning: policy.tuning)
        guard fused.fused >= policy.tuning.minAutoLockConfidence else {
            phase = .aligning(reason: .lowConfidence)
            return nil
        }

        if let since = lastLockedAt[key], policy.cooldown > 0, now - since < policy.cooldown {
            phase = .searching
            return .suppressed(plate: key, retryAt: since + policy.cooldown)
        }

        var bucket = (votes[key] ?? []).filter { now - $0.at <= policy.voteWindow }
        bucket.append(Vote(confidence: fused.fused, at: now, plate: plate))
        votes[key] = bucket
        let accepted = bucket.count

        guard accepted >= policy.votesNeeded else {
            phase = .reading(accepted: accepted, needed: policy.votesNeeded)
            return nil
        }

        let winner = Self.pluralityPlate(in: bucket, fallback: plate)
        // Clustering is single-linkage, and single-linkage chains: `MQB-9003` locked, then a frame
        // reads `HAB-9003` (distance 2, so it starts its own bucket), then `HQB-9003` merges into
        // *that* bucket (distance 1) and locks — a second record for the same car.  Measured on
        // `IMG_8335.MOV`.  So the winner is checked against every plate locked inside the cooldown
        // window as well, not only against its own bucket's key.  Trade-off, stated plainly: two
        // genuinely different cars whose plates differ by one character inside 30 s will be treated
        // as the same car; set `mergeDistance` to 0 to turn both rules off.
        if let near = lockedNear(winner, now: now) {
            phase = .searching
            return .suppressed(plate: near, retryAt: lastLockedAt[near]! + policy.cooldown)
        }
        lastLockedAt[key] = now
        votes[key] = nil
        framesSeen[key] = 0
        phase = .searching
        return .locked(plate: winner, kind: kind, confidence: fused, revocableUntil: now + policy.revokeWindow)
    }

    /// A plate locked inside the cooldown window that is within `mergeDistance` of `plate`, other
    /// than `plate` itself.
    private func lockedNear(_ plate: String, now: TimeInterval) -> String? {
        guard policy.mergeDistance > 0 else { return nil }
        var best: (key: String, distance: Int)?
        for (key, at) in lastLockedAt {
            guard key != plate, policy.cooldown <= 0 || now - at < policy.cooldown,
                  let distance = PlateDistance.hamming(key, plate),
                  distance <= policy.mergeDistance else { continue }
            if best == nil || distance < best!.distance { best = (key, distance) }
        }
        return best?.key
    }

    /// Manual shutter: skip the vote entirely (spec §6.4 point 3 keeps a physical shutter
    /// for low light, moving cars, and the "I pressed it so it counts" case).
    public mutating func forceLock(_ observation: PlateObservation, at now: TimeInterval) -> LockEvent? {
        guard let plate = observation.plate, let kind = observation.reading.kind else { return nil }
        let fused = ConfidenceFuser.fuse(plate: observation.reading, evidence: observation.history,
                                         framesObserved: max(observation.history.count, 1),
                                         tuning: policy.tuning)
        let key = clusterKey(for: plate, now: now) ?? plate
        lastLockedAt[key] = now
        votes[key] = nil
        framesSeen[key] = 0
        phase = .searching
        return .locked(plate: plate, kind: kind, confidence: fused, revocableUntil: now + policy.revokeWindow)
    }

    /// User undid the lock inside the revoke window: forget the cooldown so a re-scan works.
    public mutating func revoke(plate: String) {
        lastLockedAt.removeValue(forKey: plate)
        votes[plate] = nil
        // The cluster it belonged to, too, or the undo would be undone by the next near-miss read.
        if policy.mergeDistance > 0 {
            for key in lastLockedAt.keys
            where (PlateDistance.hamming(key, plate) ?? .max) <= policy.mergeDistance {
                lastLockedAt.removeValue(forKey: key)
                votes[key] = nil
            }
        }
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

/// How far apart two plate strings are, for the "same car, one noisy frame" decision.
public enum PlateDistance {
    /// Hamming distance for equal-length strings; `nil` when the lengths differ.
    ///
    /// Length mismatch is deliberately *not* a distance of 1: `A12-3456` (motorcycle, §3 P0) and
    /// `ABC-1234` (car) are two different vehicles that happen to share characters, and merging
    /// them would file a motorcycle under a car's record.  A read that short or long is already
    /// the *other* layout's business, so it should vote in its own bucket.
    public static func hamming(_ a: String, _ b: String) -> Int? {
        guard a.count == b.count else { return nil }
        var distance = 0
        for (left, right) in zip(a, b) where left != right { distance += 1 }
        return distance
    }
}
