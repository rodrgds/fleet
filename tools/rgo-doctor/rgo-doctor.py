#!/usr/bin/env python3
"""Read-only fleet health check for rgo-desktop, rgo-laptop, and rgo-vps.

  rgo-doctor                 check this host
  rgo-doctor HOST...         check hosts over SSH in parallel (`local` is this host)
  rgo-doctor --json HOST...  print full results as JSON
  rgo-doctor --share HOST... print redacted JSON safe for bug reports

This script is also its own probe: for remote targets it streams its own source
to `python3 - --probe`, so targets only need sshd and python3. Standard library
only and Python 3.9+ compatible (works with macOS system python3).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import email.utils
import json
import os
from pathlib import Path
import platform
import pwd
import re
import resource
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from typing import Callable, Dict, List, Optional, Tuple

OK, WARN, FAIL, SKIP = "ok", "WARN", "FAIL", "-"
RANK = {SKIP: 0, OK: 1, WARN: 2, FAIL: 3}
Result = Tuple[str, str]

GROUPS = {
    "boot": "recovery, clock, tailscale",
    "limits": "disk, watchers, open files, swap, cpu",
    "tools": "agent CLI baseline and plain PATH",
    "shell": "login shell, agent hooks, host manifest",
    "browser": "user namespaces and headless click",
    "jobs": "user manager, orphan servers, kernel OOM/stalls",
}

CORE_TOOLS = (
    "bash",
    "git",
    "curl",
    "jq",
    "rg",
    "fd",
    "tmux",
    "ssh",
    "timeout",
    "rsync",
    "zstd",
    "sqlite3",
    "python3",
    "uv",
)
AGENT_TOOLS = ("node", "bun", "gh", "claude", "codex")
PLAIN_PATH_TOOLS = ("git", "rg", "fd", "jq", "tmux", "node", "bun", "gh", "python3", "uv")

CLOCK_REFERENCES = ("https://www.cloudflare.com", "https://www.google.com")
DEV_SERVER = re.compile(
    r"\b(vite|next dev|next-server|webpack|astro dev|wrangler dev|"
    r"(pnpm|npm|bun|yarn) (run )?dev|http\.server|serve -)"
)
HOST_MANIFEST = Path("/etc/host-agent-facts.md")
CODE_ROOTS = ("dev", "Code", "code", "projects")
SSH_TIMEOUT = 8
HOST_TIMEOUT = 75


def run(
    cmd: List[str], env: Optional[Dict[str, str]] = None, timeout: float = 10
) -> Tuple[Optional[int], str, str]:
    """Run cmd with stdin detached so nothing can block on a prompt."""
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
            encoding="utf-8",
            errors="replace",
        )
    except OSError as error:
        return None, "", str(error)
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err
    except subprocess.TimeoutExpired:
        kill_group(proc)
        proc.wait()
        return None, "", f"timed out after {timeout:g}s"


def kill_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def read(path, default: str = "") -> str:
    try:
        return Path(path).read_text(errors="replace")
    except OSError:
        return default


def last_line(text: str) -> str:
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return lines[-1][:160] if lines else ""


def gb(n: float) -> str:
    return f"{n / 1e9:.0f} GB"


def parse_etime(text: str) -> int:
    """Parse `ps -o etime` ([[dd-]hh:]mm:ss) into seconds."""
    days, _, rest = text.strip().rpartition("-")
    parts = [int(p) for p in rest.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0)
    return (int(days) if days else 0) * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]


def worst(statuses: List[str]) -> str:
    return max(statuses, key=RANK.__getitem__) if statuses else SKIP


class Box:
    def __init__(self) -> None:
        self.system = platform.system()
        self.linux = self.system == "Linux"
        self.home = Path.home()
        self.user = pwd.getpwuid(os.getuid())
        self.plain = dict(os.environ)
        shell = [self.user.pw_shell, "-lc"] if self.linux else [self.user.pw_shell, "-lic"]
        code = 'import json,os;print("RGOENV"+json.dumps(dict(os.environ)))'
        _, out, _ = run(shell + [f"exec '{sys.executable}' -c '{code}'"], timeout=15)
        found = [line[line.find("RGOENV{") + 6 :] for line in out.splitlines() if "RGOENV{" in line]
        self.env = json.loads(found[-1]) if found else self.plain
        self.path = self.env.get("PATH", "")
        self.is_workstation = (
            (self.home / ".claude").exists()
            or (self.home / ".codex").exists()
            or (self.home / ".t3").exists()
            or not self.linux
        )
        try:
            self.claude = json.loads(read(self.home / ".claude/settings.json", "null"))
        except ValueError:
            self.claude = None

    def which(self, *names: str, path: Optional[str] = None) -> Optional[str]:
        search = self.path if path is None else path
        for name in names:
            found = shutil.which(name, path=search)
            if found:
                return found
        return None

    def fs(self, path: str) -> Tuple[str, str]:
        if not self.linux:
            return ("apfs", "/")
        _, out, _ = run(["findmnt", "-no", "FSTYPE,TARGET", "--target", path], env=self.env)
        parts = out.split()
        return (parts[0], parts[1]) if len(parts) == 2 else ("?", "?")

    def label(self, path: Path) -> str:
        return str(path).replace(str(self.home), "~")


CHECKS: List[Tuple[str, str, Callable[[Box], Result]]] = []


def check(group: str, name: str, linux_only: bool = False, workstation_only: bool = False):
    def add(fn: Callable[[Box], Result]) -> Callable[[Box], Result]:
        def wrapped(box: Box) -> Result:
            if linux_only and not box.linux:
                return SKIP, "Linux only"
            if workstation_only and not box.is_workstation:
                return SKIP, "workstation only"
            return fn(box)

        CHECKS.append((group, name, wrapped))
        return fn

    return add


# ------------------------------------------------------------------ boot


@check("boot", "watchdog", linux_only=True)
def boot_watchdog(box: Box) -> Result:
    panic = read("/proc/sys/kernel/panic").strip()
    watchdog = run(
        ["systemctl", "show", "-p", "RuntimeWatchdogUSec", "--value"], env=box.env
    )[1].strip()
    issues = []
    if panic in ("", "0"):
        issues.append("kernel.panic=0 (no reboot after panic)")
    if watchdog in ("", "0", "infinity"):
        issues.append("RuntimeWatchdogSec unset")
    return (WARN, "; ".join(issues)) if issues else (OK, f"panic {panic}s, watchdog {watchdog}")


@check("boot", "clock")
def boot_clock(box: Box) -> Result:
    for url in CLOCK_REFERENCES:
        start = time.time()
        rc, out, _ = run(
            [
                "curl",
                "-sS",
                "-I",
                "-m",
                "5",
                "-w",
                "\nRGOTIMING %{time_appconnect} %{time_starttransfer}\n",
                url,
            ],
            env=box.env,
            timeout=6,
        )
        date = re.search(r"^date:\s*(.+?)\s*$", out, re.I | re.M)
        timing = re.search(r"^RGOTIMING ([\d.]+) ([\d.]+)", out, re.M)
        if rc == 0 and date and timing:
            local = start + (float(timing.group(1)) + float(timing.group(2))) / 2
            offset = local - (email.utils.parsedate_to_datetime(date.group(1)).timestamp() + 0.5)
            return (WARN if abs(offset) > 2 else OK), f"{offset:+.1f}s"
    return WARN, "no time reference reachable"


@check("boot", "tailscale")
def boot_tailscale(box: Box) -> Result:
    raw_cli = box.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    # On macOS, the app binary crashes when launched through a symlink; on
    # NixOS, `tailscale` is a multicall symlink to `tailscaled` that inspects argv[0].
    cli = raw_cli if box.linux else os.path.realpath(raw_cli)
    rc, out, err = run([cli, "status", "--json"], env=box.env)
    try:
        status = json.loads(out)
    except ValueError:
        return FAIL, "tailscale not running: " + (last_line(err) or f"exit {rc}")
    state = status.get("BackendState")
    if state != "Running":
        return FAIL, f"tailscale is {state}"
    me = status.get("Self") or {}
    dns = (me.get("DNSName") or "").rstrip(".")
    expiry = me.get("KeyExpiry")
    if not expiry:
        return OK, dns or "running"
    left = (
        datetime.strptime(expiry[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
        - datetime.now(timezone.utc)
    )
    return (
        (FAIL if left.days < 14 else WARN),
        f"node key expires {expiry[:10]} ({left.days} days); disable expiry in Tailscale admin",
    )


@check("boot", "linger", linux_only=True, workstation_only=True)
def boot_linger(box: Box) -> Result:
    if Path("/var/lib/systemd/linger", box.user.pw_name).exists():
        return OK, "enabled"
    return WARN, "linger disabled (user services stop after logout)"


@check("boot", "sudo", linux_only=True)
def boot_sudo(box: Box) -> Result:
    if run(["sudo", "-n", "true"], env=box.env)[0] == 0:
        return OK, "passwordless sudo"
    return OK, "password-gated sudo"


@check("boot", "gpu-kvm", linux_only=True, workstation_only=True)
def boot_gpu_kvm(box: Box) -> Result:
    issues = []
    for dev in ("/dev/kvm", "/dev/dri/renderD128"):
        if Path(dev).exists() and not os.access(dev, os.R_OK | os.W_OK):
            issues.append(f"no rw access to {dev}")
    pid = run(
        ["systemctl", "show", "-p", "MainPID", "--value", f"user@{os.getuid()}.service"],
        env=box.env,
    )[1].strip()
    if pid.isdigit():
        groups_m = re.search(r"^Groups:(.*)$", read(f"/proc/{pid}/status"), re.M)
        if groups_m:
            mgr_gids = set(groups_m.group(1).split())
            for dev in ("/dev/kvm", "/dev/dri/renderD128"):
                try:
                    st = os.stat(dev)
                    if str(st.st_gid) not in mgr_gids and (st.st_mode & 0o006) != 0o006:
                        issues.append(
                            f"user manager lacks group for {dev} (reboot to refresh linger session)"
                        )
                except OSError:
                    pass
    return (WARN, "; ".join(issues)) if issues else (OK, "kvm/render accessible")


# ------------------------------------------------------------------ limits


@check("limits", "disk")
def limits_disk(box: Box) -> Result:
    paths = [Path("/"), box.home, box.home / ".t3/userdata", Path("/tmp"), box.home / "dev"]
    seen = set()
    details = []
    highest = 0.0
    for path in paths:
        if not path.is_dir():
            continue
        dev = path.stat().st_dev
        if dev in seen:
            continue
        seen.add(dev)
        usage = shutil.disk_usage(path)
        used = 100.0 - usage.free / usage.total * 100.0
        highest = max(highest, used)
        details.append(f"{box.label(path)} {used:.0f}% used ({gb(usage.free)} free)")
    status = FAIL if highest >= 90 else WARN if highest >= 80 else OK
    return status, "; ".join(details)


@check("limits", "watchers", linux_only=True)
def limits_watchers(box: Box) -> Result:
    watches = int(read("/proc/sys/fs/inotify/max_user_watches", "0").strip() or 0)
    return (OK if watches >= 524288 else WARN), f"{watches} inotify watches"


@check("limits", "open-files")
def limits_open_files(box: Box) -> Result:
    soft = resource.getrlimit(resource.RLIMIT_NOFILE)[0]
    issues = []
    if soft < 65536 and soft != resource.RLIM_INFINITY:
        issues.append(f"shell soft limit {soft}")
    if box.linux:
        sys_soft = run(
            ["systemctl", "show", "-p", "DefaultLimitNOFILESoft", "--value"], env=box.env
        )[1].strip()
        if sys_soft.isdigit() and int(sys_soft) < 65536:
            issues.append(f"systemd DefaultLimitNOFILESoft={sys_soft}")
    if issues:
        return WARN, "; ".join(issues)
    return OK, f"soft limit {soft}"


@check("limits", "swap", linux_only=True)
def limits_swap(box: Box) -> Result:
    meminfo = read("/proc/meminfo")
    swap_m = re.search(r"^SwapTotal:\s+(\d+)", meminfo, re.M)
    ram_m = re.search(r"^MemTotal:\s+(\d+)", meminfo, re.M)
    swap = int(swap_m.group(1)) * 1024 if swap_m else 0
    ram = int(ram_m.group(1)) * 1024 if ram_m else 0
    if not swap:
        return WARN, "no swap configured"
    return OK, f"{gb(swap)} swap, {gb(ram)} RAM"


@check("limits", "cpu", linux_only=True, workstation_only=True)
def limits_cpu(box: Box) -> Result:
    govs = {
        read(f).strip()
        for f in Path("/sys/devices/system/cpu").glob("cpu*/cpufreq/scaling_governor")
    }
    if not govs:
        return SKIP, "no cpufreq"
    if govs == {"performance"}:
        return OK, "performance"
    return WARN, "governor " + ", ".join(sorted(govs))


@check("limits", "git-tmp-packs")
def limits_git_tmp_packs(box: Box) -> Result:
    count = size = 0
    seen = set()
    deadline = time.time() + 10
    roots = [box.home / name for name in CODE_ROOTS] + [box.home / ".config/home"]
    for base in roots:
        if not base.is_dir():
            continue
        key = (base.stat().st_dev, base.stat().st_ino)
        if key in seen:
            continue
        seen.add(key)
        for dirpath, dirs, _ in os.walk(base):
            if ".git" in dirs:
                for pack in Path(dirpath, ".git/objects/pack").glob("tmp_pack_*"):
                    try:
                        count += 1
                        size += pack.stat().st_size
                    except OSError:
                        pass
            depth = len(Path(dirpath).relative_to(base).parts)
            dirs[:] = (
                [d for d in dirs if d != "node_modules" and not d.startswith(".")]
                if depth < 4
                else []
            )
            if time.time() > deadline:
                break
    if size < 1e9:
        return OK, f"{count} leftover packs" if count else "clean"
    return (FAIL if size > 50e9 else WARN), f"{count} leftover git tmp_pack files ({gb(size)})"


# ------------------------------------------------------------------ tools


@check("tools", "core", workstation_only=True)
def tools_core(box: Box) -> Result:
    missing = [name for name in CORE_TOOLS if not box.which(name)]
    return (WARN, "missing " + ", ".join(missing)) if missing else (OK, f"all {len(CORE_TOOLS)}")


@check("tools", "agent", workstation_only=True)
def tools_agent(box: Box) -> Result:
    missing = [name for name in AGENT_TOOLS if not box.which(name)]
    return (WARN, "missing " + ", ".join(missing)) if missing else (OK, f"all {len(AGENT_TOOLS)}")


@check("tools", "plain-path", workstation_only=True)
def tools_plain_path(box: Box) -> Result:
    plain_path = box.plain.get("PATH", "")
    missing = [name for name in PLAIN_PATH_TOOLS if not box.which(name, path=plain_path)]
    return (WARN, "missing on plain SSH PATH: " + ", ".join(missing)) if missing else (OK, "all present")


# ------------------------------------------------------------------ shell


@check("shell", "login")
def shell_login(box: Box) -> Result:
    shell_path = box.user.pw_shell
    name = Path(shell_path).name
    if not box.linux and shell_path.startswith("/nix/store/"):
        return FAIL, f"macOS login shell points to Nix store ({shell_path})"
    if name != "bash":
        return WARN, f"login shell is {name}, expected bash"
    return OK, shell_path


@check("shell", "claude", workstation_only=True)
def shell_claude(box: Box) -> Result:
    if box.claude is None:
        return WARN, "missing or invalid ~/.claude/settings.json"
    issues = []
    if box.linux:
        bash_env = (box.claude.get("env") or {}).get("BASH_ENV", "")
        if "agent-shell/env.sh" not in bash_env:
            issues.append("missing env.BASH_ENV for agent-shell/env.sh")
        hooks = (box.claude.get("hooks") or {}).get("SessionStart") or []
        has_hook = any(
            "agent-shell/env.sh" in (h.get("command") or "")
            for group in hooks
            for h in (group.get("hooks") or [])
        )
        if not has_hook:
            issues.append("missing SessionStart hook for socket-stdin shells")
    return (WARN, "; ".join(issues)) if issues else (OK, "configured")


@check("shell", "codex", workstation_only=True)
def shell_codex(box: Box) -> Result:
    text = read(box.home / ".codex/config.toml")
    if not text:
        return WARN, "missing ~/.codex/config.toml"
    issues = []
    if not re.search(r"^\s*shell_snapshot\s*=\s*false\b", text, re.M):
        issues.append("shell_snapshot is not false")
    if "agent-shell/env.sh" not in text:
        issues.append("missing BASH_ENV for agent-shell/env.sh")
    return (WARN, "; ".join(issues)) if issues else (OK, "configured")


@check("shell", "manifest", workstation_only=True)
def shell_manifest(box: Box) -> Result:
    missing = []
    if not HOST_MANIFEST.is_file():
        missing.append(str(HOST_MANIFEST))
    for rel in (".claude/CLAUDE.md", ".codex/AGENTS.md"):
        if not (box.home / rel).exists():
            missing.append(f"~/{rel}")
    return (WARN, "missing " + ", ".join(missing)) if missing else (OK, str(HOST_MANIFEST))


# ------------------------------------------------------------------ browser


@check("browser", "userns", linux_only=True, workstation_only=True)
def browser_userns(box: Box) -> Result:
    rc, _, err = run(["unshare", "-Ur", "true"], env=box.env)
    if rc == 0:
        return OK, "enabled"
    return FAIL, "unprivileged user namespaces blocked: " + (last_line(err) or f"exit {rc}")


def browser_click(cmd: List[str], env: Dict[str, str]) -> str:
    """Exercise 2 animation frames and a trusted click over Chrome's CDP pipe."""
    launch = ["sh", "-c", 'exec "$@" 3<&0 4>&1 </dev/null >/dev/null', "sh", *cmd]
    with tempfile.TemporaryFile() as log, subprocess.Popen(
        launch,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=log,
        start_new_session=True,
    ) as browser:
        deadline = time.monotonic() + 20
        session: dict = {}
        pending = b""
        seq = 0

        def call(method: str, **params) -> dict:
            nonlocal pending, seq
            seq += 1
            msg = dict(id=seq, method=method, params=params, **session)
            assert browser.stdin is not None and browser.stdout is not None
            browser.stdin.write(json.dumps(msg).encode() + b"\0")
            browser.stdin.flush()
            while True:
                while b"\0" not in pending:
                    left = deadline - time.monotonic()
                    if left <= 0 or not select.select([browser.stdout], [], [], left)[0]:
                        raise TimeoutError(f"timed out at {method}")
                    chunk = os.read(browser.stdout.fileno(), 65536)
                    if not chunk:
                        raise BrokenPipeError("browser exited")
                    pending += chunk
                line, _, pending = pending.partition(b"\0")
                reply = json.loads(line)
                if reply.get("id") == seq:
                    if "error" in reply:
                        raise RuntimeError(reply["error"]["message"])
                    return reply["result"]

        try:
            target = call("Target.createTarget", url="about:blank")
            session.update(
                call("Target.attachToTarget", targetId=target["targetId"], flatten=True)
            )
            ready = call(
                "Runtime.evaluate",
                awaitPromise=True,
                expression="""
                new Promise(resolve => {
                    document.body.innerHTML = '<button style="width:120px;height:60px">Click</button>';
                    document.querySelector('button').onclick = e => { if (e.isTrusted) document.title = 'ok' };
                    requestAnimationFrame(() => requestAnimationFrame(() => resolve(true)));
                    setTimeout(() => resolve(false), 3000);
                })""",
            )
            if not ready["result"].get("value"):
                return "fewer than two animation frames in 3s"
            for event in ("mousePressed", "mouseReleased"):
                call(
                    "Input.dispatchMouseEvent",
                    type=event,
                    x=50,
                    y=30,
                    button="left",
                    clickCount=1,
                )
            if call("Runtime.evaluate", expression="document.title")["result"].get("value") != "ok":
                return "button did not receive trusted click"
            session.clear()
            call("Browser.close")
            browser.wait(timeout=3)
            return ""
        except BrokenPipeError:
            log.seek(0)
            return last_line(log.read().decode(errors="replace")) or "browser exited"
        except (OSError, RuntimeError, TimeoutError, subprocess.TimeoutExpired) as error:
            return str(error)
        finally:
            if browser.poll() is None:
                kill_group(browser)


