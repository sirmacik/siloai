"""JSON launch boundaries for silo-core."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
class BoundaryTests(unittest.TestCase):
    """The launcher reads one JSON object from each backend call (lib/launch.sh siloai_json_vars)."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="siloai-boundary-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(os.path.realpath(self.temp.name))
        self.host = self.root / "host"
        self.host.mkdir(mode=0o700)
        self.tree = self.root / "tree"
        (self.tree / ".silo").mkdir(parents=True, mode=0o700)
        (self.tree / "w").mkdir()
        config = self.tree / ".silo/silo.yaml"
        config.write_text("version: 1\nworkspace: cwd\n")
        config.chmod(0o600)

    def run_core(self, *args, stdin=None):
        return subprocess.run([REPO / "dist/silo-core", *args], input=stdin, capture_output=True, text=True,
                              cwd=self.tree / "w")

    def test_plan_prints_one_json_object(self):
        result = self.run_core("project_home", "plan", "--check-inputs", "--start", ".",
                             "--home", str(self.host), "--config", str(self.root / "absent.toml"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.stdout.splitlines()), 1)
        plan = json.loads(result.stdout)
        self.assertEqual(plan["tree"], str(self.tree))
        self.assertEqual(plan["workspace"], str(self.tree / "w"))

    def test_plan_input_check_keeps_its_message(self):
        fifo = self.tree / "w" / "pipe"
        os.mkfifo(fifo)
        result = self.run_core("project_home", "plan", "--check-inputs", "--start", ".",
                             "--home", str(self.host), "--config", str(self.root / "absent.toml"))
        self.assertEqual(result.returncode, 2)
        self.assertIn("siloai: trusted inputs: socket, pipe or device in workload input", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_data_policy_prints_one_json_object(self):
        result = self.run_core("data_policy", "--check-inputs", "--home", str(self.host),
                             "--project", str(self.tree / "w"), "--agent", "claude",
                             "--state-root", str(self.root / "state"), "--config", str(self.root / "absent.toml"))
        self.assertEqual(result.returncode, 0, result.stderr)
        policy = json.loads(result.stdout)
        self.assertEqual(policy["profile"], "scoped")
        self.assertTrue(policy["state_home"].startswith(str(self.root / "state")))

    def test_snapshot_plan_prints_one_json_object(self):
        plan = {"tree": str(self.tree), "workspace": str(self.tree / "w"), "workdir": str(self.tree / "w"),
                "variant": "s", "workspace_source": "snapshot", "home": ""}
        env = {**os.environ, "XDG_STATE_HOME": str(self.root / "state")}
        result = subprocess.run([REPO / "dist/silo-core", "project_snapshot", "plan"], input=json.dumps(plan),
                                capture_output=True, text=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(json.loads(result.stdout)), {"run", "workspace"})


if __name__ == "__main__":
    unittest.main()
