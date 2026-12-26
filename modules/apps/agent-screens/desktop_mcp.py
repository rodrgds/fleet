#!/usr/bin/env python3
"""Desktop MCP server for isolated per-session agent screens (rgo-space).

Standard library only so each agent session stays tiny. Opens one Unix socket
to rgo-spaced on first GUI tool call; the private Xvnc screen and its systemd
slice are destroyed automatically when this process exits.
"""

import base64
import inspect
import json
import os
import re
import socket
import stat
import subprocess
import sys
import threading
import time
import uuid

SHARED_DISPLAY = os.environ.get("RGO_SPACES_DISPLAY")
SPACES = "/tmp/rgo-spaces"
CACHE_DIR = os.path.expanduser("~/.cache/rgo-spaces")
VNC_PASSWORD_HINT = "~/.config/rgo-spaces/vnc-password"
BUTTONS = {"left": "1", "middle": "2", "right": "3"}
SCROLL = {"up": "4", "down": "5", "left": "6", "right": "7"}
KEYS_WAIT = 0.2
CHROME_BIN = os.environ.get("RGO_CHROME_BIN", "google-chrome-stable")
CHROME = [
    CHROME_BIN,
    "--force-dark-mode",
    "--ozone-platform=x11",
    "--password-store=basic",
    "--no-first-run",
    "--no-default-browser-check",
]

SCREENS = """You get a private X11 screen for this session (isolated from the user's
Hyprland desktop). It starts on your first desktop tool call. Call screen_info
before starting a GUI app from the shell and wait for its reply. For headless
web checks, prefer headless Chromium/Playwright instead of desktop tools. Use
the private screen for visible GUI apps, Electron builds, or when the user
needs to watch or sign in over VNC. The screen and all apps in it stop when
this session ends."""

SHARED = """Your desktop tools use the shared screen DISPLAY={d}."""

space: dict = {}
lock = threading.Lock()
mouse_lock = threading.Lock()
type_lock = threading.Lock()
notices: list[str] = []
session = {"key": os.environ.get("CLAUDE_CODE_SESSION_ID", "")}


class Image:
    def __init__(self, data: bytes) -> None:
        self.data = data


def daemon(msg: dict, retry: bool = True) -> dict:
    if "conn" not in space:
        try:
            owner = os.lstat(SPACES)
        except OSError:
            owner = None
        if owner and (not stat.S_ISDIR(owner.st_mode) or owner.st_uid != os.getuid()):
            raise RuntimeError(
                f"{SPACES} does not belong to this user; remove it and restart rgo-spaced"
            )
        conn = socket.socket(socket.AF_UNIX)
        try:
            conn.connect(f"{SPACES}/ctl.sock")
        except OSError as error:
            conn.close()
            raise RuntimeError(
                f"rgo-spaced did not answer ({error}); check `systemctl --user status rgo-spaced`"
            ) from None
        space["conn"], space["io"] = conn, conn.makefile("rw")
    try:
        space["io"].write(json.dumps(msg) + "\n")
        space["io"].flush()
        line = space["io"].readline()
        if not line:
            raise ConnectionError("rgo-spaced closed the connection")
    except OSError:
        drop()
        if msg["op"] != "create" or not retry:
            raise RuntimeError(
                "this session lost its screen (rgo-spaced restarted); call screen_info for a new one"
            )
        return daemon(msg, retry=False)
    reply = json.loads(line)
    if "error" in reply:
        raise RuntimeError(reply["error"])
    return reply


def drop() -> None:
    if "conn" in space:
        space["io"].close()
        space["conn"].close()
    space.clear()


def owned() -> bool:
    try:
        return space["conn"].recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) != b""
    except BlockingIOError:
        return True
    except OSError:
        return False


def answers(path: str) -> bool:
    with socket.socket(socket.AF_UNIX) as probe:
        probe.settimeout(2)
        try:
            probe.connect(path)
        except OSError:
            return False
    return True


