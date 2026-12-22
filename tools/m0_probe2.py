"""M0 probe #2: per-plate detail, score thresholds, crop geometry, EP string parity.

probe #1 produced two things that need explaining before they can go into the spec:
  (a) a detect/exact dip at 90px, and an exact-rate drop again at >=260px;
  (b) it applied no score threshold, while upstream fast-alpr defaults to 0.4.

Checked against the upstream source (fast_alpr 0.4.0 / fast_plate_ocr):
  - plate crop is the raw box with **no padding** (alpr.py: img[y1:y2, x1:x2])
  - OCR input is **stretched** to 64x128 (`keep_aspect_ratio: false`, linear interp)
  - `ALPR(detector_conf_thresh=0.4)` is the library default
so probe #2 ablates threshold x pad x resize-mode instead of assuming one setting.

Run: ./venv/bin/python m0_probe2.py
"""
import json, pathlib
import numpy as np
from PIL import Image
from plate_render import (BOX, DETP, LABEL, OCRP, SCORE, WANTS, crop_plate, decode,
                          letterbox, mean_slot_prob, ocr_preprocess, render_plate,
                          rows_by_score, scene, sess, show, unletterbox)

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE / "out"
OUT.mkdir(exist_ok=True)
R = np.random.default_rng(20261223)          # different stream from probe #1 on purpose
PX = [90, 180, 320]
PADS = [0.0, 0.08, 0.2]
THRESHOLDS = [0.05, 0.15, 0.3, 0.4]
IOU_SUPPRESS = 0.3

det = sess(DETP)
ocr = sess(OCRP)
ocr_core = sess(OCRP, ("CoreMLExecutionProvider", "CPUExecutionProvider"))
det_core = sess(DETP, ("CoreMLExecutionProvider", "CPUExecutionProvider"))
DI, OI = det.get_inputs()[0].name, ocr.get_inputs()[0].name


def iou(a, b):
    ax1, ay1, ax2, ay2 = [float(v) for v in a]
    bx1, by1, bx2, by2 = [float(v) for v in b]
    ix1, iy1 = max(ax1, bx1), max(ay1, by1)
    ix2, iy2 = min(ax2, bx2), min(ay2, by2)
    iw, ih = max(0.0, ix2 - ix1), max(0.0, iy2 - iy1)
    inter = iw * ih
    ua = (ax2 - ax1) * (ay2 - ay1) + (bx2 - bx1) * (by2 - by1) - inter
    return inter / ua if ua > 0 else 0.0


