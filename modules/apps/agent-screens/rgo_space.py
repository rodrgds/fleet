#!/usr/bin/env python3
"""Per-session isolated Xvnc agent screens ("spaces").

One private X display (:101..:140) per agent session with its own pointer,
keyboard, window manager (openbox), GPU render node (DRI3), memory-capped
systemd user slice (rgo-space-N.slice), and ephemeral Chrome profile.

The daemon (rgo-spaced.service) listens on /tmp/rgo-spaces/ctl.sock. Each
session's desktop MCP server holds one Unix socket connection; when the session
ends or crashes, the connection closes and the daemon sweeps shell-started GUI
processes on that display, stops rgo-space-N.slice, removes the ephemeral
Chrome profile, and unpublishes the Tailscale VNC forward.
"""

from __future__ import annotations

import contextlib
import ctypes
import glob
import itertools
import json
import os
import re
import secrets
import shutil
import signal
import socket
import socketserver
from stat import S_ISDIR
import subprocess
import sys
import threading
import time

DIR = "/tmp/rgo-spaces"
SOCK = f"{DIR}/ctl.sock"
BY_KEY = f"{DIR}/by-key"
AGENTS = {"claude", "codex", "agy"}
TMUX = "tmux: server"
HOME = os.path.expanduser("~")
CONFIG_DIR = f"{HOME}/.config/rgo-spaces"
CACHE_DIR = f"{HOME}/.cache/rgo-spaces"
VNC_PASSWD = f"{CONFIG_DIR}/vncpasswd"
VNC_PASSWORD_PLAIN = f"{CONFIG_DIR}/vnc-password"
MAX = 40


def display(n: int) -> str:
    return f":{100 + n}"


def port(n: int) -> int:
    return 5910 + n


