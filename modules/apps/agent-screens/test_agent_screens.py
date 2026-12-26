#!/usr/bin/env python3
"""Contract tests for desktop_mcp.py and rgo_space.py helpers."""

import json
from pathlib import Path
import subprocess
import sys
import unittest


HERE = Path(__file__).parent
MCP = HERE / "desktop_mcp.py"


class AgentScreensTests(unittest.TestCase):
    def test_desktop_mcp_stdio_initialize_and_tools_list(self):
        requests = [
            {
                "jsonrpc": "2.0",
                "id": 0,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "test", "version": "1"},
                },
            },
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 2, "method": "ping"},
        ]
        proc = subprocess.run(
            [sys.executable, str(MCP)],
            input="".join(json.dumps(r) + "\n" for r in requests),
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
        replies = {
            msg["id"]: msg
            for line in proc.stdout.splitlines()
            if (msg := json.loads(line)) and "id" in msg
        }
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "desktop")
        tool_names = {t["name"] for t in replies[1]["result"]["tools"]}
        for required in (
            "screen_info",
            "screenshot",
            "click",
            "move",
            "drag",
            "type_text",
            "key",
            "scroll",
            "windows",
            "open_url",
            "launch",
            "wait",
        ):
            self.assertIn(required, tool_names)
        self.assertEqual(replies[2]["result"], {})


if __name__ == "__main__":
    unittest.main()