@check("browser", "headless", workstation_only=True)
def browser_headless(box: Box) -> Result:
    exe = box.env.get("PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH")
    if exe and not os.access(exe, os.X_OK):
        exe = None
    if not exe:
        candidates = (
            ("chromium", "google-chrome-stable", "google-chrome")
            if box.linux
            else (
                "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            )
        )
        for cand in candidates:
            found = cand if os.path.isabs(cand) and os.access(cand, os.X_OK) else box.which(cand)
            if found:
                exe = found
                break
    if not exe:
        return WARN, "no Chromium/Chrome executable found"
    with tempfile.TemporaryDirectory(prefix="rgo-doctor-") as profile:
        cmd = [
            exe,
            "--headless=new",
            "--no-first-run",
            "--disable-background-networking",
            "--use-mock-keychain",
            "--password-store=basic",
            "--remote-debugging-pipe",
            f"--user-data-dir={profile}",
        ]
        error = browser_click(cmd, box.env)
    if error:
        return FAIL, f"{Path(exe).name}: {error}"
    return OK, f"{Path(exe).name} headless click passed"


@check("browser", "spaces", linux_only=True, workstation_only=True)
def browser_spaces(box: Box) -> Result:
    if not box.which("rgo-space"):
        return SKIP, "rgo-space not installed"
    sock_path = "/tmp/rgo-spaces/ctl.sock"
    try:
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(3)
            conn.connect(sock_path)
            conn.sendall(b'{"op": "list"}\n')
            live = json.loads(conn.makefile().readline())["spaces"]
    except (OSError, ValueError, KeyError) as error:
        return FAIL, f"rgo-spaced did not answer at {sock_path}: {error}"
    return OK, f"daemon healthy ({len(live)} live spaces)"


def mcp_tools(command: List[str], env: Dict[str, str]) -> Tuple[List[str], str]:
    hello = [
        {
            "jsonrpc": "2.0",
            "id": 0,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "rgo-doctor", "version": "1"},
            },
        },
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
    ]
    try:
        proc = subprocess.run(
            command,
            input="".join(json.dumps(m) + "\n" for m in hello),
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return [], str(error)
    for line in proc.stdout.splitlines():
        try:
            reply = json.loads(line)
        except ValueError:
            continue
        if reply.get("id") == 1:
            return [t["name"] for t in reply.get("result", {}).get("tools", [])], ""
    return [], last_line(proc.stderr) or f"exit {proc.returncode}"


@check("browser", "desktop-mcp", linux_only=True, workstation_only=True)
def browser_desktop_mcp(box: Box) -> Result:
    if not box.which("rgo-desktop-mcp"):
        return SKIP, "rgo-desktop-mcp not installed"
    problems = []
    try:
        claude = (json.loads(read(box.home / ".claude.json", "{}")).get("mcpServers") or {}).get(
            "desktop"
        )
    except ValueError:
        claude = None
    codex = re.search(
        r"^\[mcp_servers\.desktop\]\n(.*?)(?=^\[|\Z)",
        read(box.home / ".codex/config.toml"),
        re.M | re.S,
    )
    if not claude:
        problems.append("missing in ~/.claude.json")
    if not codex:
        problems.append("missing in ~/.codex/config.toml")
    elif not re.search(r'^\s*default_tools_approval_mode\s*=\s*"approve"', codex.group(1), re.M):
        problems.append("Codex desktop MCP missing default_tools_approval_mode = approve")
    command = [claude.get("command", "")] + claude.get("args", []) if claude else []
    if command and command[0]:
        tools, error = mcp_tools(command, box.env)
        if "screenshot" not in tools:
            problems.append("desktop MCP failed stdio check: " + (error or "no screenshot tool"))
    return (FAIL, "; ".join(problems)) if problems else (OK, "Claude and Codex stdio ok")


@check("browser", "brave-agent", workstation_only=True)
def browser_brave_agent(box: Box) -> Result:
    if not box.which("rgo-brave-mcp"):
        return SKIP, "brave agent MCP not installed"
    try:
        with socket.create_connection(("127.0.0.1", 9222), timeout=1):
            return OK, "brave-agent CDP active on 127.0.0.1:9222"
    except OSError:
        return OK, "idle (start brave-agent or enable brave://inspect/#remote-debugging)"


# ------------------------------------------------------------------ jobs


@check("jobs", "t3-local", linux_only=True, workstation_only=True)
def jobs_t3_local(box: Box) -> Result:
    runtime_file = box.home / ".t3/userdata/server-runtime.json"
    if not runtime_file.is_file():
        return SKIP, "no active T3 server runtime file"
    try:
        port = int(json.loads(read(runtime_file))["port"])
    except (ValueError, KeyError, TypeError):
        return WARN, "invalid T3 server-runtime.json"
    rc, out, _ = run(
        [
            "curl",
            "-q",
            "--noproxy",
            "*",
            "-fsS",
            "--max-time",
            "4",
            f"http://127.0.0.1:{port}/.well-known/t3/environment",
        ],
        env=box.env,
        timeout=5,
    )
    try:
        desc = json.loads(out)
        if rc == 0 and isinstance(desc, dict) and desc.get("environmentId"):
            return OK, f"loopback port {port} healthy"
    except ValueError:
        pass
    return WARN, f"no T3 environment response on loopback port {port}"


@check("jobs", "user-services", linux_only=True, workstation_only=True)
def jobs_user_services(box: Box) -> Result:
    state = run(["systemctl", "--user", "is-system-running"], env=box.env)[1].strip()
    if state == "running":
        return OK, "running"
    if state == "degraded":
        failed = run(
            ["systemctl", "--user", "--failed", "--no-legend", "--plain"], env=box.env
        )[1].splitlines()
        units = [line.split()[0] for line in failed if line.split()]
        return WARN, "degraded: " + (", ".join(units[:5]) or "check systemctl --user --failed")
    return FAIL, f"user manager is {state or 'unreachable'}"


def own_service(pid: str) -> bool:
    unit = read(f"/proc/{pid}/cgroup").strip().rsplit("/", 1)[-1]
    return unit.endswith(".service")


@check("jobs", "orphans")
def jobs_orphans(box: Box) -> Result:
    rows = run(["ps", "-eo", "pid=,ppid=,etime=,args="], env=box.env)[1].splitlines()
    procs = {}
    for row in rows:
        parts = row.split(None, 3)
        if len(parts) == 4 and parts[0].isdigit():
            procs[parts[0]] = parts
    daemons = {pid for pid, p in procs.items() if re.search(r"(^|/)(systemd|launchd)( |$)", p[3])}
    orphans = [
        p
        for p in procs.values()
        if DEV_SERVER.search(p[3])
        and (p[1] == "1" or p[1] in daemons)
        and parse_etime(p[2]) > 86400
        and (not box.linux or not own_service(p[0]))
    ]
    if not orphans:
        return OK, "none"
    oldest = max(parse_etime(p[2]) for p in orphans) // 86400
    return WARN, f"{len(orphans)} orphan dev servers (oldest {oldest}d)"


@check("jobs", "oom", linux_only=True)
def jobs_oom(box: Box) -> Result:
    journal = ["journalctl", "-q", "-o", "cat", "--since", "-30d", "_TRANSPORT=kernel"]
    rc, kernel, err = run(
        journal + ["--grep", "out of memory: killed|blocked for more than"], env=box.env, timeout=20
    )
    if rc == 1 and err:
        rc, kernel, err = run(journal, env=box.env, timeout=20)
    oomd = run(
        ["journalctl", "-q", "-o", "cat", "-u", "systemd-oomd", "--since", "-30d"],
        env=box.env,
        timeout=20,
    )[1]
    kills = kernel.lower().count("out of memory: killed") + sum(
        "Killed" in line for line in oomd.splitlines()
    )
    issues = [f"{kills} OOM kills in 30d"] if kills else []
    stalls = re.findall(r"INFO: task (.+?):\d+ blocked for more than (\d+) seconds", kernel)
    if stalls:
        name, seconds = max(stalls, key=lambda match: int(match[1]))
        issues.append(f"{name} blocked for {seconds}s")
    if rc is None or (rc != 0 and err):
        issues.append("kernel journal unavailable")
    return (WARN, "; ".join(issues)) if issues else (OK, "no OOM kills or stalls in 30d")


def probe() -> dict:
    box = Box()
    results: Dict[str, Result] = {}
    with ThreadPoolExecutor(max(4, len(CHECKS))) as pool:
        futures = {f"{g}.{n}": pool.submit(fn, box) for g, n, fn in CHECKS}
        for key, future in futures.items():
            try:
                results[key] = future.result()
            except Exception as error:
                results[key] = (FAIL, f"check crashed: {error!r}")
    return {
        "hostname": socket.gethostname(),
        "os": f"{box.system} {platform.release()}",
        "user": box.user.pw_name,
        "checks": {k: {"status": s, "detail": d} for k, (s, d) in results.items()},
    }


# ------------------------------------------------------------------ runner


def probe_command(target: str) -> List[str]:
    remote = "python3 - --probe"
    if target != "local":
        return [
            "ssh",
            "-T",
            "-o",
            "BatchMode=yes",
            "-o",
            f"ConnectTimeout={SSH_TIMEOUT}",
            "-o",
            "LogLevel=ERROR",
            target,
            remote,
        ]
    user = pwd.getpwuid(os.getuid())
    path = (
        "/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin"
        if platform.system() == "Linux"
        else "/run/current-system/sw/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    )
    return [
        "/usr/bin/env",
        "-i",
        f"HOME={user.pw_dir}",
        f"USER={user.pw_name}",
        f"LOGNAME={user.pw_name}",
        f"SHELL={user.pw_shell}",
        f"XDG_RUNTIME_DIR=/run/user/{user.pw_uid}",
        "SSH_CLIENT=127.0.0.1 0 22",
        f"PATH={path}",
        user.pw_shell,
        "-c",
        remote,
    ]


def check_host(target: str, source: str) -> dict:
    try:
        proc = subprocess.run(
            probe_command(target),
            input=source,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=HOST_TIMEOUT,
        )
        lines = [line for line in proc.stdout.splitlines() if line.startswith("RGORESULT ")]
        if lines:
            return {"name": target, **json.loads(lines[-1][len("RGORESULT ") :])}
        error = last_line(proc.stderr) or f"exit {proc.returncode}"
    except subprocess.TimeoutExpired:
        error = f"no answer after {HOST_TIMEOUT}s"
    return {"name": target, "error": error, "checks": {}}


def masker(box: str, names, user: str) -> Callable[[str], str]:
    def word(text: str) -> str:
        return rf"(?<![\w-]){re.escape(text)}(?![\w-])"

    rules = [
        (r"\b[a-zA-Z][\w+.-]*://[^\s/@]+@\S+", "[redacted]"),
        (
            r"\b(?:sk-|sk_live_|pk_live_|rk_live_|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|xapp-|npm_|hf_|AIza|AKIA|ASIA|tskey-)[\w-]{8,}",
            "[redacted]",
        ),
        (r"\beyJ[\w-]+\.[\w-]+\.[\w-]+", "[redacted]"),
        (r"[\w.-]+\.ts\.net", box + ".TAILNET"),
        (r"/(?:home|Users)/[^/\s'\",;]+", "~"),
        (r"[\w.+-]+@[\w.-]+", f"USER@{box}"),
        (r"\b(?:\d{1,3}\.){3}\d{1,3}\b", "IP"),
        (r"\b(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}\b", "MAC"),
        (rf"(~/(?:{'|'.join(CODE_ROOTS)}|\.t3/worktrees))/[^\s'\",;:)]+", r"\1/[redacted]"),
    ]
    rules += [
        (rf"(?i)(?<![\w-]){re.escape(name)}(?:\.[\w-]+)*(?![\w-])", box)
        for name in sorted(set(names) - {"", "local", "localhost"}, key=len, reverse=True)
    ]
    if user:
        rules.append(("(?i)" + word(user), "USER"))

    def clean(text: str) -> str:
        for pattern, replacement in rules:
            text = re.sub(pattern, replacement, text)
        return text

    return clean


def mask(host: dict, number: int) -> dict:
    box = f"box{number}"
    names = {
        host["name"].rpartition("@")[2],
        host.get("hostname", ""),
        host.get("hostname", "").split(".")[0],
    }
    clean = masker(box, names, host.get("user", ""))
    safe = {"name": box, "os": host.get("os", "")}
    if "error" in host:
        safe["error"] = clean(host["error"])
    safe["checks"] = {
        k: {"status": c["status"], "detail": clean(c["detail"])}
        for k, c in host["checks"].items()
    }
    return safe


def render(hosts: List[dict], color: bool) -> str:
    paint = {WARN: "\033[33m", FAIL: "\033[31m"} if color else {}

    def cell(status: str, width: int) -> str:
        text = status.ljust(width)
        return f"{paint[status]}{text}\033[0m" if status in paint else text

    def group_status(host: dict, group: str) -> str:
        return worst(
            [c["status"] for k, c in host["checks"].items() if k.startswith(group + ".")]
        )

    width = max(4, *(len(h["name"]) for h in hosts))
    lines = ["  ".join(["host".ljust(width)] + [g.ljust(8) for g in GROUPS]).rstrip()]
    details = []
    for host in hosts:
        if "error" in host:
            lines.append(f"{host['name'].ljust(width)}  {cell(FAIL, 4)}  unreachable: {host['error']}")
            continue
        lines.append(
            "  ".join(
                [host["name"].ljust(width)] + [cell(group_status(host, g), 8) for g in GROUPS]
            ).rstrip()
        )
        for key, c in host["checks"].items():
            if c["status"] in (WARN, FAIL):
                details.append(
                    f"{host['name'].ljust(width)}  {key.ljust(22)}  {cell(c['status'], 4)}  {c['detail']}"
                )
    return "\n".join(lines + ([""] + details if details else []))


def main() -> int:
    parser = argparse.ArgumentParser(description="Check fleet host readiness for agent work.")
    parser.add_argument("hosts", nargs="*", help="SSH targets; `local` is this box (default)")
    parser.add_argument("--json", action="store_true", help="print full results as JSON")
    parser.add_argument(
        "--share", action="store_true", help="print redacted JSON safe for bug reports"
    )
    parser.add_argument("--probe", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.probe:
        print("RGORESULT " + json.dumps(probe()), flush=True)
        return 0
    source = Path(__file__).read_text()
    targets = args.hosts or ["local"]
    with ThreadPoolExecutor(len(targets)) as pool:
        hosts = list(pool.map(lambda t: check_host(t, source), targets))
    if args.share:
        print(json.dumps([mask(h, n) for n, h in enumerate(hosts, 1)], indent=2))
    elif args.json:
        print(json.dumps(hosts, indent=2))
    else:
        print(render(hosts, sys.stdout.isatty() and not os.environ.get("NO_COLOR")))
    failed = any(
        "error" in h or any(c["status"] == FAIL for c in h["checks"].values()) for h in hosts
    )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
