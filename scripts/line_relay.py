#!/usr/bin/env python3
"""LINE desktop relay: an HTTP endpoint that posts to LINE group chats.

Runs on a Mac that has the LINE desktop app installed and logged in. Any
program on the LAN can POST {chat, text, image_b64} to /notify, and the
relay opens the named chat, pastes the image and text, and sends it using
AppleScript + Quartz. Requests are serialised because the automation
drives the real UI.

Usage:
    python3 line_relay.py --port 8098            # serve (needs pyobjc Quartz)
    python3 line_relay.py --selftest CHAT        # send a test message + image

Config: ~/.config/line-relay/config.json {"token": "..."} (optional).
Set LINE_RELAY_CONFIG / LINE_RELAY_IMAGE_DIR to use different paths.
"""

from __future__ import annotations

import argparse
import base64
import json
import logging
import os
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LOG = logging.getLogger("line-relay")

# Kept so existing installs (the relay started life inside ALPR-123) keep
# working when the code is updated in place.
LEGACY_CONFIG_PATH = Path.home() / ".config" / "alpr-line-relay" / "config.json"
LEGACY_IMAGE_DIR = Path.home() / "Library" / "Application Support" / "alpr-line-relay" / "images"


def _resolve_config_path() -> Path:
    env = os.environ.get("LINE_RELAY_CONFIG")
    if env:
        return Path(env).expanduser()
    preferred = Path.home() / ".config" / "line-relay" / "config.json"
    if not preferred.exists() and LEGACY_CONFIG_PATH.exists():
        return LEGACY_CONFIG_PATH
    return preferred


def _resolve_image_dir() -> Path:
    env = os.environ.get("LINE_RELAY_IMAGE_DIR")
    if env:
        return Path(env).expanduser()
    preferred = Path.home() / "Library" / "Application Support" / "line-relay" / "images"
    if not preferred.parent.exists() and LEGACY_IMAGE_DIR.parent.exists():
        return LEGACY_IMAGE_DIR
    return preferred


CONFIG_PATH = _resolve_config_path()
IMAGE_DIR = _resolve_image_dir()
MAX_IMAGE_BYTES = 8 * 1024 * 1024
MAX_TEXT_CHARS = 4500
RETRY_ATTEMPTS = 3
RETRY_DELAY = 8
DELIVERED_MAX = 500

_ui_lock = threading.Lock()
_pending_lock = threading.Lock()
_pending = 0
_last_delivery: dict = {}
_delivered_lock = threading.Lock()


def _delivered_path() -> Path:
    return CONFIG_PATH.parent / "delivered.json"


def _load_delivered() -> dict:
    try:
        return json.loads(_delivered_path().read_text())
    except Exception:
        return {}


def _already_delivered(message_id: str) -> bool:
    with _delivered_lock:
        return message_id in _load_delivered()


def _remember_delivery(message_id: str) -> None:
    with _delivered_lock:
        data = _load_delivered()
        data[message_id] = int(time.time())
        if len(data) > DELIVERED_MAX:
            for key in sorted(data, key=data.get)[: len(data) - DELIVERED_MAX]:
                data.pop(key, None)
        try:
            path = _delivered_path()
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps(data, ensure_ascii=False))
            tmp.replace(path)
        except Exception as exc:
            LOG.warning("cannot persist dedupe store: %s", exc)


def wake_display(seconds: int = 10) -> None:
    """Wake a sleeping display so UI automation can run unattended."""
    try:
        subprocess.run(["caffeinate", "-u", "-t", str(seconds)], timeout=seconds + 5)
    except Exception as exc:
        LOG.debug("caffeinate skipped: %s", exc)


def split_message(text: str, limit: int = MAX_TEXT_CHARS) -> list[str]:
    """Split long text on line boundaries so each part fits one LINE message."""
    if len(text) <= limit:
        return [text]
    parts: list[str] = []
    buffer = ""
    for block in text.split("\n"):
        candidate = block if not buffer else buffer + "\n" + block
        if len(candidate) <= limit:
            buffer = candidate
            continue
        if buffer:
            parts.append(buffer)
            buffer = ""
        while len(block) > limit:
            parts.append(block[:limit])
            block = block[limit:]
        buffer = block
    if buffer:
        parts.append(buffer)
    return parts or [text[:limit]]


