// 截圖比對卡在 App 裡的三件事：字型真的進了 bundle、牌面真的讀得回來、主題真的跟著截圖走。
//
// Why these are iOS-side tests and not kit tests: the font is registered by the *app bundle's*
// Info.plist (`UIAppFonts`), and `ImageRenderer` needs UIKit plus a screen scale.  Both fail
// silently — a missing file entry still builds, and `Font.custom` still draws (in the fallback
// face) — so "we render plate glyphs" has to be proven by reading the rendered pixels back
// with the same OCR engine and level the scanner defaults to.
import SwiftUI
import Testing
import UIKit
import WhoseCarKit
@testable import WhoseCar

@MainActor
struct PlateCardRenderTests {
    private func setup() throws -> (ScanViewModel, PlateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whoscar-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try PlateStore(path: dir.appendingPathComponent("events.sqlite").path)
        let defaults = UserDefaults(suiteName: "whoscar-card-\(UUID().uuidString)")!
        let model = ScanViewModel(store: store, settings: AppSettings(defaults: defaults), storageRoot: dir)
        return (model, store, dir)
    }

    /// Fill a plate-sized image with one grey, so the crop's measured luma is known exactly.
    private func solidJPEG(_ white: UInt8, size: CGSize = CGSize(width: 240, height: 100)) -> Data? {
        let color = UIColor(white: CGFloat(white) / 255, alpha: 1)
        return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.95) { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    @Test("TW Plate Sans 真的被載進 App，不是只用 Font.custom 假裝有")
    func fontIsInBundle() throws {
        // `Font.custom("…")` falls back to the system face without a word when the font is
        // missing, so the font object itself is the only honest check.
        let font = try #require(UIFont(name: PlateTypography.postScriptName, size: 40),
                               "\(PlateTypography.postScriptName) 沒進 bundle：UIAppFonts 或 Resources/Fonts 掉了")
        #expect(font.fontName == PlateTypography.postScriptName)
        // The card has to say which face it drew, and here it must not be the fallback.
        #expect(PlateTypography.isAvailable)
        #expect(!PlateTypography.credit.contains("未載入"), "牌卡自己承認沒字型：\(PlateTypography.credit)")
    }

