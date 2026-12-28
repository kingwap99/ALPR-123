# Whose Car? (誰的車) — iOS app

iPhone-only plate scanner. Route A of
[`docs/IOS_APP_SPEC.zh-TW.md`](../docs/IOS_APP_SPEC.zh-TW.md): handheld, fully offline,
no server, no Home Assistant sync. Requirements D-3…D-9 in that spec are implemented here.

The project grew out of [kingwap99/ALPR-123](https://github.com/kingwap99/ALPR-123)
(fixed-camera ALPR service) and keeps that history; the app itself is a standalone product
(spec D-5: no sync with ALPR-123 / Home Assistant). That service is maintained in its own repo —
this README and the repo-root README cover the app only.

```text
ios/
  project.yml              XcodeGen spec — the .xcodeproj is generated, not authored
  WhoseCar/                app target: camera, UI, permission plumbing (Swift 6, iOS 18, arm64)
    Assets.xcassets/       app icon (one 1024 px RGB PNG, generated — see Commands)
    NotificationService    local notifications for watched plates (spec §8.3)
  WhoseCarTests/           iOS unit tests; they feed real fixture frames through the app pipeline
  WhoseCarUITests/         XCUITest smoke: tabs, watch-list entry, settings rows,
                           small-screen/large-text layout regression (SmallScreenTests)
  WhoseCarKit/             SwiftPM package: grammar, repair, gates, confidence, store, Vision,
                           watch policy, retention pruning, CSV/JSON export, latency percentiles,
                           plate-card (redrawn plate face) + watermark wording
  WhoseCar/Resources/Fonts/TWPlateSans-Bold.ttf  the plate face used by the comparison card
```

The split matters: every "is this a plate / is it worth storing / should it buzz" rule lives in
`WhoseCarKit` so it can be re-run with `swift test` on the Mac, and the app target only moves
pixels, files, and permissions. `VisionPlateEngine` is a thin shell over the kit's `VisionOCR`.

## Commands

```sh
# Kit logic + real Vision on real fixture images (macOS, ~5 s)  → 124 tests / 26 suites
cd ios/WhoseCarKit && swift test

# The measurement run that spec §4.2/§4.5 numbers come from (foreground only)
cd ios/WhoseCarKit && swift run -c release vision-probe Tests/WhoseCarKitTests/Fixtures

# Read any screenshot back with the app's own OCR + grammar (simulator has no camera)
cd ios/WhoseCarKit && swift run -c release shot-ocr /tmp/whosecar.png
#   SHOT_OCR_SUPPORTED=1 prints the language list the OS offers; SHOT_OCR_LANGS / SHOT_OCR_ACCURATE override the two
#   engine settings. Measured there: `.fast` offers en-US,fr-FR,it-IT,de-DE,es-ES,pt-BR only — no Chinese.
#   So shot-ocr is a plate-text and box-geometry check, not a UI-string check (see Honest limits).

# Regenerate the project after adding/renaming any source or test file
cd ios && xcodegen generate

# App build (iPhone 17 simulator)
cd ios && xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath .build/dd build

# iOS tests: 33 unit (Swift Testing) + 11 XCTest cases, UI smoke included
# (≈5 min; prints ** TEST SUCCEEDED **). SmallScreenTests XCTSkips unless the simulator
# content size was set to accessibility-extra-large with `simctl ui` — by design, batch
# runs must not fail on the environment; run it dedicated for the small-screen regression.
cd ios && xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath .build/dd test

# Just the UI layer, or one case inside it
#   -only-testing:WhoseCarUITests
#   -only-testing:WhoseCarUITests/SmokeTests/testWatchListAcceptsPlateFromKeyboard

# Regenerate the app icon (needs Pillow: tools/venv/bin/pip install pillow)
tools/venv/bin/python tools/make_app_icon.py

# Launch it and look at what it actually drew
xcrun simctl boot "iPhone 17"; xcrun simctl install booted \
  ios/.build/dd/Build/Products/Debug-iphonesimulator/WhoseCar.app
xcrun simctl launch booted com.kingwap99.whosecar
xcrun simctl io booted screenshot /tmp/whosecar.png
cd ios/WhoseCarKit && swift run -c release shot-ocr /tmp/whosecar.png
```

Adding a file without running `xcodegen generate` fails the test build with
`Build input file cannot be found` — the project file is what lists sources.

## P0 coverage (spec §3) and which test holds each one up

| P0 item | Where it lives | Held up by |
|---|---|---|
| Offline OCR, four plate layouts incl. motorcycle `A12-3456` | `CameraService`, `VisionPlateEngine`, `PlateGrammar` | Kit grammar/Vision suites; `VisionOnIOSTests` (same fixtures inside the app process) |
| Multi-frame lock + haptic feedback | `LockStateMachine`, `UIImpactFeedbackGenerator` | `ScanPipelineTests` "同一車牌兩票後入庫" |
| Manual correction re-validated by grammar | `PlateStore.update(plate:)` → `PlateGrammar.canonical` | `RecordFeatureTests.correctionPath`, Kit "手動改車號要重新過文法" |
| Records, search, retention days (0 = keep forever, starred exempt) | `RecordsView`, `PlateStore.search/prune` | Kit "裁剪只刪過期的，標星的留下來"; `RecordFeatureTests` deletes for real and then checks the JPEG is gone from disk |
| Watch list + local notification + quiet hours | `WatchedView`, `WatchPolicy/WatchDecision`, `NotificationService` | Kit quiet-hours tests (wrap-around 23:00–07:00, `start == end` = muted all day); `RecordFeatureTests.watchListMatching` |
| Location on every record, coordinates offline (spec §7.2 three states) | `LocationService`, `geocodeState` | `ScanPipelineTests.locationSwitchIsHonest` reads the stored row back, not just the view model |
| Export CSV / JSON / share one record | `PlateExport` (UTF-8 BOM, CRLF, formula-injection guard) | Kit export tests; `RecordFeatureTests.exportCSV` |
| Per-stage diagnostics (p50/p95 over a 200-frame ring buffer) | `ScanViewModel.processFrame` timing, `LatencyStats` | `RecordFeatureTests.diagnosticsFillIn`; shown at the bottom of the settings page |
| Schema upgrade without losing rows | `PlateStore` ALTER-in-place after `PRAGMA table_info` | Kit "舊檔開起來要原地補上 starred，既存紀錄一個都不能掉" |
| Redrawn plate card next to the real crop (spec §3 item 4b) | `PlateCard` (kit: group split per layout, theme from measured luma), `PlateCardView`/`PlateCardFace` | Kit `PlateCardTests` (four layouts split at their printed hyphen, non-plates get no card, inverted pixels flip the theme); `PlateCardRenderTests` proves `TWPlateSans-Bold` is really in the bundle and that a rendered face reads back as the same plate through `.fast` |
| Scanner watermark of the last five sightings, sighting time and watch-added time on separate lines (spec §8.1, feedback 2026-12-26) | `ScanViewModel.recentEntries` → `PlateCard.recentEntries/sightingText/watchText` | Kit `RecentTwoTimesTests` + `PlateWatermarkTests`: one line per plate, newest first, 剛剛/分鐘/小時/日期 windows, and one wording per geocode state |

Not done, deliberately: night/backlight tuning and the device sweep (spec §10.2).

## The plate card, and what it is not

The detail page draws the recognised string back as a plate face (`PlateCardFace`, 2.37:1 like a
real issued plate) **above** the real crop — never instead of it. Two deliberate choices:

- **The theme is measured, not chosen.** `PlateCard.theme(meanLuma:)` consumes the crop's own
  grayscale (same Rec.601 weights as the focus gate), so a night scan does not answer with a
  glaring white card. No crop → neutral light card: a *missing* measurement must not be allowed
  to pick the dark theme, because 0 is black.
- **The slot pitch is fixed, but the advances are not.** `PlateLayout` mirrors the 8099 app's
  fixed-slot rendering: every character gets the same pitch and the separator gets a wider slot.
  The narrow `1` outlines remain narrow, so repeated digits stay separated without becoming
  monospaced.
- **The font may not be there.** `TWPlateSans-Bold.ttf` comes from `assets/fonts/`, whose own
  README says it is unofficial and "verify upstream terms before redistributing". So the card
  prints which face it actually drew, and `PlateTypography.plate(_:)` falls back to the system
  monospaced face rather than rendering nothing. Licensing is item 5 of spec §12.3 — until it is
  settled, this build goes to TestFlight, not the App Store.

## What is measured, not assumed

| Setting | Value | Evidence |
|---|---|---|
| Default OCR level | `.fast` | simulator: p50 15.8 ms vs `.accurate` 591.8 ms, and `.accurate` returned nothing at all for one fixture (spec §4.3) |
| Focus gate | `minSharpness = 0.15`, measured **on the plate box** | clean plates score 0.65–0.97 inside the box but only 0.18–0.22 whole-frame, so a whole-frame gate rejects every usable frame (spec §4.2) |
| Focus cost | only the plate rectangle is converted | whole frame 90 ms vs plate box 13 ms; `processFrame` p50 went 115 ms → 28 ms (spec §4.5) |
| Box geometry | engine self-reports `BoxCalibration` (`.fast` 0.66/0.42) | Vision returns the text line, not the plate: aspect 3.76 vs the plate's 2.37. Uncalibrated gates reject every box and the scanner never locks (spec §4.2) |
| Shutter path | OCR the whole photo — never re-OCR a tight crop | pre-cropping drops `.fast` from 93% to 7% usable (spec §4.2) |
| Repair tiers | slot-class fixes are free, confusion-pair search capped at 2 chars | Vision reads `ADF1101` as `ADFIIOI`; four forced fixes exceed the cap, so without the free tier that plate is thrown away (spec §5) |
| Watch matching | both sides of the comparison go through `canonical` | measured with `shot-ocr`: the fixture really does come back as `ADFIIOI`, so a raw string compare would never fire |

Test output prints the numbers it asserts on (`FRAME-BUDGET`, `FOCUS-COST`, `IOS-VISION`,
`CROP-GAP`) so a regression shows up as a changed measurement, not just a red X.

## Honest limits of the current evidence

- **The simulator has no camera.** Everything green here was produced by feeding fixture
  images into `processFrame`; live camera framing, autofocus hunting, and heat are untested
  (spec §10.2 is the device sweep). The UI tests assert that the scanner page *shows a status
  line*, never that it captured a car.
- **Notifications are verified as a decision, not as a delivered banner.** `WatchDecision`
  is unit-tested (watched / not watched / globally off / muted per plate / inside quiet
  hours); nothing here proves the OS shows the notification on a real device.
- **Fixtures are synthetic renders** (`tools/make_ios_fixtures.py`) of the four plate layouts.
  Night, backlight, rain, dirt, and real motorcycle plates are not covered.
- **The app icon is script-drawn** (`tools/make_app_icon.py`), asserted only to be 1024 px
  RGB without alpha. It has had no design review and the App Store screenshots do not exist yet.
- The ONNX/CCT-XS engine (`WhoseCar/Engine/OnnxPlateEngine.swift`) is wired up but reports
  `runtimeUnavailable`: Microsoft's ONNX Runtime SwiftPM package is 404. P1 work, and it is
  blocked separately (spec §12.4).
- Model-weight licensing for the ONNX path is still unanswered; the P0 Vision path does not
  depend on it (spec §12.3).
- **`.fast` cannot read Chinese at all** (measured, spec §4.6): the OS reports
  `en-US,fr-FR,it-IT,de-DE,es-ES,pt-BR` for `.fast` and adds `zh-Hans,zh-Hant,yue-*,…` only for
  `.accurate`. A plate's label line (台灣 / 營業車) therefore does not appear at the default
  level, and screenshots cannot be used to check Chinese UI text — `shot-ocr` reads back the
  status-bar clock and nothing else from a screenshot of the running app, and `.accurate`
  renders every Chinese row as Latin noise. UI strings are checked through the accessibility
  tree in `WhoseCarUITests` instead; `VisionRealityTests.languageSupportIsHonest` pins what
  dropping Chinese is allowed to do.
- UI strings are `zh-Hant` only, and `CFBundleLocalizations` says so. The English name
  "Whose Car?" is App Store metadata (spec §14), not an in-app localization.
