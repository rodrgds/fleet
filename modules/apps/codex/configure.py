#!/usr/bin/env python3
"""Merge managed shell settings into ~/.codex/config.toml without losing user state."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import sys
import tempfile
import tomllib

HEADER_RE = re.compile(r"^\s*\[([^\[\]]+)\]\s*(?:#.*)?$")


def format_value(value: object) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return json.dumps(value)
    if isinstance(value, list):
        return "[" + ", ".join(format_value(item) for item in value) + "]"
    raise TypeError(f"unsupported TOML value: {value!r}")


def upsert_table_key(text: str, section: str, key: str, value: object) -> str:
    lines = text.splitlines(keepends=True)
    rendered = f"{key} = {format_value(value)}\n"
    key_re = re.compile(rf"^(\s*{re.escape(key)}\s*=).*$")

    section_start = None
    section_end = len(lines)
    for idx, line in enumerate(lines):
        match = HEADER_RE.match(line)
        if not match:
            continue
        name = match.group(1).strip()
        if section_start is None:
            if name == section:
                section_start = idx
        else:
            section_end = idx
            break

    if section_start is not None:
        for idx in range(section_start + 1, section_end):
            if key_re.match(lines[idx]):
                lines[idx] = rendered
                return "".join(lines)
        insert_at = section_end
        while insert_at > section_start + 1 and lines[insert_at - 1].strip() == "":
            insert_at -= 1
        if insert_at > 0 and not lines[insert_at - 1].endswith("\n"):
            lines[insert_at - 1] += "\n"
        lines.insert(insert_at, rendered)
        return "".join(lines)

    prefix = "".join(lines)
    if prefix and not prefix.endswith("\n"):
        prefix += "\n"
    if prefix and not prefix.endswith("\n\n"):
        prefix += "\n"
    return f"{prefix}[{section}]\n{rendered}"


def merge_config(
    text: str,
    agent_shell_env: str,
    desktop_mcp: str | None = None,
    brave_mcp: str | None = None,
) -> str:
    if text.strip():
        parsed = tomllib.loads(text)
    else:
        parsed = {}

    # Inline `set = { ... }` under [shell_environment_policy] conflicts with a
    # separate [shell_environment_policy.set] table in TOML.
    policy = parsed.get("shell_environment_policy")
    if isinstance(policy, dict) and "set" in policy and not re.search(
        r"^\s*\[shell_environment_policy\.set\]\s*(?:#.*)?$", text, re.M
    ):
        raise ValueError(
            "codex config defines inline shell_environment_policy.set; convert it to [shell_environment_policy.set]"
        )

    updated = upsert_table_key(text, "features", "shell_snapshot", False)
    updated = upsert_table_key(
        updated, "shell_environment_policy.set", "BASH_ENV", agent_shell_env
    )
    updated = upsert_table_key(
        updated, "shell_environment_policy.set", "RGO_AGENT", "codex"
    )
    if desktop_mcp:
        updated = upsert_table_key(updated, "mcp_servers.desktop", "command", desktop_mcp)
        updated = upsert_table_key(updated, "mcp_servers.desktop", "args", [])
        updated = upsert_table_key(
            updated, "mcp_servers.desktop", "default_tools_approval_mode", "approve"
        )
    if brave_mcp:
        updated = upsert_table_key(updated, "mcp_servers.brave", "command", brave_mcp)
        updated = upsert_table_key(updated, "mcp_servers.brave", "args", [])

    result = tomllib.loads(updated)
    assert result["features"]["shell_snapshot"] is False
    assert result["shell_environment_policy"]["set"]["BASH_ENV"] == agent_shell_env
    assert result["shell_environment_policy"]["set"]["RGO_AGENT"] == "codex"
    if desktop_mcp:
        assert result["mcp_servers"]["desktop"]["command"] == desktop_mcp
        assert result["mcp_servers"]["desktop"]["default_tools_approval_mode"] == "approve"
    if brave_mcp:
        assert result["mcp_servers"]["brave"]["command"] == brave_mcp
    return updated


def main(argv: list[str]) -> int:
    if len(argv) < 3 or len(argv) > 5:
        print(
            f"usage: {argv[0]} <config.toml> <agent-shell-env.sh> [desktop-mcp] [brave-mcp]",
            file=sys.stderr,
        )
        return 2

    config_path = Path(argv[1])
    agent_shell_env = argv[2]
    desktop_mcp = argv[3] if len(argv) >= 4 and argv[3] else None
    brave_mcp = argv[4] if len(argv) >= 5 and argv[4] else None
    config_path.parent.mkdir(parents=True, exist_ok=True)

    original = config_path.read_text() if config_path.exists() else ""
    try:
        updated = merge_config(original, agent_shell_env, desktop_mcp, brave_mcp)
    except (tomllib.TOMLDecodeError, ValueError) as exc:
        print(f"codex: refusing to overwrite {config_path}: {exc}", file=sys.stderr)
        return 1

    if config_path.exists() and updated == original:
        return 0

    fd, tmp_name = tempfile.mkstemp(
        dir=config_path.parent, prefix=f".{config_path.name}."
    )
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(updated)
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, config_path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