def ensure_vnc_password() -> None:
    """Create an 8-character VNC password and TigerVNC passwd file on first run."""
    os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
    os.chmod(CONFIG_DIR, 0o700)
    if os.path.isfile(VNC_PASSWD) and os.path.getsize(VNC_PASSWD) >= 8:
        return
    if os.path.isfile(VNC_PASSWORD_PLAIN) and os.path.getsize(VNC_PASSWORD_PLAIN) > 0:
        pw = open(VNC_PASSWORD_PLAIN, "r", encoding="utf-8").read().strip()
    else:
        alphabet = "abcdefghijkmnopqrstuvwxyz23456789"
        pw = "".join(secrets.choice(alphabet) for _ in range(8))
        fd = os.open(VNC_PASSWORD_PLAIN, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(pw + "\n")
    proc = subprocess.run(
        ["vncpasswd", "-f"],
        input=(pw + "\n").encode("utf-8"),
        capture_output=True,
        check=True,
    )
    fd = os.open(VNC_PASSWD, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(proc.stdout)


def tailscale_serve(*args: str) -> str:
    with contextlib.suppress(FileNotFoundError, subprocess.TimeoutExpired):
        return subprocess.run(
            ["tailscale", "serve", *args], capture_output=True, text=True, timeout=5
        ).stdout
    return ""


def in_space(n: int, *argv: str, cwd: str | None = None, unit: str | None = None) -> None:
    """Start argv on space n's display inside its memory-capped slice."""
    subprocess.run(
        [
            "systemd-run",
            "--user",
            "--quiet",
            "--collect",
            "--expand-environment=no",
            f"--slice=rgo-space-{n}.slice",
            "-E",
            f"DISPLAY={display(n)}",
            *([f"--working-directory={cwd}"] if cwd else []),
            *([f"--unit={unit}"] if unit else []),
            "--",
            *argv,
        ],
        check=True,
    )


def des(key: bytes, data: bytes, encrypt: bool) -> bytes:
    """VNC-style bit-reversed DES using triple-DES with one key via OpenSSL 3."""
    crypto = ctypes.CDLL(os.environ.get("RGO_LIBCRYPTO", "libcrypto.so.3"))
    crypto.EVP_CIPHER_CTX_new.restype = crypto.EVP_des_ede3_ecb.restype = ctypes.c_void_p
    context = ctypes.c_void_p(crypto.EVP_CIPHER_CTX_new())
    cipher = ctypes.c_void_p(crypto.EVP_des_ede3_ecb())
    key = bytes(int(f"{byte:08b}"[::-1], 2) for byte in key) * 3
    out, size = ctypes.create_string_buffer(len(data) + 8), ctypes.c_int()
    try:
        if not (
            crypto.EVP_CipherInit_ex(context, cipher, None, key, None, int(encrypt))
            and crypto.EVP_CIPHER_CTX_set_padding(context, 0)
            and crypto.EVP_CipherUpdate(context, out, ctypes.byref(size), data, len(data))
        ):
            raise ValueError("OpenSSL cannot perform DES")
    finally:
        crypto.EVP_CIPHER_CTX_free(context)
    return out.raw[: size.value]


def watch(vnc_port: int) -> None:
    """Keep a silent RFB connection open so TigerVNC does not drop to 1 FPS."""
    with open(VNC_PASSWD, "rb") as handle:
        hidden = handle.read(8)
    if len(hidden) < 8:
        raise OSError("VNC password file is incomplete")
    password = des(bytes([23, 82, 107, 6, 35, 78, 88, 7]), hidden, encrypt=False)
    with socket.create_connection(("127.0.0.1", vnc_port)) as conn, conn.makefile("rb") as server:

        def read_exact(size: int) -> bytes:
            data = server.read(size)
            if len(data) < size:
                raise ConnectionError("X server closed the VNC connection")
            return data

        read_exact(12)
        conn.sendall(b"RFB 003.008\n")
        read_exact(read_exact(1)[0])
        conn.sendall(b"\x02")
        conn.sendall(des(password, read_exact(16), encrypt=True))
        if any(read_exact(4)):
            raise ValueError(f"wrong VNC password for port {vnc_port}")
        conn.sendall(b"\x01")
        with contextlib.suppress(ConnectionError):
            while conn.recv(65536):
                pass


def keep_awake(vnc_port: int) -> None:
    for tries in itertools.count():
        try:
            watch(vnc_port)
            return
        except OSError as error:
            if tries == 20:
                print(
                    f"port {vnc_port}: {error}; screen may run at 1 FPS without a viewer",
                    file=sys.stderr,
                    flush=True,
                )
                return
        except ValueError as error:
            print(f"{error}; screen may run at 1 FPS without a viewer", file=sys.stderr, flush=True)
            return
        time.sleep(0.5)


def proc_name(pid: int) -> str:
    with open(f"/proc/{pid}/comm", errors="replace") as handle:
        return handle.read().strip()


def proc_stat(pid: int) -> tuple[int, str]:
    with open(f"/proc/{pid}/stat", errors="replace") as handle:
        fields = handle.read().rsplit(")", 1)[1].split()
    return int(fields[1]), fields[19]


def on_display(n: int, key: str = "", kept: bool = False) -> dict[int, str]:
    """Find this user's shell-started processes outside space n's slice using DISPLAY=:10N."""
    want = {f"DISPLAY={display(n)}".encode(), f"DISPLAY={display(n)}.0".encode()}
    mark = (
        {f"CLAUDE_CODE_SESSION_ID={key}".encode(), f"CODEX_THREAD_ID={key}".encode()}
        if key
        else set()
    )
    envs: dict[int, set[bytes]] = {}
    for pid in map(int, filter(str.isdigit, os.listdir("/proc"))):
        try:
            if pid != os.getpid() and os.stat(f"/proc/{pid}").st_uid == os.getuid():
                with open(f"/proc/{pid}/environ", "rb") as handle:
                    envs[pid] = set(handle.read().split(b"\0"))
        except OSError:
            continue
    found: dict[int, str] = {}
    for pid, env in envs.items():
        if want.isdisjoint(env):
            continue
        try:
            with open(f"/proc/{pid}/cgroup") as handle:
                if f"/rgo-space-{n}.slice/" in handle.read():
                    continue
            agent = pid
            try:
                while agent in envs and proc_name(agent) not in AGENTS:
                    agent = proc_stat(agent)[0]
            except OSError:
                agent = 0
            if not kept and (
                proc_name(pid) in (TMUX, "timeout") or not want.isdisjoint(envs.get(agent, ()))
            ):
                continue
            parent, found[pid] = proc_stat(pid)
            while (
                mark
                and not mark.isdisjoint(envs.get(parent, ()))
                and proc_name(parent) not in AGENTS | {TMUX}
            ):
                grand, started = proc_stat(parent)
                if proc_name(parent) != "timeout":
                    found[parent] = started
                parent = grand
        except OSError:
            continue
    return found


def signal_if_same(pid: int, started: str, sig: int) -> None:
    """Signal pid only if its start time still matches (pidfd prevents PID reuse)."""
    try:
        fd = os.pidfd_open(pid)
    except OSError:
        return
    try:
        with open(f"/proc/{pid}/stat", errors="replace") as handle:
            if handle.read().rsplit(")", 1)[1].split()[19] == started:
                signal.pidfd_send_signal(fd, sig)
    except OSError:
        pass
    finally:
        os.close(fd)


def sweep(n: int, key: str = "") -> None:
    deadline = time.monotonic() + 3
    seen: dict[int, str] = {}
    while procs := on_display(n, key):
        new = {p: t for p, t in procs.items() if seen.get(p) != t}
        if new:
            print(f"space {n}: stopping {sorted(new)}", file=sys.stderr, flush=True)
            for pid, started in new.items():
                signal_if_same(pid, started, signal.SIGTERM)
            seen.update(new)
        if time.monotonic() > deadline:
            for _ in range(2):
                for pid, started in on_display(n, key).items():
                    signal_if_same(pid, started, signal.SIGKILL)
                time.sleep(0.1)
            return
        time.sleep(0.1)


def listens(n: int) -> bool:
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", port(n)))
        except OSError:
            return True
    return False


def taken(n: int) -> bool:
    if listens(n) or os.path.exists(f"/tmp/.X11-unix/X{100 + n}") or on_display(n, kept=True):
        return True
    shutil.rmtree(f"{CACHE_DIR}/{n}", ignore_errors=True)
    return os.path.exists(f"{CACHE_DIR}/{n}")


class Spaces:
    def __init__(self) -> None:
        self.live: dict[int, str] = {}
        self.keys: dict[int, str] = {}
        self.lock = threading.Lock()
        self.shared: set[int] = set()
        self.sharing = threading.Lock()

    def create(self, label: str, key: str = "") -> int:
        with self.lock:
            n = next((i for i in range(1, MAX + 1) if i not in self.live and not taken(i)), None)
            if n is None:
                raise RuntimeError(f"all {MAX} spaces are in use")
            self.live[n] = label
        try:
            self.start(n, key)
        except Exception:
            self.destroy(n)
            raise
        return n

    def start(self, n: int, key: str) -> None:
        ensure_vnc_password()
        os.makedirs(f"{CACHE_DIR}/{n}", mode=0o700, exist_ok=True)
        gpu = sorted(glob.glob("/dev/dri/renderD*"))[:1]
        in_space(
            n,
            "Xvnc",
            display(n),
            "-geometry",
            "1440x900",
            "-depth",
            "24",
            "-localhost",
            "-rfbport",
            str(port(n)),
            "-SecurityTypes",
            "VncAuth",
            "-PasswordFile",
            VNC_PASSWD,
            "-AlwaysShared",
            "-desktop",
            f"{os.uname().nodename} space {n}",
            *(["-rendernode", gpu[0]] if gpu else []),
        )
        for _ in range(100):
            if os.path.exists(f"/tmp/.X11-unix/X{100 + n}"):
                break
            time.sleep(0.1)
        threading.Thread(target=keep_awake, args=(port(n),), daemon=True).start()
        in_space(n, "openbox")
        self.shared.add(n)
        self.share()
        if re.fullmatch(r"[A-Za-z0-9-]{1,64}", key):
            with self.lock:
                self.keys[n] = key
                os.makedirs(BY_KEY, mode=0o700, exist_ok=True)
                with open(f"{BY_KEY}/.{key}", "w", encoding="utf-8") as handle:
                    handle.write(display(n) + "\n")
                os.replace(f"{BY_KEY}/.{key}", f"{BY_KEY}/{key}")

    def share(self) -> None:
        with self.sharing:
            status = tailscale_serve("status", "--json")
            if not status:
                return
            try:
                ports = (json.loads(status) or {}).get("TCP") or {}
            except ValueError:
                return
            for n in range(1, MAX + 1):
                on = ports.get(str(port(n)), {}).get("TCPForward") == f"localhost:{port(n)}"
                if n in self.shared and not on:
                    tailscale_serve("--bg", "--tcp", str(port(n)), f"tcp://localhost:{port(n)}")
                elif on and n not in self.shared and not listens(n):
                    tailscale_serve(f"--tcp={port(n)}", "off")

    def destroy(self, n: int) -> None:
        key = self.keys.pop(n, "")
        if key:
            with self.lock, contextlib.suppress(FileNotFoundError), open(
                f"{BY_KEY}/{key}", encoding="utf-8"
            ) as handle:
                if handle.read() == f"{display(n)}\n":
                    os.remove(handle.name)
        sweep(n, key)
        subprocess.run(["systemctl", "--user", "stop", f"rgo-space-{n}.slice"], capture_output=True)
        self.shared.discard(n)
        self.share()
        shutil.rmtree(f"{CACHE_DIR}/{n}", ignore_errors=True)
        with contextlib.suppress(FileNotFoundError):
            os.remove(f"/tmp/.X11-unix/X{100 + n}")
        with self.lock:
            self.live.pop(n, None)


SPACES = Spaces()


class Session(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        n = None
        try:
            for line in self.rfile:
                req = json.loads(line)
                try:
                    if req["op"] == "create" and n is None:
                        n = SPACES.create(req.get("label", "agent"), req.get("key", ""))
                        reply = {"n": n, "display": display(n), "port": port(n)}
                    elif req["op"] == "run" and n is not None:
                        in_space(n, *req["argv"], cwd=req.get("cwd"), unit=req.get("unit"))
                        reply = {"ok": True}
                    elif req["op"] == "list":
                        reply = {"spaces": {str(k): v for k, v in sorted(SPACES.live.items())}}
                    else:
                        reply = {"error": f"bad request {req['op']}"}
                except Exception as error:
                    reply = {"error": str(error)}
                self.wfile.write((json.dumps(reply) + "\n").encode("utf-8"))
        finally:
            if n is not None:
                SPACES.destroy(n)


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def own_dir() -> None:
    try:
        st = os.lstat(DIR)
    except FileNotFoundError:
        sys.exit(f"no {DIR}: rgo-spaced is not running")
    if not S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        sys.exit(f"{DIR} does not belong to this user; remove it and restart rgo-spaced")


def daemon() -> None:
    ensure_vnc_password()
    os.makedirs(DIR, mode=0o700, exist_ok=True)
    own_dir()
    os.chmod(DIR, 0o700)
    for path in glob.glob(f"{BY_KEY}/*"):
        with open(path, encoding="utf-8") as handle:
            old = re.fullmatch(r":1(\d\d)", handle.read().strip())
        if old:
            sweep(int(old[1]), os.path.basename(path))
        os.remove(path)
    subprocess.run(["systemctl", "--user", "stop", "rgo-space-*.slice"], capture_output=True)
    shutil.rmtree(CACHE_DIR, ignore_errors=True)
    SPACES.share()
    with contextlib.suppress(FileNotFoundError):
        os.remove(SOCK)
    with Server(SOCK, Session) as server:
        os.chmod(SOCK, 0o600)
        server.serve_forever()


def request(conn: socket.socket, msg: dict) -> dict:
    conn.sendall((json.dumps(msg) + "\n").encode("utf-8"))
    return json.loads(conn.makefile().readline())


def connect() -> socket.socket:
    own_dir()
    conn = socket.socket(socket.AF_UNIX)
    conn.connect(SOCK)
    return conn


def live() -> dict[str, str]:
    with connect() as conn:
        return request(conn, {"op": "list"})["spaces"]


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "daemon":
        daemon()
    elif cmd == "list":
        for n, label in live().items():
            print(f"{n}\t{display(int(n))}\t{port(int(n))}\t{label}")
    elif cmd == "hold":
        with connect() as conn:
            print(request(conn, {"op": "create", "label": "manual test"}))
            input("Holding the space. Press Enter or Ctrl+C to destroy it. ")
    elif cmd == "password":
        ensure_vnc_password()
        print(f"VNC password file: {VNC_PASSWORD_PLAIN}")
    else:
        print("usage: rgo-space [daemon|list|hold|password]", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
