"""M0 gate: ONNX -> CoreML conversion + numerical parity for both models.

Three variants matter for the iOS app:
  *_tensor : fixed float input, CoreML is a pure graph copy (safest reference)
  *_image  : CoreML takes an image/CVPixelBuffer directly, so Swift does no
             manual letterbox normalisation (must be proven equal)

Run: ./venv/bin/python convert.py
"""
import json, pathlib, time
import numpy as np
import onnx
import onnxruntime as ort
import coremltools as ct

OUT = pathlib.Path(__file__).resolve().parent / "models"
OUT.mkdir(exist_ok=True)
RNG = np.random.default_rng(20261222)

DET = pathlib.Path.home() / ".cache/open-image-models/yolo-v9-t-384-license-plate-end2end/yolo-v9-t-384-license-plates-end2end.onnx"
OCR = pathlib.Path.home() / ".cache/fast-plate-ocr/cct-xs-v2-global-model/cct_xs_v2_global.onnx"


def sess_of(path):
    so = ort.SessionOptions()
    so.log_severity_level = 3
    so.intra_op_num_threads = 4
    return ort.InferenceSession(str(path), sess_options=so, providers=["CPUExecutionProvider"])


def bench(fn, n=15):
    fn()
    xs = []
    for _ in range(n):
        t = time.perf_counter()
        fn()
        xs.append((time.perf_counter() - t) * 1000)
    xs.sort()
    return {"p50": round(xs[len(xs) // 2], 1), "p95": round(xs[int(len(xs) * .95)], 1)}


def parity(sess, out_names, pairs, tag):
    worst = 0.0
    for ort_in, core_in in pairs:
        ref = sess.run(None, {**ort_in})
        got = None
        for attempt in (lambda p: p, lambda p: p):
            try:
                got = core_in[1](core_in[0])
                break
            except Exception as exc:
                last = exc
        if got is None:
            print(f"    {tag} predictor failed: {last!r}"[:200])
            return None
        for name, r in zip(out_names, ref):
            g = np.asarray(got[name], dtype=np.float64)
            r = np.asarray(r, dtype=np.float64)
            if r.shape != g.shape:
                print(f"    {tag} shape mismatch ort{r.shape} vs coreml{g.shape}")
                return None
            worst = max(worst, float(np.max(np.abs(r - g))))
    return worst


def convert(path, inputs, cu=ct.ComputeUnit.CPU_ONLY):
    try:
        return ct.convert(str(path), inputs=inputs, compute_units=cu,
                          minimum_deployment_target=ct.target.iOS16)
    except Exception:
        return ct.convert(str(path), source="milinternal", inputs=inputs, compute_units=cu,
                          minimum_deployment_target=ct.target.iOS16)


report = {}

# ---------------- plate detector: float NCHW 384x384 ----------------
print("=" * 68)
print("plate_detector (yolo-v9-t end2end)")
sess = sess_of(DET)
in_name = sess.get_inputs()[0].name
out_names = [o.name for o in sess.get_outputs()]
raw = [RNG.integers(0, 256, size=(1, 384, 384, 3), dtype=np.uint8) for _ in range(6)]

# tensor variant: CoreML gets the already-normalised float NCHW
m_t = convert(DET, [ct.TensorType(name=in_name, shape=(1, 3, 384, 384), dtype=np.float32)])
p_t = m_t.make_predictor()
pairs = []
for r in raw:
    x = (r.transpose(0, 3, 1, 2).astype(np.float32) / 255.0)
    pairs.append(({in_name: x}, ({in_name: x}, lambda d, p=p_t: p(d))))
d = parity(sess, out_names, pairs, "tensor")
size = 0
m_t.save(str(OUT / "plate_detector_tensor.mlpackage"))
size = sum(f.stat().st_size for f in (OUT / "plate_detector_tensor.mlpackage").rglob("*") if f.is_file()) / 1e6
x0 = (raw[0].transpose(0, 3, 1, 2).astype(np.float32) / 255.0)
print(f"  tensor OK  size={size:.2f}MB  max_abs_diff={d}")
report["plate_detector_tensor"] = dict(converted=True, size_mb=round(size, 2), max_abs_diff=d,
                                       onnx_ms=bench(lambda: sess.run(None, {in_name: x0})),
                                       coreml_ms=bench(lambda: p_t({in_name: x0})))

# image variant: CoreML takes uint8 RGB, does /255 + NCHW itself
m_i = convert(DET, [ct.ImageType(name=in_name, shape=(1, 3, 384, 384),
                                color_layout="RGB", channel_first=True,
                                scale=1.0 / 255.0, bias=[0, 0, 0])])
m_i.save(str(OUT / "plate_detector_image.mlpackage"))
isize = sum(f.stat().st_size for f in (OUT / "plate_detector_image.mlpackage").rglob("*") if f.is_file()) / 1e6
p_i = m_i.make_predictor()
feed = raw[0][0]  # HWC uint8
try:
    got = p_i({in_name: feed})
    ref = sess.run(None, {in_name: (raw[0].transpose(0, 3, 1, 2).astype(np.float32) / 255.0)})
    dd = max(float(np.max(np.abs(np.asarray(ref[i], dtype=np.float64) - np.asarray(got[out_names[i]], dtype=np.float64))))
             for i in range(len(out_names)))
    print(f"  image  OK  size={isize:.2f}MB  max_abs_diff={dd:.3e}")
    report["plate_detector_image"] = dict(converted=True, size_mb=round(isize, 2), max_abs_diff=dd)
except Exception as exc:
    print("  image  feed failed:", repr(exc)[:220])
    report["plate_detector_image"] = dict(converted=True, feed_error=repr(exc)[:220])

# ---------------- OCR: uint8 NHWC 128x64 ----------------
print("=" * 68)
print("ocr (cct-xs-v2 global)")
sess2 = sess_of(OCR)
in2 = sess2.get_inputs()[0].name
out2 = [o.name for o in sess2.get_outputs()]
ocr_raw = [RNG.integers(0, 256, size=(1, 64, 128, 3), dtype=np.uint8) for _ in range(6)]

m_o = convert(OCR, [ct.TensorType(name=in2, shape=(1, 64, 128, 3), dtype=np.float32)])
m_o.save(str(OUT / "ocr_tensor.mlpackage"))
osize = sum(f.stat().st_size for f in (OUT / "ocr_tensor.mlpackage").rglob("*") if f.is_file()) / 1e6
p_o = m_o.make_predictor()
dd = 0.0
for r in ocr_raw:
    ref = sess2.run(None, {in2: r})
    got = p_o({in2: r.astype(np.float32)})
    dd = max(dd, max(float(np.max(np.abs(np.asarray(ref[i]) - np.asarray(got[out2[i]]))))
                     for i in range(len(out2))))
print(f"  tensor(float input, graph casts to uint8) size={osize:.2f}MB  max_abs_diff={dd:.3e}")
report["ocr_tensor"] = dict(converted=True, size_mb=round(osize, 2), max_abs_diff=dd,
                            onnx_ms=bench(lambda: sess2.run(None, {in2: ocr_raw[0]})),
                            coreml_ms=bench(lambda: p_o({in2: ocr_raw[0].astype(np.float32)})))

m_oi = convert(OCR, [ct.ImageType(name=in2, shape=(1, 64, 128, 3), color_layout="RGB",
                                 channel_first=False, scale=1.0, bias=[0, 0, 0])])
m_oi.save(str(OUT / "ocr_image.mlpackage"))
oisize = sum(f.stat().st_size for f in (OUT / "ocr_image.mlpackage").rglob("*") if f.is_file()) / 1e6
print(f"  image variant saved size={oisize:.2f}MB")
report["ocr_image"] = dict(converted=True, size_mb=round(oisize, 2))

(OUT / "convert_report.json").write_text(json.dumps(report, indent=2))
print("\nwrote", OUT / "convert_report.json")
