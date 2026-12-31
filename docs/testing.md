# Testing

`siloai` ships an on-demand test suite under `test/` (never invoked automatically by `build.sh`).

```bash
./test/test.sh                                                      # default: quick
./test/test.sh security                                             # hermetic security suites + shellcheck gate
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./test/test.sh artifacts --arch amd64
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./test/test.sh vm --arch amd64
./test/test.sh all --live
```

Output reports `✓ <name>`, `✗ <name>: <reason>`, and `– <name> (skipped: …)`, ends with `N passed, M failed, K skipped`, and exits non-zero on any failure. Shell integration tests require a matching `dist/silo-core` binary (build by sourcing `lib/core.sh` and running `siloai_core_build .`). Run Go unit tests with `(cd core && go test ./...)`.

- [Test phases](#test-phases)
- [Security suites and shellcheck gate](#security-suites-and-shellcheck-gate)
- [Workload security matrix (`test/security-matrix.py`)](#workload-security-matrix-testsecurity-matrixpy)
- [Image secret scan](#image-secret-scan)
- [Parallel execution and dry-run design](#parallel-execution-and-dry-run-design)
- [Adding regression tests](#adding-regression-tests)
- [Live VM and periodic checks](#live-vm-and-periodic-checks)

## Test phases

| Phase | Scope | Requirements |
|---|---|---|
| `quick` *(default)* | Offline runner, grammar, tiers, env/secret redaction, config precedence, wrappers, project homes, `silo home sync`, build context, variants, workspace snapshots, layered VM layout & seed stubs, `stacks.d/`, organisation layer, custom-example contract, `skills/silo-project-setup` contract (`59-skill.sh`), remote Podman checks, `silo auth` & zero-config `.nosilo`, NixOS host checks, hermetic security suites & shellcheck gate (`47-security.sh`), offline browser sidecar (`40-browser-sidecar.sh`), plus image-content checks (`10-base.sh`, `20-custom.sh`, `37-project-image.sh`, `40-agents.sh`) for any locally built images. | Podman + built images (missing images skip cleanly; ~8 GB free in `/var/tmp` when scanning a built project image) |
| `security` | Runs `47-security.sh` only (all hermetic `test/security-*.py`, `image-secret-scan-test.py`, and `shellcheck-gate.sh`). | `python3`; `shellcheck` for the gate |
| `agents` | Starts-clean check across installed agents (`--live` adds real one-shot prompts). | Built image (`--live` needs API auth) |
| `matrix` | `test/agentic-matrix.sh`: one print-mode prompt across agents (dry run unless `--live`). | Built image (`--live` needs API auth) |
| `artifacts` | Validates rootfs tarball, provenance `.meta`, non-bootable QCOW2, and bootable QCOW2 for the selected image and architecture. | `guestfs-tools`, artifacts in `dist/` |
| `vm` | Boots a throwaway VM from the selected golden and verifies localhost, SSH, writable root, and an in-VM agent. Also runs `60-vm-layered.sh` (direct kernel boot, seed detach, EROFS overlay, project tree) when a layered artifact exists. | QEMU, KVM (amd64), bootable artifact |
| `all` | `quick` + `artifacts` + `vm`. | All of the above |

`--live` is the only flag that invokes model APIs; default checks have zero token cost.

Additional checks:

- **Browser sidecar live suite:** `quick` runs the offline part of `test/40-browser-sidecar.sh`. Run `bash test/40-browser-sidecar.sh` standalone for live Playwright/chrome-devtools MCP navigation, screenshot, hostile `containers.conf` override, and signal-cleanup tests (`BS_SELFTEST=gateway`, `BS_SELFTEST=agent`).
- **No-Nix image check:** `10-base.sh`, `20-custom.sh`, and `37-project-image.sh` verify that every built image carries `io.siloai.no-nix=adr-012` and contains no Nix binary, `/opt/siloai/bin/silo-nix-env`, `/etc/nix`, or `/nix`. Set `SILOAI_TEST_ALLOW_STALE_IMAGES=1` only to skip older unlabelled images.
- **Standalone suites:** `31-upgrade.sh`, `55-bootable-provider.sh`, `56-fedora-bootable-provider.sh`, `57-tumbleweed-bootable-provider.sh`, `runner-hermetic.sh`, and `test/security-vm.py` run directly outside `test.sh quick`.

## Security suites and shellcheck gate

`test/47-security.sh` runs every `test/security-*.py` and `test/image-secret-scan-test.py` in parallel from an empty working directory under `python3 -I` (`security-network.py` uses `python3 -E -s` so it can import `test/network_fixture.py`). `security-vm.py` is recorded as a named skip because it boots a real QEMU VM (see [Live VM and periodic checks](#live-vm-and-periodic-checks)). Any new `test/security-*.py` file not listed in `47-security.sh` fails the phase automatically.

`47-security.sh` also runs `test/shellcheck-gate.sh` over all Git-tracked shell scripts (excluding `core/vendor`) against `test/fixtures/shellcheck-baseline.tsv`:

- Reads ShellCheck `json1` output and fails closed on parse errors, malformed baseline rows, new findings, or increased counts. Fewer findings pass.
- Skips loudly (exit `3`) if `shellcheck` is not installed.
- Regenerate the baseline after fixing or deliberately reviewing findings:
  ```bash
  bash test/shellcheck-gate.sh --exclude core/vendor --print . > test/fixtures/shellcheck-baseline.tsv
  ```

## Workload security matrix (`test/security-matrix.py`)

`test/security-matrix.py` provides a hermetic JSON-reporting matrix reusing `test/security-data.py` without starting real agents or contacting model providers:

```bash
python3 -I test/security-matrix.py --self-check --result matrix.json
python3 -I test/security-matrix.py --require-complete --result matrix-complete.json
```

The first command fails on unexpected failures (and verifies via `--self-check` that weakening the in-memory import validator causes negative tests to fail); `--require-complete` also exits non-zero on any `skip`, `known-failure`, or `unsupported` row.

| Phase | Default behavior | Opt-in gate |
|---|---|---|
| `offline` | Central policy/state tests with synthetic `HOME`, config, keys, and fake helpers | None |
| `local` | Marks runtime rows `unsupported` unless a selected control adapter supplies evidence | `--allow-local` |
| `provider` | Marks provider rows `unsupported` unless a selected control adapter supplies evidence | `--allow-provider` |

### Control adapter seam

Run a trusted repository control adapter under `test/security_controls/<name>.py` explicitly (adapters are never auto-discovered; 300 s timeout with process-group cleanup, isolated `HOME`/XDG):

```bash
python3 -I test/security-matrix.py --phase local --allow-local --control egress --result matrix-local.json
```

Each adapter writes a regular, non-symlink JSON file (max 64 KiB) matching schema `1`:

```json
{
  "schema": 1,
  "cases": [
    {
      "case_id": "egress-ipv4-denied",
      "domain": "network",
      "status": "pass",
      "reason_code": "controlled-endpoint-blocked"
    }
  ],
  "environment": {
    "runtime": "podman",
    "runtime_version": "5.0.0",
    "image_digest": null,
    "policy_fingerprint": null
  }
}
```

- Valid `status`: `pass`, `fail`, `skip`, `known-failure`, `unsupported`.
- Valid `domain`: `filesystem`, `state`, `credentials`, `sockets`, `mcp`, `process`, `resources`, `network`, `reconnect`, `import`, `cleanup`, `harness`.
- `case_id` and `reason_code`: lowercase alphanumeric + hyphens, starting with a letter, max 80 characters, no duplicate IDs, no free-form logs or credentials.

## Image secret scan

`test/37-project-image.sh` exports a built project image with `podman save` and runs `test/image-secret-scan.py` over every layer (including inherited base layers) and the image config. It flags credential filenames (`auth.json`, `.npmrc`, `hosts.yml`, etc.) and token patterns from `silo-core project_image`, reporting only path, finding name, and digest prefix — never matched secret values.

Reviewed exceptions live in `test/fixtures/image-secret-allowlist.tsv` (tab-separated):

```text
<path pattern>	<finding>	<sha256:HEX | empty>	<reason>
```

- **Path pattern:** layer-relative path where `*` and `?` match within a single path component (never use a glob spanning user-data directories like `.silo-home`).
- **Condition:** `sha256:<full-file-digest>` binds the exception to the exact whole file, or `empty` requires a 0-byte file. A modified file at an allowlisted path reports `CHANGED` and fails the scan; an unmatched entry reports `STALE` without failing.
- `test/image-secret-scan-test.py` exercises allowlist enforcement offline against synthetic layers.

### Reviewing a new or changed finding

1. Export the image to scratch storage (~8 GB free):
   ```bash
   d="$(mktemp -d -p /var/tmp)"
   podman save --format docker-archive -o "$d/image.tar" silo-<name>-<tree-id>:latest
   ```
2. Run masked review mode (prints the first 4 characters, match length, masked preceding 32 bytes, and a `candidate:` line with the file SHA-256; never prints text after a match):
   ```bash
   python3 test/image-secret-scan.py --review "$d/image.tar" test/fixtures/image-secret-allowlist.tsv
   ```
3. Confirm from the path, owning package, and masked context whether the hit is a placeholder, documentation, test vector, or vendor binary. If you must inspect the file, run a throwaway container check that prints a boolean rather than pasting values into logs or tickets.
4. If the finding is a verified non-secret, add the `candidate:` line to `test/fixtures/image-secret-allowlist.tsv` with a clear reason stating what the match is and which layer provides it. Delete `$d` afterwards.
5. Never allowlist anything that could be a real credential — remove it from the image and rebuild.

## Parallel execution and dry-run design

The `quick` suite stays fast and deterministic by routing runner checks through `SILOAI_DRYRUN=1` and running phases in parallel background subshells (`t_job` in `test/lib.sh`), printing results in fixed phase order (`40-agents.sh` runs sequentially afterwards). Run phases sequentially in one shell with:

```bash
SILOAI_TEST_SERIAL=1 ./test/test.sh quick
```

Run a single phase directly if it sources `test/lib.sh` (`bash test/46-stacks.sh`, `bash test/59-skill.sh`), or source it explicitly:

```bash
bash -c '. test/lib.sh; . test/30-runner.sh; t_summary'
```

Because phases run concurrently, each phase must avoid calling `exit` when sourced, avoid shadowing shell builtins, and isolate all temporary directories (`mktemp`) and container/resource names.

## Adding regression tests

Add assertions to the relevant `test/NN-*.sh` phase using helpers in `test/lib.sh`: `assert`, `assert_eq`, `assert_contains`, `assert_absent`, `mk_cfg`, `have_image`, `vm_boot_run`, `fake_runtime`, and `fake_uname`. Name every assertion after the behavior it protects. Use explicit `skip "<name>" "<reason>"` when a check requires unavailable host tools or images.

## Live VM and periodic checks

Slow, hardware-dependent, or cross-platform checks run manually rather than in `quick`:

- **Live VM security suite** (requires `/dev/kvm` and a built bootable artifact under `dist/`):
  ```bash
  python3 test/security-vm.py
  python3 test/security-vm.py --harden
  python3 test/security-vm.py --gateway
  ```
- **Live container hardening & constrained network suites** (Linux rootless Podman):
  ```bash
  python3 test/security-hardening.py --live
  python3 test/security-network.py --live
  python3 test/security-trusted.py --live
  ```
- **Full three-distro rebuild:** run `./build.sh` for `debian`, `fedora`, and `tumbleweed` (or `SILOAI_REBUILD_DISTROS='debian fedora tumbleweed' ci/rebuild-images.sh --force` in a superproject) and verify `test/test.sh quick`.
- **Mac pack and acceptance checklist:** run `bash pack/test-pack.sh` and `./pack.sh --profile mac` in the superproject, then run checklists M1–M12 and P1–P7 in [macOS](macos.md#mac-verification-checklist).
- **Allowlist hygiene:** periodically remove `STALE` entries from `test/fixtures/image-secret-allowlist.tsv` after vendor binary upgrades and prune old `dist/` artifacts and `:prev-*` rollback tags selectively (never `podman image prune -a` or `podman volume prune`).
