"""Shared helpers for the M0 probes: plate rendering, scene compositing,
letterbox/crop post-processing, and the OCR decode alphabet.

Dependency-light on purpose (numpy + Pillow) so later probes reuse the same code
instead of copy/pasting and drifting.
"""
import pathlib
import time

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageDraw, ImageFont

HERE = pathlib.Path(__file__).resolve().parent
FONT = HERE.parent / "assets/fonts/TWPlateSans-Bold.ttf"
DETP = pathlib.Path.home() / (
    ".cache/open-image-models/yolo-v9-t-384-license-plate-end2end/"
    "yolo-v9-t-384-license-plates-end2end.onnx")
OCRP = pathlib.Path.home() / ".cache/fast-plate-ocr/cct-xs-v2-global-model/cct_xs_v2_global.onnx"
ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_"

# Match alpr_gate.draw_plate_card(): every character occupies its own fixed
# slot, while the glyph outlines keep their proportional advances.  In
# particular, do not let a narrow "1" pull its neighbours closer together.
SLOT_RATIO = 0.375
SEPARATOR_RATIO = 1.35

# detector row layout: [batch_index, x1, y1, x2, y2, class_id, score]
BOX = slice(1, 5)
LABEL, SCORE = 5, 6

# 6 car plates + old motorcycle `1234-ABC` + new motorcycle `A12-3456` (D-4 is P0)
WANTS = ["ABC1234", "ADF1101", "KKE1515", "BCD0108",
         "JAN5080", "RDE6789", "1234ABC", "A123456"]


def sess(path, providers=("CPUExecutionProvider",), threads=4):
    so = ort.SessionOptions()
    so.log_severity_level = 3
    so.intra_op_num_threads = threads
    return ort.InferenceSession(str(path), sess_options=so, providers=list(providers))


