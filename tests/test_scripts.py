"""Offline tests for the add-on's shell scripts."""

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SIGNAL = Path(__file__).resolve().parents[1] / "signal"


class ScheduleTests(unittest.TestCase):
    def valid(self, schedule):
        source = (SIGNAL / "options.sh").read_text()
        start = source.index("valid_cron_field() {")
        functions = source[start : source.index("\nMODE=", start)]
        script = f'set -euo pipefail\n{functions}\nif valid_schedule "$1"; then echo yes; else echo no; fi'
        result = subprocess.run(
            ["bash", "-c", script, "bash", schedule],
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout.strip() == "yes"

    def test_valid_schedules(self):
        for schedule in (
            "0 22 * * *",
            "*/15 * * * *",
            "0,30 08-18/2 1-31 JAN-mar mon-FRI",
            "5/10 ? ? 12 6",
            "1,,2 * * * *",
        ):
            with self.subTest(schedule=schedule):
                self.assertTrue(self.valid(schedule))

    def test_invalid_schedules(self):
        for schedule in (
            "0 25 * * *",
            "60 * * * *",
            "* * 0 * *",
            "* * * 13 *",
            "* * * * 7",
            "* * * * fri-mon",
            "*/0 * * * *",
            "a b c d e",
            "0 22 * *",
            "1-2-3 * * * *",
            "mon * * * *",
        ):
            with self.subTest(schedule=schedule):
                self.assertFalse(self.valid(schedule))


class HealthCheckTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        curl = self.root / "curl"
        curl.write_text(
            "#!/bin/sh\n"
            'for url; do :; done\necho "$url" >> "$CALLS"\n'
            'case "$url" in *"$FAIL") exit 28 ;; esac\n'
        )
        curl.chmod(0o755)

    def check(self, mode, fail="none"):
        (self.root / "env").write_text(f"export MODE='{mode}'\n")
        calls = self.root / "calls"
        calls.write_text("")
        result = subprocess.run(
            ["sh", str(SIGNAL / "healthcheck.sh")],
            env={
                "PATH": f"{self.root}:{os.environ['PATH']}",
                "CALLS": str(calls),
                "FAIL": fail,
                "SIGNAL_ADDON_ENV": str(self.root / "env"),
                "SIGNAL_ADDON_STAMP": str(self.root / "stamp"),
            },
            capture_output=True,
        )
        return result.returncode, "/v1/accounts" in calls.read_text()

    def test_per_request_modes_only_check_the_api(self):
        for mode in ("normal", "native"):
            self.assertEqual(self.check(mode), (0, False))
        self.assertEqual(self.check("normal", "/v1/health"), (1, False))

    def test_json_rpc_probe_is_throttled_only_after_success(self):
        for mode in ("json-rpc", "json-rpc-native"):
            (self.root / "stamp").unlink(missing_ok=True)
            self.assertEqual(self.check(mode, "/v1/accounts"), (1, True))
            self.assertEqual(self.check(mode, "/v1/accounts"), (1, True))
            self.assertEqual(self.check(mode), (0, True))
            self.assertEqual(self.check(mode), (0, False))
            old = time.time() - 400
            os.utime(self.root / "stamp", (old, old))
            self.assertEqual(self.check(mode, "/v1/accounts"), (1, True))


class AttachmentCleanupTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.config = Path(directory.name)
        (self.config / "attachments").mkdir()

    def add(self, name, days):
        path = self.config / name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"x" * 1000)
        modified = time.time() - days * 86400
        os.utime(path, (modified, modified))
        return path

    def clean(self, days):
        return subprocess.run(
            ["sh", str(SIGNAL / "attachment-cleanup.sh"), "--once"],
            env={
                "PATH": os.environ["PATH"],
                "SIGNAL_CLI_CONFIG_DIR": str(self.config),
                "ATTACHMENT_RETENTION_DAYS": days,
            },
            capture_output=True,
            text=True,
            check=True,
        )

    def test_only_expired_attachments_are_deleted(self):
        expired = self.add("attachments/private name.jpg", 30.1)
        kept = [
            self.add("attachments/recent.jpg", 29.9),
            self.add("data/123456", 400),
            self.add("avatars/contact", 400),
        ]
        outside = self.add("outside/file", 400)
        link = self.config / "attachments/link"
        link.symlink_to(outside.parent)
        output = self.clean("30").stdout
        self.assertFalse(expired.exists())
        for path in (*kept, outside, link):
            self.assertTrue(path.exists(), path)
        self.assertIn("Deleted 1 attachment file(s)", output)
        self.assertNotIn("private", output)

    def test_disabled_or_invalid_values_delete_nothing(self):
        old = self.add("attachments/old.jpg", 4000)
        for days in ("0", "", "-1", "abc", "1.5"):
            with self.subTest(days=days):
                self.clean(days)
                self.assertTrue(old.exists())

    def test_missing_folder_is_fine(self):
        (self.config / "attachments").rmdir()
        self.assertEqual(self.clean("30").stdout, "")


class TimeoutOptionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        chown = self.root / "chown"
        chown.write_text("#!/bin/sh\nexit 0\n")
        chown.chmod(0o755)

    def run_options(self, timeout):
        config = self.root / "options.json"
        payload = {"mode": "normal"}
        if timeout is not None:
            payload["SIGNAL_CLI_CMD_TIMEOUT"] = timeout
        config.write_text(str(payload).replace("'", '"'))
        env_dir = self.root / "env"
        result = subprocess.run(
            ["bash", str(SIGNAL / "options.sh")],
            env={
                "PATH": f"{self.root}:{os.environ['PATH']}",
                "SIGNAL_ADDON_OPTIONS_JSON": str(config),
                "SIGNAL_ADDON_CONFIG_DIR": str(self.root / "config"),
                "SIGNAL_ADDON_ENV_DIR": str(env_dir),
            },
            capture_output=True,
            text=True,
        )
        env = (env_dir / "options.env").read_text() if env_dir.exists() else ""
        return result.returncode, result.stderr, env

    def test_valid_timeout_is_exported(self):
        code, _, env = self.run_options("60")
        self.assertEqual(code, 0)
        self.assertIn("export SIGNAL_CLI_CMD_TIMEOUT='60'", env)

    def test_zero_uses_upstream_default(self):
        code, stderr, env = self.run_options("0")
        self.assertEqual(code, 0)
        self.assertNotIn("SIGNAL_CLI_CMD_TIMEOUT", env)
        self.assertIn("upstream default", stderr)

    def test_invalid_timeout_does_not_abort_startup(self):
        for timeout in ("abc", "-5", "1.5", "60 sec"):
            with self.subTest(timeout=timeout):
                code, stderr, env = self.run_options(timeout)
                self.assertEqual(code, 0)
                self.assertNotIn("SIGNAL_CLI_CMD_TIMEOUT", env)
                self.assertIn("not a whole number", stderr)

    def test_absent_timeout_is_not_exported(self):
        code, stderr, env = self.run_options(None)
        self.assertEqual(code, 0)
        self.assertEqual(stderr, "")
        self.assertNotIn("SIGNAL_CLI_CMD_TIMEOUT", env)


if __name__ == "__main__":
    unittest.main()
