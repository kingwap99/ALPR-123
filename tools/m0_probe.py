"""M0 probe #1: engine parity, output layout, and the real distance curve.

Unlike the earlier bare-card sweep (scripts/ios_spike), this renders plates into a
1280x720 scene and letterboxes them the way fast-alpr does, so the numbers here are
about *working distance*, not an off-domain crop.

Shared rendering/pre-processing lives in plate_render.py so probe #2 cannot drift.

Run: ./venv/bin/python m0_probe.py
"""
import json, pathlib, time
import numpy as np
import onnxruntime as ort
from plate_render import (ALPHABET, BOX, DETP, OCRP, WANTS, bench, crop_plate,
                         decode, letterbox, ocr_preprocess, render_plate, rows_by_score,
                         scene, sess, show)

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE / "out"
OUT.mkdir(exist_ok=True)
# one shared stream: same seed => byte-identical scenes across reruns and probes
R = np.random.default_rng(20261222)


det = sess(DETP)
ocr = sess(OCRP)
det_in = det.get_inputs()[0].name
det_out = [o.name for o in det.get_outputs()]
ocr_in = ocr.get_inputs()[0].name
ocr_out = [o.name for o in ocr.get_outputs()]

print("== 1. EP parity (CPU vs CoreML), same inputs ==")
xp = scene(render_plate(WANTS[0], 240), rng=R)
xin, _ = letterbox(xp)
ref = det.run(None, {det_in: xin})[0]
core = sess(DETP, ("CoreMLExecutionProvider", "CPUExecutionProvider"))
got = core.run(None, {det_in: xin})[0]
# layout: [batch_index, x1, y1, x2, y2, class_id, score]
r_, g_ = rows_by_score(ref), rows_by_score(got)
print(f"  detector rows cpu={r_.shape} coreml={g_.shape}")
for i, (a, b) in enumerate(zip(r_, g_)):
    print(f"    cpu[{i}]    " + " ".join(f"{v:.3f}" for v in a))
    print(f"    coreml[{i}] " + " ".join(f"{v:.3f}" for v in b))
if r_.shape == g_.shape:
    print(f"  max_abs_diff={np.max(np.abs(r_ - g_)):.3e}")
xo = ocr_preprocess(render_plate(WANTS[0], 240))
oref = ocr.run(None, {ocr_in: xo})
ocore = sess(OCRP, ("CoreMLExecutionProvider", "CPUExecutionProvider")).run(None, {ocr_in: xo})
print("  ocr max_abs_diff_plate="
      f"{np.max(np.abs(oref[0].astype('float64') - ocore[0].astype('float64'))):.3e}")

print("\n== 2. latency by provider (M1 Pro) ==")
lat = {}
for name, mdl, x in [("detector", det, xin), ("ocr", ocr, xo)]:
    lat[name + "_cpu"] = bench(lambda: mdl.run(None, {mdl.get_inputs()[0].name: x}))
    print(f"  {name:9} cpu {lat[name + '_cpu']}")
for name, path, x in [("detector", DETP, xin), ("ocr", OCRP, xo)]:
    m = sess(path, ("CoreMLExecutionProvider", "CPUExecutionProvider"))
    lat[name + "_coreml_ep"] = bench(lambda m=m, x=x: m.run(None, {m.get_inputs()[0].name: x}))
    print(f"  {name:9} coreml_ep {lat[name + '_coreml_ep']}")

print("\n== 3. detector output layout (single plate scene, cols: batch,x1,y1,x2,y2,label,score) ==")
print("  cpu rows sorted by score:", [[round(float(v), 3) for v in r] for r in rows_by_score(ref)])
scale_info = f"letterbox scale={letterbox(xp)[1]:.4f}"
print("  " + scale_info)

print("\n== 4. distance curve: plate pixel width -> detect / read ==")
curve = {}
for px in [60, 90, 120, 180, 260, 400]:
    hits = exact = 0; characc = 0.0; boxw_px = []
    for w in WANTS:
        img = scene(render_plate(show(w), px), rng=R)
        x, s = letterbox(img)
        r = det.run(None, {det_in: x})[0]
        if len(r) == 0:
            continue
        hits += 1
        b = r[0]
        crop = crop_plate(img, b[BOX], s)
        o = ocr.run(None, {ocr_in: ocr_preprocess(crop)})[0][0]
        text = decode(o)
        chars = sum(a == bch for a, bch in zip(text, w)) / len(w)
        characc += chars
        if text == w:
            exact += 1
        boxw_px.append(int(crop.width))
    curve[px] = {"detected": f"{hits}/{len(WANTS)}", "exact": f"{exact}/{len(WANTS)}",
                 "char_acc": round(characc / len(WANTS) * 100, 1),
                 "median_box_px": int(np.median(boxw_px)) if boxw_px else None}
    print(f"  plate {px:4d}px  detect {curve[px]['detected']:7} exact {curve[px]['exact']:6}"
          f" char_acc {curve[px]['char_acc']:5}%  median_box {curve[px]['median_box_px']}px")

(OUT / "m0_probe.json").write_text(json.dumps({"latency": lat, "curve": curve}, indent=2))
print("\nwrote", OUT / "m0_probe.json")
