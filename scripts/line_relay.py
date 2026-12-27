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
import hashlib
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


class SendInFlight(RuntimeError):
    """Raised when the same message id is already being delivered."""


_opened_lock = threading.Lock()
_opened_images: dict[str, int] = {}
_inflight_lock = threading.Lock()
_inflight: set[str] = set()


def _image_already_opened(token: str) -> bool:
    if not token:
        return False
    with _opened_lock:
        return token in _opened_images


def _mark_image_opened(token: str) -> None:
    """Record that the file dialog's Open was pressed for this picture.

    The caller may still judge the send as failed if the row check cannot see
    the new message. Remembering the click means a retry - which is exactly
    what a client that timed out will do - re-sends the text but not a second
    copy of the same photo.
    """
    if not token:
        return
    with _opened_lock:
        _opened_images[token] = int(time.time())
        if len(_opened_images) > DELIVERED_MAX:
            for key in sorted(_opened_images, key=_opened_images.get)[: len(_opened_images) - DELIVERED_MAX]:
                _opened_images.pop(key, None)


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


def _line_panes_ready() -> bool:
    """True when the chat panes this relay clicks on really exist.

    A LINE window can come back from a broken state while still showing only
    the friends list: no splitter group, no search field and no compose box.
    Waiting on "a window exists" alone reports success there and every retry
    fails on the same missing pane.
    """
    win = 'window "LINE"'
    try:
        _osascript(
            'tell application "System Events" to tell process "LINE" '
            f"to get splitter group 1 of {win}"
        )
    except RuntimeError:
        return False
    try:
        _first_expr(_SEARCH_PATHS, win)
    except RuntimeError:
        return False
    return True


