# Security and Tiers

`siloai` uses the rootless container or throwaway QEMU VM boundary as its isolation perimeter, combined with strict controls on mounted paths, host credentials, environment variables, runtime flags, and network access.

- [Threat model and scope](#threat-model-and-scope)
- [Tiers and data profiles](#tiers-and-data-profiles)
- [Isolated tier](#isolated-tier)
- [Runtime host defaults (Podman)](#runtime-host-defaults-podman)
- [Environment passthrough and secret redaction](#environment-passthrough-and-secret-redaction)
- [Scoped data profile](#scoped-data-profile)
- [Project homes](#project-homes)
- [Trusted policy, configuration, and MCP](#trusted-policy-configuration-and-mcp)
- [Opt-in runtime hardening on Linux](#opt-in-runtime-hardening-on-linux)
- [Constrained networking on Linux](#constrained-networking-on-linux)
- [Workspace snapshots and reviewed results](#workspace-snapshots-and-reviewed-results)
- [Safe diagnostics and opt-in scanning](#safe-diagnostics-and-opt-in-scanning)

## Threat model and scope

- **The container or VM is the sandbox.** In the normal tier, agents run with autonomous permissions (`--dangerously-skip-permissions` for Claude Code), a writable workspace, and outbound network access by default. A prompt-injected or buggy agent can modify or exfiltrate anything inside its mounted workspace and home. Never run untrusted prompts against live sensitive repositories in open-network normal mode.
- **No ambient host credentials by default.** In the default `scoped` and `project` profiles, host `~/.ssh`, `~/.aws`, `~/.azure`, `~/.gnupg`, `~/.config/gh`, and global agent homes are never mounted, and ambient shell tokens are not forwarded. Only explicitly granted variables or logins created inside the silo are reachable.
- **Use the isolated tier (`silo x`) for clean-room runs.** It mounts nothing, forwards no secrets, drops all capabilities, and never persists. Network access remains enabled so the agent can reach its model API; for zero-egress execution, use a Linux variant with `harden: true` and `network: none`.
- **Secrets stay off `argv` and logs.** Granted variables pass to containers by name (`-e VAR`) and to VMs in a `0600` file over `scp`. `SILOAI_DRYRUN=1` and `SILOAI_DEBUG=1` redact secret values and never enable `set -x`.
- **Platform notes:** Windows is not supported (the 9p VM share is kept only for forward compatibility). macOS supports Docker Desktop and `podman machine` without Linux runtime hardening or `network: gateway` ([macOS](macos.md)); Apple `container` is refused.

## Tiers and data profiles

In the **normal** tier, mounted state depends on the active data profile:

| Profile | When active | Workspace | Home (`/home/dev`) | Host credentials |
|---|---|---|---|---|
| `project` | Inside an in-tree `.silo/` or registered project | Project workspace (or snapshot) | `.silo-home/` (or `per-agent` / `isolated` / `none`) | Explicit grants only (`data_env`, `data_env_file`, `data_keyring`, `data_gh`), filterable per variant |
| `scoped` | Default outside a project tree | `$PWD` (refuses `$HOME` and `/`) | Per-(project, agent, identity) dir under `$XDG_STATE_HOME/siloai/scopes/` | Explicit grants only |
| `legacy` *(deprecated)* | Explicit opt-in (`SILOAI_DATA_PROFILE=legacy` or `data_profile = "legacy"`) | `$PWD` | Host agent dirs, caches, and `:ro` creds (`.ssh`, `.aws`, `.azure`, `.config/gh`, `.gitconfig`; `.gnupg` never mounted; `~/.rulesync` never mounted) | Legacy allowlist, `SILOAI_ENV`, live `gh` token; tune cred mounts with `mount_creds = ro\|rw\|none` |

## Isolated tier

Selected with `silo x` / `silo iso` or `xs*` wrappers:

- Mounts no workspace, no host config, and no credentials (working directory `/home/dev`).
- Runs with `--cap-drop=ALL` and `--security-opt=no-new-privileges`.
- Forwards no environment variables, `data_env_file`, `data_keyring`, or `gh` tokens.
- Ignores project trees and variants; never persists.
- Keeps outbound networking enabled so an interactive login inside the ephemeral container can reach model APIs.

## Runtime host defaults (Podman)

Host `containers.conf` (`env_host = true`) and `mounts.conf` entries can silently inject host environment variables or secret mounts (which `podman inspect` does not list) into every container. `silo` overrides these defaults by profile:

| Data profile | Local Podman | Remote Podman (`podman machine`) |
|---|---|---|
| `scoped` (normal or isolated) | Passes `--env-host=false` and global `--default-mounts-file=/dev/null` | Omits flags; inspects machine `containers.conf` and `mounts.conf` via `podman machine ssh` and exits `2` if host env or mounts are configured |
| `project` | Same as `scoped` | Same as `scoped` |
| `legacy` *(deprecated)* | Host Podman defaults apply | No machine check |

Docker has no `env_host` or `mounts.conf` equivalent. Podman's `*_proxy` forwarding and `containers.conf` `env` entries remain active on agent containers (a proxy URL containing credentials reaches the agent).

## Environment passthrough and secret redaction

- **`scoped` and `project`:** forward only explicitly granted variable names (`data_env`, `data_env_file`, `data_keyring`) and `GH_TOKEN` when `data_gh = true`. Reserved names (`HOME`, `XDG_*`, `LLM_USER_PATH`, `SILOAI_*`, loader/shell injection variables) are rejected. A `data_env_file` must be a caller-owned `0600` regular file (no final symlink) outside the workspace.
- **`legacy`:** forwards the provider allowlist (`ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_CUSTOM_HEADERS`, `ANTHROPIC_API_KEY`, `OPENAI_BASE_URL`, `OPENAI_API_KEY`, `GOOGLE_GENAI_BASE_URL`, `GEMINI_API_KEY`, `CS_AI_API_KEY`, `NPM_TOKEN`), extra names in `SILOAI_ENV`, and the live `gh` token.
- **Localhost rewriting:** any forwarded `*_URL` pointing at `localhost` or `127.0.0.1` has its host component rewritten to `host.containers.internal` (Podman), `host.docker.internal` (Docker), or `10.0.2.2` (VM), leaving path substrings untouched.
- **Redaction:** values are passed via `-e NAME` (containers) or a `0600` file over `scp` (VMs), never on `podman`, `qemu`, or `ssh` command lines. `SILOAI_DRYRUN=1` and `SILOAI_DEBUG=1` redact any `NAME=value` secrets.

## Scoped data profile

Outside a project tree, `silo` isolates each `(canonical project, canonical agent, data_identity)` tuple into `$XDG_STATE_HOME/siloai/scopes/` (with private `0700` ownership checks and no symlink traversal). Legacy host agent directories (`.claude`, `.codex`, `.gemini`, `.vibe`, `.pi/agent`) are never copied automatically.

- Inspect paths with `silo data <agent>`.
- Import one vetted regular file read-only into a container's scoped config store with `silo data <agent> import <source-file> <home-relative-target>`. Credential/history targets, symlinks, and overlapping targets are refused. Importing `.gitconfig` or `.config/git/config` copies only directly declared `user.name` and `user.email` (stripping includes, hooks, aliases, credential helpers, and signing commands).
- Scoped VM launches start from a bounded snapshot of the scoped home (rejecting links/special files, capping at 16 MiB per file / 256 MiB total / 10,000 entries) and do not write guest changes back to the host home. VMs refuse scopes with read-only config imports because guest `chmod` cannot enforce immutability against guest root.
- Removing a `data_env` grant does not delete credentials saved inside a scope by an earlier run; switch `data_identity` for a clean scope and revoke provider tokens if needed.

## Project homes

### Trust boundaries

- **`.silo/` (or `~/.config/siloai/projects/<name>/`) is never mounted.** An agent cannot modify its `silo.yaml`, `Containerfile`, build context, or `silo home sync` manifests.
- **Refusals:** launches fail closed if the workspace equals, contains, or lies inside `.silo/`, `.silo-home/`, or `.silo-homes/`, contains `$HOME`, shadows `/home/dev`, or lies inside a private host directory; if `.silo/` or a home is a symlink or group/world-writable; or if a tree root lies inside another tree's `.silo*` directories.
- **Controlled imports:** `silo home sync` runs manually only and enforces `snapshot.roots`, single-hard-link regular files, and a credential/database deny-list (`keys.json`, `auth.json`, `credentials.json`, `.credentials.json`, `logs.db`, `embeddings.db`, and all overlay deny-list paths). Ancestor `.silo-home/` overlays copy only missing regular files, never follow symlinks, and enforce the same deny-list (`inherit: false` disables overlays). Note that deny-lists match paths and filenames; a secret placed inside an innocently named file under an approved root is not automatically detected.
- **Shared vs. separated logins:** in the default `home_mode: shared`, every agent in the project mounts the same `.silo-home/` and can read every login stored there. Use `home_mode: per-agent`, a variant with `home: isolated`, or an ephemeral `home: none` tmpfs to separate agent credentials. Variants can only tighten the project default.
- **No in-container Nix:** images carry no Nix binary or `/etc/nix` (`io.siloai.no-nix=adr-012`), launches mount no `/nix` store, and workspace `flake.nix` files are never evaluated.

### Image supply chain and browser sidecar

- **Build hardening:** base installers (`uv`, `bun`, `mise`) verify pinned per-architecture SHA-256 checksums, `awscli` verifies its GPG signature, `agy` verifies its manifest SHA-512, npm dependencies apply `NPM_MIN_RELEASE_AGE` (7 days default), and `uv` uses `--exclude-newer P7D --no-build`. `silo build` strips credential-like environment variables, builds local Podman contexts with `--default-mounts-file=/dev/null --pull=never`, rejects credential filenames and token patterns, and requires a clean Git checkout for `build.pi_acp_harness`.
- **Browser sidecar (`browser: true`):** runs non-root with `--read-only`, `--cap-drop=ALL`, `no-new-privileges`, `--init`, 1 GB `/tmp`, 1024 PIDs, 2 GB memory, `--http-proxy=false`, `--env-host=false`, `--unsetenv-all`, `--default-mounts-file=/dev/null`, only its tree-labelled `/data` volume, and its own tree-labelled network. Agents join by validated container ID (`--network=container:<id>`), and launches refuse `browser: true` with `network: none`, `network: gateway`, or `home: none`. (Podman has no atomic check-and-join between final inspect and container start; a container replaced with a mismatched spec is caught on every launch, and a deleted container fails startup.)

### Residual risks

- With default `network: open` and a live writable workspace, an agent can modify or exfiltrate workspace and home files, including rewriting `~/.local/bin` inside its own home (which precedes image binaries on `PATH`).
- There is no credential broker; agents hold their granted or in-silo tokens directly inside the container/VM.
- There is no general egress allowlist; `network: gateway` is the constrained service-transport path.

## Trusted policy, configuration, and MCP

- Scoped launches read policy only from host-owned `SILOAI_CONFIG` / XDG config outside the writable project, refusing symlinks/hardlinks to untrusted locations and group/world-writable files (`chmod 600`).
- **Launch-time input scan:** before mounting a workspace or scoped home, `silo` inspects every entry of the project for existing Unix sockets, named pipes (FIFOs), device nodes, and private browser profiles (identified by corroborating credential/cookie/history files or Chromium `Local State` beside `Default`/`Profile N`, so benign packages like `node_modules/@sparticuz/chromium` are not falsely flagged). In a home directory (not the workspace), package caches (`.cache`, `.npm/_cacache`, `.npm/_npx`, `.npm/_logs`, `.local/share/uv`, `.local/share/pnpm`, `.bun/install/cache`, `.cargo/registry`, `.cargo/git`, `go/pkg/mod`) are scanned separately: on containers, any cache containing a forbidden entry or exceeding 1,000,000 entries is shadowed with an empty `tmpfs` (`siloai: trusted inputs: hiding ~/<path> from the agent`); live-shared VM homes refuse instead, while scoped VM snapshots provide those cache directories empty.
- Forwarding host IPC selector variables (`SSH_AUTH_SOCK`, `DBUS_SESSION_BUS_ADDRESS`, `DOCKER_HOST`) via `data_env` is refused.
- Repository files like `.mcp.json`, `.envrc`, `.dir-locals.el`, Git hooks, and editor tasks are untrusted inputs once executed by a tool. Launch-time scanning never executes them and cannot prevent race conditions on a live writable workspace — use `workspace: snapshot` for untrusted code.

## Opt-in runtime hardening on Linux

Enable hardening in `scoped` mode via `data_harden = true` (`SILOAI_DATA_HARDEN=true`, optionally `data_require = "runtime-hardening"`) or per variant in `silo.yaml` via `harden: true`. Hardening is Linux-only and ignored in `legacy` mode.

- **Podman:** requires an unprivileged launcher, rootless daemon, and cgroup v2. Enforces `--read-only` root, `--cap-drop=ALL`, `no-new-privileges`, 256 PIDs, 4 GiB memory, 2 CPUs, and `nosuid,nodev,noexec` tmpfs mounts on `/tmp` (256 MiB) and `/run` (64 MiB). Removes `label=disable` and refuses live project mounts under enforcing SELinux rather than relabelling host paths.
- **Docker:** requires rootless Docker with cgroup v2, systemd, and memory, PID, and CFS quota/period support; missing or unknown capabilities fail closed.
- **QEMU VM:** creates a separate per-launch `silo-control` SSH account with fresh pinned client/server keys outside the workspace and agent home, strips `dev` of `sudo` and supplementary groups, disables user SSH rc/env, runs host SSH/scp with `-F /dev/null` (no multiplexing, X11, or agent forwarding), drops privileges into `dev` via `setpriv` with `no-new-privileges`, no capabilities, 256-process limit, and 1 GiB per-file limit. QEMU runs with no user config, no implicit devices, and seccomp filtering; `virtiofsd` requires its namespace sandbox (9p fallback is refused).

Verify with `python3 test/security-hardening.py --live` and `python3 test/security-vm.py --harden`.

## Constrained networking on Linux

Requires `harden: true` (or `data_harden = true` in `scoped` mode). Set `network: none` (`data_network = "none"`) for no outbound network, or `network: gateway` (`data_network = "gateway"`) with a host Unix socket (`SILOAI_GATEWAY_SOCKET` or `data_gateway_socket`). Required capabilities: `enforced-egress` and (for gateway) `service-transport`. Isolated mode never mounts a gateway socket.

- **Containers (Podman / Docker):** run with `--network=none` (loopback only). In `gateway` mode, only the validated caller-owned Unix socket (outside workspace/home, private parent permissions) and a bounded Python relay exposing `127.0.0.1:18080` are mounted (max 16 concurrent connections, bounded buffers, idle/send/total timeouts). Missing or dead sockets refuse startup; relay loss never re-enables ordinary networking.
- **QEMU VMs:** run with `restrict=on` user networking and expose the host Unix socket via an explicit pinned `ssh -R` loopback forward (no dynamic SOCKS forwarding; cleaned up with the VM).

Workloads cannot resolve external DNS or reach host, LAN, link-local, or internet IPs directly. Note that the relay/forward is transport only: the upstream host service/broker must authorize every request, path, redirect, and quota. Verify with `python3 test/security-network.py --live` and `python3 test/security-vm.py --gateway`.

## Workspace snapshots and reviewed results

`silo-core workspace` and `silo-core project_snapshot` isolate untrusted edits from the live repository ([Configuration](configuration.md#workspace-snapshots-workspace-snapshot)):

- **Selection:** copies tracked, staged, and untracked files (including ignored files) byte-for-byte with executable bits preserved, excluding `.git`, `.env*`, PEM/key bundles, credential JSON, `.ssh`, `.aws`, `.azure`, `.gnupg`, `.config`, `.local`, agent directories, `.gitconfig`, `.gitattributes`, `.gitmodules`, `.envrc`, `.dir-locals.el`, `.npmrc`, `.pypirc`, `.yarnrc*`, MCP/editor directories, `AGENTS.md`, `CLAUDE.md`, browser profiles, and empty directories. Submodules, nested Git repositories, and unresolved merge conflicts are refused unless excluded via `workspace_exclude` / `--exclude`.
- **Bounds and safety:** rejects symlinks, hard-linked files, sockets, FIFOs, devices, and setuid/setgid bits; caps at 16 MiB per file, 256 MiB total, and 10,000 entries per tree. Uses `O_NOFOLLOW` directory descriptors and re-checks files, timestamps, and Git metadata (`git >= 2.45` with `--no-lazy-fetch`, isolated `HOME`, hooks/fsmonitor disabled) before publication.
- **Untrusted result import:** accepts a directory or uncompressed/gzip USTAR tar archive (rejecting traversal paths, links, special files, PAX/sparse extensions, and expansion bombs without `tar extract` or kernel mounts). Produces a separate three-way review tree (`report.json` + `review/guest-conflicts/` for whole-file host/guest conflicts) under an exclusive `flock` without ever mutating the live repository.

Direct CLI usage:

```bash
install -d -m 700 "$HOME/.local/state/siloai/workspace-reviews"
dist/silo-core workspace create --project "$PWD" \
  --destination "$HOME/.local/state/siloai/workspace-reviews/example" --exclude 'customer-private'
dist/silo-core workspace import \
  --snapshot "$HOME/.local/state/siloai/workspace-reviews/example" \
  --guest "$HOME/.local/state/siloai/workspace-reviews/example/workspace" \
  --project "$PWD" --destination "$HOME/.local/state/siloai/workspace-reviews/example-review"
```

Verify with `python3 -I test/security-workspace.py -v` and `test/42-project-snapshot.sh`.

## Safe diagnostics and opt-in scanning

`silo-core diagnostics` emits sanitized protection reports and performs explicit secret-pattern scans without mutating policy or writing persistent logs:

```bash
silo diagnostics claude                  # sanitized siloai.diagnostics.v1 JSON for resolved policy
silo diagnostics claude vm
silo scan --stdin < request.txt          # explicit stdin scan (max 4 MiB)
silo scan --root /path/to/staged-output  # explicit tree scan (O_NOFOLLOW, max 4 MiB / 256 files)
```

- **Protection reports** include only known runtime/profile enums, scope/policy fingerprints, grant counts, and capability states (`configured`, `required`, and `runtime_evidence`, which defaults to `unverified`). Host paths, image names, agent/identity names, and environment names/values are omitted.
- **Opt-in scanning** checks three heuristic rules (private-key headers, common credential assignments, `Authorization: Bearer` headers) and returns counts only — never matched text, filenames, or hashes. Budgets: 4 MiB total, 256 KiB per file, 256 files, 2,048 directory entries, depth 16.
- **Exit codes:** `0` (no matches in covered input), `1` (pattern detected), `2` (invalid input/error), `3` (incomplete coverage — takes precedence over `1`). No matches does not prove absence of secrets (encoded or novel tokens evade heuristics).

Verify with `python3 -I test/security-diagnostics.py`.
