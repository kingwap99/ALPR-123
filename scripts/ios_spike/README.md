# iOS OCR spike

Evidence behind `docs/IOS_APP_SPEC.zh-TW.md` section 4. Both scripts render the same
plate strings with `assets/fonts/TWPlateSans-Bold.ttf` (white card, 2.37:1) and feed the
same images to two recognizers.

```sh
# Apple Vision OCR (macOS, Xcode toolchain)
swiftc -O ocr_sweep.swift -o out/ocr_sweep && ./out/ocr_sweep > out/sweep.jsonl

# Existing server pipeline (Python 3.10-3.13; onnxruntime has no 3.14 wheel)
python3.13 -m venv venv && ./venv/bin/pip install "fast-alpr[onnx]==0.4.0" pillow
./venv/bin/python fastalpr_baseline.py

# Reproduce the spec table
python3 compare.py
```

`vision_test.swift` is the first smoke version: it also runs Vision on `work/sample.jpg`.

## Findings (2026-12-22, synthetic renders only)

- Vision reports `confidence = 1.00` even when the plate string is wrong.
- Vision misreads are systematic: `1 -> I` (103) and `0 -> O` (46) dominate, plus a few
  `2 -> 3`, `3 -> 4`, and dropped characters. Grammar repair lifts exact-match from ~62%
  to ~88%. Taiwan new plates omit `I`, `O`, and `4`, so those repairs are deterministic.
- Vision's top-4 candidates are identical to the top-1, so candidate voting does not help.
- `fast-alpr` reads almost every plate it detects (25 of 27); the limiting stage is plate
  detection, which only fires on 19-44% of these bare-card renders.

## What this spike decided (and what overrode it)

Two later rounds replaced parts of this page, because they ran on the shipped code path:

- `ios/WhoseCarKit` (`swift run -c release vision-probe …`) re-measured the same idea against
  14 fixtures at several capture settings. It set `BoxCalibration` (Vision's box is the text
  line: 0.66 of the plate width, 0.42 of its height), the focus gate (0.15, measured on the
  plate box), and killed the "crop then re-OCR" step for Vision (93% → 7% usable).
- `ios/WhoseCarTests` re-ran the fixtures inside the iOS app process and made `.fast` the
  default engine (p50 15.8 ms vs 591.8 ms).

See spec §4.2–§4.5 and `ios/README.md` for the current numbers; this page stays as the
round-one record that justified building the grammar-repair layer at all.

## Limits

Synthetic crops only: no night, backlight, rain, dirt, occlusion, or motorcycle plates, and
the detector input is off-domain for YOLO. The detection percentages are therefore not the
production camera numbers, and Vision must be re-measured on a real iPhone before these
percentages are treated as targets.

The `fast-alpr` baseline scripts below belong to the **P1 ONNX/CoreML path**, which is on
hold: `tools/convert.py` could not produce a `.mlpackage` for either model
(`tools/models/convert_report.json`), and ONNX Runtime has no working SwiftPM package for iOS
(spec §12.4). Nothing on the P0 shipping path imports `fast-alpr`.
