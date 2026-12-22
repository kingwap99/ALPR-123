"""Is the CoreML EP crash tied to zero detections, and can EP options dodge it?

probe #2 hit: `Input (/end2end/Add_1_output_0) has a dynamic shape ({-1}) but the
runtime shape ({0}) has zero elements. This is not supported by the CoreML EP.`
Handheld scanning returns empty frames most of the time, so this is not academic.

Run: ./venv/bin/python coreml_ep_zero_check.py
"""
import numpy as np
from plate_render import DETP, BOX, SCORE, letterbox, render_plate, rows_by_score, scene, sess, show
import pathlib

DI = "images"
R = np.random.default_rng(7)


def frame(px, seed_shift=0):
    if px == 0:
        return letterbox(scene(render_plate(" ", 8), rng=R))[0]      # plate out of frame
    return letterbox(scene(render_plate(show("ABC1234"), px), rng=R))[0]


def try_run(label, providers, x):
    try:
        s = sess(DETP, providers)
        out = s.run(None, {DI: x})[0]
        rows = rows_by_score(out)
        top = f"{float(rows[0][SCORE]):.3f}" if len(rows) else "-"
        print(f"  {label:34} OK    rows={len(rows)} top_score={top}")
        return True
    except Exception as e:
        msg = str(e).split("Status Message:")[-1].strip()[:110]
        print(f"  {label:34} FAIL  {msg}")
        return False


print("== zero-detection frame vs plate frame, per EP option ==")
empty, plate = frame(0), frame(240)
for label, prov in [
    ("CPU", ("CPUExecutionProvider",)),
    ("CoreML default", ("CoreMLExecutionProvider", "CPUExecutionProvider")),
    ("CoreML model_format=NEURALNETWORK",
     (("CoreMLExecutionProvider", {"model_format": "NEURALNETWORK"}), "CPUExecutionProvider")),
    ("CoreML only (no CPU fallback)", ("CoreMLExecutionProvider",)),
]:
    try_run(label + " / empty", prov, empty)
    try_run(label + " / plate", prov, plate)

print("\n== how often is a frame empty? (40 scenes, thr=0.4) ==")
s = sess(DETP, ("CPUExecutionProvider",))
n = empty_ct = 0
for px in [60, 90, 120, 180, 260, 400]:
    for w in ["ABC1234", "ADF1101", "1234ABC", "A123456"]:
        x, _ = letterbox(scene(render_plate(show(w), px), rng=R))
        rows = [r for r in rows_by_score(s.run(None, {DI: x})[0]) if float(r[SCORE]) >= 0.4]
        n += 1
        empty_ct += len(rows) == 0
print(f"  {empty_ct}/{n} frames would carry zero rows at thr=0.4 "
      f"({empty_ct / n * 100:.0f}% of frames hit the CoreML zero-shape path)")
