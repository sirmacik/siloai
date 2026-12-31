# siloai

Run coding agents in rootless OCI containers (Podman or Docker) or throwaway QEMU VMs — with strict credential boundaries, per-project toolchains, and persistent per-project homes.

One root filesystem, three packagings: **OCI container**, **rootfs tarball**, and **bootable QCOW2 VM** — across **Debian** (default), **Fedora**, and **openSUSE Tumbleweed** on `amd64` and `arm64`.

## Why siloai

- **No ambient host credentials:** Containers and VMs never mount your host `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config`, or shell environment by default. Explicitly granted secrets are passed by variable name (`-e VAR`) to containers or via a `0600` file over `scp` to VMs — never on command-line `argv`, never in logs, and never baked into images.
- **Owner-controlled project config:** Project configuration (`silo.yaml`, `Containerfile`) never lives inside the writable workspace, so an agent cannot edit its own sandbox policy or image recipe. Keep `.silo/` beside a workspace or register any repository in the host-side project registry (`~/.config/siloai/projects/<name>/`) without wrapper directories or polluting Git.
- **Composable CLI:** One consistent grammar for containers, VMs, isolated runs, one-shot print mode, distros, and per-project policy variants (`silo c`, `silo vm cx`, `silo x v`, `silo @offline c`, `silo p c -- "task"`).
- **Composable toolchains (`stacks.d/`):** Build reusable base stacks (e.g. TeX, Chromium, language SDKs) once and layer per-project `Containerfile`s on top.
- **Self-contained Go backend:** Host-side policy, project discovery, image context, snapshot, and auth logic run in a single vendored Go binary (`silo-core`) with thin Bash entrypoints.

## Quick Start

### Prerequisites

- **Linux:** Bash 4+, rootless Podman (default) or Docker, Git, `jq`, `curl`, `sqlite3`, Go (matching `core/go.mod`), and QEMU/KVM for the VM tier.
- **macOS (Apple Silicon):** Docker Desktop (or `podman machine`), `brew install bash git curl jq sqlite`, and Go. See [docs/macos.md](docs/macos.md) for the full macOS guide.

### Build and Install

```bash
# 1. Build the base OCI image (Debian default; or --distro fedora | tumbleweed)
./build.sh

# 2. Build the local silo-core binary and install silo into ~/.local/bin
(cd core && go build -mod=vendor -ldflags="-X main.contract=$(cat CONTRACT)" -o ../dist/silo-core .)
cp core/CONTRACT dist/silo-core.contract
./wrappers/install.sh
```

### Register a Project and Launch

```bash
cd /path/to/your-repo

# Register per-project config in ~/.config/siloai/projects/<name>/ (writes nothing to the repo)
silo init --register

# Build the project image from its Containerfile (optional)
silo build

# Launch an agent in the project's rootless container
silo c          # Claude Code
silo cx         # Codex CLI
silo a          # Antigravity (agy)
silo v          # Mistral Vibe
silo s          # Interactive shell
```

## CLI Reference

`silo [env…] <agent> [-- agent-args]` — the **last token** selects the agent; earlier tokens modify the environment:

| Token / Command | Meaning |
|---|---|
| `c` / `container` *(default)* | Rootless OCI container (Podman or Docker) |
| `vm` | Throwaway QEMU VM (KVM on Linux, HVF on macOS) |
| `x` / `iso` | Isolated tier — no host workspace or credentials mounted |
| `p` / `print` | One-shot non-interactive print mode (exits on completion) |
| `deb` / `fed` / `tw` | Select distro (`debian`, `fedora`, `tumbleweed`) |
| `@<variant>` | Select a named `silo.yaml` policy variant (e.g. `@ci`, `@offline`) |
| `c` / `cx` / `a` / `v` / `va` / `pi` / `s` | Agents: `claude`, `codex`, `antigravity`, `vibe`, `vibe-acp`, `pi`, `shell` |

### Project, Auth, and Session Commands

