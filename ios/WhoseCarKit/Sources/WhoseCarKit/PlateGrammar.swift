// 車牌文法（規格 §5）。四種 P0 型別 + 位置級白名單驗證。
//
// The point of this file is that a plate string is never "just text": a read either
// fits one of the issued Taiwanese layouts or it does not, and that check is what the
// app uses instead of Apple Vision's confidence (measured: Vision reports 1.00 while
// reading the plate wrong — docs/IOS_APP_SPEC.zh-TW.md §4).
import Foundation

/// Character class required at one position of a plate.
public enum PlateSlot: Equatable, Sendable {
    case letter
    case digit
}

/// Issued Taiwanese layouts in scope for P0 (spec §5, D-4 puts both motorcycle
/// formats in P0).
public enum PlateKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case carNew
    case carOld
    case motorcycleOld
    case motorcycleNew

    public var id: String { rawValue }

    /// Slot layout, left to right.
    public var slots: [PlateSlot] {
        switch self {
        case .carNew:         return [.letter, .letter, .letter, .digit, .digit, .digit, .digit]
        case .carOld:         return [.letter, .letter, .digit, .digit, .digit, .digit]
        case .motorcycleOld:  return [.digit, .digit, .digit, .digit, .letter, .letter, .letter]
        case .motorcycleNew:  return [.letter, .digit, .digit, .digit, .digit, .digit, .digit]
        }
    }

    public var length: Int { slots.count }

    /// Where the hyphen goes when showing the plate to a human.  Straight from spec §5:
    /// `ABC-1234`, `AB-1234`, `1234-ABC`, `A12-3456` (D-4 is the user's own example, so
    /// the new motorcycle plate splits after three characters, not after one).
    public var hyphenAfter: Int {
        switch self {
        case .carNew, .motorcycleNew: return 3
        case .carOld:                 return 2
        case .motorcycleOld:          return 4
        }
    }

    /// `I`/`O` were never issued on Taiwanese plates, so they are hard violations.
    ///
    /// `4` is *not* treated as a violation.  assets/fonts/README.md claims "the official
    /// new plate encoding does not use `I`, `O`, or `4`", but that file documents an
    /// unofficial font, and the claim contradicts this repo's own fixtures:
    /// `alpr_gate.py` validates with `^[A-Z]{2,3}[0-9]{4}$` (no 4 exclusion) and the
    /// sample plate used across examples/ and README.md is `AB1234` — which contains a 4.
    /// So digit 4 only acts as a tie-breaker inside `PlateRepairTable`, never as a reject.
    /// Flip this to true (and re-run the grammar tests) if the exclusion is ever confirmed.
    public var excludesDigitFour: Bool { false }

    public var label: String {
        switch self {
        case .carNew:         return "新式汽車"
        case .carOld:         return "舊式汽車"
        case .motorcycleOld:  return "機車（舊式）"
        case .motorcycleNew:  return "機車（新式）"
        }
    }

    public var example: String {
        switch self {
        case .carNew:         return "ABC-1234"
        case .carOld:         return "AB-1234"
        case .motorcycleOld:  return "1234-ABC"
        case .motorcycleNew:  return "A12-3456"
        }
    }

    /// Longest match first so a 7-slot layout cannot be shadowed by a 6-slot one.
    static let searchOrder: [PlateKind] = [.carNew, .motorcycleOld, .motorcycleNew, .carOld]
}

/// One forbidden character found at a specific position.
public struct PlateViolation: Equatable, Sendable {
    public let index: Int
    public let character: Character
    public let slot: PlateSlot
    public init(index: Int, character: Character, slot: PlateSlot) {
        self.index = index
        self.character = character
        self.slot = slot
    }
}

/// Allowed character sets.  Keeping them as ordered arrays (not Sets) keeps repair
/// enumeration deterministic across runs and devices.
public enum PlateCharset {
    /// Every uppercase Latin letter, before restrictions.
    public static let allLetters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    /// Letters actually issued on Taiwanese plates.
    public static let allowedLetters = allLetters.filter { $0 != "I" && $0 != "O" }
    public static let allDigits = Array("0123456789")
    public static let allowedDigits = allDigits.filter { $0 != "4" }

    public static func allowedLetters(for kind: PlateKind) -> [Character] { allowedLetters }
    public static func allowedDigits(for kind: PlateKind) -> [Character] {
        kind.excludesDigitFour ? allowedDigits : allDigits
    }
}

