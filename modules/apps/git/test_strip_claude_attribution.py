import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("strip-claude-attribution.sh")

MESSAGE = """fix(web): keep the Claude Code page open

Generated with care, see https://claude.ai/code for the feature.

\U0001f916 Generated with [Claude Code](https://claude.com/claude-code)

Changelog: none
Co-authored-by: Ana <ana@example.com>
Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_1
"""

CLEAN = """fix(web): keep the Claude Code page open

Generated with care, see https://claude.ai/code for the feature.

Changelog: none
Co-authored-by: Ana <ana@example.com>"""


class StripClaudeAttributionTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name) / "repo"
        config = Path(temporary.name) / "gitconfig"
        config.write_text(
            "[user]\n\tname = Test\n\temail = test@example.com\n"
            '[hook "strip-claude-attribution"]\n'
            "\tevent = prepare-commit-msg\n\tevent = commit-msg\n"
            f'\tcommand = "bash {SCRIPT}"\n'
        )
        self.env = {
            **os.environ,
            "GIT_CONFIG_GLOBAL": str(config),
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        subprocess.run(["git", "init", "-q", self.repo], env=self.env, check=True)

    def git(self, *arguments):
        return subprocess.run(
            ["git", *arguments],
            cwd=self.repo,
            env=self.env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()

    def commit(self, *arguments):
        self.git("commit", "-q", "--allow-empty", *arguments)
        return self.git("log", "-1", "--format=%B")

    def test_removes_only_claude_attribution(self):
        self.assertEqual(self.commit("-m", MESSAGE), CLEAN)

    def test_applies_when_hooks_are_skipped(self):
        self.assertEqual(self.commit("--no-verify", "-m", MESSAGE), CLEAN)

    def test_applies_to_the_trailer_option(self):
        self.assertEqual(
            self.commit("-m", "fix: one", "--trailer", "Co-Authored-By: Claude <noreply@anthropic.com>"),
            "fix: one",
        )

    def test_keeps_the_repository_hooks(self):
        hook = self.repo / ".git" / "hooks" / "commit-msg"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text('#!/bin/sh\necho "Checked: yes" >> "$1"\n')
        hook.chmod(0o755)
        self.assertEqual(self.commit("-m", MESSAGE), f"{CLEAN}\nChecked: yes")


if __name__ == "__main__":
    unittest.main()
