#!/usr/bin/env python3
"""Fixture tests for test/image-secret-scan.py: small fake docker-archive images, no podman needed.

Usage: python3 test/image-secret-scan-test.py [-v]
"""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

SCANNER = Path(__file__).resolve().parent / "image-secret-scan.py"
# WHY: assembled at run time so this file never holds a token-shaped literal itself.
FAKE_AWS = ("AKIA" + "Z" * 9 + "FIXTURE").encode()
FAKE_GITHUB = ("ghp" + "_" + "F" * 36).encode()
DOC = b"aws_access_key_id = " + FAKE_AWS + b"\n"


def sha(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def layer_tar(files):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as layer:
        for name, data in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            layer.addfile(member, io.BytesIO(data))
    return buffer.getvalue()


class ScanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="siloai-scan-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)

    def image(self, *layers):
        archive = self.base / "image.tar"
        config = json.dumps({"config": {"Env": ["PATH=/usr/bin"]}}).encode()
        blobs = {"config.json": config}
        names = []
        for index, files in enumerate(layers):
            names.append(f"layer{index}/layer.tar")
            blobs[names[-1]] = layer_tar(files)
        blobs["manifest.json"] = json.dumps([{"Config": "config.json", "Layers": names}]).encode()
        archive.write_bytes(layer_tar(blobs))
        return archive

    def scan(self, archive, *lines):
        allowlist = self.base / "allow.tsv"
        allowlist.write_text("# reviewed\n" + "".join("\t".join(line) + "\n" for line in lines))
        result = subprocess.run([sys.executable, "-I", str(SCANNER), str(archive), str(allowlist)],
                                capture_output=True, text=True, timeout=60)
        return result.returncode, result.stdout + result.stderr

    def test_reviewed_content_passes(self):
        archive = self.image({"usr/share/doc/aws/example.rst": DOC})
        rc, out = self.scan(archive, ("usr/share/doc/aws/example.rst", "aws-access-key", sha(DOC), "doc"))
        self.assertEqual(rc, 0, out)
        self.assertIn("0 unexpected, 0 changed, 1 allowlisted, 0 stale", out)

    def test_changed_content_at_allowlisted_path_fails(self):
        changed = DOC + b"aws_access_key_id = AKIA" + b"Q" * 16 + b"\n"
        archive = self.image({"usr/share/doc/aws/example.rst": changed})
        rc, out = self.scan(archive, ("usr/share/doc/aws/example.rst", "aws-access-key", sha(DOC), "doc"))
        self.assertEqual(rc, 1, out)
        self.assertIn("CHANGED layer 0: usr/share/doc/aws/example.rst aws-access-key", out)
        self.assertIn(f"expects {sha(DOC)[7:19]}, found {hashlib.sha256(changed).hexdigest()[:12]}", out)
        self.assertNotIn(FAKE_AWS.decode(), out)

    def test_same_content_in_upper_layer_still_checked(self):
        archive = self.image({"opt/tool/notes.md": DOC}, {"opt/tool/notes.md": DOC + FAKE_GITHUB})
        rc, out = self.scan(archive, ("opt/tool/notes.md", "aws-access-key", sha(DOC), "doc"))
        self.assertEqual(rc, 1, out)
        self.assertIn("CHANGED layer 1: opt/tool/notes.md aws-access-key", out)
        self.assertIn("FINDING layer 1: opt/tool/notes.md github-token", out)

    def test_empty_condition_accepts_only_a_zero_byte_file(self):
        npmrc = "usr/lib/node_modules/npm/.npmrc"
        entry = (npmrc, "credential-name", "empty", "builtin empty config")
        rc, out = self.scan(self.image({npmrc: b""}), entry)
        self.assertEqual(rc, 0, out)
        rc, out = self.scan(self.image({npmrc: b"//registry.npmjs.org/:_authToken=synthetic\n"}), entry)
        self.assertEqual(rc, 1, out)
        self.assertIn(f"CHANGED layer 0: {npmrc} credential-name: allowlist line 2 expects empty, found", out)
        self.assertNotIn("synthetic", out)

    def test_glob_follows_a_version_bump_with_identical_content(self):
        entry = ("usr/local/aws-cli/v2/*/dist/examples/iam/list-users.rst", "aws-access-key", sha(DOC), "doc")
        rc, out = self.scan(self.image({"usr/local/aws-cli/v2/2.41.0/dist/examples/iam/list-users.rst": DOC}), entry)
        self.assertEqual(rc, 0, out)
        rc, out = self.scan(self.image({"usr/local/aws-cli/v2/2.42.1/dist/examples/iam/list-users.rst": DOC}), entry)
        self.assertEqual(rc, 0, out)
        bumped = DOC.replace(b"=", b":")
        rc, out = self.scan(self.image({"usr/local/aws-cli/v2/2.42.1/dist/examples/iam/list-users.rst": bumped}), entry)
        self.assertEqual(rc, 1, out)
        self.assertIn("CHANGED", out)

    def test_glob_star_stays_within_one_component(self):
        entry = ("usr/local/aws-cli/v2/*/list-users.rst", "aws-access-key", sha(DOC), "doc")
        rc, out = self.scan(self.image({"usr/local/aws-cli/v2/2.41.0/extra/list-users.rst": DOC}), entry)
        self.assertEqual(rc, 1, out)
        self.assertIn("FINDING layer 0: usr/local/aws-cli/v2/2.41.0/extra/list-users.rst aws-access-key", out)
        self.assertIn("1 stale", out)

    def test_unlisted_finding_fails(self):
        archive = self.image({"home/dev/.config/gh/hosts.yml": b"token: " + FAKE_GITHUB + b"\n"})
        rc, out = self.scan(archive, ("usr/share/doc/aws/example.rst", "aws-access-key", sha(DOC), "doc"))
        self.assertEqual(rc, 1, out)
        self.assertIn("FINDING layer 0: home/dev/.config/gh/hosts.yml credential-name", out)
        self.assertIn("FINDING layer 0: home/dev/.config/gh/hosts.yml github-token", out)
        self.assertIn("STALE allowlist line 2", out)
        self.assertNotIn(FAKE_GITHUB.decode(), out)

    def test_other_finding_on_an_allowlisted_file_fails(self):
        archive = self.image({"opt/tool/notes.md": DOC + FAKE_GITHUB})
        rc, out = self.scan(archive, ("opt/tool/notes.md", "aws-access-key", sha(DOC + FAKE_GITHUB), "doc"))
        self.assertEqual(rc, 1, out)
        self.assertIn("FINDING layer 0: opt/tool/notes.md github-token", out)

    def test_review_masks_the_value(self):
        archive = self.image({"opt/tool/notes.md": DOC + b"x " + FAKE_GITHUB})
        result = subprocess.run([sys.executable, "-I", str(SCANNER), "--review", str(archive)],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("match github-token at byte", result.stdout)
        self.assertIn("ghp_… (40 chars)", result.stdout)
        self.assertIn("<20 chars>", result.stdout)
        self.assertIn(f"candidate: opt/tool/notes.md\tgithub-token\t{sha(DOC + b'x ' + FAKE_GITHUB)}\t", result.stdout)
        self.assertNotIn(FAKE_GITHUB.decode(), result.stdout)
        self.assertNotIn(FAKE_AWS.decode(), result.stdout)

    def review(self, files):
        result = subprocess.run([sys.executable, "-I", str(SCANNER), "--review", str(self.image(files))],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 1, result.stdout)
        return result.stdout

    def test_review_masks_a_neighbour_cut_by_the_context_window(self):
        out = self.review({"opt/tool/notes.md": b"x " + FAKE_GITHUB + b" " * 17 + FAKE_AWS + b"\n"})
        aws_line = next(line for line in out.splitlines() if "match aws-access-key" in line)
        self.assertIn("after '<40 chars>" + " " * 17 + "'", aws_line)
        for length in range(4, len(FAKE_GITHUB)):
            self.assertNotIn(FAKE_GITHUB[-length:].decode(), out)
        self.assertNotIn(FAKE_AWS[4:].decode(), out)

    def test_review_masks_a_whole_pem_block_before_a_match(self):
        body = b"\n".join([b"Q" * 64, b"Q" * 64, b"Zm9v"])
        pem = b"-----BEGIN PRIVATE KEY-----\n" + body + b"\n-----END PRIVATE KEY-----\n"
        out = self.review({"opt/tool/blob": pem + b" " + FAKE_AWS})
        aws_line = next(line for line in out.splitlines() if "match aws-access-key" in line)
        self.assertNotIn("Zm9v", out)
        self.assertNotIn("END PRIVATE KEY", aws_line)
        self.assertRegex(aws_line, r"after '<\d+ chars>\. '$")

    def test_review_masks_a_token_cut_at_the_window_start(self):
        spec = importlib.util.spec_from_file_location("image_secret_scan", SCANNER)
        scanner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(scanner)
        window = FAKE_GITHUB[-12:] + b"  " + FAKE_AWS
        [line] = scanner.mask_matches(window, 0)
        self.assertIn("after '<12 chars>  '", line)
        self.assertNotIn(FAKE_GITHUB[-12:].decode(), line)

    def test_malformed_condition_is_rejected(self):
        rc, out = self.scan(self.image({"a": b""}), ("a", "credential-name", "sha256:abc", "short"))
        self.assertEqual(rc, 1, out)
        self.assertIn("condition must be sha256:<64 lowercase hex> or empty", out)


if __name__ == "__main__":
    unittest.main()