    @Test("牌面渲染出來再讓 Vision 讀，讀回的車號要與原本同一個")
    func renderedFaceReadsBack() throws {
        guard let card = PlateCard.model(plate: "ADF-1101") else { Issue.record("ADF-1101 該畫出牌卡"); return }
        // 474x200 ≈ the real plate ratio at a size `.fast` can work with (the same 2.37:1 the
        // geometry gate assumes, so nothing in the test is friendlier than the product).
        let renderer = ImageRenderer(content: PlateCardFace(card: card).frame(width: 474, height: 200))
        renderer.scale = 2
        guard let image = renderer.uiImage, let cg = image.cgImage else {
            Issue.record("ImageRenderer 沒產出圖"); return
        }
        // Keep the pixels.  The assertion below proves a machine can read the card; the file
        // lets a human check that it *looks* like a plate, which no assertion covers.
        // `xcrun simctl get_app_container booted com.kingwap99.whosecar data` → Documents/.
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? image.pngData()?.write(to: documents.appendingPathComponent("plate-card-light.png"))
        var night = card
        night.theme = .dark
        let nightRenderer = ImageRenderer(content: PlateCardFace(card: night).frame(width: 474, height: 200))
        nightRenderer.scale = 2
        try? nightRenderer.uiImage?.pngData()?
            .write(to: documents.appendingPathComponent("plate-card-dark.png"))
        guard let buffer = PixelBufferFactory.draw(cg) else { Issue.record("渲染圖轉不成 pixel buffer"); return }
        let lines = VisionOCR(level: .fast, languages: ["en-US"]).lines(in: buffer)
        let recovered = lines.compactMap { PlateGrammar.canonical($0.text) }
        #expect(recovered.contains("ADF-1101"),
                "牌面讀回來是 \(lines.map(\.text))／過文法後 \(recovered)")
    }

    @Test("固定槽位渲染後仍讀得回 BLB-1112")
    func repeatedOnesStaySeparated() throws {
        let card = try #require(PlateCard.model(plate: "BLB-1112"))
        let renderer = ImageRenderer(content: PlateCardFace(card: card).frame(width: 474, height: 200))
        renderer.scale = 2
        let image = try #require(renderer.uiImage)
        let cg = try #require(image.cgImage)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try image.pngData()?.write(to: documents.appendingPathComponent("plate-card-BLB-1112.png"))
        let buffer = try #require(PixelBufferFactory.draw(cg))
        let lines = VisionOCR(level: .fast, languages: ["en-US"]).lines(in: buffer)
        let recovered = lines.compactMap { PlateGrammar.canonical($0.text) }
        #expect(recovered.contains("BLB-1112"),
                "固定槽位牌面讀回來是 \(lines.map(\.text))")
    }

    @Test("夜拍截圖讓牌卡變黑底白字，白天不會；沒有截圖時不亂猜")
    func themeFollowsTheStoredCrop() async throws {
        let (model, store, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let crops = dir.appendingPathComponent("crops", isDirectory: true)
        try FileManager.default.createDirectory(at: crops, withIntermediateDirectories: true)
        guard let bright = solidJPEG(240), let dark = solidJPEG(12) else {
            Issue.record("畫不出測試用截圖"); return
        }
        try bright.write(to: crops.appendingPathComponent("1.jpg"))
        try dark.write(to: crops.appendingPathComponent("2.jpg"))

        let draft = PlateEvent(timestamp: Date(), plate: "ADF-1101", plateRaw: "ADFIIOI",
                               kind: .carNew, engine: "vision-fast")
        let dayID = try await store.insert(draft.copy(imagePath: "crops/1.jpg"))
        let nightID = try await store.insert(draft.copy(imagePath: "crops/2.jpg"))
        let orphanID = try await store.insert(draft.copy(imagePath: nil))
        // `insert` hands back an id, so the rows are read back out of the store: that also
        // proves the theme comes from what was persisted, not from an in-memory draft.
        let day = try #require(await store.event(id: dayID))
        let night = try #require(await store.event(id: nightID))
        let orphan = try #require(await store.event(id: orphanID))

        #expect(model.card(for: day)?.theme == .light, "白天的截圖不該畫成夜間牌面")
        #expect(model.card(for: night)?.theme == .dark, "夜拍截圖還畫白底會亮瞎眼")
        // 沒有截圖＝沒有任何亮度資訊，此時只能回到預設白牌，不能當成黑牌。
        #expect(model.card(for: orphan)?.theme == .light)
        // 換主題不能順手改字：牌面內容要與入庫的正規形一致。
        #expect(model.card(for: night)?.plate == "ADF-1101")
        #expect(model.card(for: orphan)?.group == "ADF")
    }

    @Test("不是車號的紀錄不硬畫牌卡")
    func noCardForNonPlates() async throws {
        let (model, store, dir) = try setup()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try await store.insert(PlateEvent(timestamp: Date(), plate: "ADF-1101",
                                                  plateRaw: "ADS11OI", engine: "vision-fast"))
        let row = try #require(await store.event(id: id))
        #expect(model.card(for: row) != nil)
        // 資料庫裡可能有非車號的歷史列（例如手動匯入），詳情頁那時只能沒有牌卡，
        // 不能把「未知」兩個字套進牌框假裝是車號。
        var noise = row
        noise.plate = "未知"
        #expect(model.card(for: noise) == nil, "「未知」不該被畫成牌面")
    }
}

extension PlateEvent {
    /// Copy with a different crop path — `PlateEvent` has no memberwise copy with defaults, and
    /// the three theme cases differ in exactly one field.
    func copy(imagePath: String?) -> PlateEvent {
        var clone = self
        clone.imagePath = imagePath
        return clone
    }
}
