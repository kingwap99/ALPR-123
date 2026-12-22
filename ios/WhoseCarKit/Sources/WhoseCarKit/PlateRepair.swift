// 混淆修補（規格 §5）：只在「讓字串變成合法型別」時改字，而且要留下痕跡。
//
// Measured justification: probe2 read the new motorcycle plate `A-123456` as
// `AI23456` (tools/out/m0_probe2.json, section 1) — a classic `1 -> I` swap that lands
// in a digit slot, i.e. exactly the case the layout check can prove wrong and the table
// can undo deterministically.  Apple Vision's own confidence cannot: it reports 1.00
// while wrong (docs/IOS_APP_SPEC.zh-TW.md §4).
import Foundation

/// One substitution the repair engine applied, kept for the audit trail (spec §5:
/// `raw_text` / `repaired_from` must stay visible in the record UI).
public struct PlateRepair: Equatable, Hashable, Sendable {
    public let index: Int
    public let from: Character
    public let to: Character
    public let rule: String

    public init(index: Int, from: Character, to: Character, rule: String) {
        self.index = index
        self.from = from
        self.to = to
        self.rule = rule
    }

    public var description: String { "[\(index)] \(from)->\(to) (\(rule))" }
}

// `Character` is not Codable, and the repair trace is stored as JSON text in
// events.repair_from, so encode single characters as strings.
extension PlateRepair: Codable {
    private enum CodingKeys: String, CodingKey { case index, from, to, rule }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fromString = try container.decode(String.self, forKey: .from)
        let toString = try container.decode(String.self, forKey: .to)
        guard let fromChar = fromString.first, let toChar = toString.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                   debugDescription: "empty repair character"))
        }
        self.index = try container.decode(Int.self, forKey: .index)
        self.from = fromChar
        self.to = toChar
        self.rule = try container.decode(String.self, forKey: .rule)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(String(from), forKey: .from)
        try container.encode(String(to), forKey: .to)
        try container.encode(rule, forKey: .rule)
    }
}

public enum PlateRepairTable {
    /// Confusion pairs, most reliable first (spec §5).  Both directions are used.
    public static let rules: [(a: Character, b: Character, name: String)] = [
        ("I", "1", "I↔1"),
        ("O", "0", "O↔0"),
        ("Z", "2", "Z↔2"),
        ("S", "5", "S↔5"),
        ("B", "8", "B↔8"),
        ("G", "6", "G↔6"),
        ("2", "3", "2↔3"),
        ("3", "4", "3↔4"),
    ]

    /// Hard cap on substitutions per read.  More than this and the string is a bad OCR
    /// crop, not a plate with two confusable characters — repairing it would invent data.
    public static let maxRepairs = 2

    /// Slot-class corrections, applied *before* the capped ambiguity search and not
    /// counted against `maxRepairs`.
    ///
    /// These carry no ambiguity: `I`/`O` were never issued, so a letter sitting in a digit
    /// slot can only be `1`/`0` — the layout proves it.  Measured need: Apple Vision reads
    /// `ADF1101` as `ADFIIOI`, i.e. four certain fixes in one 7-character read
    /// (`swift run vision-probe`, spec §4.1).  With only `maxRepairs` available that plate
    /// was thrown away even though every substitution was forced.
    public static let classFixes: [(from: Character, to: Character, name: String)] = [
        ("I", "1", "欄位級別 I→1"),
        ("O", "0", "欄位級別 O→0"),
    ]

    /// The forced replacement for one character in one slot, if any.  Only digit slots are
    /// forced: a `1` in a letter slot could be `I` (illegal) or a misread letter, which is
    /// an ambiguity, not a certainty.
    public static func classFix(for ch: Character, slot: PlateSlot) -> (to: Character, rule: String)? {
        guard slot == .digit else { return nil }
        guard let fix = classFixes.first(where: { $0.from == ch }) else { return nil }
        return (fix.to, fix.name)
    }