```bash
# Project setup, images, and stacks
silo init [--register [NAME] [DIR]]   # Create project config (in-tree .silo/ or host registry)
silo build [--no-cache]               # Build stacks.d dependencies + project image
silo images [--json]                  # List registered project images and stacks.d stacks
silo home sync [--dry-run]            # Snapshot approved host dotfiles into the project home

# Credentials and logins
silo auth login <agent>               # Per-silo login (codex --device-auth, agy, gh, pi, vibe, claude)
silo auth list | status               # Inspect silo credential status
silo auth clone [--safe] <src> [dst]  # Clone credentials (--safe skips rotating Claude/Codex OAuth)
silo auth refresh [target]            # Refresh stale Claude/Codex logins from host home

# Workspace snapshots, browser sidecar, and persistent sessions
silo snapshot list | review | diff | drop
silo browser init | build | up | down | status
silo ls | attach [name] | stop <name>|--all
```

## Security and Isolation Model

| Profile / Tier | Mounted Workspace | Home (`/home/dev`) | Host Credentials |
|---|---|---|---|
| **Project** *(inside `.silo/` or registered project)* | Project workspace (or private snapshot via variant) | Persistent `.silo-home/` (or per-agent / isolated / ephemeral tmpfs) | Explicit grants only (`data_env`, `data_env_file`, `data_keyring`, `data_gh`); narrowed by variants |
| **Scoped** *(default outside a project)* | Current directory (refuses `$HOME` and `/`) | Per-(workspace, agent, identity) home under `$XDG_STATE_HOME/siloai/` | Explicit grants only |
| **Isolated (`silo x`)** | None | Ephemeral | None |
| **VM (`silo vm`)** | VirtioFS share (with `9p` fallback) | Guest home (or shared project home) | `0600` env file over `scp`, never on SSH `argv` |

Long-lived subscription or API tokens (such as `CLAUDE_CODE_OAUTH_TOKEN`, `MISTRAL_API_KEY`, or `TINFOIL_API_KEY`) can be granted from a `0600` file (`data_env_file`) or the OS keyring (`data_keyring`) in `~/.config/siloai/config.toml` without exporting them in host shells. See [docs/security-and-tiers.md](docs/security-and-tiers.md) and [docs/configuration.md](docs/configuration.md).

## Repository Layout

```text
Containerfile             Multi-distro OCI base (DISTRO=debian | fedora | tumbleweed)
Containerfile.agents      Distro-neutral agent stages (built once per agent version)
Containerfile.bootable    Bootable VM image variant (amd64 BIOS / arm64 EFI)
silo                      Composable CLI entrypoint
run.sh                    Rootless Podman / Docker container runner
silo-vm.sh                Throwaway QEMU VM launcher
build.sh / bootable.sh    Container and bootable QCOW2 image builders
core/                     Vendored Go `silo-core` CLI and internal packages
lib/                      Shared Bash launcher, VM, bootable, and image build helpers
org/                      Organisation-layer extension hooks
stacks.d/                 Reusable build-time Containerfile stacks
templates/                Project and browser sidecar templates
examples/                 Public custom-layer example (examples/siloai-custom-example)
test/                     Phased offline/image/VM/security verification suites
docs/                     Full architecture, configuration, security, and runbook guides
```

## Documentation

Start at [docs/README.md](docs/README.md), or jump directly to:

- [Getting Started](docs/getting-started.md) — installation, first build, first launch
- [The `silo` Command](docs/silo.md) — full CLI grammar, subcommands, and exit codes
- [Configuration](docs/configuration.md) — `config.toml`, `silo.yaml` v1, variants, project registry, and `data_env_file` / `data_keyring`
- [Project Homes Runbook](docs/project-homes-runbook.md) — per-project setups, logins, and resets
- [Security and Tiers](docs/security-and-tiers.md) — threat model, isolation boundaries, and hardening
- [Building Images](docs/building-images.md) — architecture, layers, stacks, and custom layers
- [VMs and Artifacts](docs/vms-and-artifacts.md) — bootable QCOW2 images, virtiofsd, and layered boots
- [macOS](docs/macos.md) & [Docker / Apple Container](docs/docker-and-apple-container.md) — macOS setup and runtime notes
- [Testing](docs/testing.md) — running the test suites and security checks

## Verification

```bash
(cd core && go test ./...)
bash test/shellcheck-gate.sh --exclude core/vendor . test/fixtures/shellcheck-baseline.tsv
bash test/test.sh quick
```

## Contributing and License

Contributions follow Conventional Commits with DCO `Signed-off-by:` trailers and `Assisted-by: LLM` disclosure when AI tools were used.

Licensed under the **Apache License, Version 2.0** — see [LICENSE](LICENSE).
