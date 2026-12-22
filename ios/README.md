# Whose Car? (誰的車) — iOS app

iPhone-only plate scanner for the ALPR-123 project. Route A of
[`docs/IOS_APP_SPEC.zh-TW.md`](../docs/IOS_APP_SPEC.zh-TW.md): handheld, fully offline,
no server, no Home Assistant sync. Requirements D-3…D-9 in that spec are implemented here.

```text
ios/
  project.yml              XcodeGen spec — the .xcodeproj is generated, not authored
  WhoseCar/                app target: camera, UI, permission plumbing (Swift 6, iOS 18, arm64)
  WhoseCarTests/           iOS tests; they feed real fixture frames through the app pipeline
  WhoseCarKit/             SwiftPM package: grammar, repair, gates, confidence, store, Vision
```

The split matters: every "is this a plate / is it worth storing" rule lives in `WhoseCarKit`
so it can be re-run with `swift test` on the Mac, and the app target only moves pixels,
files, and permissions. `VisionPlateEngine` is a thin shell over the kit's `VisionOCR`.

## Commands

```sh
# Kit logic + real Vision on real fixture images (macOS, ~5 s)
cd ios/WhoseCarKit && swift test

# The measurement run that spec §4.2/§4.5 numbers come from (foreground only)
cd ios/WhoseCarKit && swift run -c release vision-probe Tests/WhoseCarKitTests/Fixtures

# Regenerate the project after adding/renaming any source or test file
cd ios && xcodegen generate

# App build (iPhone 17 simulator)
cd ios && xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath .build/dd build

# iOS tests — same fixtures as the kit, run inside the app's own process
cd ios && xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath .build/dd test

# Launch it
xcrun simctl boot "iPhone 17"; xcrun simctl install booted \
  ios/.build/dd/Build/Products/Debug-iphonesimulator/WhoseCar.app
xcrun simctl launch booted com.kingwap99.whosecar
xcrun simctl io booted screenshot /tmp/whosecar.png     # then OCR it: no camera in the simulator
```

Adding a file without running `xcodegen generate` fails the test build with
`Build input file cannot be found` — the project file is what lists sources.

## What is measured, not assumed

| Setting | Value | Evidence |
|---|---|---|
| Default OCR level | `.fast` | simulator: p50 15.8 ms vs `.accurate` 591.8 ms, and `.accurate` returned nothing at all for one fixture (spec §4.3) |
| Focus gate | `minSharpness = 0.15`, measured **on the plate box** | clean plates score 0.65–0.97 inside the box but only 0.18–0.22 whole-frame, so a whole-frame gate rejects every usable frame (spec §4.2) |
| Focus cost | only the plate rectangle is converted | whole frame 90 ms vs plate box 13 ms; `processFrame` p50 went 115 ms → 28 ms (spec §4.5) |
| Box geometry | engine self-reports `BoxCalibration` (`.fast` 0.66/0.42) | Vision returns the text line, not the plate: aspect 3.76 vs the plate's 2.37. Uncalibrated gates reject every box and the scanner never locks (spec §4.2) |
| Shutter path | OCR the whole photo — never re-OCR a tight crop | pre-cropping drops `.fast` from 93% to 7% usable (spec §4.2) |
| Repair tiers | slot-class fixes are free, confusion-pair search capped at 2 chars | Vision reads `ADF1101` as `ADFIIOI`; four forced fixes exceed the cap, so without the free tier that plate is thrown away (spec §5) |

Test output prints the numbers it asserts on (`FRAME-BUDGET`, `FOCUS-COST`, `IOS-VISION`,
`CROP-GAP`) so a regression shows up as a changed measurement, not just a red X.

## Honest limits of the current evidence

- **The simulator has no camera.** Everything green here was produced by feeding fixture
  images into `processFrame`; live camera framing, autofocus hunting, and heat are untested
  (spec §10.2 is the device sweep).
- **Fixtures are synthetic renders** (`tools/make_ios_fixtures.py`) of the four plate layouts.
  Night, backlight, rain, dirt, and real motorcycle plates are not covered.
- The ONNX/CCT-XS engine (`WhoseCar/Engine/OnnxPlateEngine.swift`) is wired up but reports
  `runtimeUnavailable`: Microsoft's ONNX Runtime SwiftPM package is 404. P1 work, and it is
  blocked separately (spec §12.4).
- Model-weight licensing for the ONNX path is still unanswered; the P0 Vision path does not
  depend on it (spec §12.3).