def build_crop(img, box384, scale, pad, mode):
    """OCR input crop: widen the box by `pad`, then stretch (upstream) or pad-aspect."""
    X1, Y1, X2, Y2 = unletterbox(box384, scale, img.size)
    dx, dy = (X2 - X1) * pad, (Y2 - Y1) * pad
    x1, y1 = max(0, int(X1 - dx)), max(0, int(Y1 - dy))
    x2, y2 = min(img.width, int(X2 + dx)), min(img.height, int(Y2 + dy))
    crop = img.crop((x1, y1, x2, y2))
    if mode == "stretch":
        return crop
    # aspect-preserving: scale to fit 128x64, pad the remainder with the letterbox grey
    s = min(128 / crop.width, 64 / crop.height)
    nw, nh = max(1, int(crop.width * s)), max(1, int(crop.height * s))
    canvas = Image.new("RGB", (128, 64), (114, 114, 114))
    canvas.paste(crop.resize((nw, nh)), ((128 - nw) // 2, (64 - nh) // 2))
    return canvas


# --- one scene per (px, plate), reused by every axis below ---------------------
# Boxes/OCR for the same frame must be compared against each other; re-rendering
# per axis would mix noise variation into the pad/mode/threshold signal.
EPS = {"cpu": det, "coreml": det_core}
CACHE = []
coreml_aborts = 0
for px in PX + [120, 260]:
    for w in WANTS:
        img = scene(render_plate(show(w), px), rng=R)
        x, s = letterbox(img)
        rowsets = {"cpu": rows_by_score(det.run(None, {DI: x})[0])}
        try:
            rowsets["coreml"] = rows_by_score(det_core.run(None, {DI: x})[0])
        except Exception:
            # CoreML EP aborts on zero-detection frames (see coreml_ep_zero_check.py):
            # count it as a frame the app would have lost, then carry on with CPU rows.
            coreml_aborts += 1
            rowsets["coreml"] = np.zeros((0, 7))
        CACHE.append({"px": px, "want": w, "img": img, "scale": s, "rows": rowsets})
print(f"  built {len(CACHE)} scenes; CoreML EP aborted on {coreml_aborts}"
      f" of them ({coreml_aborts / len(CACHE) * 100:.0f}%)")


def select(rows_, thr):
    """Threshold first, then greedy IoU suppression (what the app must do itself)."""
    out = []
    for r in rows_:
        if float(r[SCORE]) < thr:
            continue
        if any(iou(r[BOX], k[BOX]) > IOU_SUPPRESS for k in out):
            continue
        out.append(r)
    return out


def read(img, scale, box, pad=0.0, mode="stretch", engine=None):
    crop = build_crop(img, box, scale, pad, mode)
    x = ocr_preprocess(crop)
    logits = (engine or ocr).run(None, {OI: x})[0][0]
    return decode(logits), logits


print("\n== 1. per-plate detail (thr=0.05, pad=0 stretch = upstream crop) ==")
detail = {}
for c in CACHE:
    if c["px"] not in PX:
        continue
    rows = select(c["rows"]["cpu"], 0.05)
    key = f"{c['px']}:{show(c['want'])}"
    if not rows:
        raw = c["rows"]["cpu"]
        best = round(float(raw[0][SCORE]), 3) if len(raw) else None
        detail[key] = {"det": False, "raw_rows": int(len(raw)), "best_score": best}
        print(f"  {c['px']:4d}px {show(c['want']):9} MISS (raw rows={len(raw)}"
              f" best score={best})")
        continue
    b = rows[0]
    text, logits = read(c["img"], c["scale"], b[BOX])
    x1, y1, x2, y2 = unletterbox(b[BOX], c["scale"], c["img"].size)
    acc = sum(a == ch for a, ch in zip(text, c["want"])) / len(c["want"])
    detail[key] = {"det": True, "score": round(float(b[SCORE]), 3), "rows": len(rows),
                   "box_px": int(x2 - x1), "box_h": int(y2 - y1), "text": text,
                   "exact": text == c["want"], "char_acc": round(acc * 100, 1),
                   "ocr_conf": round(mean_slot_prob(logits), 3)}
    print(f"  {c['px']:4d}px {show(c['want']):9} score={b[SCORE]:.3f} rows={len(rows)}"
          f" box={int(x2 - x1):4d}x{int(y2 - y1):3d}px read={text:10}"
          f" exact={text == c['want']} char={acc * 100:5.1f}% conf={mean_slot_prob(logits):.3f}")

print("\n== 2. crop geometry ablation: pad x resize mode (identical boxes) ==")
geom = {}
for px in PX:
    sub = [c for c in CACHE if c["px"] == px]
    for pad in PADS:
        for mode in ("stretch", "aspect"):
            exact = hit = 0
            for c in sub:
                # floor must stay below the 180px score band (0.06-0.13), otherwise this
                # axis silently measures nothing at close range -- that was the probe-1 trap.
                rows = select(c["rows"]["cpu"], 0.02)
                if not rows:
                    continue
                hit += 1
                text, _ = read(c["img"], c["scale"], rows[0][BOX], pad, mode)
                exact += text == c["want"]
            geom[f"{px}:{pad}:{mode}"] = {"exact": f"{exact}/{hit}"}
            print(f"  {px:4d}px pad={pad:<5} {mode:7} exact {exact}/{hit}")

print("\n== 3. detector score threshold sweep (identical scenes) ==")
sweep = {}
for thr in THRESHOLDS:
    hit = exact = extra = 0
    for c in CACHE:
        rows = select(c["rows"]["cpu"], thr)
        if not rows:
            continue
        hit += 1
        extra += len(rows) - 1
        text, _ = read(c["img"], c["scale"], rows[0][BOX])
        exact += text == c["want"]
    sweep[str(thr)] = {"detected": f"{hit}/{len(CACHE)}", "exact": exact, "extra_boxes": extra}
    print(f"  thr {thr:<5} detect {sweep[str(thr)]['detected']:7} exact {exact:3}"
          f" extra_boxes {extra}")

print("\n== 4. false positives: same backdrop, plate pushed out of frame ==")
fp = {}
for label, kw in [("no_plate", dict(x_frac=2.0)), ("tiny_1px", dict(x_frac=0.5))]:
    bg = scene(render_plate(show("ABC1234"), 1), rng=R, **kw)
    x, s = letterbox(bg)
    rows = rows_by_score(det.run(None, {DI: x})[0])
    fp[label] = [round(float(r[SCORE]), 3) for r in rows[:5]]
    print(f"  {label:9} top scores {fp[label]}")

print("\n== 5. EP parity on *strings*, not floats ==")
bad_det = bad_str = dmax = omax = 0
for c in CACHE:
    a, b = select(c["rows"]["cpu"], 0.4), select(c["rows"]["coreml"], 0.4)
    bad_det += len(a) != len(b)
    if a and b:
        dmax = max(dmax, abs(float(a[0][SCORE]) - float(b[0][SCORE])))
    sa = [read(c["img"], c["scale"], r[BOX])[0] for r in a]
    sb = [read(c["img"], c["scale"], r[BOX])[0] for r in b]
    bad_str += sa != sb
    if a:
        xi = ocr_preprocess(build_crop(c["img"], a[0][BOX], c["scale"], 0.0, "stretch"))
        omax = max(omax, float(np.max(np.abs(
            ocr.run(None, {OI: xi})[0].astype('float64')
            - ocr_core.run(None, {OI: xi})[0].astype('float64')))))
print(f"  scenes={len(CACHE)} detector row-count mismatches={bad_det}"
      f" max top-score delta={float(dmax):.4f}")
print(f"  final plate-string mismatches (CPU det vs CoreML det)={bad_str}")
print(f"  ocr logit max_abs_diff across crops={float(omax):.3e}")

print("\n== 6. is the OCR head logits or probabilities? (decides the confidence formula) ==")
c = next(c for c in CACHE if select(c["rows"]["cpu"], 0.4))
_, logits = read(c["img"], c["scale"], select(c["rows"]["cpu"], 0.4)[0][BOX])
a = np.asarray(logits, dtype=np.float64)
print(f"  scene {show(c['want'])} read={decode(a)}")
print(f"  per-slot sum min/max: {a.sum(-1).min():.4f} / {a.sum(-1).max():.4f}"
      f"  (1.0 => already softmax probabilities)")
print(f"  raw max per slot: {' '.join(f'{v:.3f}' for v in a.max(-1))}")
print(f"  raw min value overall: {a.min():.4f} (negative => true logits)")
direct = float(np.mean(a.max(-1)))
after = mean_slot_prob(a)
print(f"  mean chosen-class prob taken directly={direct:.3f} vs re-softmaxed={after:.3f}"
      f"  <- use the former if row sums are 1")

(OUT / "m0_probe2.json").write_text(json.dumps(
    {"detail": detail, "geometry": geom, "thresholds": sweep, "false_positives": fp,
     "coreml_ep_abort_frames": coreml_aborts, "frames": len(CACHE),
     "ocr_head": {"slot_sum_min": float(a.sum(-1).min()), "slot_sum_max": float(a.sum(-1).max()),
                  "min_value": float(a.min()), "mean_prob_direct": direct,
                  "mean_prob_resoftmaxed": after},
     "ep_parity": {"scenes": len(CACHE), "det_row_mismatch": bad_det,
                   "plate_string_mismatch": bad_str,
                   "det_score_max_delta": float(dmax),
                   "ocr_logit_max_abs_diff": float(omax)}}, indent=2))
print("\nwrote", OUT / "m0_probe2.json")
