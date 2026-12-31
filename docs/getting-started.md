# Getting Started

Build a base image, install the `silo` CLI and wrapper aliases, and run your first coding agent in a rootless container or throwaway QEMU VM.

- [Prerequisites](#prerequisites)
- [NixOS host](#nixos-host)
- [Build the base image](#build-the-base-image)
- [Install `silo` and aliases](#install-silo-and-aliases)
- [First launch](#first-launch)
- [Alias cheat sheet](#alias-cheat-sheet)
- [Core workflows](#core-workflows)

## Prerequisites

- **Container runtime:** rootless **Podman** (preferred on Linux) or **Docker**. `siloai` detects the runtime automatically; override with `SILOAI_RUNTIME` or `container_runtime` in `config.toml`. On macOS, use Docker Desktop or `podman machine` ([macOS](macos.md)). Apple's `container` runtime is not supported ([details](docker-and-apple-container.md#apple-container-not-supported-yet)).
- **Bash 4 or later** first on `PATH` for all host scripts (`silo`, `bootstrap.sh`, `build.sh`, `org/build.sh`, `lib/resolve-agent-versions.sh`). Linux distributions ship Bash 4+; on macOS, install it with `brew install bash`.
- **Host utilities:** `git`, `python3`, `curl`, `jq`, and `sqlite3` (for SQLite credential cloning). Building `silo-core` from source also requires the Go toolchain version declared in `core/go.mod`. Release cooldown filtering (`SILOAI_AGENT_COOLDOWN_DAYS`) requires GNU `date -d @<seconds>` or BSD `date -r <seconds>`.
- **Optional (VM runner and disk artifacts, Linux only):** `qemu-system-x86_64` (or `qemu-system-aarch64`), `virtiofsd` for fast host directory sharing, and `guestfs-tools` (`virt-customize`, `virt-make-fs`, `guestfish`) for ext4 golden disks. Layered VM launches need QEMU and Python without `guestfs-tools`. On Debian/Ubuntu: `sudo apt install qemu-system-x86 guestfs-tools virtiofsd`.
- **Optional (multi-arch builds on Linux):** `qemu-user-static` and `binfmt-support`.

## NixOS host

NixOS as a host is supported in maintenance mode (best-effort, covered by `test/41-nixos-host.sh`). Because NixOS keeps almost nothing in `/usr/bin` and provides no `/bin/bash`, declare the host packages in your system configuration (replace `alice` with your username):

```nix
{ pkgs, ... }: {
  virtualisation.podman.enable = true;
  # Pulling distro bases by short name requires one search registry.
  virtualisation.containers.registries.search = [ "docker.io" ];
  users.users.alice = { extraGroups = [ "kvm" ]; autoSubUidGidRange = true; };
  environment.systemPackages = with pkgs; [
    python3
    qemu virtiofsd guestfs-tools  # VM runner and disk artifacts
  ];
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];  # only for arm64 builds on amd64
}
```

On NixOS, the arm64 VM searches `/usr/share` Debian/Fedora paths first for UEFI firmware, then checks `share/qemu` beside the resolved `qemu-system-aarch64` binary (`edk2-aarch64-code.fd` with `edk2-arm-vars.fd` or `edk2-aarch64-vars.fd`). The amd64 VM boots with QEMU's default BIOS.

In-container and in-VM Nix are not supported; install project tools at image build time using `.silo/Containerfile`, `stacks.d/`, or `mise` ([Configuration](configuration.md#project-tools)).

## Build the base image

```bash
./build.sh                  # siloai-debian:latest (default, host architecture)
./build.sh --fedora         # siloai-fedora:latest
./build.sh --tumbleweed     # siloai-tumbleweed:latest
```

This builds a lean public base image containing Claude Code (`claude`), Codex (`codex`), Antigravity (`agy`), Mistral Vibe (`vibe`, `vibe-acp`), and core developer tools (`node`, `uv`, `mise`, `bun`, `aws`, `gh`, `ripgrep`, `neovim`, `shellcheck`). See [Building Images](building-images.md) for multi-arch manifests, organisation layers, shared stacks, and building your own custom layer.

## Install `silo` and aliases

Build `silo-core` (if not using a prebuilt pack) and run the wrapper installer:

```bash
(cd core && go build -mod=vendor -ldflags="-X main.contract=$(cat CONTRACT)" -o ../dist/silo-core .)
cp core/CONTRACT dist/silo-core.contract
./wrappers/install.sh
```

`wrappers/install.sh` installs `silo` and 56 short/long aliases into `~/.local/bin` and seeds `~/.config/siloai/config.toml` from `config/config.toml`. Add `~/.local/bin` to your `PATH` if it is not already present. Re-run `./wrappers/install.sh` if you move your checkout.

## First launch

```bash
cd ~/my-project

sc                     # Claude Code in a container ($PWD mounted rw, separate scoped home)
silo c                 # same command via the silo entrypoint
svmc                   # Claude Code in a throwaway QEMU VM (Linux)
silo x v               # Vibe in the isolated tier (no workspace, no credentials)
silo tw c              # Claude Code on the Tumbleweed image
```

Preview the resolved container or QEMU command without starting anything:

```bash
SILOAI_DRYRUN=1 sc
SILOAI_DRYRUN=1 silo vm c
```

For recurring projects with persistent logins and custom toolchains, create a project configuration (`silo init --register` or `silo init`). See the [Project Homes Runbook](project-homes-runbook.md).

## Alias cheat sheet

Each agent has eight generated aliases covering `{normal | isolated} x {container | vm}` in short (`s<letter>`) and long (`silo-<agent>`) forms.

Short letters: `c` (claude), `x` (codex), `a` (antigravity), `v` (vibe), `va` (vibe-acp), `pi` (pi), `s` (shell).

| Form | Container | Container (isolated) | VM | VM (isolated) |
|---|---|---|---|---|
| Short | `sc` | `xsc` | `svmc` | `xsvmc` |
| Long | `silo-claude` | `silo-iso-claude` | `silo-vm-claude` | `silo-vm-iso-claude` |

In wrappers, Codex uses `x` (`sx`, `svmx`); in the interactive `silo` CLI grammar, Codex is `cx` (`silo cx`, `silo vm cx`).

## Core workflows

`siloai` uses one mechanism — running an agent inside a rootless container or VM — across three primary workflows.

### 1. Daily isolated development

Run an agent against the project in `$PWD` while preserving host-UID file ownership.

- Outside a project tree, the default `scoped` profile mounts `$PWD` read-write and gives the agent a private home under `$XDG_STATE_HOME/siloai/scopes/` with no host `~/.claude`, `~/.codex`, `~/.ssh`, or ambient API keys.
- Inside a configured project (`.silo/` or registered in `~/.config/siloai/projects/`), the `project` profile mounts the project workspace and a persistent `.silo-home/`.

```bash
cd ~/my-project
silo c                 # Claude Code in a container
silo vm c              # Claude Code in a throwaway VM
```

### 2. Ephemeral CI/CD sandbox

The isolated tier (`x` / `iso`) mounts no host directory, forwards no credentials, drops all capabilities, and never persists. Pair it with print mode (`p`) for one-shot automated tasks that return an exit code:

```bash
silo x p claude -- "run the test suite and summarize failures"
```

Isolated containers still have outbound network access by default so agents can reach model APIs. For zero-egress runs inside a project tree, define a variant with `harden: true` and `network: none` ([Security and Tiers](security-and-tiers.md#constrained-networking-on-linux)).

### 3. Non-interactive print mode and agent matrix

By default, `silo <agent>` opens an interactive session. **Print mode** (`silo p` or `SILOAI_PRINT=1`) runs each agent's non-interactive command, prints the answer, and exits with no tmux and no TTY:

| Agent | Print invocation |
|---|---|
| `claude` | `claude --dangerously-skip-permissions -p <prompt>` |
| `codex` | `codex exec --skip-git-repo-check <prompt>` |
| `antigravity` (`agy`) | `agy --dangerously-skip-permissions -p <prompt>` |
| `vibe` | `vibe -p <prompt>` |
| `pi` | `pi -p <prompt>` |
| `vibe-acp` | Not supported (ACP protocol only; print mode exits with an error) |

Override per agent in `config.toml` with `[agent.<name>].print_args`.

```bash
silo p claude -- "reply with exactly: OK"
silo vm p codex -- "reply with exactly: OK"
SILOAI_DRYRUN=1 silo p claude -- "fix the failing test"
```

To run one prompt across multiple agents under identical conditions, use `test/agentic-matrix.sh`:

```bash
test/agentic-matrix.sh --dry                     # preview resolved commands (no API calls)
test/agentic-matrix.sh                           # live run across agents
test/agentic-matrix.sh --vm --agents claude,codex
test/test.sh matrix                              # run as a test phase (--live for API calls)
```

Next: [The `silo` Command](silo.md) · [Configuration](configuration.md) · [Project Homes Runbook](project-homes-runbook.md).
