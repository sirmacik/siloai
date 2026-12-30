import os
from pathlib import Path
import socket
import shlex
import subprocess
import sys
import tempfile
import unittest

LIB = Path(__file__).resolve().parents[1] / 'lib'
sys.path.insert(0, str(Path(__file__).resolve().parent))
import core_cli as state_store
import core_cli as data_policy
from core_cli import call, CoreError

LIVE = "--live" in sys.argv
if LIVE:
    sys.argv.remove("--live")


class TrustedInputsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='siloai-trusted-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.project = self.root / 'project'
        self.project.mkdir()

    def check_launch_inputs(self, policy=None, project=None, home=None, config=None, home_caches=True):
        if not home_caches:
            self.validate_tree(home)
        return call("trusted_inputs", policy=policy, project=project, home=home, config=config).decode().splitlines()

    def validate_tree(self, root):
        self.check_launch_inputs(project=root, home=root, config=root)

    def cache_masks(self, home):
        return self.check_launch_inputs(project=self.project, home=home, config=self.project)

    def test_host_socket_and_child_mcp_rejected(self):
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(self.project / 'emacs.sock'))
            with self.assertRaises(ValueError):
                self.validate_tree(self.project)
    def test_pipe_and_browser_state_rejected(self):
        os.mkfifo(self.project / 'pipe')
        with self.assertRaises(ValueError):
            self.validate_tree(self.project)
        (self.project / 'pipe').unlink()
        firefox = self.project / '.mozilla' / 'firefox' / 'abc.default'
        firefox.mkdir(parents=True)
        (firefox / 'key4.db').touch()
        (firefox / 'cert9.db').touch()
        with self.assertRaisesRegex(ValueError, 'private browser profile'):
            self.validate_tree(self.project)
        (firefox / 'key4.db').unlink()
        (firefox / 'cert9.db').unlink()
        chrome = self.project / '.config' / 'google-chrome'
        (chrome / 'Default').mkdir(parents=True)
        (chrome / 'Local State').write_text('{}')
        with self.assertRaisesRegex(ValueError, 'private browser profile'):
            self.validate_tree(self.project)

    def test_browser_profiles_are_found_by_their_files_not_their_names(self):
        """A-F1: node_modules/@sparticuz/chromium and empty profile-named directories are ordinary input."""
        package = self.project / 'node_modules' / '@sparticuz' / 'chromium'
        (package / 'bin').mkdir(parents=True)
        (package / 'package.json').write_text('{}')
        (package / 'bin' / 'chromium.br').write_bytes(b'x')
        for name in ('.mozilla', 'google-chrome', 'BraveSoftware'):
            (self.project / 'vendor' / name).mkdir(parents=True)
        (self.project / 'src').mkdir()
        (self.project / 'src' / 'prefs.js').write_text('export default {}')
        self.validate_tree(self.project)
        for markers in (['Cookies', 'Login Data'], ['Login Data', 'History'], ['Cookies', 'Network Persistent State'],
                        ['cert9.db', 'key4.db'], ['places.sqlite', 'times.json'], ['prefs.js', 'times.json']):
            with self.subTest(markers=markers):
                profile = self.root / ('profile-' + '-'.join(markers).replace(' ', '_')) / 'Default'
                profile.mkdir(parents=True)
                for marker in markers:
                    (profile / marker).touch()
                with self.assertRaisesRegex(ValueError, 'private browser profile'):
                    self.validate_tree(profile.parent)

    def test_home_caches_do_not_block_a_launch(self):
        """A-F1: stale sockets/FIFOs and huge caches in a home's .cache, .npm/_cacache or uv store are skipped."""
        home = self.root / 'home'
        for cache in ('.cache/tool', '.npm/_cacache/index', '.local/share/uv/cache'):
            (home / cache).mkdir(parents=True)
        os.mkfifo(home / '.cache' / 'tool' / 'stale.fifo')
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(str(home / '.npm' / '_cacache' / 'stale.sock'))
        for index in range(50):
            (home / '.local' / 'share' / 'uv' / 'cache' / str(index)).touch()
        config = self.root / 'config-root'
        config.mkdir()
        args = dict(policy=None, project=self.project, home=home, config=config)
        self.check_launch_inputs(**args)
        with self.assertRaises(CoreError):
            self.check_launch_inputs(**args, home_caches=False)
        (home / '.config').mkdir()
        os.mkfifo(home / '.config' / 'live.fifo')
        with self.assertRaisesRegex(CoreError, 'socket, pipe or device'):
            self.check_launch_inputs(**args)
        (home / '.config' / 'live.fifo').unlink()
        (self.project / '.cache').mkdir()
        os.mkfifo(self.project / '.cache' / 'p')
        with self.assertRaisesRegex(CoreError, 'socket, pipe or device'):
            self.check_launch_inputs(**args)

    def test_cache_masks_name_special_files_profiles_and_oversized_caches(self):
        """A-F1 round 2: skipped caches are not exposed; their unsafe directories are reported for masking."""
        home = self.root / 'home'
        (home / '.cache/tool/deep').mkdir(parents=True)
        os.mkfifo(home / '.cache/tool/deep/stale.fifo')
        (home / '.cache/ms-playwright/profile/Default').mkdir(parents=True)
        (home / '.cache/ms-playwright/profile/Local State').write_text('{}')
        (home / '.cache/clean').mkdir()
        (home / '.cache/clean/blob').write_text('x')
        self.assertEqual(self.cache_masks(home), ['.cache/ms-playwright/profile', '.cache/tool/deep'])
        (home / '.cache/a:b').mkdir()
        os.mkfifo(home / '.cache/a:b/p')
        with self.assertRaisesRegex(ValueError, 'cannot be masked'):
            self.cache_masks(home)

    def launch_argv(self, env_home, cwd, extra=None):
        config = self.root / 'policy.toml'
        config.write_text('[defaults]\ndata_profile="scoped"\n')
        config.chmod(0o600)
        env = {'HOME': str(env_home), 'PATH': '/usr/bin:/bin', 'SILOAI_CONFIG': str(config),
               'SILOAI_RUNTIME': 'podman', 'SILOAI_DRYRUN': '1', 'SILOAI_IMAGE': 'siloai-debian:latest', **(extra or {})}
        result = subprocess.run([str(LIB.parent / 'run.sh'), 'python3', '-c', 'pass'], cwd=cwd, env=env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return shlex.split(result.stdout), result.stderr

    def test_scoped_launch_hides_unsafe_cache_contents(self):
        """A-F1 round 2, container launch boundary: a FIFO, socket or profile in a scoped home cache is masked."""
        host = self.root / 'host'
        host.mkdir()
        plan = data_policy.resolve(home=host, project=self.project, agent='python3')
        state_store.prepare(plan['state_home'], plan['config_root'])
        home = Path(plan['state_home'])
        argv, _ = self.launch_argv(host, self.project)
        self.assertFalse([a for a in argv if a.startswith('/home/dev/.cache')], argv)
        (home / '.cache/tool').mkdir(parents=True)
        os.mkfifo(home / '.cache/tool/stale.fifo')
        (home / '.npm/_cacache').mkdir(parents=True)
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        cwd = os.getcwd()
        os.chdir(home / '.npm/_cacache')
        try:
            server.bind('host.sock')
        finally:
            os.chdir(cwd)
        (home / '.cache/ms-playwright/prof').mkdir(parents=True)
        (home / '.cache/ms-playwright/prof/Cookies').touch()
        (home / '.cache/ms-playwright/prof/Login Data').touch()
        argv, err = self.launch_argv(host, self.project)
        tmpfs = [argv[i + 1].split(':')[0] for i, a in enumerate(argv) if a == '--tmpfs']
        self.assertEqual(sorted(tmpfs), ['/home/dev/.cache/ms-playwright/prof', '/home/dev/.cache/tool',
                                         '/home/dev/.npm/_cacache'])
        home_mount = argv.index(f'{home}:/home/dev')
        self.assertTrue(all(argv.index(m) > home_mount for m in ('--tmpfs',)))
        self.assertIn('hiding ~/.cache/tool', err)

    def test_project_launch_hides_unsafe_cache_contents(self):
        """A-F1 round 2, container launch boundary: the same masks apply to a project home."""
        host = self.root / 'host'
        host.mkdir()
        tree = self.root / 'tree'
        (tree / '.silo').mkdir(parents=True)
        (tree / '.silo').chmod(0o700)
        (tree / '.silo/silo.yaml').write_text('version: 1\nworkspace: cwd\n')
        (tree / '.silo/silo.yaml').chmod(0o600)
        (tree / '.silo-home/.cache/tool').mkdir(parents=True)
        (tree / '.silo-home').chmod(0o700)
        os.mkfifo(tree / '.silo-home/.cache/tool/stale.fifo')
        (tree / 'app').mkdir()
        argv, _ = self.launch_argv(host, tree / 'app', {'SILOAI_DATA_PROFILE': 'project'})
        tmpfs = [argv[i + 1].split(':')[0] for i, a in enumerate(argv) if a == '--tmpfs']
        self.assertIn('/home/dev/.cache/tool', tmpfs)

    def test_vm_snapshot_skips_home_caches(self):
        """A-F1: uv hard links, stale FIFOs and many cache files no longer stop the scoped VM snapshot."""
        home, config = self.root / 'scope/home', self.root / 'scope/config'
        state_store.prepare(home, config)
        uv = home / '.local/share/uv/cache'
        uv.mkdir(parents=True)
        (uv / 'a').write_text('x')
        os.link(uv / 'a', uv / 'b')
        os.mkfifo(home / '.cache' / 'stale.fifo')
        (home / '.npm/_cacache').mkdir(parents=True)
        for index in range(30):
            (home / '.npm/_cacache' / str(index)).touch()
        (home / 'history').write_text('KEEP')
        destination = self.root / 'snap'
        state_store.snapshot(home, config, destination)
        self.assertEqual((destination / 'history').read_text(), 'KEEP')
        self.assertTrue((destination / '.cache').is_dir())
        self.assertEqual(list((destination / '.cache').iterdir()), [])
        self.assertEqual(list((destination / '.local/share/uv').iterdir()), [])
        os.link(home / 'history', home / 'history-link')
        with self.assertRaises(ValueError):
            state_store.snapshot(home, config, self.root / 'snap2')

    def test_lone_marker_names_are_not_browser_profiles(self):
        """A directory named Cookies, or one marker file alone, is ordinary project input."""
        (self.project / 'src' / 'Cookies').mkdir(parents=True)
        (self.project / 'src' / 'Cookies' / 'jar.py').write_text('x = 1')
        (self.project / 'src' / 'Login Data').mkdir()
        (self.project / 'data').mkdir()
        (self.project / 'data' / 'History').write_text('changelog')
        (self.project / 'conf').mkdir()
        (self.project / 'conf' / 'Local State').write_text('{}')
        self.validate_tree(self.project)
        self.assertEqual(self.cache_masks(self.project), [])
        (self.project / 'data' / 'Cookies').touch()
        with self.assertRaisesRegex(ValueError, 'private browser profile'):
            self.validate_tree(self.project)

    def test_large_workspace_is_inspected_in_full(self):
        """More than 100000 entries do not stop a launch, and a FIFO reached only after 100000 entries is refused."""
        big = self.project / 'node_modules'
        for group in range(101):
            directory = big / f'pkg{group:03d}'
            directory.mkdir(parents=True)
            for index in range(1000):
                os.close(os.open(directory / str(index), os.O_CREAT | os.O_WRONLY, 0o600))
        config = self.root / 'config-root'
        config.mkdir()
        home = self.root / 'home'
        home.mkdir()
        self.assertEqual(self.check_launch_inputs(policy=None, project=self.project, home=home,
                                                            config=config), [])
        os.mkfifo(big / 'pkg100' / 'late.fifo')
        with self.assertRaisesRegex(CoreError, 'socket, pipe or device'):
            self.check_launch_inputs(project=self.project, home=home, config=config)

    def test_policy_ownership_permissions_and_links(self):
        config = self.root / 'config'
        config.write_text('[defaults]\ndata_profile="scoped"\n')
        config.chmod(0o600)
        self.check_launch_inputs(policy=config, project=self.project, home=self.project, config=self.root / "no-config")
        config.chmod(0o666)
        with self.assertRaises(ValueError):
            self.check_launch_inputs(policy=config, project=self.project, home=self.project, config=self.root / "no-config")
        config.chmod(0o600)
        alias = self.root / 'alias'
        alias.symlink_to(config)
        self.check_launch_inputs(policy=alias, project=self.project, home=self.project, config=self.root / "no-config")
        self.check_launch_inputs(policy=alias, project=self.project, home=self.project, config=self.root / "no-config")
        inside = self.project / 'config'
        inside.write_text(config.read_text())
        with self.assertRaises(ValueError):
            self.check_launch_inputs(policy=inside, project=self.project, home=self.project, config=self.root / "no-config")

    def test_git_identity_excludes_helpers_includes_hooks(self):
        included = self.root / 'included'
        included.write_text('[user]\nname=INCLUDED\n')
        data = f'[user]\nname="Ada Example"\nemail=ada@example.invalid\n[include]\npath={included}\n[credential]\nhelper=!touch SHOULD_NOT_EXIST\n[core]\nhooksPath=/host/hooks\n[alias]\nx=!sh\n'.encode()
        clean = b'[user]\n\tname = "Ada Example"\n\temail = "ada@example.invalid"\n'
        self.assertFalse((self.root / 'SHOULD_NOT_EXIST').exists())
        source = self.root / 'input'
        source.write_bytes(data)
        home, config = self.root / 'scope/home', self.root / 'scope/config'
        state_store.import_config(home, config, source, '.gitconfig')
        self.assertEqual((config / 'files/.gitconfig').read_bytes(), clean)
        self.assertEqual(source.read_bytes(), data)

    def test_git_duplicate_or_include_only_identity_rejected(self):
        for data in (b'[user]\nname=A\nname=B\n', b'[include]\npath=/missing\n', b'[user]\nname="A\\nB"\n'):
            with self.assertRaises(ValueError):
                source = self.root / "invalid"
                source.write_bytes(data)
                state_store.import_config(self.root / "scope/home", self.root / "scope/config", source, ".gitconfig")

    @unittest.skipUnless(LIVE, 'pass --live for local Podman child-process probe')
    def test_live_mcp_child_has_no_host_socket_or_policy(self):
        home = self.root / 'host-home'
        home.mkdir()
        config = self.root / 'owner-policy.toml'
        config.write_text('[defaults]\ndata_profile="scoped"\n')
        config.chmod(0o600)
        host_socket = self.root / 'host-control.sock'
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(host_socket))
            plan = data_policy.resolve(home=home, project=self.project, agent='python3')
            state_store.prepare(plan['state_home'], plan['config_root'])
            child = f"from pathlib import Path; assert not Path({str(host_socket)!r}).exists(); assert not Path({str(config)!r}).exists(); Path('MCP_CHILD_OK').write_text('ok')"
            probe = f"import subprocess,sys; subprocess.run([sys.executable,'-c',{child!r}],check=True)"
            env = {'HOME': str(home), 'PATH': '/usr/bin:/bin', 'SILOAI_CONFIG': str(config),
                   'SILOAI_RUNTIME': 'podman', 'SILOAI_IMAGE': 'siloai-custom-security-20260912:local',
                   'SILOAI_DRYRUN': '1'}
            result = subprocess.run([str(LIB.parent / 'run.sh'), 'python3', '-c', probe],
                                    cwd=self.project, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            argv = shlex.split(result.stdout)
            argv[2:2] = ['--network=none', '--pull=never']
            result = subprocess.run(argv, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / 'MCP_CHILD_OK').read_text(), 'ok')

    def test_executable_project_files_are_data_not_host_execution(self):
        marker = self.root / 'HOST_EXECUTED'
        for name in ('.envrc', '.dir-locals.el', '.mcp.json'):
            (self.project / name).write_text(f'touch {marker}')
        self.validate_tree(self.project)
        self.assertFalse(marker.exists())


if __name__ == '__main__':
    unittest.main()