    /// Apply every forced correction for `kind`, in index order (deterministic).
    static func applyClassFixes(_ chars: [Character], kind: PlateKind) -> (chars: [Character], repairs: [PlateRepair]) {
        var fixed = chars
        var repairs: [PlateRepair] = []
        for (i, slot) in kind.slots.enumerated() where i < fixed.count {
            if let fix = classFix(for: fixed[i], slot: slot) {
                repairs.append(PlateRepair(index: i, from: fixed[i], to: fix.to, rule: fix.rule))
                fixed[i] = fix.to
            }
        }
        return (fixed, repairs)
    }

    /// Ordered fix candidates for one character in one slot, lowest priority number first.
    public static func candidates(for ch: Character, slot: PlateSlot) -> [(to: Character, rule: String, priority: Int)] {
        var out: [(Character, String, Int)] = []
        var seen = Set<Character>()
        for (i, rule) in rules.enumerated() {
            for (from, to) in [(rule.a, rule.b), (rule.b, rule.a)] where from == ch {
                guard !seen.contains(to) else { continue }
                let ok: Bool
                switch slot {
                case .letter: ok = PlateCharset.allowedLetters.contains(to)
                case .digit:  ok = PlateCharset.allowedDigits.contains(to)
                }
                if ok {
                    seen.insert(to)
                    out.append((to, rule.name, i))
                }
            }
        }
        return out
    }

    /// Digit 4 is legal (see PlateKind.excludesDigitFour) but the font spec says it is
    /// avoided, so when two repairs are otherwise tied, prefer the reading with fewer 4s.
    static func fourPenalty(_ s: String) -> Int { s.filter { $0 == "4" }.count }
}

/// The result of putting one OCR string through grammar + repair.
public struct PlateReading: Equatable, Sendable {
    public enum Status: String, Sendable {
        case legal              // already a valid plate, nothing touched
        case repaired           // valid only after substitutions
        case rejectedLayout     // no P0 layout fits any repair within the cap
    }

    public let rawText: String
    public let normalized: String
    public let status: Status
    public let kind: PlateKind?
    /// Hyphenated for display and storage, e.g. `ABC-1234`.
    public let plate: String?
    public let repairs: [PlateRepair]
    /// 0...1 for the *final* string (see `PlateGrammar.grammarScore`).
    public let grammarScore: Double
    /// Grammar score of the untouched OCR output; the gap between the two is what a
    /// reviewer should look at before trusting a repaired plate.
    public let rawGrammarScore: Double

    public var isAccepted: Bool { kind != nil && plate != nil }
}

public enum PlateReader {
    /// Evaluate one OCR string.  Deterministic: same input, same repair, every time.
    public static func evaluate(raw: String) -> PlateReading {
        let normalized = PlateGrammar.normalize(raw)
        let rawScore = PlateGrammar.grammarScore(of: normalized)

        if let kind = PlateGrammar.layout(of: normalized),
           PlateGrammar.violations(of: normalized, kind: kind).isEmpty {
            return PlateReading(rawText: raw, normalized: normalized, status: .legal, kind: kind,
                                plate: PlateGrammar.display(normalized, kind: kind), repairs: [],
                                grammarScore: 1.0, rawGrammarScore: rawScore)
        }

        if let best = bestRepair(of: normalized) {
            return PlateReading(rawText: raw, normalized: normalized, status: .repaired, kind: best.kind,
                                plate: PlateGrammar.display(String(best.chars), kind: best.kind),
                                repairs: best.repairs, grammarScore: 1.0, rawGrammarScore: rawScore)
        }

        return PlateReading(rawText: raw, normalized: normalized, status: .rejectedLayout, kind: nil,
                            plate: nil, repairs: [], grammarScore: rawScore, rawGrammarScore: rawScore)
    }

