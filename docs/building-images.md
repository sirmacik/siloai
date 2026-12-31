# Building Images and Architecture

`siloai` builds one root filesystem per distro and architecture, then uses it as an OCI container, a rootfs tarball, or a bootable QEMU VM disk. This guide covers the image architecture, `build.sh`, multistage caching, organisation layers, shared `stacks.d/` stacks, custom layers, and Podman vs. Docker BuildKit behavior.

- [Architecture overview](#architecture-overview)
- [Building the base image (`build.sh`)](#building-the-base-image-buildsh)
- [Multistage layout](#multistage-layout)
- [Organisation layer — `org/build.sh`](#organisation-layer--orgbuildsh)
- [Shared stacks — `stacks.d/<name>.Containerfile`](#shared-stacks--stacksdnamecontainerfile)
- [Building your own custom layer](#building-your-own-custom-layer)
- [Project images](#project-images)
- [Podman and Docker BuildKit](#podman-and-docker-buildkit)
- [Rollback points and cleanup](#rollback-points-and-cleanup)
- [Build cache and in-place upgrades](#build-cache-and-in-place-upgrades)
- [Verifying a build](#verifying-a-build)

## Architecture overview

### One root filesystem, three packagings

```text
Containerfile → OCI image ──┬─→ container        (podman / docker run)
                            ├─→ rootfs tarball   (rootfs.sh)
                            └─→ bootable QCOW2   (bootable.sh → silo-vm.sh)
```

Because all three share the same root filesystem, tools and in-image `upgrade-all` behave identically across containers and VMs.

### Image layers and distros

- **Base (`siloai-<distro>:latest`):** public image for `debian` (default), `fedora`, and `tumbleweed` on `amd64` and `arm64`. Ships Claude Code, Codex, Antigravity (`agy`), Mistral Vibe (`vibe`, `vibe-acp`), and core dev tools (`node`, `uv`, `mise`, `bun`, `aws`, `gh`, `ripgrep`, `neovim`, `shellcheck`).
- **Organisation (`siloai-org-<org>-<distro>:latest`):** public extension layer built `FROM siloai-<distro>:latest` by `org/build.sh` for corporate CA certificates, organisation system packages, and pinned ACP adapters. Selected with `SILOAI_LAYER=org` and `SILOAI_ORG=<org>`.
- **Custom layer (`layer = "custom"`):** optional user-maintained layer built `FROM siloai-<distro>-tools:latest` that adds extra tools or agents while copying the base's core agent stages ([Building your own custom layer](#building-your-own-custom-layer)).
- **Shared stacks (`siloai-stack-<name>:latest`):** heavy reusable toolchains (`stacks.d/<name>.Containerfile`) built lazily by `silo build`.
- **Project images (`silo-<name>-<tree-id>:latest`):** per-project `Containerfile` built `FROM` a base, organisation, custom, or stack image.

One `Containerfile` builds all three distros: only `lib/10-os.sh` differs per distro (`apt` / `dnf` / `zypper`, package names, locale, and symlinking the distro CA bundle to `/etc/ssl/siloai-ca-bundle.crt`). Every subsequent `lib/NN-*.sh` layer and `Containerfile.agents` is distro-neutral.

### Shared scripts and UID mapping

| Path | Role |
|---|---|
| `silo` | Composable CLI front door dispatching to `run.sh` or `silo-vm.sh`. |
| `run.sh` / `silo-vm.sh` | Rootless container runner and QEMU VM launcher. |
| `build.sh` / `org/build.sh` | Base and organisation image builders. |
| `rootfs.sh` / `qcow2.sh` / `bootable.sh` | Rootfs tarball and VM disk artifact builders. |
| `lib/agents.sh` | Single registry of agent names, short letters, default args, and print commands. |
| `lib/common.sh` | Runtime/distro/arch detection, image resolution, config reader, and session/download helpers. |
| `lib/launch.sh` | Shared container/VM launch plan and environment forwarding helpers. |
| `core/` | Vendored Go `silo-core` binary (policy, project homes, snapshots, auth, image context, VM wait). |
| `wrappers/install.sh` | Installs `silo` and generated aliases into `~/.local/bin`. |

Every image defines a generic `dev` user (UID `1000`, `HOME=/home/dev`). `run.sh` maps the caller's UID at runtime (`--userns=keep-id` on Podman, `--user` on Docker) so files created inside the workspace have host ownership regardless of host username or UID.

## Building the base image (`build.sh`)

```bash
./build.sh                                          # siloai-debian:latest (host arch)
./build.sh --fedora                                 # siloai-fedora:latest (or --distro fedora)
./build.sh --tumbleweed                             # siloai-tumbleweed:latest (or --distro tumbleweed)
./build.sh --arch arm64                             # cross-arch build (needs qemu-user-static on amd64)
./build.sh --multiarch                              # local amd64+arm64 manifest (Podman only)
./build.sh --agent-version claude=2.1.329           # pin one agent; resolve others to newest
./build.sh --pull always                            # refresh distro base and agent builder base
./build.sh --no-stable-timestamp                    # use wall-clock timestamps instead of commit times
./build.sh -- --build-arg DISTRO_REFRESH=2026-W48   # refresh the os and tools stages
```

| Flag | Effect |
|---|---|
| `--debian` / `--fedora` / `--tumbleweed` / `--distro <d>` | Selects `DISTRO=<d>` and default `OS_BASE` → `siloai-<d>:latest`. Passthrough `DISTRO` is refused; passthrough `OS_BASE` overrides the default. |
| `--arch host\|amd64\|arm64` | Single-architecture target (`--platform` is always pinned). |
| `--multiarch` | Builds a local `amd64` + `arm64` manifest list (Podman only; Docker refuses because `buildx` requires `--push`). Builds to a temporary tag and promotes only after both platforms succeed. |
| `--agent-version <agent>=<version>` | Pins `claude`, `codex`, or `agy`. Unpinned agents resolve via `lib/resolve-agent-versions.sh` (`SILOAI_AGENT_COOLDOWN_DAYS=N` selects the newest npm release at least `N` days old). |
| `--pull always\|missing\|never\|newer` | Pull policy for the `tools` stage (distro base). Agent stages always use `missing` for their digest-pinned Debian builder; the final stage uses `never`. |
| `--no-stable-timestamp` | Disables deterministic commit-time layer timestamps (`SILOAI_STABLE_TIMESTAMP=0` does the same; `SILOAI_BUILD_EPOCH` and `SILOAI_AGENTS_BUILD_EPOCH` set exact epochs). |
| `-- …` | Extra flags passed to the builder. `--tag`/`-t`, `--manifest`, `--output`/`-o`, `--push`, `--cache-to`, short-flag clusters containing `t` or `o`, `--target`, and `--iidfile` are refused (`exit 2`). Passthrough `--build-arg <AGENT>_VERSION=…` overrides `--agent-version`. |

## Multistage layout

Stages are split across two files so distro-neutral agents are built once and reused across Debian, Fedora, and Tumbleweed:

```text
Containerfile.agents
  agent-build    FROM ${AGENT_BUILD_BASE}  Debian trixie-slim pinned by digest + Node 24
    agent-claude   ARG CLAUDE_VERSION   npm install -g @anthropic-ai/claude-code@<v> -> /opt/npm-global
    agent-codex    ARG CODEX_VERSION    npm install -g @openai/codex@<v>             -> /opt/npm-global
    agent-agy      ARG AGY_VERSION      release manifest (version + SHA-512 checked) -> /out/agy

Containerfile
  claude-src, codex-src, agy-src   FROM ${CLAUDE_IMAGE} … (global-ARG stage aliases)
  os             FROM ${OS_BASE}   lib/10-os.sh <distro>: packages + distro upgrade + dev user
  tools          FROM os           uv, mise, bun, awscli, rootfs/, vibe, pyc-hash, lib/ bake, finalize
  siloai         FROM tools        COPY --from=<agent>-src --chown=dev:dev (one layer per agent) + labels
```

| Change | What rebuilds |
|---|---|
| One agent version bump | Only that agent stage and the final `COPY` layer; other layers stay cached. |
| `DISTRO_REFRESH` or new `OS_BASE` digest | `os`, `tools`, and final stages; agent stages are reused. |
| `lib/` helper script change | Only the `lib/` bake and finalize layers at the end of `tools`. |
| Unchanged inputs | Full cache hit; identical image IDs. |

Key build invariants:

- **Agent stage reuse:** `build.sh` labels each built agent stage with `io.siloai.agent-inputs=<sha256>` covering `Containerfile.agents`, installer scripts, version, platform, timestamp, and relevant overrides. Matching stage tags are reused across distros without rebuilding. Set `SILOAI_REBUILD_AGENTS=1` or pass `--no-cache` to force a rebuild.
- **Dependency cooldown:** `Containerfile.agents` sets `NPM_CONFIG_MIN_RELEASE_AGE` (`NPM_MIN_RELEASE_AGE`, default `7` days) for transitive npm dependencies, while `uv` installs use `--exclude-newer P7D` (`SILOAI_UV_MIN_RELEASE_AGE_DAYS`) and `--no-build` (wheels only).
- **Atomic stage promotion:** every stage builds untagged (`--iidfile`) or under a temporary tag (`:building-<pid>-<n>-…`) and promotes `siloai-<d>-tools:latest`, `siloai-agent-build:latest`, and `siloai-agent-<agent>:<version>` only after the final image succeeds. Final images record each stage ID in `io.siloai.stage.<stage>` and `io.siloai.no-nix=adr-012`.
- **Checked-hash Python bytecode:** `lib/90-pyc-hash.sh` rewrites existing `.pyc` files as checked-hash bytecode so deterministic layer timestamps do not cause Python to treat stdlib `.pyc` files as stale on every startup.
- **Exact OS tracking:** `io.siloai.os-base` and `io.siloai.distro-refresh` are labelled after `os` stage `RUN` steps so Podman never serves stale cached labels when build args change.

## Organisation layer — `org/build.sh`

Build a reusable organisation layer (`siloai-org-<org>-<distro>:latest`) `FROM siloai-<distro>:latest` using a directory from your organisation's configuration repository:

```bash
org/build.sh --org acme --distro debian --from ~/dotfiles-acme/siloai-org
org/build.sh --org acme --dry-run
```

| Input | Effect |
|---|---|
| `--org <name>` | Required (`^[a-z][a-z0-9-]{1,30}$`, not a distro name). Produces `siloai-org-<name>-<distro>:latest`. |
| `--distro <d>` | Base distro (defaults to `SILOAI_DISTRO`, `[defaults].distro`, then `debian`). |
| `--from <dir>/ca/*.crt` | PEM root certificates (no private keys) installed into the distro trust store (`SSL_CERT_FILE`) and `/etc/siloai-org-ca.pem` (`NODE_EXTRA_CA_CERTS`). |
| `--from <dir>/packages.<d>.txt` | Validated package names (comments with `#`; shell syntax, flags, and paths are refused), staged as `org/packages.txt` and installed by `org/install.sh`. |

The organisation image also builds pinned ACP adapters (`claude-agent-acp`, `codex-acp`, `pi-acp` on `siloai-agent-build:latest`) and the compatibility `npx` shim. Only validated certificates and package lists enter the build context, which passes the same credential/token scanner as `silo build`. The tag promotes only after `io.siloai.org`, `io.siloai.distro`, and `/etc/os-release` match.

Never put credentials, agent configuration, or personal dotfiles in an organisation image; distribute agent instructions/skills at runtime through `silo home sync`. Select the layer with `[defaults] layer = "org"` and `org = "<name>"` (or `SILOAI_LAYER=org` and `SILOAI_ORG=<name>`).

## Shared stacks — `stacks.d/<name>.Containerfile`

Place heavy toolchains shared across multiple projects (such as Chromium or TeX Live) into a stack image rather than repeating them in every project `Containerfile`. Reference it in a project's last `FROM` (directly or via `ARG BASE_IMAGE=siloai-stack-<name>:latest`), and `silo build` builds `siloai-stack-<name>:latest` automatically.

**Lookup order (first match wins, Stow symlinks resolved):**

1. `~/.config/silo/stacks.d/<name>.Containerfile`
2. `$SILOAI_STACKS_DIR/<name>.Containerfile` (when `SILOAI_STACKS_DIR` is set)
3. Superproject `stacks.d/` (beside `src/siloai`), then this repository's [`stacks.d/`](../stacks.d/README.md)

Stack rules:

- **Names:** `[a-z0-9][a-z0-9_.-]*`.
- **Freshness:** stacks carry `io.siloai.stack.hash` (file SHA-256), `io.siloai.stack.parent` (final stage parent image ID), and `io.siloai.stack.inputs` (digest of all external `FROM` image IDs). `silo build` skips unchanged stacks and rebuilds automatically when the file or any parent/input image changes (`--no-cache` applies to the project build only). Built under a temporary tag and promoted only after `/etc/os-release`, labels, and input digests match.
- **Chains:** a stack may `FROM` or `COPY --from` another stack up to depth 8; cycles and deeper chains fail before any build runs. Run `silo build --context-only` to inspect resolved stacks without building.
- **Self-contained context:** stacks build with an empty context and cannot `COPY` host files. `silo build` passes `SILO_DISTRO` (and `BASE_IMAGE` if declared) and enforces the same distro checks as project bases.
- Shipped stacks in [`stacks.d/`](../stacks.d/README.md) (such as `chromium`) build only from public base images and ship in every pack.

## Building your own custom layer

Use [`examples/siloai-custom-example/`](../examples/siloai-custom-example/README.md) as a starter template to maintain a custom layer in your own repository. It implements the public custom-layer build contract that `silo` expects across Debian, Fedora, and openSUSE Tumbleweed:

- **Single `Containerfile.custom` across distros:** `build.sh --distro <d>` passes `--build-arg DISTRO=<d>` and builds `FROM siloai-<d>-tools:latest` (the base's tools stage). Passthrough `DISTRO` overrides, core-agent overrides, and output/tag flags (`-t`, `--tag`, `--output`, `--push`, `--target`, `--iidfile`) are refused.
- **Core agent stage verification:** reads the base image's `io.siloai.agent.<agent>.version` and `io.siloai.stage.<stage>` labels, copies those exact stage images into the final stage, and refuses any stage tag whose image ID does not match the base's labels (re-checked after the build before promotion).
- **Distro-label and promotion gate:** labels the image `io.siloai.distro=<d>` (which `silo build` checks against `silo.yaml` `distro:`), builds under a temporary tag, and promotes the final `<distro>` tag only after both `io.siloai.distro` and `/etc/os-release` match `--distro`.
- **Example structure and selection:** adds custom packages/tools (`lib/60-example-tools.sh`), an extra agent stage (`lib/70-example-agent.sh`), and `wrappers/install.sh`, integrating with `[defaults] layer = "custom"`. For backwards compatibility on Debian only, `siloai_image` (`lib/common.sh`) falls back to an unsuffixed Debian custom tag if the `-debian` tag is absent; Fedora and Tumbleweed never fall back, and the public example tags only the `-<distro>` form.

`test/58-custom-example.sh` verifies this contract offline across all three distros.

## Project images

`silo build` builds `silo-<name>-<tree-id>:latest` from the project's `Containerfile` (`FROM ${BASE_IMAGE}` by default, set by `silo init` according to `SILOAI_LAYER` / `[defaults].layer`), passes `SILO_DISTRO` from `silo.yaml` `distro:`, verifies `/etc/os-release` under a temporary tag before promoting, and checks all context files for leaked credentials. See [Configuration](configuration.md#project-images).

## Podman and Docker BuildKit

`build.sh`, `org/build.sh`, `silo build`, and `silo browser build` work on both Podman (Buildah) and Docker BuildKit (`SILOAI_RUNTIME=docker`):

| Behavior | Podman | Docker BuildKit | How scripts handle it |
|---|---|---|---|
| Stage `COPY --from` | Supports `${ARG}` | Rejects variable expansion in `--from` | Uses global `ARG` + `FROM ${ARG} AS alias` + `COPY --from=alias`. |
| Stable timestamps | `--timestamp=<epoch>` (files and image) | `--build-arg SOURCE_DATE_EPOCH=<epoch>` (image/history) | Passes `--timestamp` on Podman, `SOURCE_DATE_EPOCH` on Docker. |
| Pull policy | `--pull=always\|missing\|never\|newer` | Boolean `--pull` switch | Maps `always`/`newer` to `--pull`; omits flag for `missing`/`never`. |
| Builder driver | Local Buildah store | Buildx builder must use `docker` driver | Refuses other drivers (exit `2`); use `SILOAI_DOCKER_BUILDER=<name>`. |
| Stage IDs | `--iidfile` (`sha256:<id>`) | `--iidfile` | Strips `sha256:` prefix. |
| Cache mounts | `RUN --mount=type=cache,sharing=locked` | Supported | Used on both. |
| Rebuild ledgers | `--> <12 hex>` commit lines | No commit lines | Automated cleanup ledgers are Podman-only. |

### Checklist for macOS (Docker Desktop, arm64)

Run inside `src/siloai` with `SILOAI_RUNTIME=docker` and Bash 4+ first on `PATH`:

1. `SILOAI_RUNTIME=docker ./build.sh --distro debian --arch arm64` exits `0` and prints `[build] stage siloai-agent-claude:<v> <id>` for every stage.
2. `docker run --rm siloai-debian:latest bash -lc 'claude --version; codex --version; agy --version; vibe --version'` matches `docker image inspect --format '{{json .Config.Labels}}' siloai-debian:latest`.
3. Re-running step 1 unchanged hits cache on every step with the same image ID.
4. Re-running step 1 with `--agent-version claude=<other-version>` rebuilds only `agent-claude` and the final `COPY` layer.
5. `docker build -f Containerfile.agents --target agent-claude --build-arg CLAUDE_VERSION=<v> .` skips unused stages, and a subsequent `./build.sh --distro tumbleweed --arch arm64` reuses all agent stages.
6. Record `docker buildx version` and note any `SOURCE_DATE_EPOCH`, `--pull`, or heredoc warnings.
7. Confirm `bash --version` is 4+ and `lib/resolve-agent-versions.sh --cooldown-days 7 claude codex agy` prints three `<agent>=<version>` lines.
8. Confirm `docker run --rm --user dev siloai-debian:latest python3 -v -c 'import json, email.mime.text' 2>&1 | grep -c 'bytecode is stale'` prints `0`.

## Rollback points and cleanup

When using automated rebuilds (such as `ci/rebuild-images.sh` in a superproject), previous published tags are retained as `<name>:prev-YYYYMMDD-HHMMSS` (UTC, keeping `SILOAI_REBUILD_ROLLBACK_KEEP`, default `2`) and superseded untagged images recorded in the build ledger are removed with `rmi --no-prune`. Failed runs delete nothing, and global `image prune` is never used.

List and roll back manually on Podman:

```bash
podman images --filter 'reference=localhost/siloai-*:prev-*' --filter 'reference=localhost/silo-*:prev-*'
podman tag localhost/siloai-debian:prev-20261119-151700 localhost/siloai-debian:latest
```

To preserve an image beyond rollback retention, assign a custom tag such as `:keep-good`.

## Build cache and in-place upgrades

- **Cache mounts:** `--mount=type=cache` caches `apt`/`dnf`/`zypper` packages, `/root/.npm`, `/root/.cache/uv`, and `/opt/dl` (SHA-256-keyed release archives) outside the final image.
- **In-place upgrades (`upgrade-all`):** update a long-running container or VM without rebuilding:
  ```bash
  silo s -- -c upgrade-all
  ```
  Runs the distro package upgrade first (`apt-get upgrade`, `dnf upgrade`, or `zypper dup`), followed by npm agents, `uv` tools, and Antigravity. Any package-phase failure halts later phases.

## Verifying a build

```bash
podman run --rm siloai-debian:latest bash -lc 'node --version; command -v claude codex agy vibe mise uv'
podman run --rm siloai-tumbleweed:latest bash -lc '. /etc/os-release; echo "$ID"; command -v claude codex agy vibe upgrade-all'
./test/test.sh quick
```
