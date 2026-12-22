"""Render the iOS Vision-OCR fixtures and their manifest.

Why this exists: every accuracy claim in docs/IOS_APP_SPEC.zh-TW.md §4 so far came from the
ONNX models under Python. The engine that actually ships in P0 is Apple Vision, so its read
quality has to be measured too — inside `swift test`, on committed images, with the same plate
font and scene compositor the ONNX probes used (tools/plate_render.py).

Run:  tools/venv/bin/python tools/make_ios_fixtures.py
Out:  ios/WhoseCarKit/Tests/WhoseCarKitTests/Fixtures/*.jpg + manifest.json
"""
import json
import pathlib

from PIL import Image, ImageFilter

from plate_render import render_plate, scene

OUT = pathlib.Path(__file__).resolve().parent.parent / "ios/WhoseCarKit/Tests/WhoseCarKitTests/Fixtures"

# (plate_without_hyphen, kind, plate width in px inside a 1280x720 frame, tag)
# Widths straddle the gates measured by probe2: ~120 px is the reject floor, ~260 px is where
# detector score jumps to 0.8+, and 380 px is a comfortable close-up.
CASES = [
    ("ABC1234", "carNew", 380, "clean"),
    ("ADF1101", "carNew", 320, "clean"),
    ("KKE1515", "carNew", 260, "clean"),
    ("BCD0108", "carNew", 260, "clean"),
    ("JAN5080", "carNew", 190, "clean"),
    ("RDE6789", "carNew", 150, "clean"),
    ("AB1234", "carOld", 300, "clean"),
    ("DF1234", "carOld", 220, "clean"),
    ("1234ABC", "motorcycleOld", 300, "clean"),
    ("5678DEF", "motorcycleOld", 230, "clean"),
    ("A123456", "motorcycleNew", 340, "clean"),
    ("B987654", "motorcycleNew", 260, "clean"),
    ("ABC1234", "carNew", 110, "small"),    # under minPlateWidthPx -> must be gated out
    ("KKE1515", "carNew", 300, "blurry"),   # defocus: §12.2's #1 risk for handheld mode
]


def slug(text, kind, width, tag, index):
    return f"{index:02d}_{kind}_{text}_{width}px_{tag}"


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for stale in OUT.glob("*.jpg"):
        stale.unlink()

    manifest = []
    for index, (text, kind, width, tag) in enumerate(CASES):
        plate = render_plate(text, width)
        img = scene(plate, x_frac=0.5, y_frac=0.62)
        if tag == "blurry":
            img = img.filter(ImageFilter.GaussianBlur(radius=2.6))
        name = slug(text, kind, width, tag, index)
        # JPEG, not PNG: a camera pipeline never sees lossless frames, and the lossy
        # ringing around the glyph edges is part of what Vision actually has to read.
        img.save(OUT / f"{name}.jpg", quality=88)
        manifest.append({
            "file": f"{name}.jpg",
            "expected": text,
            "kind": kind,
            "plateWidthPx": width,
            "tag": tag,
            "frame": list(img.size),
        })

    (OUT / "manifest.json").write_text(
        json.dumps({"cases": manifest}, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"wrote {len(manifest)} fixtures into {OUT}")


if __name__ == "__main__":
    main()
