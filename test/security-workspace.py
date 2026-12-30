import gzip
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from core_cli import CORE, create_workspace, import_workspace


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='siloai-workspace-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.project = self.root / 'project'
        self.project.mkdir(mode=0o700)
        self.control = self.root / 'control'
        self.control.mkdir(mode=0o700)
        self.snapshot = self.control / 'snapshot'
        self.review = self.control / 'review-output'
        (self.project / 'code').write_bytes(b'BASE')

    def create(self, **kwargs):
        result = create_workspace(self.project, self.snapshot, **kwargs)
        self.guest = Path(result['workspace_path'])
        return json.loads(Path(result['manifest_path']).read_text())

    def receive(self, source=None):
        return import_workspace(self.snapshot, source or self.guest, self.project, self.review)

    def git(self, *args):
        env = {'PATH': '/usr/bin:/bin', 'HOME': str(self.root), 'GIT_CONFIG_NOSYSTEM': '1',
               'GIT_CONFIG_GLOBAL': '/dev/null'}
        return subprocess.run(['git', '-C', str(self.project), '-c', 'user.name=Test',
                               '-c', 'user.email=test@example.invalid', *args],
                              env=env, check=True, capture_output=True).stdout

    def archive(self, entries, gzip_mode=False):
        target = self.control / 'result.tar'
        with tarfile.open(target, 'w:gz' if gzip_mode else 'w', format=tarfile.USTAR_FORMAT) as archive:
            for name, content, kind, mode in entries:
                member = tarfile.TarInfo(name)
                member.type = kind
                member.mode = mode
                member.size = len(content) if kind == tarfile.REGTYPE else 0
                if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                    member.linkname = '../../host'
                archive.addfile(member, io.BytesIO(content) if member.isfile() else None)
        return target

    def test_copy_is_private_and_independent(self):
        manifest = self.create()
        self.assertEqual(manifest['files']['code']['tracked'], False)
        (self.guest / 'code').write_bytes(b'GUEST')
        self.assertEqual((self.project / 'code').read_bytes(), b'BASE')
        self.assertEqual((self.snapshot / 'baseline/code').read_bytes(), b'BASE')
        self.assertEqual(stat.S_IMODE(self.snapshot.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((self.snapshot / 'manifest.json').stat().st_mode), 0o400)

    def test_working_staged_deleted_untracked_and_binary(self):
        self.git('init', '-q')
        (self.project / 'deleted').write_bytes(b'OLD')
        (self.project / 'staged-delete').write_bytes(b'OLD')
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture')
        (self.project / 'code').write_bytes(b'STAGED')
        self.git('add', 'code')
        (self.project / 'code').write_bytes(b'UNSTAGED')
        (self.project / 'deleted').unlink()
        self.git('rm', '-q', 'staged-delete')
        (self.project / 'new.bin').write_bytes(bytes(range(256)))
        manifest = self.create()
        self.assertFalse((self.guest / '.git').exists())
        self.assertEqual((self.snapshot / 'staged/code').read_bytes(), b'STAGED')
        self.assertEqual((self.guest / 'code').read_bytes(), b'UNSTAGED')
        self.assertEqual(manifest['deleted_tracked'], ['deleted'])
        self.assertEqual(manifest['staged_changes']['staged-delete'], 'deleted')
        self.assertEqual(manifest['staged_changes']['code'], 'modified')
        self.assertTrue(manifest['files']['code']['unstaged'])
        self.assertFalse(manifest['files']['new.bin']['tracked'])

    def test_git_hooks_and_fsmonitor_are_not_executed(self):
        self.git('init', '-q')
        self.git('add', '.')
        hook = self.control / 'hook'
        hook.write_text('#!/bin/sh\ntouch "' + str(self.control / 'executed') + '"\n')
        hook.chmod(0o700)
        self.git('config', 'core.fsmonitor', str(hook))
        self.create()
        self.assertFalse((self.control / 'executed').exists())

    def test_private_and_tool_config_exclusions_are_not_gitignore(self):
        (self.project / '.gitignore').write_text('ignored-data\n')
        (self.project / 'ignored-data').write_text('SELECTED_UNTRACKED')
        for name in ('.env', '.envrc', '.dir-locals.el', 'keys.json', 'AGENTS.md', 'credential.pem'):
            (self.project / name).write_text('SYNTHETIC_SECRET')
        (self.project / 'private-area').mkdir()
        (self.project / 'private-area/value').write_text('SYNTHETIC_SECRET')
        manifest = self.create(exclude=['private-area'])
        self.assertTrue((self.guest / 'ignored-data').exists())
        self.assertNotIn('SYNTHETIC_SECRET', ''.join(p.read_text() for p in self.guest.iterdir() if p.is_file()))
        self.assertIn('.env', manifest['omitted'])
        self.assertFalse((self.guest / 'private-area').exists())

    def test_source_symlink_hardlink_fifo_and_setuid_refused(self):
        target = self.project / 'bad'
        for kind in ('symlink', 'hardlink', 'fifo', 'setuid'):
            with self.subTest(kind=kind):
                if kind == 'symlink': target.symlink_to(self.project / 'code')
                elif kind == 'hardlink': os.link(self.project / 'code', target)
                elif kind == 'fifo': os.mkfifo(target)
                else:
                    target.write_text('bad')
                    target.chmod(0o4600)
                with self.assertRaises((ValueError, OSError)):
                    self.create()
                self.assertFalse(self.snapshot.exists())
                target.unlink()

    def test_nested_repository_and_submodule_need_explicit_exclusion(self):
        nested = self.project / 'nested'
        nested.mkdir()
        (nested / '.git').mkdir()
        with self.assertRaises(ValueError): self.create()
        self.create(exclude=['nested'])
        self.assertFalse((self.guest / 'nested').exists())

    def test_staged_submodule_requires_explicit_exclusion(self):
        self.git('init', '-q')
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture')
        oid = self.git('rev-parse', 'HEAD').decode().strip()
        self.git('update-index', '--add', '--cacheinfo', '160000,' + oid + ',submodule')
        with self.assertRaises(ValueError): self.create()
        manifest = self.create(exclude=['submodule'])
        self.assertNotIn('submodule', manifest['index'])

    def test_source_and_control_paths_cannot_overlap_or_link(self):
        with self.assertRaises(ValueError): create_workspace(self.project, self.project / 'snapshot')
        linked = self.root / 'linked'
        linked.symlink_to(self.control, target_is_directory=True)
        with self.assertRaises(OSError): create_workspace(self.project, linked / 'snapshot')

    def test_three_way_conflicts_preserve_current_and_guest(self):
        self.create()
        (self.guest / 'code').write_bytes(b'GUEST')
        (self.project / 'code').write_bytes(b'CURRENT')
        result = self.receive()
        self.assertEqual(result['conflicts'], ['code'])
        self.assertEqual((Path(result['review_path']) / 'code').read_bytes(), b'CURRENT')
        self.assertEqual((self.review / 'guest-conflicts/code').read_bytes(), b'GUEST')
        self.assertEqual((self.project / 'code').read_bytes(), b'CURRENT')
        self.assertFalse(json.loads(Path(result['report_path']).read_text())['live_project_modified'])

    def test_add_delete_binary_host_only_and_same_change(self):
        for name in ('delete', 'host-only', 'same'):
            (self.project / name).write_bytes(b'BASE')
        self.create()
        (self.guest / 'delete').unlink()
        (self.guest / 'added.bin').write_bytes(b'\x00\xffGUEST')
        (self.project / 'host-only').write_bytes(b'HOST')
        (self.project / 'same').write_bytes(b'BOTH')
        (self.guest / 'same').write_bytes(b'BOTH')
        result = self.receive(); tree = Path(result['review_path'])
        self.assertEqual(result['conflicts'], [])
        self.assertFalse((tree / 'delete').exists())
        self.assertTrue((self.project / 'delete').exists())
        self.assertEqual((tree / 'added.bin').read_bytes(), b'\x00\xffGUEST')
        self.assertEqual((tree / 'host-only').read_bytes(), b'HOST')
        self.assertEqual((tree / 'same').read_bytes(), b'BOTH')
        self.assertFalse((self.project / 'added.bin').exists())

    def test_binary_delete_modify_and_executable_conflict(self):
        (self.project / 'binary').write_bytes(b'\x00BEFORE')
        self.create()
        (self.guest / 'binary').unlink()
        (self.project / 'binary').write_bytes(b'\x00HOST')
        (self.guest / 'code').chmod(0o700)
        (self.project / 'code').write_bytes(b'HOST')
        result = self.receive()
        self.assertEqual(result['conflicts'], ['binary', 'code'])
        self.assertEqual((Path(result['review_path']) / 'binary').read_bytes(), b'\x00HOST')

    def test_file_directory_conflict_is_reviewable(self):
        self.create()
        (self.guest / 'code').unlink()
        (self.guest / 'code').mkdir()
        (self.guest / 'code/child').write_bytes(b'GUEST')
        (self.project / 'code').write_bytes(b'HOST')
        result = self.receive()
        self.assertIn('code', result['conflicts'])
        self.assertEqual((Path(result['review_path']) / 'code').read_bytes(), b'HOST')
        self.assertEqual((self.review / 'guest-conflicts/code/child').read_bytes(), b'GUEST')

    def test_untrusted_config_and_modified_baseline_refused(self):
        self.create()
        (self.guest / '.envrc').write_text('touch forbidden')
        with self.assertRaises(ValueError): self.receive()
        self.assertFalse(self.review.exists())
        (self.guest / '.envrc').unlink()
        (self.snapshot / 'baseline/code').chmod(0o600)
        (self.snapshot / 'baseline/code').write_bytes(b'ALTERED')
        with self.assertRaises(ValueError): self.receive()

    def test_manifest_modification_refused(self):
        self.create()
        path = self.snapshot / 'manifest.json'
        manifest = json.loads(path.read_text()); manifest['project'] = str(self.control)
        path.chmod(0o600); path.write_text(json.dumps(manifest))
        with self.assertRaises(ValueError): self.receive()

    def test_tar_and_gzip_allow_ordinary_binary_results(self):
        self.create()
        for compressed in (False, True):
            with self.subTest(compressed=compressed):
                archive = self.archive([('code', b'\x00GUEST', tarfile.REGTYPE, 0o644)], compressed)
                result = import_workspace(self.snapshot, archive, self.project, self.control / ('review-' + str(compressed)))
                self.assertEqual((Path(result['review_path']) / 'code').read_bytes(), b'\x00GUEST')

    def test_tar_traversal_links_special_setuid_duplicates_and_overlap(self):
        self.create()
        bad = [
            [('../host', b'x', tarfile.REGTYPE, 0o644)],
            [('/host', b'x', tarfile.REGTYPE, 0o644)],
            [('a//b', b'x', tarfile.REGTYPE, 0o644)],
            [('linked', b'', tarfile.SYMTYPE, 0o644)],
            [('hardlink', b'', tarfile.LNKTYPE, 0o644)],
            [('pipe', b'', tarfile.FIFOTYPE, 0o644)],
            [('device', b'', tarfile.CHRTYPE, 0o644)],
            [('setuid', b'x', tarfile.REGTYPE, 0o4644)],
            [('same', b'x', tarfile.REGTYPE, 0o644), ('same', b'y', tarfile.REGTYPE, 0o644)],
            [('a', b'x', tarfile.REGTYPE, 0o644), ('a/b', b'y', tarfile.REGTYPE, 0o644)],
            [('.git/hooks/anything', b'x', tarfile.REGTYPE, 0o644)],
        ]
        for index, entries in enumerate(bad):
            with self.subTest(index=index), self.assertRaises(ValueError):
                self.receive(self.archive(entries))
            self.assertFalse(self.review.exists())
        self.assertEqual((self.project / 'code').read_bytes(), b'BASE')

    def test_guest_link_refused(self):
        self.create()
        (self.guest / 'link').symlink_to(self.project / 'code')
        with self.assertRaises((ValueError, OSError)): self.receive()
        (self.guest / 'link').unlink()
    def test_cli_roundtrip_and_refusal_without_payload_output(self):
        command = [CORE, "workspace", 'create', '--project', str(self.project),
                   '--destination', str(self.snapshot)]
        result = subprocess.run(command, capture_output=True, text=True, check=True)
        created = json.loads(result.stdout)
        self.guest = Path(created['workspace_path'])
        (self.guest / 'code').write_bytes(b'GUEST')
        result = subprocess.run([CORE, "workspace", 'import', '--snapshot', str(self.snapshot),
                                 '--guest', str(self.guest), '--project', str(self.project),
                                 '--destination', str(self.review)], capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(result.stdout)['conflicts'], [])
        self.assertEqual((self.project / 'code').read_bytes(), b'BASE')
        refused = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(refused.returncode, 2)
        self.assertNotIn('BASE', refused.stdout + refused.stderr)
        self.assertNotIn('GUEST', refused.stdout + refused.stderr)

if __name__ == '__main__':
    unittest.main()
