#!/usr/bin/env python3
"""Hang up the simplified characters that keep sliding into the iOS app's Chinese.

Why a script and not one more careful reading: the last cleanup went through a hand-written
character list, and it still left `不上传影像` on the settings screen.  A list is only as wide
as whoever wrote it, so this walks every tracked file through OpenCC's simplified-to-traditional
converter instead and reports whatever it had to change.

Whitelisted below are characters where OpenCC's traditional output is *not* what this project
wants.  `台` is the Taiwan standard (not `臺`), `干擾` really is written with `干`, and `才/吃/
群/表/核/游/只` are standard traditional forms whose variants (`纔喫羣錶覈遊隻`) OpenCC prefers.
`里` stays because the watch list stores real names — `陳里長` is a surname-plus-title and the
converter wants to turn it into `陳裏長`, which is simply a different (and wrong) word.
Those are documented decisions, not holes in the check: every other difference is a finding.

Scope is the iOS deliverable — `ios/**` plus the app spec.  The ALPR-123 gateway's own Chinese
docs are reported as information only, because this app must not quietly rewrite another
implementation's files.

Untracked files count too.  A file that has not been `git add`ed yet is precisely where a
simplified character was just typed, so `ls-files` alone would have skipped the newest risk.
Only untracked paths under the strict scope are read, so a scratch directory elsewhere in the
checkout cannot drown the report.

    tools/venv/bin/python tools/check_traditional.py          # exit 1 on findings
    tools/venv/bin/python tools/check_traditional.py --all     # include the gateway docs
"""

import argparse
import pathlib
import subprocess
import sys

from opencc import OpenCC

# Characters OpenCC "corrects" into variants we deliberately do not use.  `里` is the one in
# 里長/village chief: names on the watch list must not be rewritten (`陳里長` → `陳裏長`).
WHITELIST = set("台才吃群表干核游只里")

STRICT_ROOTS = ("ios",)
# The spec plus the two documents that describe *this* app's behaviour on a real phone.  They
# are quoted verbatim during device triage, so a wrong character there becomes a wrong instruction.
STRICT_FILES = ["docs/IOS_APP_SPEC.zh-TW.md",
                "docs/DEVICE_TEST_PLAN.zh-TW.md",
                "docs/APP_STORE_SUBMISSION.zh-TW.md"]
INFO_ROOTS = ("docs", "custom_components", "dashboard.html", "README.md")
SUFFIXES = {".swift", ".md", ".yml", ".yaml", ".py", ".json", ".plist", ".html"}


def tracked_files() -> list[str]:
    out = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                         capture_output=True, text=True, check=True)
    return [line for line in out.stdout.splitlines() if line]


def cached_files() -> set[str]:
    """Files already in the index — used to tell a new file from a pre-existing one."""
    out = subprocess.run(["git", "ls-files", "--cached"], capture_output=True, text=True, check=True)
    return set(out.stdout.splitlines())


def owned(path: str, roots: tuple[str, ...], files: list[str]) -> bool:
    if path in files:
        return True
    return any(path == root or path.startswith(root + "/") or root in pathlib.Path(path).parts
               for root in roots)


def findings(cc: OpenCC, path: pathlib.Path) -> list[str]:
    try:
        text = path.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return []
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        converted = cc.convert(line)
        marks = [(a, b) for a, b in zip(line, converted) if a != b and a not in WHITELIST]
        if marks:
            detail = " ".join(f"{a}→{b}" for a, b in dict.fromkeys(marks))
            found.append(f"{path}:{number}: {detail}  |  {line.strip()[:80]}")
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true",
                        help="also report the ALPR-123 gateway docs (information only)")
    args = parser.parse_args()

    cc = OpenCC("s2t")
    strict, info = [], []
    tracked_set = cached_files()
    for name in tracked_files():
        path = pathlib.Path(name)
        if path.suffix.lower() not in SUFFIXES:
            continue
        is_strict = owned(name, STRICT_ROOTS, STRICT_FILES)
        # Untracked scratch (a `work/` dump, a teammate's dropped folder) is only read when its
        # report would actually be used; tracked gateway files still get the information pass.
        untracked = name not in tracked_set
        is_info = args.all and owned(name, INFO_ROOTS, []) and not (untracked and path.parts[0] not in INFO_ROOTS)
        if not (is_strict or is_info):
            continue
        row = findings(cc, path)
        if is_strict:
            strict += row
        elif is_info:
            info += row

    for row in info:
        print(f"[info] {row}")
    for row in strict:
        print(row)

    if args.all and info:
        print(f"\n資訊（不擋）：gateway 文件尚有 {len(info)} 處，屬另一個實作，本腳本不順手改。")
    if strict:
        print(f"\nFAIL：iOS 交付範圍內有 {len(strict)} 處簡體字。")
        return 1
    print("OK：ios/ 與 IOS_APP_SPEC 全數為繁體（白名單字除外）。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
