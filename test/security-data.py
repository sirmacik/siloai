import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import core_cli as policy
import core_cli as state
from core_cli import call, project_plan

LLM_TARGET = "/home/dev/.config/llm"
LIVE = "--live" in sys.argv
if LIVE:
    sys.argv.remove("--live")


def llm_plan(home, mode, mounts, roots=None):
    if roots is None:
        return call("llm_mounts", home, mode, *mounts).decode().strip().splitlines()
    with tempfile.TemporaryDirectory() as directory:
        config = Path(directory) / "config.toml"
        config.write_text("[defaults]\nllm_roots = " + json.dumps(roots))
        return call("llm_mounts", "--config", config, home, mode, *mounts).decode().strip().splitlines()


class LlmPolicyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="siloai-data-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.home = self.base / "home"
        self.root = self.home / ".config/llm"
        self.root.mkdir(parents=True)
        (self.root / "keys.json").write_text('{"test":"SYNTHETIC_ONLY"}')
        (self.root / "logs.db").write_text("PRIVATE_HISTORY")
        (self.root / "aliases.json").write_text('{}')
        (self.root / "templates").mkdir()
        (self.root / "templates/review.yaml").write_text("prompt: test")
        self.project = self.base / "project with spaces"
        self.project.mkdir()
        self.config = self.base / "config.toml"
        self.bin = self.base / "bin"
        self.bin.mkdir()
        (self.bin / "gh").write_text("#!/bin/sh\nexit 1\n")
        (self.bin / "gh").chmod(0o755)

    def mounts(self, mode):
        return llm_plan(self.home, mode, [str(self.project)])

    def runner(self, mode, isolated=False):
        self.config.write_text(f'[defaults]\nmount_creds = "{mode}"\npersist = "never"\n')
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home),
               "SILOAI_RUNTIME": "podman", "SILOAI_CONFIG": str(self.config),
               # ticket-138: these cases cover the legacy llm mounts; outside a tree the default is scoped
               "SILOAI_DATA_PROFILE": "legacy",
               "SILOAI_DRYRUN": "1", "SILOAI_IMAGE": "siloai-debian:latest"}
        if isolated:
            env["SILOAI_ISOLATED"] = "1"
        return subprocess.run([str(REPO / "run.sh"), "python3", "-c", "pass"],
                              cwd=self.project, env=env, text=True, capture_output=True)

    def test_key_modes_and_no_history(self):
        for mode in ("ro", "rw", "none"):
            with self.subTest(mode=mode):
                mounts = self.mounts(mode)
                keys = [m for m in mounts if "/keys.json:" in m]
                self.assertEqual(len(keys), int(mode != "none"))
                if keys:
                    self.assertTrue(keys[0].endswith(":" + mode))
                self.assertFalse(any("logs.db" in m for m in mounts))
                self.assertTrue(any("aliases.json:ro" in m for m in mounts))
                self.assertTrue(any("review.yaml:ro" in m for m in mounts))

    def test_runner_selected_files_and_isolated(self):
        for mode in ("ro", "rw", "none"):
            result = self.runner(mode)
            self.assertEqual(result.returncode, 0, result.stderr)
            argv = shlex.split(result.stdout)
            sources = [argv[i+1] for i,a in enumerate(argv) if a == "-v"]
            self.assertFalse(any(s.startswith(str(self.root) + ":") for s in sources))
            self.assertEqual(any("/keys.json:" in s for s in sources), mode != "none")
        result = self.runner("ro", isolated=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("-v", shlex.split(result.stdout))

    def test_missing_files_do_not_create_host_data(self):
        (self.root / "keys.json").unlink()
        self.assertFalse(any("keys.json" in m for m in self.mounts("rw")))
        self.assertFalse((self.root / "keys.json").exists())
        self.assertEqual(llm_plan(self.base / "absent", "none", []), [])

    def test_rejects_parent_workspace_and_shared_alias(self):
        for source in (self.home, self.home / ".config", self.root, self.root / "keys.json"):
            with self.subTest(source=source), self.assertRaises(ValueError):
                llm_plan(self.home, "none", [str(source)])
        alias = self.base / "alias"
        alias.symlink_to(self.home)
        with self.assertRaises(ValueError):
            llm_plan(self.home, "ro", [str(alias)])
        self.assertTrue(llm_plan(self.home, "none", [str(self.home / ".config/llm-other")]))

    def test_rejects_config_key_aliases(self):
        config = self.root / "aliases.json"
        config.unlink()
        config.symlink_to(self.root / "keys.json")
        with self.assertRaises(ValueError):
            self.mounts("none")
        config.unlink()
        os.link(self.root / "keys.json", config)
        with self.assertRaises(ValueError):
            self.mounts("none")

    def test_rejects_destination_shadow_even_without_host_config(self):
        for dest in ("/home/dev", "/home/dev/.config", LLM_TARGET, LLM_TARGET + "/logs.db"):
            with self.subTest(dest=dest), self.assertRaises(ValueError):
                llm_plan(self.base / "absent", "none", [f"{self.project}:{dest}"])

    def test_rejects_template_links_and_key_symlink(self):
        template = self.root / "templates/review.yaml"
        template.unlink()
        template.symlink_to(self.root / "keys.json")
        with self.assertRaises(ValueError):
            self.mounts("none")
        template.unlink()
        key = self.root / "keys.json"
        key.unlink()
        key.symlink_to(self.root / "logs.db")
        with self.assertRaises(ValueError):
            self.mounts("ro")

    def stow(self, repo, relative, content="value"):
        """Stow-style relative link ~/.config/llm/<relative> -> ~/<repo>/llm/.config/llm/<relative>."""
        target = self.home / repo / "llm/.config/llm" / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)
        link = self.root / relative
        if os.path.lexists(link):
            link.unlink()
        link.symlink_to(os.path.relpath(target, link.parent))
        return target

    def test_stow_link_mounts_resolved_target(self):
        model = self.stow("dotfiles-prv", "default_model.txt")
        template = self.stow("dotfiles-common", "templates/review.yaml")
        mounts = self.mounts("ro")
        self.assertIn(f"{model}:{LLM_TARGET}/default_model.txt:ro", mounts)
        self.assertIn(f"{template}:{LLM_TARGET}/templates/review.yaml:ro", mounts)
        self.assertFalse(any(m.startswith(str(self.root / "default_model.txt") + ":") for m in mounts))

    def test_stow_link_outside_roots_refused(self):
        outside = self.base / "elsewhere/llm/.config/llm/aliases.json"
        outside.parent.mkdir(parents=True)
        outside.write_text("{}")
        (self.root / "aliases.json").unlink()
        (self.root / "aliases.json").symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "outside the approved"):
            self.mounts("none")
        self.assertTrue(llm_plan(self.home, "none", [str(self.project)], roots=[str(self.base / "elsewhere")]))
        with self.assertRaisesRegex(ValueError, "outside the approved"):
            llm_plan(self.home, "none", [str(self.project)], roots=[])

    def test_stow_link_to_keys_refused(self):
        for target in (self.root / "keys.json", self.stow("dotfiles-prv", "keys.json")):
            with self.subTest(target=target):
                link = self.root / "templates/review.yaml"
                link.unlink()
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "deny-listed"):
                    self.mounts("none")

    def test_link_aliasing_linked_private_data_refused(self):
        for private, config in (("keys.json", "aliases.json"), ("logs.db", "templates/review.yaml"),
                                ("embeddings.db", "default_model.txt")):
            for mode in ("none", "ro"):
                with self.subTest(private=private, config=config, mode=mode):
                    store = self.home / "dotfiles-prv/llm/innocent.txt"
                    store.parent.mkdir(parents=True, exist_ok=True)
                    store.write_text("SYNTHETIC_SECRET")
                    target = self.root / private
                    if os.path.lexists(target):
                        target.unlink()
                    target.symlink_to(store)
                    link = self.root / config
                    if os.path.lexists(link):
                        link.unlink()
                    link.symlink_to(store)
                    with self.assertRaisesRegex(ValueError, "aliases llm keys or history|must not be a symlink"):
                        self.mounts(mode)
                    with self.assertRaisesRegex(ValueError, "aliases llm keys or history"):
                        self.mounts("none")
                    link.unlink()
                    target.unlink()

    def test_workspace_containing_linked_history_refused(self):
        history = self.project / "history.sqlite"
        history.write_text("PRIVATE_HISTORY")
        (self.root / "logs.db").unlink()
        (self.root / "logs.db").symlink_to(history)
        with self.assertRaisesRegex(ValueError, "overlaps llm private data"):
            self.mounts("none")

    def test_stow_link_to_hard_linked_file_refused(self):
        target = self.stow("dotfiles-common", "aliases.json")
        os.link(target, self.home / "dotfiles-common/other.json")
        with self.assertRaisesRegex(ValueError, "hard-linked"):
            self.mounts("none")

    def test_folded_templates_dir_follows_roots(self):
        folded = self.home / "dotfiles-common/llm/.config/llm/templates"
        folded.mkdir(parents=True)
        (folded / "chat.yaml").write_text("prompt: chat")
        (self.root / "templates/review.yaml").unlink()
        (self.root / "templates").rmdir()
        (self.root / "templates").symlink_to(folded)
        self.assertIn(f"{folded / 'chat.yaml'}:{LLM_TARGET}/templates/chat.yaml:ro", self.mounts("none"))
        with self.assertRaisesRegex(ValueError, "templates link resolves outside"):
            llm_plan(self.home, "none", [str(self.project)], roots=["~/dotfiles-prv"])

    def test_configured_roots(self):
        for root in ("../outside", "~/../outside"):
            with self.assertRaises(ValueError):
                llm_plan(self.home, "none", [str(self.project)], roots=[root])

    def test_runner_honours_configured_roots(self):
        target = self.home / "dots/default_model.txt"
        target.parent.mkdir()
        target.write_text("model")
        (self.root / "default_model.txt").symlink_to(target)
        self.assertNotEqual(self.runner("none").returncode, 0)
        self.config.write_text('[defaults]\nmount_creds = "none"\npersist = "never"\nllm_roots = ["~/dots"]\n')
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home), "SILOAI_RUNTIME": "podman",
               "SILOAI_DATA_PROFILE": "legacy",
               "SILOAI_CONFIG": str(self.config), "SILOAI_DRYRUN": "1", "SILOAI_IMAGE": "siloai-debian:latest"}
        result = subprocess.run([str(REPO / "run.sh"), "python3", "-c", "pass"],
                                cwd=self.project, env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{target}:{LLM_TARGET}/default_model.txt:ro", shlex.split(result.stdout))

    def test_root_symlink_does_not_import_siblings(self):
        actual = self.base / "approved/actual config"
        actual.parent.mkdir()
        self.root.rename(actual)
        (actual / "keys.json").unlink()
        self.root.symlink_to(actual)
        mounts = llm_plan(self.home, "ro", [str(self.project)], roots=[str(actual.parent)])
        self.assertTrue(mounts)
        self.assertTrue(all(m.startswith(str(actual) + "/") for m in mounts))

    def test_root_symlink_outside_roots_refused(self):
        actual = self.base / "elsewhere/llm"
        actual.parent.mkdir()
        self.root.rename(actual)
        self.root.symlink_to(actual)
        for mode in ("none", "ro"):
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, "outside the approved llm_roots"):
                self.mounts(mode)
        config = self.home / ".config"
        self.root.unlink()
        config.rename(self.base / "config dir")
        config.symlink_to(self.base / "config dir")
        (self.base / "config dir/llm").symlink_to(actual)
        with self.assertRaisesRegex(ValueError, "outside the approved llm_roots"):
            self.mounts("none")

    def test_root_symlink_into_roots_follows_them_but_never_mounts_keys(self):
        folded = self.home / "dotfiles-common/llm/.config/llm"
        folded.parent.mkdir(parents=True)
        self.root.rename(folded)
        self.root.symlink_to(os.path.relpath(folded, self.root.parent))
        mounts = self.mounts("none")
        self.assertIn(f"{folded / 'aliases.json'}:{LLM_TARGET}/aliases.json:ro", mounts)
        self.assertIn(f"{folded / 'templates/review.yaml'}:{LLM_TARGET}/templates/review.yaml:ro", mounts)
        self.assertFalse(any("keys.json" in m or "logs.db" in m for m in mounts))
        for mode in ("ro", "rw"):
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, "keys.json must not be a symlink"):
                self.mounts(mode)
        with self.assertRaisesRegex(ValueError, "outside the approved llm_roots"):
            llm_plan(self.home, "none", [str(self.project)], roots=["~/other-dots"])

    @unittest.skipUnless(LIVE, "use --live for local Podman mount checks")
    def test_live_foreign_uid_can_write_private_logs(self):
        image = os.environ.get("SILOAI_TEST_DATA_IMAGE", "siloai-llm-data-test:latest")
        result = subprocess.run(["podman", "run", "--rm", "--pull=never", "--network=none",
                                 "--user", "12345:12345", image, "python3", "-c",
                                 "from pathlib import Path; Path('/home/dev/.config/llm/logs.db').write_text('LOCAL')"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(LIVE, "use --live for local Podman mount checks")
    def test_live_permissions_and_logs(self):
        image = os.environ.get("SILOAI_TEST_DATA_IMAGE", "siloai-llm-data-test:latest")
        for mode in ("ro", "rw", "none"):
            (self.root / "keys.json").write_text('{"test":"SYNTHETIC_ONLY"}')
            cmd = ["podman", "run", "--rm", "--pull=never", "--network=none",
                   "--userns=keep-id:uid=1000,gid=1000", "--security-opt=label=disable",
                   "-e", "HOME=/home/dev"]
            for mount in self.mounts(mode):
                cmd += ["-v", mount]
            probe = '''import pathlib,sys
p=pathlib.Path('/home/dev/.config/llm')
mode=sys.argv[1]
key=p/'keys.json'
assert key.exists() == (mode != 'none')
if mode != 'none':
 assert 'SYNTHETIC_ONLY' in key.read_text()
 try:
  key.write_text('UPDATED')
 except OSError:
  assert mode == 'ro'
 else:
  assert mode == 'rw'
(p/'logs.db').write_text('LOCAL_HISTORY')
assert (p/'aliases.json').read_text() == '{}'
try:
 (p/'aliases.json').write_text('changed')
except OSError:
 pass
else:
 raise AssertionError('config was writable')
'''
            result = subprocess.run(cmd + [image, "python3", "-c", probe, mode],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((self.root / "logs.db").read_text(), "PRIVATE_HISTORY")
            expected = "UPDATED" if mode == "rw" else '{"test":"SYNTHETIC_ONLY"}'
            self.assertEqual((self.root / "keys.json").read_text(), expected)


class ScopedDataTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="siloai-scoped-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.project = self.root / "project"
        self.project.mkdir()
        self.config = self.root / "config.toml"
        self.config.write_text('[defaults]\ndata_profile = "scoped"\npersist = "always"\n')
        self.config.chmod(0o600)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text('#!/bin/sh\nprintf invoked >> "$HOME/gh-invoked"\nprintf SYNTHETIC_GH\n')
        gh.chmod(0o755)
        self.env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home),
                    "SILOAI_CONFIG": str(self.config), "SILOAI_RUNTIME": "podman",
                    "SILOAI_DRYRUN": "1", "SILOAI_IMAGE": "siloai-debian:latest",
                    "OPENAI_API_KEY": "SYNTHETIC_OPENAI", "ANTHROPIC_API_KEY": "SYNTHETIC_ANTHROPIC",
                    "NPM_TOKEN": "SYNTHETIC_NPM", "GH_TOKEN": "SYNTHETIC_AMBIENT_GH",
                    "SILOAI_ENV": "NPM_TOKEN"}
        for name in (".codex", ".claude", ".aws", ".ssh", ".cache", ".config/llm"):
            d = self.home / name
            d.mkdir(parents=True, exist_ok=True)
            (d / "secret").write_text("SYNTHETIC_PRIVATE")

    def run_adapter(self, vm=False, agent="claude", **env):
        return subprocess.run([str(REPO / ("silo-vm.sh" if vm else "run.sh")), agent],
                              cwd=self.project, env={**self.env, **env}, capture_output=True, text=True)

    def test_no_ambient_credentials_or_global_mounts(self):
        for vm in (False, True):
            result = self.run_adapter(vm)
            self.assertEqual(result.returncode, 0, result.stderr)
            for forbidden in ("SYNTHETIC_", "NPM_TOKEN", "OPENAI_API_KEY", "GH_TOKEN", str(self.home / ".codex")):
                self.assertNotIn(forbidden, result.stdout)
            self.assertFalse((self.home / "gh-invoked").exists())
        mounts = shlex.split(self.run_adapter().stdout)
        self.assertNotIn("-d", mounts)

    def test_grants_match_both_adapters_without_secret_values(self):
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_env="OPENAI_API_KEY OPENAI_BASE_URL"\ndata_gh=true\n')
        for vm in (False, True):
            result = self.run_adapter(vm, OPENAI_BASE_URL="http://localhost:9999/path?key=SYNTHETIC_URL")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("OPENAI_API_KEY", result.stdout)
            self.assertNotIn("SYNTHETIC", result.stdout)
            self.assertNotIn("ANTHROPIC_API_KEY", result.stdout)
        self.assertFalse((self.home / "gh-invoked").exists())

    def test_invalid_or_reserved_grants_fail_before_execution(self):
        for name in ("HOME", "BASH_ENV", "LLM_USER_PATH", "LD_PRELOAD", "XDG_CONFIG_HOME", "GH_TOKEN", "SILOAI_CONFIG", "A=B"):
            self.config.write_text(f'[defaults]\ndata_profile="scoped"\ndata_env="{name}"\n')
            for vm in (False, True):
                with self.subTest(name=name, vm=vm):
                    self.assertNotEqual(self.run_adapter(vm).returncode, 0)

    def test_empty_per_agent_grant_clears_defaults(self):
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_env="OPENAI_API_KEY"\ndata_gh=true\n[agent.claude]\ndata_env=""\ndata_gh=false\n')
        for vm in (False, True):
            result = self.run_adapter(vm)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("OPENAI_API_KEY", result.stdout)
            self.assertNotIn("GH_TOKEN", result.stdout)

    def test_isolated_suppresses_grants_and_mounts(self):
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_env="OPENAI_API_KEY"\ndata_gh=true\n')
        for vm in (False, True):
            result = self.run_adapter(vm, SILOAI_ISOLATED="1")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("OPENAI_API_KEY", result.stdout)
            self.assertNotIn("-v", shlex.split(result.stdout))
        self.assertFalse((self.home / "gh-invoked").exists())

    def test_unsupported_guarantees_and_runtime_overrides_fail(self):
        for option in ('data_require="deny-egress"', '[podman]\nargs="--privileged"\n[qemu]\nargs="-net user"'):
            self.config.write_text('[defaults]\ndata_profile="scoped"\n' + option + '\n')
            for vm in (False, True):
                self.assertNotEqual(self.run_adapter(vm).returncode, 0)

    def test_scope_and_private_workspace_checks(self):
        args = dict(home=self.home, project=self.project, agent="claude")
        first = policy.resolve(**args)
        self.assertNotEqual(first["scope"], policy.resolve(**{**args, "agent": "codex"})["scope"])
        self.assertNotEqual(first["scope"], policy.resolve(**args, identity="work")["scope"])
        self.assertNotEqual(first["fingerprint"], policy.resolve(**args, env_names=["OPENAI_API_KEY"])["fingerprint"])
        for project in (self.home, self.home / ".ssh", self.root):
            with self.assertRaises(ValueError):
                policy.resolve(**{**args, "project": project})
        with self.assertRaises(ValueError):
            policy.resolve(**args, config=self.project / "policy.toml")

    @unittest.skipUnless(LIVE, "use --live for local Podman env checks")
    def test_live_scoped_env_grants(self):
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_env="OPENAI_API_KEY"\n')
        probe = "import os; assert os.getenv('OPENAI_API_KEY') == 'SYNTHETIC_OPENAI'; assert os.getenv('NPM_TOKEN') is None; assert os.getenv('GH_TOKEN') is None"
        result = subprocess.run([str(REPO / "run.sh"), "python3", "-c", probe],
                                cwd=self.project, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        argv = shlex.split(result.stdout)
        for index, value in enumerate(argv):
            if value == "-v" and argv[index + 1].endswith(":/home/dev"):
                home = Path(argv[index + 1].split(":")[0])
                state.prepare(home, home.parent / "config")
        argv[2:2] = ["--pull=never", "--network=none"]
        live = subprocess.run(argv, env={**os.environ, **{k:v for k,v in self.env.items() if k.endswith("_TOKEN") or k.endswith("_KEY")}},
                              capture_output=True, text=True)
        self.assertEqual(live.returncode, 0, live.stderr)

    def scoped_plan(self, **changes):
        return policy.resolve(**{**dict(home=self.home, project=self.project, agent="claude"), **changes})

    def test_state_home_is_private_and_project_separated(self):
        first = self.scoped_plan()
        state.prepare(first["state_home"], first["config_root"])
        (Path(first["state_home"]) / "history").write_text("PROJECT_A")
        other = self.root / "other-project"
        other.mkdir()
        second = self.scoped_plan(project=other)
        state.prepare(second["state_home"], second["config_root"])
        self.assertFalse((Path(second["state_home"]) / "history").exists())
        self.assertEqual(Path(first["state_home"]).stat().st_mode & 0o777, 0o700)
        self.assertFalse((Path(first["state_home"]) / ".codex/secret").exists())

    def test_explicit_import_preserves_source_and_rejects_vm(self):
        plan = self.scoped_plan()
        source = self.root / "SKILL.md"
        source.write_text("SELECTED_CONFIG")
        state.import_config(plan["state_home"], plan["config_root"], source, ".claude/skills/test/SKILL.md")
        mounts = state.prepare(plan["state_home"], plan["config_root"])
        self.assertEqual(len(mounts), 1)
        self.assertTrue(mounts[0].endswith(":ro"))
        source.write_text("LATER_HOST_CHANGE")
        self.assertEqual((Path(plan["config_root"]) / "files/.claude/skills/test/SKILL.md").read_bytes(), b"SELECTED_CONFIG")
        with self.assertRaises(ValueError):
            state.prepare(plan["state_home"], plan["config_root"], runtime="vm")

    def test_import_rejects_links_traversal_and_credential_targets(self):
        plan = self.scoped_plan()
        source = self.root / "selected"
        source.write_text("SAFE")
        alias = self.root / "alias"
        alias.symlink_to(source)
        for target in ("../outside", "/absolute", ".codex/auth.json", ".ssh/config", "a:b"):
            with self.subTest(target=target), self.assertRaises(ValueError):
                state.import_config(plan["state_home"], plan["config_root"], source, target)
        with self.assertRaises(OSError):
            state.import_config(plan["state_home"], plan["config_root"], alias, "config")
        state.prepare(plan["state_home"], plan["config_root"])
        (Path(plan["state_home"]) / "redirect").symlink_to(self.root)
        state.import_config(plan["state_home"], plan["config_root"], source, "redirect/selected")
        with self.assertRaises(OSError):
            state.prepare(plan["state_home"], plan["config_root"])

    def test_snapshot_is_scoped_and_does_not_save_back(self):
        plan = self.scoped_plan()
        state.prepare(plan["state_home"], plan["config_root"])
        original = Path(plan["state_home"]) / "history"
        original.write_text("SCOPED")
        destination = self.root / "snapshot"
        state.snapshot(plan["state_home"], plan["config_root"], destination)
        self.assertEqual((destination / "history").read_text(), "SCOPED")
        self.assertFalse((destination / ".ssh/secret").exists())
        (destination / "history").write_text("GUEST_CHANGE")
        self.assertEqual(original.read_text(), "SCOPED")
        (Path(plan["state_home"]) / "evil").symlink_to(self.home / ".ssh/secret")
        with self.assertRaises(OSError):
            state.snapshot(plan["state_home"], plan["config_root"], self.root / "bad-snapshot")

    def test_data_cli_resolves_alias_and_imports_without_launch(self):
        source = self.root / "skill"
        source.write_text("TRUSTED")
        command = [str(REPO / "silo"), "data", "c", "import", str(source), ".claude/skills/test/SKILL.md"]
        result = subprocess.run(command, cwd=self.project, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.scoped_plan()["state_home"], result.stdout)
        self.assertFalse((self.home / "gh-invoked").exists())

    @unittest.skipUnless(LIVE, "use --live for local Podman project isolation checks")
    def test_live_two_projects_config_and_persistent_scoped_home(self):
        def launch(probe):
            result = subprocess.run([str(REPO / "run.sh"), "python3", "-c", "exec(" + repr(probe) + ")"],
                                    cwd=self.project, env=self.env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            argv = shlex.split(result.stdout)
            argv[2:2] = ["--network=none", "--pull=never"]
            result = subprocess.run(argv, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

        first = self.scoped_plan(agent="python3")
        source = self.root / "config-input"
        source.write_text("TRUSTED_INPUT")
        state.import_config(first["state_home"], first["config_root"], source, ".config/selected")
        state.prepare(first["state_home"], first["config_root"])
        launch("""from pathlib import Path
p=Path.home()
assert not (p/'.ssh/secret').exists()
assert not (p/'.codex/secret').exists()
assert (p/'.config/selected').read_text() == 'TRUSTED_INPUT'
try:
 (p/'.config/selected').write_text('POISON')
except OSError:
 pass
else:
 raise AssertionError('trusted config writable')
(p/'history').write_text('PROJECT_A')
""")
        original_project = self.project
        self.project = self.root / "second-project"
        self.project.mkdir()
        second = self.scoped_plan(agent="python3")
        state.prepare(second["state_home"], second["config_root"])
        launch("from pathlib import Path; p=Path.home(); assert not (p/'history').exists(); assert not (p/'.config/selected').exists(); (p/'history').write_text('PROJECT_B')")
        self.project = original_project
        launch("from pathlib import Path; assert (Path.home()/'history').read_text() == 'PROJECT_A'")
        self.assertEqual(source.read_text(), "TRUSTED_INPUT")
        self.assertEqual((self.home / ".codex/secret").read_text(), "SYNTHETIC_PRIVATE")

    def test_every_agent_gets_distinct_state_without_global_union(self):
        names = ("claude", "codex", "antigravity", "vibe", "vibe-acp", "pi", "shell", "python3")
        homes = set()
        for agent in names:
            result = self.run_adapter(agent=agent)
            self.assertEqual(result.returncode, 0, result.stderr)
            plan = self.scoped_plan(agent=agent)
            argv = " ".join(shlex.split(result.stdout))
            self.assertIn(plan["state_home"], argv)
            homes.add(plan["state_home"])
            self.assertNotIn(str(self.home / ".codex"), argv)
        self.assertEqual(len(homes), len(names))


class VariantGrantTests(unittest.TestCase):
    """ticket-140: a silo.yaml variant only narrows the host data_env/data_gh grants (role presets)."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="silo-grants-")
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name).resolve()
        self.home = root / "home"; self.home.mkdir()
        self.tree = root / "tree"; (self.tree / ".silo").mkdir(parents=True); (self.tree / "w").mkdir()
        conf = self.tree / ".silo/silo.yaml"
        conf.write_text("version: 1\nworkspace: cwd\nvariants:\n"
                        "  research: {data_gh: false, data_env: []}\n"
                        "  build: {data_env: [OPENAI_API_KEY]}\n"
                        "  offline: {harden: true, network: none, data_gh: false, data_env: []}\n")
        conf.chmod(0o600)

    def plan(self, variant):
        return project_plan(self.tree / "w", self.home, env_names=["OPENAI_API_KEY", "GEMINI_API_KEY"], gh=True,
                            variant=variant)

    def test_research_and_offline_keep_no_grant(self):
        for variant in ("research", "offline"):
            result = self.plan(variant)
            self.assertEqual((result["env_names"], result["gh"]), ([], False), variant)
            self.assertEqual((result["withheld_env"], result["gh_withheld"]),
                             (["GEMINI_API_KEY", "OPENAI_API_KEY"], True), variant)

    def test_build_and_default_never_widen(self):
        self.assertEqual((self.plan("build")["env_names"], self.plan("build")["gh"]), (["OPENAI_API_KEY"], True))
        self.assertEqual(self.plan("default")["env_names"], ["GEMINI_API_KEY", "OPENAI_API_KEY"])
        nothing = project_plan(self.tree / "w", self.home, env_names=[], gh=False, variant="build")
        self.assertEqual((nothing["env_names"], nothing["gh"]), ([], False))

    def test_variant_cannot_grant(self):
        for body, message in (("{data_gh: true}", "data_gh must be false"),
                              ("{data_env: [HOME_x]}", "must be an environment variable name"),
                              ("{data_env: OPENAI_API_KEY}", "must be a list")):
            with self.subTest(body=body), self.assertRaisesRegex(ValueError, message):
                (self.tree / ".silo/silo.yaml").write_text(f"version: 1\nvariants:\n  r: {body}\n")
                self.plan("r")


if __name__ == "__main__":
    unittest.main()
