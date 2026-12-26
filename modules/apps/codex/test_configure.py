import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest


CONFIGURE = Path(__file__).with_name("configure.py")
AGENT_ENV = "/home/rgo/.config/agent-shell/env.sh"


class CodexConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.fixture = tempfile.TemporaryDirectory()
        self.addCleanup(self.fixture.cleanup)
        self.config = Path(self.fixture.name) / ".codex/config.toml"

    def configure(self, desktop_mcp=None, brave_mcp=None, check=True):
        cmd = [sys.executable, str(CONFIGURE), str(self.config), AGENT_ENV]
        if desktop_mcp is not None or brave_mcp is not None:
            cmd.append(desktop_mcp or "")
        if brave_mcp is not None:
            cmd.append(brave_mcp)
        return subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            check=check,
        )

    def test_fresh_file_and_idempotence(self):
        self.configure()
        data = tomllib.loads(self.config.read_text())
        self.assertIs(data["features"]["shell_snapshot"], False)
        self.assertEqual(data["shell_environment_policy"]["set"]["BASH_ENV"], AGENT_ENV)
        self.assertEqual(data["shell_environment_policy"]["set"]["RGO_AGENT"], "codex")
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)

        inode = os.stat(self.config).st_ino
        self.configure()
        self.assertEqual(os.stat(self.config).st_ino, inode)

    def test_registers_desktop_mcp_while_preserving_other_servers(self):
        self.config.parent.mkdir(parents=True)
        self.config.write_text(
            "[mcp_servers.openpost]\n"
            'url = "https://app.openpo.st/mcp"\n'
        )
        self.configure(desktop_mcp="/nix/store/demo/bin/rgo-desktop-mcp")
        data = tomllib.loads(self.config.read_text())
        self.assertEqual(
            data["mcp_servers"]["openpost"]["url"], "https://app.openpo.st/mcp"
        )
        self.assertEqual(
            data["mcp_servers"]["desktop"],
            {
                "command": "/nix/store/demo/bin/rgo-desktop-mcp",
                "args": [],
                "default_tools_approval_mode": "approve",
            },
        )
        inode = os.stat(self.config).st_ino
        self.configure(desktop_mcp="/nix/store/demo/bin/rgo-desktop-mcp")
        self.assertEqual(os.stat(self.config).st_ino, inode)

    def test_registers_brave_mcp_with_empty_desktop_mcp(self):
        self.configure(desktop_mcp="", brave_mcp="/nix/store/demo/bin/rgo-brave-mcp")
        data = tomllib.loads(self.config.read_text())
        self.assertNotIn("desktop", data["mcp_servers"])
        self.assertEqual(
            data["mcp_servers"]["brave"],
            {"command": "/nix/store/demo/bin/rgo-brave-mcp", "args": []},
        )

    def test_preserves_existing_user_settings_and_updates_stale_values(self):
        self.config.parent.mkdir(parents=True)
        self.config.write_text(
            'model = "gpt-6.1-sol"\n'
            'model_reasoning_effort = "high"\n'
            "\n"
            "[features]\n"
            "shell_snapshot = true\n"
            "custom_flag = true\n"
            "\n"
            "[shell_environment_policy.set]\n"
            'FOO = "bar"\n'
            'BASH_ENV = "/old/env.sh"\n'
            "\n"
            '[projects."/home/rgo/.config/home"]\n'
            'trust_level = "trusted"\n'
            "\n"
            "[mcp_servers.openpost]\n"
            'url = "https://app.openpo.st/mcp"\n'
        )

        self.configure()
        data = tomllib.loads(self.config.read_text())
        self.assertEqual(data["model"], "gpt-6.1-sol")
        self.assertIs(data["features"]["shell_snapshot"], False)
        self.assertIs(data["features"]["custom_flag"], True)
        self.assertEqual(data["shell_environment_policy"]["set"]["FOO"], "bar")
        self.assertEqual(data["shell_environment_policy"]["set"]["BASH_ENV"], AGENT_ENV)
        self.assertEqual(
            data["projects"]["/home/rgo/.config/home"]["trust_level"], "trusted"
        )
        self.assertEqual(
            data["mcp_servers"]["openpost"]["url"], "https://app.openpo.st/mcp"
        )

    def test_invalid_toml_is_preserved(self):
        self.config.parent.mkdir(parents=True)
        self.config.write_text("not = [valid toml\n")
        result = self.configure(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.config.read_text(), "not = [valid toml\n")


if __name__ == "__main__":
    unittest.main()
