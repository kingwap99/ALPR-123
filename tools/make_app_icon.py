"""Render the iOS app icon (1024x1024, no alpha) straight into the asset catalog.

Why a script and not a hand-drawn PNG: the icon is a build input for App Store submission
(spec §14 / D-8), and Xcode rejects an icon with an alpha channel.  Regenerating must be one
command, and the geometry must be reviewable in a diff instead of inside a binary.

Run:  tools/venv/bin/python tools/make_app_icon.py
Out:  ios/WhoseCar/Assets.xcassets/AppIcon.appiconset/icon-1024.png (+ Contents.json)
"""
import json
import pathlib

from PIL import Image, ImageDraw, ImageFont

SIZE = 1024
OUT = pathlib.Path(__file__).resolve().parent.parent / "ios/WhoseCar/Assets.xcassets"
ICON_DIR = OUT / "AppIcon.appiconset"

TOP = (11, 42, 107)      # deep navy, same family as the plate text
BOTTOM = (30, 111, 232)  # the accent blue used by the scanner UI
PLATE = (248, 250, 252)
INK = (15, 32, 66)
MARK = (74, 222, 128)     # the green the scanner draws on an accepted plate


def font(size, bold=True):
    for candidate in (
        "/System/Library/Fonts/PingFang.ttc",
        "/System/Library/Fonts/Supplemental/Songti.ttc",
        "/System/Library/Fonts/Helvetica.ttc",
    ):
        try:
            return ImageFont.truetype(candidate, size, index=1 if bold else 0)
        except OSError:
            continue
    raise SystemExit("no usable system font found for the app icon")


def rounded(draw, box, radius, **kwargs):
    draw.rounded_rectangle(box, radius=radius, **kwargs)


def main():
    icon = Image.new("RGB", (SIZE, SIZE), TOP)
    draw = ImageDraw.Draw(icon)
    # Vertical gradient: a flat tile looks like a placeholder in the App Store grid.
    for y in range(SIZE):
        t = y / SIZE
        draw.line([(0, y), (SIZE, y)],
                  fill=tuple(int(a + (b - a) * t) for a, b in zip(TOP, BOTTOM)))

    # Corner brackets: "point the phone at it" is the whole product, and it survives
    # being scaled down to 40pt far better than a license-plate silhouette does.
    pad, arm, weight = 128, 150, 22
    for (x, y, dx, dy) in [
        (pad, pad, 1, 1), (SIZE - pad, pad, -1, 1),
        (pad, SIZE - pad, 1, -1), (SIZE - pad, SIZE - pad, -1, -1),
    ]:
        draw.line([(x, y), (x + dx * arm, y)], fill=(255, 255, 255), width=weight)
        draw.line([(x, y), (x, y + dy * arm)], fill=(255, 255, 255), width=weight)

    # The plate itself, tilted nothing, drawn like the real thing: white field, thin border.
    plate = (176, 392, SIZE - 176, SIZE - 392 + 240)
    rounded(draw, plate, 34, fill=PLATE, outline=INK, width=8)
    # Inner rule, like the embossed border on a real plate.
    draw.rectangle((plate[0] + 22, plate[1] + 58, plate[2] - 22, plate[3] - 58),
                   outline=(148, 163, 184), width=4)

    text = "誰的車"
    label = font(190)
    box = draw.textbbox((0, 0), text, font=label)
    w, h = box[2] - box[0], box[3] - box[1]
    draw.text(((SIZE - w) / 2 - box[0], (plate[1] + plate[3]) / 2 - h / 2 - box[1]),
              text, font=label, fill=INK)

    # Scan line across the plate: the shutter state the scanner page shows, in one stroke.
    draw.line([(plate[0] - 26, (plate[1] + plate[3]) / 2 + 150),
               (plate[2] + 26, (plate[1] + plate[3]) / 2 + 150)], fill=MARK, width=14)

    ICON_DIR.mkdir(parents=True, exist_ok=True)
    icon.save(ICON_DIR / "icon-1024.png", format="PNG", optimize=True)
    (ICON_DIR / "Contents.json").write_text(json.dumps({
        "images": [{
            "size": "1024x1024",
            "idiom": "universal",
            "filename": "icon-1024.png",
            "platform": "ios",
        }],
        "info": {"version": 1, "author": "xcode"},
    }, indent=2) + "\n", encoding="utf-8")
    (OUT / "Contents.json").write_text(json.dumps({
        "info": {"version": 1, "author": "xcode"},
    }, indent=2) + "\n", encoding="utf-8")

    with_alpha = Image.open(ICON_DIR / "icon-1024.png").mode
    print(f"wrote {ICON_DIR / 'icon-1024.png'} mode={with_alpha}")
    assert with_alpha == "RGB", "App Store 不收含 alpha 的 icon"


if __name__ == "__main__":
    main()
