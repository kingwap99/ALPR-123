#!/usr/bin/env python3
"""量掃描頁截圖裡「畫出來的框」與「標註」的實際像素幾何。

為什麼要有這支：2026-12-25 使用者從 iPhone 13 Pro 給的三張掃描頁截圖
（IMG_8338/8339/8340.PNG）裡，框被畫成直條（實測長寬比 0.21／0.26／0.22，車牌是 2.37:1），
而且標註在窄框裡換行成「DL／7068」。**這兩件事用看的只會得到「比例怪怪的」**，
量得出來才算證據，修法也才知道有沒有改到（規格 §4.7）。

截圖怎麼從手機拿下來（有線，不需越獄）：

    export PYMOBILEDEVICE3_UDID=<UDID>
    pymobiledevice3 afc ls /DCIM/108APPLE | grep PNG
    pymobiledevice3 afc pull /DCIM/108APPLE/IMG_8339.PNG /tmp/wc_shots/

用法：

    tools/venv/bin/python tools/measure_overlay_boxes.py /tmp/wc_shots/IMG_8339.PNG
    # 要把框換回相機圖框座標（驗證 BoxCalibration / ViewportMapping）時：
    tools/venv/bin/python tools/measure_overlay_boxes.py \
        --frame 720x1280 --view-px 1170x2532 --scale 0.659 --offset-px -125x0 \
        /tmp/wc_shots/IMG_8339.PNG

`--scale/--offset-px` 是取景層 aspect-fill 的比例與位移（點，乘以 3 倍率換成像素）；
`ViewportMapping.aspectFill` 算的是同一件事，這裡只是把它的輸出寫成參數，
好讓截圖可以反推回相機座標去對 `plateRect` 的結果。
"""
import argparse
import sys

import numpy as np
from PIL import Image

# SwiftUI 系統色（sRGB 8bit）：.green ≈ (52,199,89)、.yellow ≈ (255,204,0)、.orange ≈ (255,149,0)
TINTS = {
    "green": lambda r, g, b: (g > 140) & (r < 130) & (b < 170) & ((g - r) > 60) & ((g - b) > 40),
    "yellow": lambda r, g, b: (r > 190) & (g > 150) & (b < 120) & ((r - b) > 90) & ((g - b) > 70),
    "orange": lambda r, g, b: (r > 190) & (g > 95) & (g < 175) & (b < 110) & ((r - b) > 90),
}

PLATE_ASPECT = 2.37  # 發牌規格 30cm × 12.7cm，與 WhoseCarKit.PlateGeometry.aspect 同一個數


def clusters(mask, min_px=40):
    """4-連通外掛：回傳 (x, y, w, h, 像素數)，由大到小。框是空心描邊，所以看外接框就好。"""
    ys, xs = np.nonzero(mask)
    todo = set(zip(ys.tolist(), xs.tolist()))
    out = []
    while todo:
        seed = todo.pop()
        stack, comp = [seed], [seed]
        while stack:
            y, x = stack.pop()
            for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                p = (y + dy, x + dx)
                if p in todo:
                    todo.discard(p)
                    stack.append(p)
                    comp.append(p)
        if len(comp) >= min_px:
            cy = [c[0] for c in comp]
            cx = [c[1] for c in comp]
            out.append((min(cx), min(cy), max(cx) - min(cx) + 1, max(cy) - min(cy) + 1, len(comp)))
    return sorted(out, key=lambda t: -t[4])


def to_frame(px, py, args):
    """截圖像素 → 相機圖框像素（aspect-fill 的反換算）。"""
    scale, (off_x, off_y) = args.scale, args.offset_px
    return ((px - off_x) / scale, (py - off_y) / scale)


def main():
    ap = argparse.ArgumentParser(description="量掃描頁截圖裡的框與標註幾何")
    ap.add_argument("shots", nargs="+")
    ap.add_argument("--scale", type=float, default=None, help="取景層 aspect-fill 比例（點/圖框像素）")
    ap.add_argument("--view-px", default=None, help="截圖尺寸，例 1170x2532（含 Retina 倍率）")
    ap.add_argument("--frame", default=None, help="相機圖框尺寸，例 720x1280")
    ap.add_argument("--offset-px", default="0x0", help="圖框原點在截圖像素上的位移，例 -125x0")
    ap.add_argument("--scale-px", type=float, default=None, help="直接給像素對像素的比例（會覆寫 --scale）")
    ap.add_argument("--min-px", type=int, default=40)
    args = ap.parse_args()

    if args.scale_px is not None:
        args.scale = args.scale_px
    args.offset_px = tuple(int(v) for v in args.offset_px.lower().split("x"))
    if args.scale and args.view_px:
        # 截圖是 Retina 像素，而 aspect-fill 的位移是用點算的；這裡換一次就好，倍率寫死 3
        # （iPhone 13 Pro @3x）。要量別台裝置就用 --scale-px 直接給像素比例。
        args.offset_px = tuple(v * 3 for v in args.offset_px)

    for path in args.shots:
        image = Image.open(path).convert("RGB")
        arr = np.array(image)
        r, g, b = (arr[..., i].astype(int) for i in range(3))
        print(f"=== {path}  {image.size[0]}x{image.size[1]}")
        for name, predicate in TINTS.items():
            found = clusters(predicate(r, g, b), args.min_px)
            if not found:
                continue
            print(f"  {name}: {len(found)} 個框")
            for x, y, w, h, n in found[:6]:
                aspect = w / max(1, h)
                verdict = "車牌形" if abs(aspect - PLATE_ASPECT) / PLATE_ASPECT <= 0.55 else \
                    "✘ 不是車牌形（車牌 2.37）"
                line = (f"    bbox x={x} y={y} w={w} h={h} 長寬比={aspect:.2f} {verdict} 邊框像素={n}")
                if args.scale and args.frame:
                    fx, fy = to_frame(x, y, args)
                    fw, fh = (w / args.scale, h / args.scale)
                    line += f"  → 圖框座標 ({fx:.0f},{fy:.0f}) {fw:.0f}x{fh:.0f}"
                print(line)


if __name__ == "__main__":
    sys.exit(main())
