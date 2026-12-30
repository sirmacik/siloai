#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
SENTINEL = "SYNTHETIC_DIAGNOSTIC_SECRET_8172"


class DiagnosticTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_cli_scanning_has_no_implicit_logs(self):
        before = set(self.root.rglob("*"))
        result = subprocess.run([REPO / "dist/silo-core", "diagnostics", "scan", "--stdin"],
                                input=('api_key="' + SENTINEL + '"').encode(), capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertNotIn(SENTINEL.encode(), result.stdout + result.stderr)
        self.assertEqual(before, set(self.root.rglob("*")))

    def test_cli_error_does_not_echo_bad_path(self):
        result = subprocess.run([REPO / "dist/silo-core", "diagnostics", "report", "--policy", str(self.root / SENTINEL)], capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertNotIn(SENTINEL.encode(), result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stderr)["code"], "diagnostic_input_invalid")

    def test_cli_bad_arguments_do_not_echo_values(self):
        result = subprocess.run([REPO / "dist/silo-core", "diagnostics", "scan", "--unknown", SENTINEL], capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertNotIn(SENTINEL.encode(), result.stdout + result.stderr)

    def test_policy_stdin_is_bounded_and_redacted(self):
        policy = dict(profile="scoped", runtime="podman", required=[], image=SENTINEL, capabilities=["enforced-egress", "service-transport"])
        result = subprocess.run([REPO / "dist/silo-core", "diagnostics", "report", "--policy", "-"],
                                input=json.dumps(policy).encode(), capture_output=True)
        self.assertEqual(result.returncode, 0)
        self.assertNotIn(SENTINEL.encode(), result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["controls"]["enforced-egress"],
                         {"configured": True, "required": False, "runtime_evidence": "unverified"})
        oversized = subprocess.run([REPO / "dist/silo-core", "diagnostics", "report", "--policy", "-"],
                                   input=b"x" * 65537, capture_output=True)
        self.assertEqual(oversized.returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