def display() -> str:
    if SHARED_DISPLAY:
        return SHARED_DISPLAY
    with lock:
        old = space.get("display")
        if old and (not owned() or not answers(f"/tmp/.X11-unix/X{100 + space['n']}")):
            drop()
        if "display" not in space:
            try:
                with open(f"/proc/{os.getppid()}/comm", encoding="utf-8") as handle:
                    agent = handle.read().strip()
            except OSError:
                agent = "agent"
            space.update(
                daemon(
                    {
                        "op": "create",
                        "key": session["key"],
                        "label": f"{agent.capitalize()} · {os.path.basename(os.getcwd())}",
                    }
                )
            )
            if old:
                notices.append(
                    f"Your old screen is gone. You now have a new empty screen, "
                    f"DISPLAY={space['display']}. Start your apps again on DISPLAY={space['display']}."
                )
        return space["display"]


def current() -> dict:
    display()
    with lock:
        return dict(space)


def told(text: str = "ok") -> str:
    with lock:
        extra = notices[:]
        notices.clear()
    return "\n".join([text, *extra])


def run(*args: str, timeout: float = 30) -> bytes:
    out = subprocess.run(
        args, env={**os.environ, "DISPLAY": display()}, capture_output=True, timeout=timeout
    )
    if out.returncode != 0:
        raise RuntimeError(out.stderr.decode(errors="replace").strip() or f"{args[0]} failed")
    if args[:2] == ("xdotool", "key") and b"No such key name" in out.stderr:
        warnings = dict.fromkeys(out.stderr.decode(errors="replace").splitlines())
        raise RuntimeError(told("\n".join(warnings) + "\nOther keys may have been pressed."))
    return out.stdout


