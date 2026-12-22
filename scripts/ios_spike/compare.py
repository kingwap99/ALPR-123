#!/usr/bin/env python3
"""Compare Apple Vision OCR against the fast-alpr pipeline on shared renders.

Reads out/sweep.jsonl (Vision, produced by ocr_sweep.swift) and
out/fastalpr_baseline.jsonl (fast-alpr, produced by fastalpr_baseline.py) and
prints the per-width table used in docs/IOS_APP_SPEC.zh-TW.md.
"""
import json
import re
from collections import defaultdict
from pathlib import Path

OUT = Path(__file__).resolve().parent / "out"

# Taiwan new-style plates omit I, O and 4 (assets/fonts/README.md), so a Latin
# misread in a digit slot has exactly one legal repair.
DIGIT_TO_LETTER = {"0": "O", "1": "I", "2": "Z", "5": "S", "8": "B", "6": "G"}
LETTER_TO_DIGIT = {v: k for k, v in DIGIT_TO_LETTER.items()}
PLATE_TYPES = {
    "new_car": r"[A-Z]{3}[0-9]{4}",
    "old_car": r"[A-Z]{2}[0-9]{4}",
    "motorcycle_old": r"[0-9]{4}[A-Z]{3}",
    "motorcycle_new": r"[A-Z][0-9]{6}",
}


def norm(text: str) -> str:
    return re.sub(r"[^A-Z0-9]", "", text.upper())


def repair(candidate: str, want: str) -> bool:
    """True when the candidate is a legal-grammar repair of want's shape."""
    if len(candidate) != len(want):
        return False
    fixed = []
    for char, slot in zip(candidate, want):
        if slot.isdigit():
            fixed.append(char if char.isdigit() else LETTER_TO_DIGIT.get(char, char))
        else:
            fixed.append(DIGIT_TO_LETTER.get(char, char) if char.isdigit() else char)
    return "".join(fixed) == want and candidate != want


def load(name: str, key: str):
    path = OUT / name
    if not path.is_file():
        raise SystemExit(f"missing {path}; regenerate it first")
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()], key


def main() -> None:
    vision, _ = load("sweep.jsonl", "cands")
    alpr, _ = load("fastalpr_baseline.jsonl", "cands")

    v = defaultdict(lambda: [0, 0, 0])
    for row in vision:
        if not row["acc"]:
            continue  # accurate mode only; fast mode is measured separately
        cells = [norm(c["s"]) for c in row["cands"] if norm(c["s"])]
        bucket = v[row["px"]]
        bucket[0] += 1
        if cells and cells[0] == row["want"]:
            bucket[1] += 1
        if any(c == row["want"] or repair(c, row["want"]) for c in cells):
            bucket[2] += 1

    f = defaultdict(lambda: [0, 0, 0])
    for row in alpr:
        cells = [norm(c["s"]) for c in row["cands"]]
        bucket = f[row["px"]]
        bucket[0] += 1
        if cells:
            bucket[1] += 1
        if row["want"] in cells:
            bucket[2] += 1

    print(f"{'px':>4} | {'Vision top1':>11} | {'+grammar':>8} | {'ALPR detect':>11} | {'ALPR exact':>10}")
    for px in sorted(f):
        vb = v.get(px, [1, 0, 0])
        n, det, exact = f[px]
        print(f"{px:>4} | {vb[1] / vb[0] * 100:10.0f}% | {vb[2] / vb[0] * 100:7.0f}% "
              f"| {det / n * 100:10.0f}% | {exact / n * 100:9.0f}%")


if __name__ == "__main__":
    main()
