// 文法與混淆修補測試。這些規則決定了 App 會存下什麼，所以每條都對應到規格或實測。
import Foundation
import Testing

@testable import WhoseCarKit

@Suite("PlateGrammar")
struct GrammarTests {
    @Test("四種 P0 型別都被接受，並補上正確連字號")
    func p0Layouts() {
        let cases: [(String, PlateKind, String)] = [
            ("ABC1234", .carNew, "ABC-1234"),
            ("AB1234", .carOld, "AB-1234"),
            ("1234ABC", .motorcycleOld, "1234-ABC"),
            ("A123456", .motorcycleNew, "A12-3456"),
        ]
        for (raw, kind, display) in cases {
            let reading = PlateReader.evaluate(raw: raw)
            #expect(reading.isAccepted, "\(raw) should be accepted")
            #expect(reading.kind == kind, "\(raw) classified as \(String(describing: reading.kind))")
            #expect(reading.plate == display)
            #expect(reading.status == .legal)
            #expect(reading.repairs.isEmpty)
        }
    }

    @Test("連字號、空白、小寫、全形數字都會先歸一化")
    func normalize() {
        #expect(PlateGrammar.normalize("abc-1234") == "ABC1234")
        #expect(PlateGrammar.normalize("KKE 1515") == "KKE1515")
        #expect(PlateGrammar.normalize("１２３４-ＡＢＣ") == "1234ABC")
        #expect(PlateGrammar.normalize("A12-3456") == "A123456")
        #expect(PlateReader.evaluate(raw: "1234-ABC").plate == "1234-ABC")
    }

    @Test("非車牌字串被擋掉，不硬湊型別")
    func rejects() {
        for raw in ["TOYOTA", "8", "ABC12345", "HELLO WORLD", "", "--", "ABCDEFGH"] {
            let reading = PlateReader.evaluate(raw: raw)
            #expect(!reading.isAccepted, "\(raw) must not be accepted")
            #expect(reading.status == .rejectedLayout)
        }
    }

    @Test("I 與 O 出现在字母槽視為違規")
    func letterWhitelist() {
        let chars = Array("IB1234")
        let bad = PlateGrammar.violations(of: String(chars), kind: .carOld)
        #expect(bad.count == 1)
        #expect(bad.first?.index == 0)
        // Digit 4 is legal: alpr_gate.py's own pattern and this repo's AB1234 fixture both
        // use it, so the font README's "no 4" claim is not enforced (see PlateKind).
        #expect(PlateGrammar.violations(of: "AB1245", kind: .carOld).isEmpty)
        #expect(!PlateKind.carNew.excludesDigitFour)
    }
}

@Suite("PlateRepair")
struct RepairTests {
    @Test("probe2 實測的 A12-3456 → AI23456 会被修回來，並留下痕跡")
    func measuredMotorcycleOneToEye() {
        let reading = PlateReader.evaluate(raw: "AI23456")
        #expect(reading.status == .repaired)
        #expect(reading.plate == "A12-3456")
        #expect(reading.repairs.count == 1)
        #expect(reading.repairs[0].index == 1)
        #expect(reading.repairs[0].from == "I")
        #expect(reading.repairs[0].to == "1")
        // `I` in a digit slot is forced by the layout, not guessed, so it is recorded as a
        // slot-class fix and does not consume the ambiguity budget (spec §5).
        #expect(reading.repairs[0].rule == "欄位級別 I→1")
        #expect(reading.rawGrammarScore < 1.0)
        #expect(reading.grammarScore == 1.0)
    }

    @Test("Vision 實測的 ADF1101 → ADFIIOI：四個欄位級別錯誤都要能修回來")
    func measuredVisionFourSlotFixes() {
        // `swift run vision-probe` level=accurate reads the 320px fixture `ADF1101`
        // as `ADFIIOI`.  Every substitution is forced (digit slot can only hold 1/0), so
        // the ambiguity cap must not throw this plate away — that was 7% of usable reads.
        let reading = PlateReader.evaluate(raw: "ADFIIOI")
        #expect(reading.isAccepted)
        #expect(reading.plate == "ADF-1101")
        #expect(reading.repairs.count == 4)
        #expect(reading.repairs.allSatisfy { $0.rule.hasPrefix("欄位級別") })
    }

    @Test("數字槽的 O 修成 0；字母槽的 O 沒有合法 substitutes 所以不硬湊")
    func zeroConfusion() {
        #expect(PlateReader.evaluate(raw: "ABC12O4").plate == "ABC-1204")
        // `OB1234` would need O -> 0 in a *letter* slot, which no rule supplies.
        let leading = PlateReader.evaluate(raw: "OB1234")
        #expect(!leading.isAccepted)
        #expect(PlateRepairTable.candidates(for: "O", slot: .letter).isEmpty)
    }

    @Test("混淆修補仍有上限，但上限只約束「猜」的那部分")
    func repairCap() {
        #expect(PlateReader.evaluate(raw: "AB12OO").plate == "AB-1200")
        // Forced slot-class fixes are unlimited: `ABIOOO` needs four and all are certain.
        #expect(PlateReader.evaluate(raw: "ABIOOO").plate == "AB-1000")
        // Four *ambiguous* Z↔2 / S↔5 guesses is a bad crop, not a plate.
        let tooMany = PlateReader.evaluate(raw: "ABSSZZ")
        #expect(!tooMany.isAccepted, "4 ambiguous fixes should exceed the cap, got \(tooMany.plate ?? "-")")
        // Two ambiguous fixes are still allowed (the cap itself).
        #expect(PlateRepairTable.maxRepairs == 2)
        #expect(PlateReader.evaluate(raw: "AB2Z9S").isAccepted)
    }

    @Test("同一輸入每次都得到同一修補結果")
    func deterministic() {
        for raw in ["AI23456", "ABC12O4", "I234ABZ", "ZB1234"] {
            let a = PlateReader.evaluate(raw: raw)
            for _ in 0..<25 {
                #expect(PlateReader.evaluate(raw: raw) == a, "\(raw) not deterministic")
            }
        }
    }

    @Test("混淆表次序與規格 §5 一致")
    func tableOrder() {
        #expect(PlateRepairTable.rules.map(\.name) == ["I↔1", "O↔0", "Z↔2", "S↔5", "B↔8", "G↔6", "2↔3", "3↔4"])
        // Priority means I↔1 wins when both could fix a digit slot.
        let options = PlateRepairTable.candidates(for: "I", slot: .digit)
        #expect(options.first?.to == "1")
    }
}