def spawn(args: list[str]) -> str:
    if SHARED_DISPLAY:
        subprocess.Popen(
            args,
            env={**os.environ, "DISPLAY": SHARED_DISPLAY},
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return ""
    display()
    with lock:
        unit = f"rgo-space-{space['n']}-{uuid.uuid4().hex[:8]}.service"
        daemon({"op": "run", "argv": args, "cwd": os.getcwd(), "unit": unit})
    return unit


def xprop(d: str, *args: str) -> str | None:
    out = subprocess.run(
        ["xprop", *args], env={**os.environ, "DISPLAY": d}, capture_output=True, text=True, timeout=10
    )
    return out.stdout if out.returncode == 0 else None


def app_windows(d: str, first_only: bool = False) -> list[str] | None:
    env = {**os.environ, "DISPLAY": d}
    out = xprop(d, "-root", "_NET_CLIENT_LIST")
    if out is None:
        raise RuntimeError(f"cannot read windows on {d}")
    if "window id" not in out:
        return None
    rows = []
    for wid in re.findall(r"0x[0-9a-f]+", out.split("#", 1)[1]):
        kind = xprop(d, "-id", wid, "_NET_WM_WINDOW_TYPE")
        if kind is None or "_NET_WM_WINDOW_TYPE_DOCK" in kind:
            continue
        if first_only:
            return [wid]
        name = subprocess.run(
            ["xdotool", "getwindowname", wid], env=env, capture_output=True, text=True, timeout=5
        )
        geo = subprocess.run(
            ["xwininfo", "-id", wid],
            env=env,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=5,
        )
        if name.returncode != 0 or geo.returncode != 0:
            continue
        place = re.findall(
            r"^  (?:Absolute upper-left [XY]|Width|Height): +(-?\d+)$", geo.stdout, re.M
        )
        if len(place) >= 4:
            rows.append(f"{wid} {' '.join(place[-4:])} {name.stdout.strip()}")
    return rows


# ------------------------------------------------------------------ tools

TOOLS: dict = {}


def tool(fn):
    types = {int: "integer", float: "number", str: "string"}
    params = inspect.signature(fn).parameters.values()
    TOOLS[fn.__name__] = (
        fn,
        {
            "name": fn.__name__,
            "description": inspect.cleandoc(fn.__doc__ or ""),
            "inputSchema": {
                "type": "object",
                "properties": {p.name: {"type": types[p.annotation]} for p in params},
                "required": [
                    p.name for p in params if p.default is inspect.Parameter.empty
                ],
            },
        },
    )
    return fn


def check_screen(d: str, kind: str) -> None:
    try:
        probe = subprocess.run(["xdpyinfo", "-display", d], capture_output=True, timeout=2)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{kind.capitalize()} screen {d} did not answer X11 within 2s.") from None
    if probe.returncode:
        raise RuntimeError(f"Cannot connect to {kind} screen {d}.")


def shared_on_tailnet(port: int) -> bool:
    try:
        status = subprocess.check_output(
            ["tailscale", "serve", "status", "--json"], stderr=subprocess.DEVNULL, timeout=2
        )
        return json.loads(status)["TCP"][str(port)]["TCPForward"] == f"localhost:{port}"
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False


@tool
def screen_info() -> str:
    """Get or create this session's private X11 screen. Call before starting a
    GUI app from the shell; returns DISPLAY and the VNC address for watching."""
    if SHARED_DISPLAY:
        check_screen(SHARED_DISPLAY, "shared")
        return f"Shared screen DISPLAY={SHARED_DISPLAY}."
    s = current()
    d, host, port = s["display"], os.uname().nodename, s["port"]
    check_screen(d, "private")
    shell = f'Run `echo "$DISPLAY"` in the next shell. If it differs, prefix GUI commands with DISPLAY={d}.'
    if shared_on_tailnet(port):
        watch = f"To watch: vnc://{host}:{port} on Tailscale (password in {VNC_PASSWORD_HINT})"
    else:
        watch = (
            f"To watch via SSH tunnel: `ssh -L {port}:localhost:{port} {host}`, "
            f"then open vnc://localhost:{port} (password in {VNC_PASSWORD_HINT})"
        )
    return told(
        f"Private screen: space {s['n']}, DISPLAY={d}. {shell} {watch}. "
        f"The screen stops when this session ends."
    )


@tool
def screenshot():
    """Take a full 1440x900 PNG screenshot of this session's private screen."""
    image = Image(run("import", "-window", "root", "png:-"))
    if SHARED_DISPLAY:
        return image
    d = display()
    hint = ""
    try:
        if not app_windows(d, first_only=True):
            hint = f"No app windows on this screen ({d}) yet. Check that the app started with DISPLAY={d}."
    except Exception:
        pass
    note = told(hint).strip()
    return [image, note] if note else image


def mouse(x: int, y: int, *args: str) -> str:
    with mouse_lock:
        run("xdotool", "mousemove", str(x), str(y), *args)
    return told()


@tool
def click(x: int, y: int, button: str = "left", count: int = 1) -> str:
    """Move the mouse to (x, y) and click. button: left, middle, or right. count: 2 for double click."""
    return mouse(x, y, "click", "--repeat", str(count), BUTTONS[button])


@tool
def move(x: int, y: int) -> str:
    """Move the mouse to (x, y) without clicking (for hover menus)."""
    return mouse(x, y)


@tool
def drag(x1: int, y1: int, x2: int, y2: int) -> str:
    """Drag with the left mouse button from (x1, y1) to (x2, y2)."""
    return mouse(
        x1,
        y1,
        "mousedown",
        "1",
        "sleep",
        "0.02",
        "mousemove",
        str((x1 + x2) // 2),
        str((y1 + y2) // 2),
        "sleep",
        "0.02",
        "mousemove",
        str(x2),
        str(y2),
        "sleep",
        "0.02",
        "mouseup",
        "1",
    )


def type_keys(text: str) -> None:
    run("xdotool", "type", "--delay", "12", "--", text, timeout=30 + len(text) / 30)


def set_keys(codes: list[str], names: list[str]) -> None:
    run(
        "xmodmap",
        *[a for code, name in zip(codes, names) for a in ("-e", f"keycode {code} = {name}")],
    )


def type_with_spare_keys(text: str) -> None:
    spare = re.findall(r"^keycode +(\d+) =\s*$", run("xmodmap", "-pke").decode(), re.M)
    if not spare:
        raise RuntimeError("this screen has no spare keys for non-ASCII characters")
    try:
        while text:
            extra = list(dict.fromkeys(c for c in text if c > "\x9f"))
            end = text.index(extra[len(spare)]) if len(extra) > len(spare) else len(text)
            set_keys(spare, [f"U{ord(c):04X}" for c in extra[: len(spare)]])
            time.sleep(KEYS_WAIT)
            type_keys(text[:end])
            time.sleep(KEYS_WAIT)
            text = text[end:]
    finally:
        set_keys(spare, [""] * len(spare))


@tool
def type_text(text: str) -> str:
    """Type text into the focused window on this screen."""
    with type_lock:
        if text.isascii() or SHARED_DISPLAY:
            type_keys(text)
        else:
            type_with_spare_keys(text)
    return told()


@tool
def key(keys: str) -> str:
    """Press keys using xdotool syntax (e.g. 'Return', 'ctrl+l', 'ctrl+a BackSpace')."""
    run("xdotool", "key", "--", *keys.split())
    return told()


@tool
def scroll(x: int, y: int, direction: str = "down", amount: int = 3) -> str:
    """Scroll at (x, y). direction: up, down, left, or right."""
    return mouse(x, y, "click", "--repeat", str(amount), SCROLL[direction])


@tool
def windows() -> str:
    """List top-level app windows on this screen as 'id x y width height title'."""
    rows = app_windows(display())
    if rows is None:
        return told("no windows yet; window manager is still starting")
    return told("\n".join(rows) or "no windows")


@tool
def open_url(url: str) -> str:
    """Open a URL in an isolated Google Chrome window on this screen."""
    s = {} if SHARED_DISPLAY else current()
    profile = [f"--user-data-dir={CACHE_DIR}/{s['n']}/chrome"] if s else []
    spawn([*CHROME, *profile, "--start-maximized", "--new-window", url])
    return told("opened; wait briefly and take a screenshot")


@tool
def launch(command: str) -> str:
    """Start a GUI program on this screen inside its memory-capped systemd slice."""
    unit = spawn(["bash", "-lc", command])
    return told(f"started; inspect logs with: journalctl --user -u {unit}" if unit else "started")


@tool
def wait(seconds: float = 1.0) -> str:
    """Wait up to 30 seconds while a page or app loads."""
    time.sleep(min(seconds, 30))
    return told()


# ------------------------------------------------------------------ MCP stdio

out_lock = threading.Lock()


def send(msg: dict) -> None:
    with out_lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


def content(result) -> list[dict]:
    items = result if isinstance(result, list) else [result]
    return [
        {"type": "image", "data": base64.b64encode(i.data).decode(), "mimeType": "image/png"}
        if isinstance(i, Image)
        else {"type": "text", "text": str(i)}
        for i in items
    ]


def call(rid, params: dict) -> None:
    key_id = (params.get("_meta") or {}).get("threadId")
    if key_id and not session["key"]:
        session["key"] = re.sub(r"[^A-Za-z0-9-]", "", str(key_id))[:64]
    try:
        fn = TOOLS[params["name"]][0]
        result = {"content": content(fn(**(params.get("arguments") or {})))}
    except Exception as error:
        result = {"content": [{"type": "text", "text": f"{type(error).__name__}: {error}"}], "isError": True}
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def serve() -> None:
    for line in sys.stdin:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        rid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
        if rid is None or method is None:
            continue
        if method == "tools/call":
            threading.Thread(target=call, args=(rid, params), daemon=True).start()
            continue
        if method == "initialize":
            result = {
                "protocolVersion": params.get("protocolVersion", "2025-06-18"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "desktop", "version": "1"},
                "instructions": SHARED.format(d=SHARED_DISPLAY) if SHARED_DISPLAY else SCREENS,
            }
        elif method == "tools/list":
            result = {"tools": [schema for _, schema in TOOLS.values()]}
        elif method == "ping":
            result = {}
        else:
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": f"no method {method}"}})
            continue
        send({"jsonrpc": "2.0", "id": rid, "result": result})


if __name__ == "__main__":
    serve()
