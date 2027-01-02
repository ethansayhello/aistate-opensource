"""Exercise the public build reader with a disposable checkout and no real credentials."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class ProjectConfigTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.repo = self.base / "checkout"
        self.reader = self.repo / "scripts/project_config.py"
        self.reader.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("project_config.py"), self.reader)
        shutil.copyfile(Path(__file__).resolve().parents[1] / ".env.local.example.json",
                        self.repo / ".env.local.example.json")
        self.local = self.base / "aistate-local"
        self.config = self.local / "development/.env.local.json"
        self.config.parent.mkdir(parents=True)

    def read(self, key="AISTATE_RELAY_HOST", *, valid=True, **settings):
        env = {k: v for k, v in os.environ.items() if not k.startswith("AISTATE_")}
        result = subprocess.run([sys.executable, str(self.reader), key], cwd=self.base,
                                env={**env, **settings}, text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, valid)
        if not valid:
            self.assertFalse(result.stdout)
            self.assertNotIn("private-fixture", result.stderr)
        return result.stdout.strip()

    def test_download_host(self):
        key = "AISTATE_DOWNLOAD_HOST"
        self.config.write_text(json.dumps({key: "downloads.example.org"}))
        self.assertEqual(self.read(key), "downloads.example.org")
        self.assertEqual(self.read(), "")
        self.read(key, valid=False, AISTATE_DOWNLOAD_HOST="private-fixture.example.org/path")

    def test_mac_environment(self):
        key = "AISTATE_MAC_ENV"
        self.assertEqual(self.read(key), "")
        self.config.write_text(json.dumps({key: "production", "AISTATE_RELAY_HOST": "relay.example.org"}))
        self.assertEqual(self.read(key), "production")
        self.assertEqual(self.read(key, AISTATE_MAC_ENV="test"), "test")
        (self.repo / self.config.name).write_text(json.dumps({key: "test"}))
        self.assertEqual(self.read(key), "test")
        self.assertEqual(self.read(), "relay.example.org")
        self.read(key, valid=False, AISTATE_MAC_ENV="invalid")

    def test_priority_by_key(self):
        self.assertEqual(self.read(), "")
        self.assertEqual(self.read("AISTATE_SIGN_IDENTITY"), "")
        self.config.write_text(json.dumps({"AISTATE_RELAY_HOST": "relay.example.org",
                                           "AISTATE_NOTARY_PROFILE": "example"}))
        self.assertEqual(self.read(), "relay.example.org")
        project = self.repo / self.config.name
        project.write_text(json.dumps({"AISTATE_RELAY_HOST": "project.example.org"}))
        self.assertEqual(self.read(), "project.example.org")
        self.assertEqual(self.read("AISTATE_NOTARY_PROFILE"), "example")
        self.assertEqual(self.read(AISTATE_RELAY_HOST="other.example.org"), "other.example.org")
        project.write_text(json.dumps({"AISTATE_RELAY_HOST": ""}))
        self.assertEqual(self.read(), "")
        project.write_text("invalid")
        self.read(valid=False)

    def test_project_init(self):
        target = self.repo / self.config.name
        self.read("--init")
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.read(), "")
        target.write_text("{}")
        self.read("--init")
        self.assertEqual(target.read_text(), "{}")

    def test_existing_external_init(self):
        self.read("--init-external")
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.config.write_text(json.dumps({"AISTATE_RELAY_HOST": "relay.example.org"}))
        self.read("--init")
        self.read("--init-external")
        self.assertFalse((self.repo / self.config.name).exists())
        self.assertEqual(self.read(), "relay.example.org")

    def test_invalid_template(self):
        (self.repo / ".env.local.example.json").write_text("{}")
        self.read("--init", valid=False)
        self.assertFalse((self.repo / self.config.name).exists())

    def test_duplicate_and_invalid_keys(self):
        for raw in ('{"AISTATE_RELAY_HOST":"","AISTATE_RELAY_HOST":""}',
                    '{"AISTATE_APPLE_TEAM":"!"}', '{"AISTATE_RELAY_HOST":42}'):
            self.config.write_text(raw)
            self.read("--check", valid=False)

    def test_override_and_location(self):
        alternate = self.base / "custom settings"
        self.local.rename(alternate)
        (alternate / "development" / self.config.name).write_text(
            json.dumps({"AISTATE_NOTARY_PROFILE": "example"}))
        self.assertEqual(self.read("AISTATE_NOTARY_PROFILE", AISTATE_LOCAL_DIR=str(alternate)), "example")
        for unsafe in ["relative", str(self.repo), str(self.repo / "subfolder")]:
            self.read(AISTATE_LOCAL_DIR=unsafe, valid=False)

    def test_exclude_operations(self):
        staging = self.local / "staging"
        staging.mkdir()
        (staging / "deployment.json").write_text("private-fixture")
        self.assertEqual(self.read(), "")
        self.read("AISTATE_SSH_USER", valid=False)
        self.config.write_text(json.dumps({"password": (staging / "deployment.json").read_text()}))
        self.read(valid=False)
        self.read(AISTATE_RELAY_HOST="private-fixture.example.org/path", valid=False)

    def test_signing(self):
        signing = self.local / "signing/.env.macos-signing"
        signing.parent.mkdir()
        signing.write_text("private-fixture")
        self.read("AISTATE_SIGN_IDENTITY", valid=False)
        self.assertEqual(self.read("AISTATE_SIGN_IDENTITY", AISTATE_SIGN_IDENTITY="-"), "-")
        signing.write_text("A" * 40 + "\n")
        self.assertEqual(self.read("AISTATE_SIGN_IDENTITY"), "A" * 40)
        (self.repo / signing.name).write_text("B" * 40)
        self.assertEqual(self.read("AISTATE_SIGN_IDENTITY"), "B" * 40)
        self.assertEqual(self.read("AISTATE_SIGN_IDENTITY", AISTATE_SIGN_IDENTITY="-"), "-")


if __name__ == "__main__":
    unittest.main()
