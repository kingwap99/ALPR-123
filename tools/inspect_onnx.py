import onnxruntime as ort, pathlib

MODELS = {
    "plate_detector": pathlib.Path.home() / ".cache/open-image-models/yolo-v9-t-384-license-plate-end2end/yolo-v9-t-384-license-plates-end2end.onnx",
    "ocr": pathlib.Path.home() / ".cache/fast-plate-ocr/cct-xs-v2-global-model/cct_xs_v2_global.onnx",
}
for name, path in MODELS.items():
    print("=" * 60)
    print(name, path.name, f"{path.stat().st_size/1e6:.2f} MB" if path.exists() else "MISSING")
    if not path.exists():
        continue
    so = ort.SessionOptions()
    so.log_severity_level = 3
    sess = ort.InferenceSession(str(path), sess_options=so, providers=["CPUExecutionProvider"])
    for i in sess.get_inputs():
        print(f"  IN  {i.name:24} {i.type:12} {i.shape}")
    for o in sess.get_outputs():
        print(f"  OUT {o.name:24} {o.type:12} {o.shape}")
    meta = sess.get_modelmeta().custom_metadata_map
    if meta:
        print("  meta:", {k: (v[:70] + "...") if len(v) > 70 else v for k, v in list(meta.items())[:8]})