def load_token() -> str:
    try:
        return str(json.loads(CONFIG_PATH.read_text()).get("token") or "")
    except Exception:
        return ""


def _osascript(script: str) -> str:
    result = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        raise RuntimeError(f"AppleScript failed: {result.stderr.strip()}")
    return result.stdout.strip()


def line_running() -> bool:
    try:
        out = _osascript('tell application "System Events" to get name of every process whose name is "LINE"')
        return "LINE" in out
    except Exception:
        return False


def _wait_for_line_window(timeout: float = 30.0) -> bool:
    """Wait until LINE has a main window after a cold start."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            _osascript(
                'tell application "System Events" to tell process "LINE" '
                'to get position of window "LINE"'
            )
            return True
        except RuntimeError:
            time.sleep(1.0)
    return False


def _main_window() -> str:
    """Return the AppleScript reference for LINE's main chat window.

    LINE opens transient popovers (notification, tooltip) that become
    "window 1"; addressing the window by name avoids typing into those.
    """
    try:
        _osascript(
            'tell application "System Events" to tell process "LINE" '
            'to get position of window "LINE"'
        )
        return 'window "LINE"'
    except RuntimeError:
        return "window 1"


def _line_window() -> tuple[str, int, int, int, int]:
    _osascript('tell application "LINE" to activate')
    time.sleep(1.2)
    win = _main_window()
    raw = _osascript(
        'tell application "System Events" to tell process "LINE" '
        f"to get {{position of {win}, size of {win}}}"
    )
    numbers = [int(float(value)) for value in raw.replace(",", " ").split()]
    if len(numbers) != 4:
        raise RuntimeError(f"cannot read LINE window bounds: {raw!r}")
    return win, numbers[0], numbers[1], numbers[2], numbers[3]


def _click(x: int, y: int) -> None:
    import Quartz

    point = Quartz.CGPointMake(x, y)
    Quartz.CGEventPost(
        Quartz.kCGHIDEventTap,
        Quartz.CGEventCreateMouseEvent(None, Quartz.kCGEventMouseMoved, point, 0),
    )
    time.sleep(0.05)
    Quartz.CGEventPost(
        Quartz.kCGHIDEventTap,
        Quartz.CGEventCreateMouseEvent(None, Quartz.kCGEventLeftMouseDown, point, 0),
    )
    time.sleep(0.06)
    Quartz.CGEventPost(
        Quartz.kCGHIDEventTap,
        Quartz.CGEventCreateMouseEvent(None, Quartz.kCGEventLeftMouseUp, point, 0),
    )


def _keys(key_cmd: str) -> None:
    template = """
tell application "System Events"
  tell process "LINE"
    {key_cmd}
  end tell
