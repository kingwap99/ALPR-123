// 截圖比對卡（規格 §3 之 4b）：把辨識到的字串重繪成一塊牌面，讓肉眼能逐字校對。
//
// Why a redraw at all: the reference crop shows whatever the camera got — motion blur, a
// partial plate, another car's bumper.  What the app *committed* to the database is a string,
// and the only way to proofread a string against a photo is to render that string back into
// the shape it is supposed to have.  So the card always sits next to the crop, never instead
// of it, and it says out loud that it is a redraw.
import SwiftUI
import UIKit
import WhoseCarKit

/// The one place the custom face name is allowed to appear.
///
/// `Font.custom` with a missing font silently falls back to the system font, so "we ship the
/// plate face" has to be checked rather than assumed: `PlateCardRenderTests` asserts
/// `UIFont(name:) != nil` inside the app process, and the card prints which face it is
/// actually drawing so a fallback can never be mistaken for the real thing on screen.
enum PlateTypography {
    static let postScriptName = "TWPlateSans-Bold"

    static var isAvailable: Bool { UIFont(name: postScriptName, size: 1) != nil }

    static func plate(_ size: CGFloat) -> Font {
        isAvailable ? .custom(postScriptName, size: size)
                    : .system(size: size, weight: .bold, design: .monospaced)
    }

    /// Printed on the card: which face is actually being drawn.
    static var credit: String {
        isAvailable ? "TW Plate Sans（非官方字型，僅供比對）" : "系統字型（TW Plate Sans 未載入）"
    }
}

/// The plate face on its own — no captions, no chrome.
///
/// Split out because `PlateCardRenderTests` renders *this* view and reads it back through
/// Vision: the caption line is Chinese, which `.fast` cannot read at all (spec §4.6), so
/// leaving it inside the frame under test would make an OCR assertion depend on text that is
/// not what is being tested.
struct PlateCardFace: View {
    let card: PlateCardModel

    /// Issued plates are 2.37:1 (`PlateBoxFilter.targetAspect`), and drawing the mock at the
    /// real ratio is part of why a wrong character stands out.
    static let aspect: CGFloat = 2.37

    /// Glyph size as a fraction of the face's height — measured off the rendered card, not
    /// guessed: at 0.35 the characters filled only the middle third of the plate and looked
    /// like a caption, at 0.62 they occupy the band real characters occupy.
    static let glyphRatio: CGFloat = 0.62

    /// One fixed-width character slot.  The glyph itself keeps its narrow or
    /// wide outline; only the layout area is uniform.
    private static func slots(_ text: String, size: CGFloat) -> some View {
        let widths = PlateLayout.slotWidths(for: text, size: size)
        return ForEach(Array(text.enumerated()), id: \.offset) { index, character in
            Text(String(character))
                .frame(width: widths[index], height: size)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let plate = card.group + "-" + card.serial
            let size = PlateLayout.fittingSize(
                plate: plate, width: proxy.size.width, height: proxy.size.height,
                heightRatio: Self.glyphRatio)
            HStack(spacing: 0) {
                Self.slots(card.group, size: size)
                Self.slots("-", size: size).opacity(0.55)
                Self.slots(card.serial, size: size)
            }
            .font(PlateTypography.plate(size))
            .foregroundStyle(card.theme == .light ? Color.black : Color.white)
            .lineLimit(1)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(Self.aspect, contentMode: .fit)
        .background(card.theme == .light ? Color.white : Color(white: 0.06))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .stroke(card.theme == .light ? Color.black.opacity(0.5) : Color.white.opacity(0.6),
                    lineWidth: 3))
        // Stable identifier so a UI test can assert the card is on screen without matching a
        // plate string that depends on what Vision happened to read.
        .accessibilityIdentifier("plateCard")
    }
}

struct PlateCardView: View {
    let card: PlateCardModel
    /// Optional second line: usually the raw OCR text the card was repaired from.
    var footnote: String?

    init(card: PlateCardModel, footnote: String? = nil) {
        self.card = card
        self.footnote = footnote
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PlateCardFace(card: card)
                .overlay(alignment: .topLeading) {
                    // The class line a real plate carries above the number.  Deliberately in
                    // the system font: TW Plate Sans only covers A–Z / 0–9.
                    Text(card.kindLabel)
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.leading, 12).padding(.top, 4)
                }
            Text("\(PlateTypography.credit)　重繪牌面，不是實拍")
                .font(.caption2).foregroundStyle(.secondary)
            if let footnote {
                Text(footnote).font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("重繪車號 \(card.plate)，\(card.kind.label)，\(card.theme.label)")
    }
}