def bench(fn, n=20):
    fn()
    xs = []
    for _ in range(n):
        t = time.perf_counter()
        fn()
        xs.append((time.perf_counter() - t) * 1000)
    xs.sort()
    return {"p50": round(xs[len(xs) // 2], 1), "p95": round(xs[int(len(xs) * .95)], 1)}


def show(w):
    """Insert the hyphen a human would read off the plate."""
    digits = sum(c.isdigit() for c in w)
    letters = len(w) - digits
    if w[:1].isdigit():                       # old motorcycle: 1234-ABC
        return w[:4] + "-" + w[4:]
    if letters == 1:                           # new motorcycle: A12-3456 (spec §5)
        return w[:3] + "-" + w[3:]
    if letters == 3:
        return w[:3] + "-" + w[3:]
    return w[:2] + "-" + w[2:]


def draw_plate_text(draw, text, font, width, height, fill):
    """Center fixed character slots; return their widths in pixels.

    The service on :8099 draws the same fixed slots.  PIL would otherwise use
    TW Plate Sans's proportional advances, which make ``1111`` visibly bunch
    up.  The hyphen keeps a wider slot than an ordinary character.
    """
    ratios = [SLOT_RATIO * (SEPARATOR_RATIO if c == "-" else 1.0) for c in text]
    slots = [font.size * ratio for ratio in ratios]
    cursor = width / 2 - sum(slots) / 2
    for char, ratio in zip(text, slots):
        slot = ratio
        draw.text((cursor + slot / 2, height * 0.52), char, font=font,
                  fill=fill, anchor="mm")
        cursor += slot
    return slots


def render_plate(text, px, fixed_slots=False):
    """Render a plate, optionally with the 8099 app's fixed character slots.

    ``fixed_slots=False`` keeps the historical fixture renderer unchanged.  The
    plate-card preview uses ``True`` to mirror ``alpr_gate.draw_plate_card()``
    without narrowing the font's ``1`` glyph itself.
    """
    h = max(8, int(px / 2.37))
    img = Image.new("RGB", (px, h), (246, 248, 255))
    d = ImageDraw.Draw(img)
    if fixed_slots:
        size = max(5, int(h * 0.60))
        while size > 4:
            f = ImageFont.truetype(str(FONT), size)
            slots = [size * SLOT_RATIO * (SEPARATOR_RATIO if c == "-" else 1.0)
                     for c in text]
            heights = [d.textbbox((0, 0), c, font=f) for c in text]
            if (sum(slots) <= px * 0.88
                    and max(box[3] - box[1] for box in heights) <= h * 0.58):
                break
            size -= 1
        draw_plate_text(d, text, f, px, h, (12, 14, 20))
        return img
    f = ImageFont.truetype(str(FONT), max(5, int(h * 0.60)))
    bb = d.textbbox((0, 0), text, font=f)
    d.text(((px - (bb[2] - bb[0])) / 2 - bb[0], (h - (bb[3] - bb[1])) / 2 - bb[1]),
           text, font=f, fill=(12, 14, 20))
    return img


def scene(plate_img, x_frac=0.5, y_frac=0.62, size=(1280, 720), rng=None):
    """Paste the plate onto a car-like backdrop: bright body band + dark bumper."""
    rng = rng if rng is not None else np.random.default_rng(20261222)
    bg = Image.new("RGB", size, (74, 80, 92))
    d = ImageDraw.Draw(bg)
    d.rectangle((0, int(size[1] * .28), size[0], int(size[1] * .86)), fill=(150, 158, 172))
    d.rectangle((0, int(size[1] * .86), size[0], size[1]), fill=(42, 46, 54))
    w, h = plate_img.size
    bg.paste(plate_img, (int(size[0] * x_frac - w / 2), int(size[1] * y_frac - h / 2)))
    noise = np.asarray(bg).astype(np.int16) + rng.integers(
        -9, 10, (size[1], size[0]), dtype=np.int16)[..., None]
    return Image.fromarray(np.clip(noise, 0, 255).astype(np.uint8))


def letterbox(img, side=384, pad=114):
    w, h = img.size
    s = min(side / w, side / h)
    nw, nh = max(1, int(w * s)), max(1, int(h * s))
    canvas = Image.new("RGB", (side, side), (pad, pad, pad))
    canvas.paste(img.resize((nw, nh)), ((side - nw) // 2, (side - nh) // 2))
    x = np.asarray(canvas, dtype=np.float32).transpose(2, 0, 1)[None] / 255.0
    return np.ascontiguousarray(x), s


def ocr_preprocess(img, hw=(64, 128)):
    return np.asarray(img.resize((hw[1], hw[0])), dtype=np.uint8)[None]


def unletterbox(box, scale, orig_wh):
    """Map a 384-space box back to original pixel coordinates."""
    ow, oh = orig_wh
    ox, oy = (384 - ow * scale) / 2, (384 - oh * scale) / 2
    x1, y1, x2, y2 = [float(v) for v in box]
    return ((x1 - ox) / scale, (y1 - oy) / scale, (x2 - ox) / scale, (y2 - oy) / scale)


def crop_plate(img, box, scale, pad=0.08):
    """Un-letterbox a detector box, widen it, and crop it out of the scene."""
    X1, Y1, X2, Y2 = unletterbox(box, scale, img.size)
    X1 -= (X2 - X1) * pad
    X2 += (X2 - X1) * pad
    Y1 -= (Y2 - Y1) * pad
    Y2 += (Y2 - Y1) * pad
    return img.crop((max(0, int(X1)), max(0, int(Y1)),
                     min(img.width, int(X2)), min(img.height, int(Y2))))


def rows_by_score(a):
    a = np.asarray(a, dtype=np.float64)
    if a.ndim == 2 and a.shape[1] > SCORE:
        return a[np.argsort(-a[:, SCORE])]
    return a


def decode(logits):
    """CCT greedy decode: argmax per slot; `_` is the blank."""
    return "".join(ALPHABET[int(np.argmax(slot))] for slot in logits).replace("_", "")


def mean_slot_prob(logits):
    """Mean softmax probability of the chosen class per slot (OCR self-confidence)."""
    a = np.asarray(logits, dtype=np.float64)
    e = np.exp(a - a.max(axis=-1, keepdims=True))
    p = e / e.sum(axis=-1, keepdims=True)
    idx = np.argmax(a, axis=-1)
    return float(np.mean([p[i, idx[i]] for i in range(len(idx))]))

