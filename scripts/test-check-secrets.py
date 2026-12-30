"""Exercise publication checks in an isolated, disposable repository."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCANNER = Path(__file__).with_name("check-secrets.py").resolve()


class PublicationChecks(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.local = self.root / "local-fixtures"
        self.env["AISTATE_LOCAL_DIR"] = str(self.local.resolve())
        self.git("init", "-q")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, env=self.env, check=True)

    def scan(self, expected, *args):
        result = subprocess.run(
            [sys.executable, str(SCANNER), *args], cwd=self.root, env=self.env,
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, expected, result.stderr)
        if expected:
            self.assertIn("findings", result.stdout)
        return result.stdout

    def test_download_host(self):
        path = self.root / "build.txt"
        key = "AISTATE_DOWNLOAD_HOST"
        path.write_text(key + "=downloads.example.org")
        self.scan(0)
        path.write_text(key + "=downloads.private.invalid")
        self.assertIn("embedded deployment setting", self.scan(1))

    def test_index_is_independent_of_worktree(self):
        path = self.root / "config.txt"
        value = "test-" + "value"
        path.write_text('password = "' + value + '"')
        self.git("add", "config.txt")
        path.write_text("configured at runtime")
        self.scan(0)
        self.assertNotIn(value, self.scan(1, "--staged"))
        self.git("add", "config.txt")
        self.scan(0, "--staged")

    def test_private_paths_and_local_values(self):
        (self.root / ".env.local.json").write_text("{}")
        self.git("add", "-f", ".env.local.json")
        self.assertIn("sensitive filename", self.scan(1, "--staged"))
        (self.root / ".git/info").mkdir(exist_ok=True)
        (self.root / ".git/info/private-values").write_text("internal.example.org")
        (self.root / "notes.md").write_text("https://INTERNAL.example.org")
        self.assertIn("private local value", self.scan(1))

    def test_external_values_and_forced_add(self):
        directory = self.local / "development"
        directory.mkdir(parents=True)
        (directory / "private-values").write_text("internal.example.org")
        (self.root / "notes.md").write_text("INTERNAL.example.org")
        self.git("add", "notes.md")
        self.assertIn("private local value", self.scan(1, "--staged"))
        copied = self.root / "aistate-local/staging"
        copied.mkdir(parents=True)
        (copied / "deployment.json").write_text("{}")
        self.git("add", "-f", "aistate-local")
        self.assertIn("sensitive filename", self.scan(1, "--staged"))

    def test_example_addresses(self):
        path = self.root / "sample.txt"
        path.write_text("127.0.0.1 192.0.2.1 198.51.100.2 203.0.113.3")
        self.scan(0)
        path.write_text(".".join(["10", "20", "30", "40"]))
        self.assertIn("deployment IP", self.scan(1))


if __name__ == "__main__":
    unittest.main()
