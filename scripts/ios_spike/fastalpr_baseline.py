import json, os, time, numpy as np, cv2
from PIL import Image, ImageDraw, ImageFont
from fast_alpr import ALPR

FONT = "/Users/yangqingyuan/Documents/ChatGPT/車牌/assets/fonts/TWPlateSans-Bold.ttf"
WANTS = ["ABC1234","AB1234","ADF1101","KKE1515","BCD0108","JAN5080","RDE6789","QFA1010"]

def show(w):
    return w[:3] + "-" + w[3:] if len(w) == 7 else w[:2] + "-" + w[2:]

def render(text, px):
    h = max(8, int(px / 2.37))
    img = Image.new("RGB", (px, h), (245, 247, 255))
    d = ImageDraw.Draw(img)
    f = ImageFont.truetype(FONT, max(4, int(h * 0.60)))
    bb = d.textbbox((0, 0), text, font=f)
    d.text(((px - (bb[2]-bb[0]))/2 - bb[0], (h - (bb[3]-bb[1]))/2 - bb[1]), text, font=f, fill=(0,0,0))
    return np.array(img)

alpr = ALPR(detector_model="yolo-v9-t-384-license-plate-end2end",
            ocr_model="cct-xs-v2-global-model",
            detector_providers=["CPUExecutionProvider"],
            ocr_providers=["CPUExecutionProvider"])
blank = np.zeros((384,384,3), dtype=np.uint8)
alpr.predict(blank)

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "out")
os.makedirs(OUT, exist_ok=True)
out = open(os.path.join(OUT, "fastalpr_baseline.jsonl"), "w")
t0 = time.time()
for px in [56,64,80,96,128,200]:
    for up in [1.0, 2.0]:
        for w in WANTS:
            rgb = render(show(w), px)
            if up != 1.0:
                rgb = cv2.resize(rgb, None, fx=up, fy=up, interpolation=cv2.INTER_CUBIC)
            bgr = cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)
            try:
                res = alpr.predict(bgr)
            except Exception as e:
                res = []
                print("ERR", px, up, w, repr(e)[:120])
            cands = []
            for r in res:
                if r.ocr and r.ocr.text:
                    confs = r.ocr.confidence or []
                    cands.append({"s": r.ocr.text, "c": float(min(confs)) if confs else 0.0,
                                  "w": float(r.detection.bounding_box.x2 - r.detection.bounding_box.x1) if getattr(r,"detection",None) else 0})
            rec = {"want": w, "px": px, "up": up, "cands": cands}
            out.write(json.dumps(rec, ensure_ascii=False) + "\n")
out.close()
print("done in %.1fs" % (time.time()-t0))