    /// Try every length-compatible layout and return the cheapest legal result.
    static func bestRepair(of normalized: String) -> Candidate? {
        let chars = Array(normalized)
        var best: Candidate?

        for kind in PlateKind.searchOrder where chars.count == kind.length {
            // Tier 1: forced slot-class corrections (`I`/`O` in a digit slot).  These do
            // not consume `maxRepairs`, so a plate that needs four of them — the measured
            // `ADFIIOI` case — still gets read.
            let stage = PlateRepairTable.applyClassFixes(chars, kind: kind)
            let base = stage.chars
            var problems: [Int] = []
            for (i, (ch, slot)) in zip(base, kind.slots).enumerated() {
                let allowed: [Character] = slot == .letter
                    ? PlateCharset.allowedLetters(for: kind)
                    : PlateCharset.allowedDigits(for: kind)
                if !allowed.contains(ch) { problems.append(i) }
            }
            if problems.isEmpty {
                // Legal after the forced tier alone; nothing ambiguous was invented.
                let candidate = Candidate(kind: kind, chars: base, repairs: stage.repairs, ambiguityCount: 0)
                if best == nil || candidate < best! { best = candidate }
                continue
            }
            // Slot-class mismatch (a letter in a digit slot) is already covered above,
            // by `applyClassFixes`; anything left here is a genuine confusion pair.
            guard !problems.isEmpty, problems.count <= PlateRepairTable.maxRepairs else { continue }

            let optionLists = problems.map { i -> [(to: Character, rule: String, priority: Int)] in
                PlateRepairTable.candidates(for: base[i], slot: kind.slots[i])
            }
            guard optionLists.allSatisfy({ !$0.isEmpty }) else { continue }

            for combo in combinations(optionLists) {
                var fixed = base
                var repairs = stage.repairs
                for (pos, option) in zip(problems, combo) {
                    fixed[pos] = option.to
                    repairs.append(PlateRepair(index: pos, from: base[pos], to: option.to, rule: option.rule))
                }
                let candidate = Candidate(kind: kind, chars: fixed, repairs: repairs, ambiguityCount: combo.count)
                if best == nil || candidate < best! { best = candidate }
            }
        }
        return best
    }

    /// A repaired string plus the audit trail, ranked best-first.
    struct Candidate: Comparable {
        var kind: PlateKind
        var chars: [Character]
        var repairs: [PlateRepair]
        /// How many of `repairs` came from the ambiguity table.  Forced slot-class fixes are
        /// excluded: the layout proves those, so they must not out-rank a cleaner read.
        var ambiguityCount: Int

        /// Sum of rule priorities: lower means the substitutions came from more reliable
        /// rules (`I↔1` before `3↔4`).  Recomputed from the repairs so ranking never
        /// depends on the order the search visited.
        var ruleCost: Int {
            repairs.reduce(0) { sum, repair in
                // Forced slot-class fixes cost nothing: they are proven by the layout, and a
                // read needing four of them must still beat a read that guessed instead.
                if PlateRepairTable.classFixes.contains(where: { $0.name == repair.rule }) {
                    return sum
                }
                return sum + (PlateRepairTable.rules.firstIndex(where: { $0.name == repair.rule }) ?? 99)
            }
        }

        static func < (lhs: Candidate, rhs: Candidate) -> Bool {
            if lhs.ambiguityCount != rhs.ambiguityCount { return lhs.ambiguityCount < rhs.ambiguityCount }
            if lhs.repairs.count != rhs.repairs.count { return lhs.repairs.count < rhs.repairs.count }
            if lhs.ruleCost != rhs.ruleCost { return lhs.ruleCost < rhs.ruleCost }
            let lf = PlateRepairTable.fourPenalty(String(lhs.chars))
            let rf = PlateRepairTable.fourPenalty(String(rhs.chars))
            if lf != rf { return lf < rf }
            return String(lhs.chars) < String(rhs.chars)
        }
    }

    /// Cartesian product, generated in a stable order (last list varies fastest).
    private static func combinations<T>(_ lists: [[T]]) -> [[T]] {
        var acc: [[T]] = [[]]
        for list in lists.reversed() {
            var next: [[T]] = []
            for head in list {
                for tail in acc { next.append([head] + tail) }
            }
            acc = next
        }
        return acc
    }
}

/// Repair-trace (de)serialisation for `events.repair_from`.  Kept here so the audit trail
/// format cannot drift between the writer and the record UI.
public enum RepairTrace {
    public static func encode(_ repairs: [PlateRepair]) -> String? {
        guard !repairs.isEmpty else { return nil }
        guard let data = try? JSONEncoder().encode(repairs),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    public static func decode(_ text: String?) -> [PlateRepair] {
        guard let text, let data = text.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([PlateRepair].self, from: data)) ?? []
    }
}
