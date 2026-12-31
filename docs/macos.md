# `silo` on macOS (Apple Silicon)

Set up `siloai` on Apple Silicon Macs from a release pack through bootstrap, organisation images, project setup, and acceptance verification.

**Docker Desktop is the default runtime on macOS.** **podman machine** is the supported alternative. Apple's `container` runtime is not supported ([why](docker-and-apple-container.md#apple-container-not-supported-yet)). Images are built natively as `arm64` on the Mac.

- [Feature support on macOS](#feature-support-on-macos)
- [Hardening status on macOS](#hardening-status-on-macos)
- [Prerequisites](#prerequisites)
- [Unpack and bootstrap](#unpack-and-bootstrap)
- [Prepare your first project](#prepare-your-first-project)
- [Troubleshooting](#troubleshooting)
- [How the Mac pack is verified](#how-the-mac-pack-is-verified)
- [Mac verification checklist](#mac-verification-checklist)

## Feature support on macOS

| Feature | Docker Desktop / podman machine |
|---|---|
| Project mode (`silo init`, `silo home sync`, `silo build`, `silo c`/`s`/`p`, variants) | Supported |
| Project tools in `.silo/Containerfile` (`mise`) and shared `stacks.d/` stacks | Supported (check in M8) |
| Organisation layer (`siloai-org-<org>-<distro>`) | Supported (check in M6) |
| Browser sidecar (`browser: true`) | Expected (check in M9) |
| `harden: true` and `network: none` | Refused today ([details below](#hardening-status-on-macos)) |
| `network: gateway` (host Unix socket) | Refused (exit `2`) before the hardening check |
| `silo vm` (QEMU/KVM) | Refused (exit `2`) |
| `bootstrap.sh --with-custom` | Refused on macOS |

## Hardening status on macOS

`harden: true` and `network: none` remain refused on macOS until a security review approves relaxing two Linux-only safety checks:

- `silo-core data_policy` refuses `harden: true` on non-Linux hosts (`runtime hardening is unavailable on this adapter`).
- `lib/hardening.sh` requires an unprivileged Linux launcher and a rootless engine with cgroup v2 controllers. Docker Desktop runs a rootful daemon inside its VM; podman machine runs rootless inside its VM, but the launcher is macOS.

Although the container flags (`--read-only`, `--cap-drop=ALL`, `no-new-privileges`, resource limits, `--network=none`) are enforced by the Linux kernel inside the runtime's VM, enabling them on macOS requires an explicit decision on whether the VM boundary satisfies the rootless threat model.

## Prerequisites

Run `./bootstrap.sh --check` from an unpacked package to check prerequisites without building anything:

- **Container runtime:** Docker Desktop (running) or Podman with a started machine (`podman machine init && podman machine start`).
- **Docker builder driver:** the active buildx builder must use the `docker` driver (`docker buildx inspect | grep -i driver`). Docker Desktop's `desktop-linux` builder uses `docker`. Override with `SILOAI_DOCKER_BUILDER=desktop-linux` if another builder is active.
- **Bash 4 or later** first on `PATH` (macOS ships Bash 3.2): `brew install bash`. All host scripts stop with an error under Bash 3.2.
- **Host CLI tools:** `python3`, `git`, `curl`, `jq`, `sqlite3`, `shasum` (built into macOS), and `readlink -f` (macOS 12.3+).
- **`silo-core` binary:** Mac packs ship a matching `darwin-arm64` binary. For a source-only checkout, `bootstrap.sh` builds `silo-core` with the Go version declared in `core/go.mod`.
- **`~/.local/bin` on `PATH`:** default macOS `zsh` omits it; add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc`.

## Unpack and bootstrap

A Mac pack consists of `siloai-mac-YYYYMMDD.tar.gz` and its `.sha256` checksum (produced on the build host by `./pack.sh --profile mac`). It contains only committed `src/siloai` files, `bootstrap.sh`, `PACK-INFO.json`, and `PACK-MANIFEST.sha256`.

```bash
# Run in the directory containing both files
shasum -a 256 -c siloai-mac-*.tar.gz.sha256
tar xzf siloai-mac-*.tar.gz
shasum -a 256 -c siloai/PACK-MANIFEST.sha256
cd siloai

./bootstrap.sh --check
./bootstrap.sh --org <org> --org-dir <org-dir>                     # Docker Desktop (default)
SILOAI_RUNTIME=podman ./bootstrap.sh --org <org> --org-dir <dir>   # podman machine
```

`bootstrap.sh` on macOS:

1. Selects the runtime (`--runtime`, `SILOAI_RUNTIME`, else Docker when installed) and refuses Apple `container`.
2. Builds `siloai-debian:latest` via `build.sh` (`--distro fedora` or `--distro tumbleweed` selects another distro) using `SILOAI_BUILD_EPOCH` from `PACK-INFO.json` for deterministic layer timestamps.
3. Builds `siloai-org-<org>-<distro>:latest` via `org/build.sh` when `--org` is provided. `<org-dir>` may hold `ca/*.crt` (corporate/proxy PEM roots) and `packages.<distro>.txt` ([Organisation layer](building-images.md#organisation-layer--orgbuildsh)).
4. Seeds `~/.config/siloai/config.toml` with `container_runtime`, `distro`, and (with `--org`) `layer = "org"` and `org = "<org>"`. Explicitly passed flags replace differing existing values and log the change; otherwise existing config values determine what is built.
5. Installs `silo` and wrapper aliases into `~/.local/bin`.

Expect 15–30 minutes for the first native arm64 base build.

## Prepare your first project

Keep `.silo/` and `.silo-home/` beside the repository (never inside it), or use `silo init --register` to store them under `~/.config/siloai/projects/`.

1. Confirm your configured runtime, distro, and organisation image exist:
   ```bash
   silo config
   docker image inspect siloai-org-<org>-debian:latest >/dev/null   # or podman
   ```
2. Initialize the project from inside the repository:
   ```bash
   cd ~/work/my-project/repo
   silo init
   ```
   With `layer = "org"`, `silo init` writes the work profile: `distro:` from `config.toml`, snapshot roots `~/dotfiles-common` and `~/dotfiles-<org>`, and `.silo/Containerfile` starting `FROM siloai-org-<org>-${SILO_DISTRO}:latest`. Set `name:` in `../.silo/silo.yaml` to a short lowercase project name.
3. Add project toolchains to `../.silo/Containerfile` with exact pinned versions (for example `RUN mise use -g node@22.12.0` or distro packages inside a `USER root` ... `USER dev` block). Never add secrets or copy repository files in `Containerfile`.
4. Sync dotfiles, build, verify tools, and launch:
   ```bash
   silo home sync
   silo build
   silo s -- -c 'node --version'
   silo c
   ```
   Log in inside the container once (`/login` in Claude Code); the login persists in `.silo-home/`.

When working alongside existing containers on the Mac, never run `docker system prune`, `docker context use`, `docker buildx use`, `podman system reset`, or install Podman's Docker-socket compatibility helper while Docker Desktop is active.

## Troubleshooting

| Message or symptom | Cause and fix |
|---|---|
| `the Apple 'container' runtime is not supported yet` | `SILOAI_RUNTIME=container` or `container_runtime = "container"`. Switch to `docker` or `podman`. |
| `the Docker builder … uses the 'docker-container' driver` | Active buildx builder does not load into the local store. Set `export SILOAI_DOCKER_BUILDER=desktop-linux`. |
| `no git history for Containerfile: no stable timestamp` | Unpacked without `PACK-INFO.json` or running `build.sh` outside `bootstrap.sh`. Pass `SILOAI_BUILD_EPOCH=<seconds>`. |
| `base image siloai-org-<org>-<d>:latest is not built` | Run `src/siloai/org/build.sh --org <org> --distro <d>` (or `bootstrap.sh --org <org>`) in the active runtime. |
| `… nix …: in-container Nix devShells were removed` | Remove `nix*` keys from `silo.yaml` and move tool installs into `.silo/Containerfile`. |
| `network: gateway is not supported on macOS` | Use `network: open` on macOS, or run on Linux. |
| `runtime hardening is unavailable on this adapter` | `harden: true` and `network: none` are Linux-only today. |
| `siloai: podman remote: the machine adds to every container: …` | The podman machine's `containers.conf` sets `env_host = true` or `mounts`, or `mounts.conf` names an existing path. Remove it via `podman machine ssh`. |
| `siloai: podman remote: cannot read the podman machine's containers.conf/mounts.conf` | `podman machine ssh` failed. Start the machine, or verify its config manually and set `SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1`. |
| `silo: command not found` | Add `~/.local/bin` to `PATH`. |
| `declare: -A: invalid option` | `silo` ran under macOS Bash 3.2. Put Homebrew's Bash 4+ first on `PATH`. |
| Image built under Docker is missing under Podman (or vice versa) | Each runtime maintains a separate store; build in the runtime you launch with. |

## How the Mac pack is verified

`pack.sh --profile mac` archives committed `HEAD` of `src/siloai` and `bootstrap.sh` deterministically (root owner, sorted members, fixed mtime, `gzip -n`), rejecting uninitialized submodules and committed symlinks. `pack/scan.py` scans the archive and deletes it on any failure: denied paths (private layers, dotfiles, `.git`, credential files), unlisted paths, symlinks or special files, non-root ownership, credential filenames or token shapes, host-local private markers (Git email, host home path, `~/.config/siloai/pack-markers`), private-layer mentions above the reviewed baseline, or `PACK-MANIFEST.sha256` mismatches.

## Mac verification checklist

Run these checks on an Apple Silicon Mac to verify a release pack. **M1–M12** verify Docker Desktop, **P1–P7** verify podman machine, and **B1–B8** verify BuildKit ([Building Images](building-images.md#checklist-for-macos-docker-desktop-arm64)).

### Docker Desktop (M1–M12)

- **M1 Versions:** record `sw_vers`, `uname -m` (`arm64`), `docker version`, `docker buildx version`, `docker buildx inspect | grep -i driver` (`docker`), `docker info --format '{{.OperatingSystem}}'`, and Docker Desktop file-sharing (VirtioFS) and disk settings.
- **M2 TLS inspection:** run `docker run --rm docker.io/library/debian:trixie-slim sh -c 'apt-get update >/dev/null && echo ok'` and `curl -sv https://registry.npmjs.org 2>&1 | grep -i issuer`. If a corporate proxy CA is used, export its PEM root into `<org-dir>/ca/`.
- **M3 Prerequisites:** `./bootstrap.sh --check` reports every prerequisite as found.
- **M4 Ownership:** `mkdir /tmp/own && docker run --rm --user 1000:1000 -v /tmp/own:/w debian:trixie-slim sh -c 'touch /w/f && ls -ln /w'`, then confirm `ls -l /tmp/own/f` on the host shows your macOS user.
- **M5 Base and org builds:** run BuildKit steps B1–B8 on `--distro debian --arch arm64`, then run `src/siloai/org/build.sh --org <org> --distro debian --from <dir>`. Record wall time for each.
- **M6 Pack integrity:** verify `shasum -a 256 -c siloai-mac-*.tar.gz.sha256`, unpack, and verify `shasum -a 256 -c siloai/PACK-MANIFEST.sha256`. Every line must report `OK`.
- **M7 First project:** follow [Prepare your first project](#prepare-your-first-project) on a small repository with one `RUN mise use -g <tool>@<version>` step, then run `silo home sync`, `silo build`, `silo s -- -c "<tool> --version"`, and `silo c`. Record build time and warm launch time.
- **M8 Variants and refusals:** verify `silo p c -- "print uname -m"` and (optional) `browser: true`. Confirm exit `2` for `network: gateway`, `silo vm c`, and (until approved) `harden: true` / `network: none`.
- **M9 Coexistence:** compare `docker images`, `docker volume ls`, and `docker context ls` before and after. Only `siloai-*`, `silo-*`, and `silo-browser-*` entries should be added; active context and builder must be unchanged.
- **M10 Apple `container` refusal:** confirm `SILOAI_RUNTIME=container silo c` exits `2` and prints `docs/docker-and-apple-container.md#apple-container-not-supported-yet`.
- **M11 Time budget:** record total wall time and hands-on time from unpack to the first `silo c` response (target: ~5 minutes hands-on, 30–45 minutes wall time).
- **M12 Clean state:** confirm no stray test containers or temporary directories remain.

### podman machine (P1–P7)

Export `SILOAI_RUNTIME=podman` (or set `container_runtime = "podman"`) so `silo` does not fall back to Docker.

- **P1 Versions and machine:** record `podman version`, `podman machine list`, `podman machine inspect` (provider `libkrun` or `applehv`, rootful flag, CPU/memory/disk, host mounts), `podman info --format '{{.Host.ServiceIsRemote}}'` (`true`), and `silo s -- true` in a test tree.
- **P2 Builds:** run `SILOAI_RUNTIME=podman src/siloai/build.sh --distro debian --arch arm64` and `SILOAI_RUNTIME=podman src/siloai/org/build.sh --org <org> --distro debian`. Confirm `podman image exists siloai-org-<org>-debian:latest` exits `0`.
- **P3 Bind-mount ownership (`keep-id`):** run `mkdir -p ~/own-test && podman run --rm --userns=keep-id:uid=1000,gid=1000 -v ~/own-test:/w siloai-debian:latest sh -c 'id -u; touch /w/f; ls -ln /w'`, confirm UID `1000` inside and your macOS user on `ls -l ~/own-test/f`, then remove `~/own-test`.
- **P4 Project build and launch:** repeat M7 in a separate test tree with `SILOAI_RUNTIME=podman`; record build time and warm launch time.
- **P5 Variants:** verify `silo p c -- "print uname -m"` with `SILOAI_RUNTIME=podman` and confirm `network: none` refusal.
- **P6 Coexistence with Docker Desktop:** confirm `docker images`, `docker volume ls`, `docker context ls`, and `/var/run/docker.sock` are untouched before and after P1–P5.
- **P7 Remote config check:** verify `siloai: podman remote:` checks run cleanly against the machine's `containers.conf` and `mounts.conf`.