end tell
"""
    _osascript(template.format(key_cmd=key_cmd))


def _type_text(text: str) -> None:
    subprocess.run(["pbcopy"], input=text.encode("utf-8"), check=True, timeout=10)
    _keys('keystroke "v" using command down')


def _copy_image(path: Path) -> None:
    _osascript(f'set the clipboard to (read (POSIX file "{path}") as JPEG picture)')


def _ui_pos(expr: str) -> tuple[int, int]:
    raw = _osascript(
        'tell application "System Events" to tell process "LINE" '
        f"to get position of {expr}"
    )
    nums = [int(float(v)) for v in raw.replace(",", " ").split()]
    if len(nums) != 2:
        raise RuntimeError(f"cannot read UI position: {raw!r}")
    return nums[0], nums[1]


def _ui_size(expr: str) -> tuple[int, int]:
    raw = _osascript(
        'tell application "System Events" to tell process "LINE" '
        f"to get size of {expr}"
    )
    nums = [int(float(v)) for v in raw.replace(",", " ").split()]
    if len(nums) != 2:
        raise RuntimeError(f"cannot read UI size: {raw!r}")
    return nums[0], nums[1]


# LINE 9.x exposes the search field directly under the outer splitter
# group, while older builds nested it one level deeper. Try both.
_SEARCH_PATHS = (
    "text field 1 of splitter group 1 of {win}",
    "text field 1 of splitter group 1 of splitter group 1 of {win}",
)
_COMPOSE_PATHS = (
    "text area 1 of splitter group 1 of splitter group 1 of {win}",
    "text area 1 of splitter group 1 of {win}",
)


def _first_expr(paths: tuple[str, ...], win: str) -> str:
    last = None
    for path in paths:
        expr = path.format(win=win)
        try:
            _ui_pos(expr)
            return expr
        except RuntimeError as exc:
            last = exc
    raise RuntimeError(f"LINE UI element not found: {last}")


def _set_value(expr: str, value: str) -> None:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    _osascript(
        'tell application "System Events" to tell process "LINE" to set value of '
        + expr
        + f' to "{escaped}"'
    )


def _compose_value(win: str) -> str:
    expr = _first_expr(_COMPOSE_PATHS, win)
    return _osascript(
        'tell application "System Events" to tell process "LINE" to get value of '
        + expr
    )


def _search_value(win: str) -> str:
    expr = _first_expr(_SEARCH_PATHS, win)
    return _osascript(
        'tell application "System Events" to tell process "LINE" to get value of '
        + expr
    )


def open_chat(chat_name: str) -> tuple[str, int, int, int, int]:
    """Open a chat via the search box; returns window reference and bounds."""
    win, wx, wy, ww, wh = _line_window()
    search = _first_expr(_SEARCH_PATHS, win)
    sx, sy = _ui_pos(search)
    sw, sh = _ui_size(search)
    _click(sx + sw // 2, sy + sh // 2)
    time.sleep(0.5)
    _keys('keystroke "a" using command down')
    _keys("key code 51")
    time.sleep(0.2)
    _type_text(chat_name)
    time.sleep(2.0)
    try:
        typed = _search_value(win)
    except RuntimeError:
        typed = ""
    if chat_name.lower() not in typed.lower():
        LOG.info("search box holds %r, retyping chat name", typed)
        _click(sx + sw // 2, sy + sh // 2)
        time.sleep(0.4)
        _keys('keystroke "a" using command down')
        _keys("key code 51")
        _type_text(chat_name)
        time.sleep(2.0)
        if chat_name.lower() not in _search_value(win).lower():
            LOG.info("paste did not land; writing the search field directly")
            _set_value(search, chat_name)
            time.sleep(1.8)
            if chat_name.lower() not in _search_value(win).lower():
                raise RuntimeError("chat name did not land in the search box; aborting")
    # Click the first search result just below the search field.
    _click(sx + sw // 2, sy + sh + 34)
    time.sleep(1.5)
    return win, wx, wy, ww, wh


def _compose_click(win: str) -> None:
    expr = _first_expr(_COMPOSE_PATHS, win)
    cx, cy = _ui_pos(expr)
    cw, ch = _ui_size(expr)
    _click(cx + cw // 2, cy + ch // 2)


def _fill_compose(win: str, text: str) -> None:
    """Put text in the compose box.

    Cmd+V is swallowed by LINE's compose view on some builds, while writing
    the accessibility value works and keeps CJK/emoji intact. Fall back to
    synthetic typing when the value does not stick.
    """
    expr = _first_expr(_COMPOSE_PATHS, win)
    try:
        _set_value(expr, text)
    except RuntimeError as exc:
        LOG.debug("AX fill failed: %s", exc)
    time.sleep(0.5)
    try:
        filled = _osascript(
            'tell application "System Events" to tell process "LINE" to get value of '
            + expr
        )
    except RuntimeError:
        filled = ""
    probe = text.strip().splitlines()[0][:12]
    if probe and probe not in filled:
        LOG.info("AX fill did not hold; typing the text instead")
        _compose_click(win)
        time.sleep(0.3)
        _type_text(text)
        time.sleep(0.8)


ATTACH_DIR = Path.home() / "Downloads"


def _send_image_via_panel(win: str, image_path: Path) -> bool:
    """Send an image through LINE's own file picker.

    Clipboard paste (Cmd+V) fails silently on macOS builds where the app has
    no paste permission, so stage the picture in Downloads, open the chat's
    file picker, click the freshly copied file and press Open. LINE sends the
    file straight away, so no Enter is needed afterwards.
    """
    target = ATTACH_DIR / f"line-relay-{int(time.time() * 1000)}.jpg"
    try:
        ATTACH_DIR.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(image_path, target)
    except Exception as exc:
        LOG.warning("cannot stage image for file send: %s", exc)
        return False

    sheet = 'splitter group 1 of sheet 1 of window "LINE"'

    def sheet_count() -> int:
        try:
            raw = _osascript(
                'tell application "System Events" to tell process "LINE" '
                f"to get count of sheets of {win}"
            )
            return int(raw)
        except (RuntimeError, ValueError):
            return 0

    try:
        _osascript(
            'tell application "System Events" to tell process "LINE" '
            f'to click button "傳送檔案" of splitter group 1 of splitter group 1 of {win}'
        )
        for _ in range(20):
            time.sleep(0.3)
            if sheet_count():
                break
        else:
            LOG.warning("file picker did not open")
            return False

        # The picker animates in and fills the list a moment later.
        time.sleep(2.0)
        try:
            sheet_x, sheet_y = _ui_pos(f"sheet 1 of {win}")
        except RuntimeError:
            sheet_x, sheet_y = _ui_pos(sheet)
        LOG.info("file picker sheet at %s,%s", sheet_x, sheet_y)
        # The list starts ~65 px below the sheet top and the first file row is
        # ~44 px into it; 109 px is the row under the date header.
        enabled = "false"
        for dy in (109, 135, 161, 83):
            _click(sheet_x + 245, sheet_y + dy)
            time.sleep(0.9)
            try:
                enabled = _osascript(
                    'tell application "System Events" to tell process "LINE" '
                    f'to get enabled of button "打開" of {sheet}'
                ).strip().lower()
            except RuntimeError:
                enabled = "false"
            LOG.info("file picker row +%s open enabled=%s", dy, enabled)
            if enabled == "true":
                break
        if enabled != "true":
            LOG.warning("file picker did not select the staged image")
            try:
                _osascript(
                    'tell application "System Events" to tell process "LINE" '
                    f'to click button "取消" of {sheet}'
                )
            except RuntimeError:
                pass
            return False
        _osascript(
            'tell application "System Events" to tell process "LINE" '
            f'to click button "打開" of {sheet}'
        )
        for _ in range(20):
            time.sleep(0.3)
            if not sheet_count():
                time.sleep(0.8)
                return True
        LOG.warning("file picker stayed open after Open")
        return False
    except RuntimeError as exc:
        LOG.warning("file send failed: %s", exc)
        return False
    finally:
        try:
            target.unlink(missing_ok=True)
        except Exception:
            pass


def send_to_chat(chat_name: str, text: str, image_path: Path | None = None) -> None:
    try:
        win, wx, wy, ww, wh = open_chat(chat_name)
    except RuntimeError as error:
        if "window" not in str(error):
            raise
        LOG.info("LINE has no window; launching and waiting for it")
        subprocess.run(["open", "-a", "LINE"], check=False, timeout=15)
        if not _wait_for_line_window(30.0):
            raise RuntimeError("LINE window did not appear after launch")
        # A cold LINE needs a moment before the chat view accepts a paste.
        time.sleep(3.0)
        win, wx, wy, ww, wh = open_chat(chat_name)

    if image_path is not None:
        if not _send_image_via_panel(win, image_path):
            LOG.warning("file send failed; falling back to clipboard paste")
            _compose_click(win)
            time.sleep(0.4)
            _copy_image(image_path)
            time.sleep(0.6)
            _keys('keystroke "v" using command down')
            time.sleep(2.5)
            _keys("key code 36")
            time.sleep(2.5)

    _compose_click(win)
    time.sleep(0.4)
    try:
        leftover = _compose_value(win)
    except RuntimeError:
        leftover = ""
    if leftover.strip():
        _keys('keystroke "a" using command down')
        _keys("key code 51")
        time.sleep(0.3)
    _fill_compose(win, text)
    time.sleep(0.4)
    marker = text.strip().splitlines()[0][:8]
    pasted = False
    for _ in range(8):
        time.sleep(0.4)
        try:
            if marker in _compose_value(win):
                pasted = True
                break
        except RuntimeError:
            pass
    if not pasted:
        raise RuntimeError("text did not land in the LINE compose box; aborting")
    _keys("key code 36")
    sent = False
    for _ in range(10):
        time.sleep(0.5)
        try:
            if not _compose_value(win).strip():
                sent = True
                break
        except RuntimeError:
            pass
    if not sent:
        raise RuntimeError("compose box did not clear after Enter; message not sent")


def prune_images(days: int = 7) -> None:
    cutoff = time.time() - days * 86400
    try:
        for path in IMAGE_DIR.glob("*.jpg"):
            if path.stat().st_mtime < cutoff:
                path.unlink(missing_ok=True)
    except Exception as exc:
        LOG.warning("image prune failed: %s", exc)


def handle_notify(payload: dict) -> dict:
    global _pending, _last_delivery
    chat = str(payload.get("chat") or "").strip()
    text = str(payload.get("text") or "").strip()
    image_b64 = str(payload.get("image_b64") or "")
    message_id = str(payload.get("id") or "").strip()
    if not chat or not text:
        raise ValueError("chat and text are required")
    if message_id and _already_delivered(message_id):
        LOG.info("duplicate id %s for %r ignored", message_id, chat)
        return {"ok": True, "duplicate": True}
    image_path = None
    if image_b64:
        raw = base64.b64decode(image_b64)
        if len(raw) > MAX_IMAGE_BYTES:
            raise ValueError("image too large")
        IMAGE_DIR.mkdir(parents=True, exist_ok=True)
        image_path = IMAGE_DIR / f"{time.strftime('%Y%m%d-%H%M%S')}-{threading.get_ident()}.jpg"
        image_path.write_bytes(raw)
    parts = split_message(text)
    with _pending_lock:
        _pending += 1
    try:
        attempt = 0
        while True:
            attempt += 1
            try:
                with _ui_lock:
                    wake_display()
                    for index, part in enumerate(parts):
                        send_to_chat(chat, part, image_path if index == 0 else None)
                break
            except RuntimeError as exc:
                # "compose box did not clear" means Enter was pressed but the
                # box looks busy; the message may already be out, so retrying
                # could duplicate it. Everything else failed before Enter.
                ambiguous = "compose box did not clear" in str(exc)
                if ambiguous or attempt >= RETRY_ATTEMPTS:
                    raise
                LOG.warning("send attempt %d/%d failed (%s); retrying", attempt, RETRY_ATTEMPTS, exc)
                time.sleep(RETRY_DELAY * attempt)
    finally:
        with _pending_lock:
            _pending -= 1
    if message_id:
        _remember_delivery(message_id)
    _last_delivery = {
        "chat": chat,
        "at": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "parts": len(parts),
        "chars": len(text),
        "image": bool(image_path),
        "id": message_id,
    }
    LOG.info("delivered to %r (image=%s parts=%d chars=%d)", chat, bool(image_path), len(parts), len(text))
    return {"ok": True, "parts": len(parts)}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        LOG.info("%s - %s", self.address_string(), fmt % args)

    def _json(self, code: int, body: dict) -> None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _authorized(self) -> bool:
        token = load_token()
        return not token or self.headers.get("X-Relay-Token") == token

    def do_GET(self):
        if self.path != "/health":
            self._json(404, {"detail": "not found"})
            return
        if not self._authorized():
            self._json(403, {"detail": "bad token"})
            return
        with _pending_lock:
            pending = _pending
        self._json(
            200,
            {
                "ok": True,
                "line_running": line_running(),
                "pending": pending,
                "last_delivery": _last_delivery or None,
            },
        )

    def do_POST(self):
        if self.path != "/notify":
            self._json(404, {"detail": "not found"})
            return
        if not self._authorized():
            self._json(403, {"detail": "bad token"})
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > MAX_IMAGE_BYTES * 2:
                raise ValueError("bad content length")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            result = handle_notify(payload)
            self._json(200, result)
        except ValueError as exc:
            self._json(400, {"detail": str(exc)})
        except Exception as exc:
            LOG.error("notify failed: %s", exc)
            self._json(500, {"detail": str(exc)})


def main() -> int:
    parser = argparse.ArgumentParser(description="ALPR LINE desktop relay")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8098)
    parser.add_argument("--selftest", metavar="CHAT", help="send a test message to CHAT and exit")
    parser.add_argument("--image", help="optional jpg to attach in selftest")
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    IMAGE_DIR.mkdir(parents=True, exist_ok=True)

    if args.selftest:
        text = f"✅ ALPR LINE relay test\n{time.strftime('%Y-%m-%d %H:%M:%S')}"
        send_to_chat(args.selftest, text, Path(args.image) if args.image else None)
        print("selftest sent")
        return 0

    prune_images()
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    LOG.info("config: %s", CONFIG_PATH)
    LOG.info("images: %s", IMAGE_DIR)
    LOG.info("line relay listening on %s:%s (token %s)", args.host, args.port, "set" if load_token() else "unset")
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