public enum PlateGrammar {
    /// Fold OCR output down to A–Z / 0–9: uppercase, drop separators, map fullwidth digits.
    /// The original string is always kept by the caller (`rawText`) so a repair can be audited.
    public static func normalize(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            // Fullwidth digits and letters show up when OCR runs over rendered text.
            if scalar.value >= 0xFF10 && scalar.value <= 0xFF19 {
                out.append(Character(UnicodeScalar(scalar.value - 0xFF10 + 0x30)!))
                continue
            }
            if scalar.value >= 0xFF21 && scalar.value <= 0xFF3A {
                out.append(Character(UnicodeScalar(scalar.value - 0xFF21 + 0x41)!))
                continue
            }
            if scalar.value >= 0xFF41 && scalar.value <= 0xFF5A {
                out.append(Character(UnicodeScalar(scalar.value - 0xFF41 + 0x41)!))
                continue
            }
            let ch = Character(scalar).uppercased().first ?? " "
            if ch >= "A" && ch <= "Z" || ch >= "0" && ch <= "9" {
                out.append(ch)
            }
        }
        return out
    }

    /// The layout a normalized string fits, ignoring the whitelist.  `nil` when the
    /// length matches nothing at all (that is a rejected read, not something to repair).
    public static func layout(of normalized: String) -> PlateKind? {
        let chars = Array(normalized)
        for kind in PlateKind.searchOrder where chars.count == kind.length {
            if zip(chars, kind.slots).allSatisfy(fitsSlot) { return kind }
        }
        return nil
    }

    /// Whitelist violations for a string that already fits `kind`'s slot shape.
    public static func violations(of normalized: String, kind: PlateKind) -> [PlateViolation] {
        let chars = Array(normalized)
        guard chars.count == kind.length else { return [] }
        var found: [PlateViolation] = []
        for (i, (ch, slot)) in zip(chars, kind.slots).enumerated() {
            switch slot {
            case .letter:
                if !PlateCharset.allowedLetters(for: kind).contains(ch) {
                    found.append(PlateViolation(index: i, character: ch, slot: slot))
                }
            case .digit:
                if !PlateCharset.allowedDigits(for: kind).contains(ch) {
                    found.append(PlateViolation(index: i, character: ch, slot: slot))
                }
            }
        }
        return found
    }

    private static func fitsSlot(_ pair: (Character, PlateSlot)) -> Bool {
        switch pair.1 {
        case .letter: return pair.0 >= "A" && pair.0 <= "Z"
        case .digit:  return pair.0 >= "0" && pair.0 <= "9"
        }
    }

    /// Insert the hyphen for display/storage (`ABC1234` -> `ABC-1234`).
    public static func display(_ normalized: String, kind: PlateKind) -> String {
        let chars = Array(normalized)
        guard normalized.count == kind.length, kind.hyphenAfter < chars.count else { return normalized }
        return String(chars[0..<kind.hyphenAfter]) + "-" + String(chars[kind.hyphenAfter...])
    }

    /// Canonical form for storage and lookup, `nil` when no P0 layout fits even after repair.
    /// Everything a human types goes through here before it is written (record correction,
    /// watched list), so a typo like `ADF-Il0l` cannot become a permanent row.
    public static func canonical(_ text: String) -> String? {
        PlateReader.evaluate(raw: text).plate
    }

    /// 0...1: how much of the string is legal for its layout.  Reported per read so the
    /// UI can show "grammar confidence" separately from model confidence (spec §9).
    public static func grammarScore(of normalized: String) -> Double {
        guard !normalized.isEmpty else { return 0 }
        if let kind = layout(of: normalized) {
            let bad = violations(of: normalized, kind: kind).count
            return 1.0 - Double(bad) / Double(kind.length)
        }
        // No layout fits: fall back to "share of characters that sit in a legal class for
        // the closest length", which keeps partial reads above zero but far below 1.
        let nearest = PlateKind.allCases.min(by: {
            abs($0.length - normalized.count) < abs($1.length - normalized.count)
        })!
        let chars = Array(normalized)
        var ok = 0
        for (i, ch) in chars.enumerated() where i < nearest.length {
            let slot = nearest.slots[i]
            if fitsSlot((ch, slot)) { ok += 1 }
        }
        return Double(ok) / Double(chars.count) * 0.5
    }
}