def _wait_for_line_window(timeout: float = 30.0) -> bool:
    """Wait until LINE has a main window whose chat panes can be driven."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if _line_panes_ready():
            return True
        time.sleep(1.0)
    return False


def _relaunch_line(timeout: float = 45.0) -> bool:
    """Reopen the chat window, restarting the app if that is not enough."""
    subprocess.run(["open", "-a", "LINE"], check=False, timeout=15)
    if _wait_for_line_window(min(12.0, timeout)):
        return True
    LOG.info("LINE window is unusable; restarting the app")
    subprocess.run(["killall", "-TERM", "LINE"], check=False, timeout=15)
    time.sleep(4.0)
    subprocess.run(["open", "-a", "LINE"], check=False, timeout=15)
    return _wait_for_line_window(timeout)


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


# The message list and the compose box used to be addressed by a hardcoded
# sibling index ("UI element 17"). LINE moves whole panes around between
# builds, and a conversation without an input box (a group you were removed
# from, or a chat list with nothing open) shifts that index by one. The lookup
# then fails silently, a photo that really was sent gets judged as undelivered,
# and every retry posts another copy. Walk the tree by role instead.
_pane_cache: dict[str, dict] = {}


def _scan_panes(win: str) -> dict:
    """Return {"list": expr|None, "compose": expr|None} for the open chat."""
    script = f'''
tell application "System Events"
  tell process "LINE"
    set paneGroup to splitter group 1 of {win}
    set out to ""
    repeat with i from 1 to (count of UI elements of paneGroup)
      set el to UI element i of paneGroup
      try
        set nLists to count of lists of el
      on error
        set nLists to 0
      end try
      try
        set nAreas to count of text areas of el
      on error
        set nAreas to 0
      end try
      try
        set elRole to role of el
      on error
        set elRole to "unknown"
      end try
      set out to out & i & ":" & nLists & "," & nAreas & "," & elRole & ";"
    end repeat
    return out
  end tell
end tell
'''
    try:
        report = _osascript(script)
    except RuntimeError as exc:
        LOG.debug("pane scan failed: %s", exc)
        return {"list": None, "compose": None}

    group = f"splitter group 1 of {win}"
    nested: list[str] = []
    direct: list[str] = []
    compose: str | None = None
    for chunk in report.split(";"):
        index, separator, counts = chunk.partition(":")
        if not separator or not counts:
            continue
        fields = counts.split(",")
        if len(fields) != 3:
            continue
        try:
            n_lists = int(fields[0])
            n_areas = int(fields[1])
        except ValueError:
            continue
        index = index.strip()
        if n_lists:
            nested.append(f"list 1 of UI element {index} of {group}")
        if n_areas and compose is None:
            compose = f"text area 1 of UI element {index} of {group}"
        if fields[2].strip() == "AXList":
            direct.append(f"UI element {index} of {group}")

    message_list = _richest_list(nested) or _richest_list(direct)
    return {"list": message_list, "compose": compose}


def _richest_list(candidates: list[str]) -> str | None:
    """Pick the list with the most rows; that is the conversation, not the sidebar."""
    best: str | None = None
    best_rows = -1
    for expr in candidates:
        try:
            raw = _osascript(
                'tell application "System Events" to tell process "LINE" '
                f"to get count of rows of {expr}"
            )
            rows = int(raw)
        except (RuntimeError, ValueError):
            continue
        if rows > best_rows:
            best, best_rows = expr, rows
    return best


def _pane_map(win: str, refresh: bool = False) -> dict:
    if not refresh:
        cached = _pane_cache.get(win)
        if cached and (cached.get("list") or cached.get("compose")):
            return cached
    found = _scan_panes(win)
    if found.get("list") or found.get("compose"):
        _pane_cache[win] = found
        LOG.debug("pane map for %s: %s", win, found)
    return found


def _list_expr(win: str, refresh: bool = False) -> str:
    expr = _pane_map(win, refresh).get("list")
    if not expr:
        raise RuntimeError("cannot find the LINE message list in this window")
    return expr


def _compose_expr(win: str, refresh: bool = False) -> str:
    expr = _pane_map(win, refresh).get("compose")
    if not expr:
        for path in _COMPOSE_PATHS:
            candidate = path.format(win=win)
            try:
                _ui_pos(candidate)
            except RuntimeError:
                continue
            expr = candidate
            break
    if not expr:
        raise RuntimeError(
            "the LINE conversation has no input box (no chat open, or the chat is read-only)"
        )
    return expr


def _set_value(expr: str, value: str) -> None:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    _osascript(
        'tell application "System Events" to tell process "LINE" to set value of '
        + expr
        + f' to "{escaped}"'
    )


def _compose_value(win: str) -> str:
    expr = _compose_expr(win)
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
    # A miss on that click, or a chat this account cannot write to (a group it
    # was removed from has no input box), used to surface only when the compose
    # lookup failed much later - after a file dialog round trip had already put
    # a picture into whatever chat was on screen. Check now instead.
    try:
        _compose_expr(win, refresh=True)
    except RuntimeError as exc:
        raise RuntimeError(f"chat {chat_name!r} did not open for writing: {exc}") from exc
    return win, wx, wy, ww, wh


def _compose_click(win: str) -> None:
    expr = _compose_expr(win)
    cx, cy = _ui_pos(expr)
    cw, ch = _ui_size(expr)
    _click(cx + cw // 2, cy + ch // 2)


def _fill_compose(win: str, text: str) -> None:
    """Put text in the compose box.

    Cmd+V is swallowed by LINE's compose view on some builds, while writing
    the accessibility value works and keeps CJK/emoji intact. Fall back to
    synthetic typing when the value does not stick.
    """
    expr = _compose_expr(win)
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


def _message_rows(win: str) -> int:
    """Number of rows in the open conversation, or 0 when unreadable."""
    for refresh in (False, True):
        try:
            expr = _list_expr(win, refresh=refresh)
        except RuntimeError:
            return 0
        try:
            raw = _osascript(
                'tell application "System Events" to tell process "LINE" '
                f"to get count of rows of {expr}"
            )
            return int(raw)
        except (RuntimeError, ValueError):
            # A pane that was cached moments ago can vanish when the chat
            # changes under us, so rescan once before reporting nothing.
            if not refresh:
                continue
            return 0
    return 0


def _image_arrived(win: str, staged_name: str, before: int) -> bool:
    """True when the conversation gained a photo row for the staged file.

    LINE shows a sent picture as a row whose text is the original file name,
    so a match on the staged name proves the upload really happened instead of
    only the file dialog closing.
    """
    for _ in range(10):
        time.sleep(0.5)
        after = _message_rows(win)
        if after <= before or after <= 0:
            continue
        # The photo may not be the last row (status lines, "read" labels), so
        # scan the newest few rows for the staged file name.
        try:
            expr = _list_expr(win)
        except RuntimeError:
            continue
        for row in range(max(1, after - 3), after + 1):
            try:
                tail = _osascript(
                    'tell application "System Events" to tell process "LINE" '
                    f"to get value of static text 1 of row {row} of {expr}"
                )
            except RuntimeError:
                continue
            if staged_name in tail or "照片" in tail:
                return True
    return False


def _send_image_via_panel(win: str, image_path: Path, image_token: str = "") -> bool:
    """Send an image through LINE's own file picker.

    Clipboard paste (Cmd+V) fails silently on macOS builds where the app has
    no paste permission, so stage the picture in Downloads, open the chat's
    file picker, select the file by typing its name and press Open. LINE sends
    the file straight away, so no Enter is needed afterwards.

    Selecting by row position is unreliable: the list remembers the last
    folder, and rows are grouped by date, so a fixed offset lands on the wrong
    item (or on nothing) once Downloads gains files. Typing the staged name
    uses the panel's own type-ahead selection, which is deterministic.
    """
    if _image_already_opened(image_token):
        LOG.info("picture for this message was already opened; skipping a second copy")
        return True
    # A leading marker keeps the name easy to type and unlikely to collide.
    staged_name = f"line-relay-{int(time.time() * 1000)}"
    target = ATTACH_DIR / f"{staged_name}.jpg"
    try:
        ATTACH_DIR.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(image_path, target)
    except Exception as exc:
        LOG.warning("cannot stage image for file send: %s", exc)
        return False

    before_rows = _message_rows(win)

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
        time.sleep(2.5)
        # Type-ahead: the panel highlights the matching file, so Open becomes
        # enabled only when the staged image was really selected.
        _keys(f'keystroke "{staged_name}"')
        time.sleep(1.5)
        enabled = "false"
        for _ in range(6):
            try:
                enabled = _osascript(
                    'tell application "System Events" to tell process "LINE" '
                    f'to get enabled of button "打開" of {sheet}'
                ).strip().lower()
            except RuntimeError:
                enabled = "false"
            if enabled == "true":
                break
            time.sleep(0.5)
        LOG.info("file picker selected %s open enabled=%s", staged_name, enabled)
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
        _mark_image_opened(image_token)
        for _ in range(20):
            time.sleep(0.3)
            if not sheet_count():
                time.sleep(0.8)
                if _image_arrived(win, staged_name, before_rows):
                    return True
                LOG.warning("file picker closed but no photo row appeared")
                return False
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


def send_to_chat(
    chat_name: str,
    text: str,
    image_path: Path | None = None,
    image_token: str = "",
) -> None:
    """Deliver one message, reopening the conversation when its view is gone."""
    try:
        _send_to_chat_once(chat_name, text, image_path, image_token)
    except RuntimeError as error:
        # A window can exist while no conversation is open (LINE reopened on
        # its chat list), so the compose box is missing. Reopening the chat
        # clears that state instead of retrying against it for hours.
        detail = str(error)
        pane_lost = any(
            hint in detail
            for hint in (
                "text area",
                "no input box",
                "did not open for writing",
                "UI element not found",
                "cannot find the LINE message list",
            )
        )
        if not pane_lost:
            raise
        LOG.info("chat view missing (%s); reopening the conversation", error)
        if not _relaunch_line(30.0):
            raise RuntimeError("LINE never exposed its chat panes after relaunch")
        time.sleep(3.0)
        _send_to_chat_once(chat_name, text, image_path, image_token)


def _send_to_chat_once(
    chat_name: str,
    text: str,
    image_path: Path | None = None,
    image_token: str = "",
) -> None:
    try:
        win, wx, wy, ww, wh = open_chat(chat_name)
    except RuntimeError as error:
        if "window" not in str(error):
            raise
        LOG.info("LINE has no usable window; relaunching it")
        if not _relaunch_line():
            raise RuntimeError("LINE window did not appear after launch")
        # A cold LINE needs a moment before the chat view accepts a paste.
        time.sleep(3.0)
        win, wx, wy, ww, wh = open_chat(chat_name)

    if image_path is not None:
        if not _send_image_via_panel(win, image_path, image_token):
            if _image_already_opened(image_token):
                # Open was pressed, so the picture is almost certainly already
                # in the chat even though the row check could not see it. A
                # clipboard paste here is what used to duplicate the photo.
                LOG.warning("picture unverified but Open was pressed; not pasting a second copy")
            else:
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
        # A leftover draft stops Enter from sending, and Cmd+A/Delete is not
        # reliable here (the web view keeps its own selection). Clear it
        # through the accessibility value instead.
        try:
            _set_value(_compose_expr(win), "")
        except RuntimeError:
            _keys('keystroke "a" using command down')
            _keys("key code 51")
        time.sleep(0.4)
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
    # A client that times out while this request is still driving LINE would
    # otherwise queue a second full send for the same message. One id, one
    # delivery at a time; the retry gets a 409 and tries again later.
    if message_id:
        with _inflight_lock:
            if message_id in _inflight:
                LOG.warning("id %s for %r is already being delivered", message_id, chat)
                raise SendInFlight(f"message {message_id} is already being delivered")
            _inflight.add(message_id)
    image_path = None
    if image_b64:
        try:
            raw = base64.b64decode(image_b64)
            if len(raw) > MAX_IMAGE_BYTES:
                raise ValueError("image too large")
            IMAGE_DIR.mkdir(parents=True, exist_ok=True)
            image_path = IMAGE_DIR / f"{time.strftime('%Y%m%d-%H%M%S')}-{threading.get_ident()}.jpg"
            image_path.write_bytes(raw)
        except Exception:
            # Nothing was attempted in LINE yet; release the id so a corrected
            # retry is not locked out by this failed request.
            if message_id:
                with _inflight_lock:
                    _inflight.discard(message_id)
            raise
    # Stable across retries of the same message, so a picture whose "Open" was
    # already pressed is never pasted or attached a second time.
    image_token = message_id or (base64.b64encode(hashlib.sha256(image_b64.encode()).digest())[:16].decode() if image_b64 else "")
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
                        send_to_chat(chat, part, image_path if index == 0 else None, image_token)
                break
            except RuntimeError as exc:
                # "compose box did not clear" means Enter was pressed but the
                # box looks busy; the message may already be out, so retrying
                # could duplicate it. Everything else failed before Enter.
                detail = str(exc)
                ambiguous = "compose box did not clear" in detail
                # A chat without an input box will not grow one between
                # attempts, so do not burn three round trips on it.
                hopeless = "did not open for writing" in detail or "no input box" in detail
                if ambiguous or hopeless or attempt >= RETRY_ATTEMPTS:
                    raise
                LOG.warning("send attempt %d/%d failed (%s); retrying", attempt, RETRY_ATTEMPTS, exc)
                time.sleep(RETRY_DELAY * attempt)
    finally:
        with _pending_lock:
            _pending -= 1
        if message_id:
            with _inflight_lock:
                _inflight.discard(message_id)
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
        except SendInFlight as exc:
            self._json(409, {"ok": False, "in_flight": True, "detail": str(exc)})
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
