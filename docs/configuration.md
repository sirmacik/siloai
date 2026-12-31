# Configuration

`siloai` combines a host-owned TOML configuration file (`config.toml`), `SILOAI_*` environment variables, and per-project YAML (`silo.yaml`). For step-by-step setup workflows, see the [Project Homes Runbook](project-homes-runbook.md). For threat boundaries, see [Security and Tiers](security-and-tiers.md).

- [Precedence](#precedence)
- [`config.toml`](#configtoml)
- [Environment variables](#environment-variables)
- [Image resolution](#image-resolution)
- [llm files and credential policy](#llm-files-and-credential-policy)
- [Scoped data policy](#scoped-data-policy)
- [Project homes](#project-homes)
- [Registered projects](#registered-projects)
- [Zero-config launches and `.nosilo`](#zero-config-launches-and-nosilo)
- [On-demand auth cloning and login management (`silo auth`)](#on-demand-auth-cloning-and-login-management-silo-auth)
- [`silo.yaml` v1](#siloyaml-v1)
- [Home modes and variants](#home-modes-and-variants)
- [Workspace snapshots (`workspace: snapshot`)](#workspace-snapshots-workspace-snapshot)
- [Project tools](#project-tools)
- [Snapshot (`silo home sync`)](#snapshot-silo-home-sync)
- [Project images](#project-images)
- [Browser sidecar](#browser-sidecar)

## Precedence

Settings resolve from highest to lowest priority:

1. **Environment variables** (`SILOAI_IMAGE`, `SILOAI_VM_MEM`, etc.)
2. **Explicit CLI token or flag** (`vm`, `x`, `fed`, `@variant`, etc.)
3. **`[agent.<name>]`** in `config.toml`
4. **`[defaults]`** in `config.toml`
5. **Built-in defaults**

## `config.toml`

Default path: `${XDG_CONFIG_HOME:-~/.config}/siloai/config.toml` (override with `SILOAI_CONFIG`). `wrappers/install.sh` seeds it from `config/config.toml` with every key commented at its built-in default. Run `silo config` to print the resolved path.

```toml
[defaults]
# layer             = "base"      # base | org | custom (mirrors SILOAI_LAYER)
# org               = ""          # organisation name for layer = "org" (mirrors SILOAI_ORG)
# container_runtime = ""          # podman | docker (else first installed; mirrors SILOAI_RUNTIME)
# image             = ""          # exact image ref (mirrors SILOAI_IMAGE; overrides layer/distro)
# distro            = "debian"    # debian | fedora | tumbleweed
# runtime           = "container" # container | vm
# tier              = "normal"    # normal | isolated
# persist           = "smart"     # smart | always | never (legacy profile only)
# vm_mem            = 8192        # MiB for QEMU VMs
# vm_cpus           = 2
# data_profile      = "scoped"    # scoped (default outside projects) | legacy (deprecated)
# data_env          = ""          # space-separated env var names to grant
# data_env_file     = ""          # path to a 0600 KEY=VALUE secrets file
# data_keyring      = ""          # space- or ;-separated VAR=attr:val,attr:val secret-tool lookups
# data_gh           = false       # true grants host gh token
# data_identity     = "default"   # scope identity label
# data_harden       = false       # Linux opt-in hardening (scoped mode)
# data_network      = "open"      # open | none | gateway (scoped mode)
# data_gateway_socket = ""        # host Unix socket for network = "gateway"
# llm_roots         = ["~/dotfiles-common", "~/my-dotfiles"] # approved symlink roots for ~/.config/llm (see below)

[podman]
# args = ""                       # extra podman run flags (legacy profile only; ignored in project mode, refused in scoped mode)

[qemu]
# args = ""                       # extra QEMU flags (legacy profile only)

[agent.claude]
# args        = "--dangerously-skip-permissions"  # REPLACES default agent args
# podman_args = ""                                # ADDS per-agent podman flags (legacy only)
# qemu_args   = ""                                # ADDS per-agent QEMU flags (legacy only)
# distro      = "fedora"                          # pin this agent to a distro
# persist     = "always"                          # pin session policy
# print_args  = ""                                # override non-interactive print invocation
```

`[agent.<name>].args` replaces the agent's built-in default arguments; `podman_args` and `qemu_args` append flags. In `scoped` and `project` profiles, `config.toml` must be caller-owned, not group- or world-writable, and outside the workspace. A symlinked `config.toml` (such as a GNU Stow link) is allowed when both link and target lie outside the workspace and the target is a caller-owned regular file with one hard link.

## Environment variables

| Variable | Effect |
|---|---|
| `SILOAI_IMAGE` | Exact image reference; overrides layer, distro, and `silo.yaml` `image:`. |
| `SILOAI_LAYER` | `base` (default), `org`, or `custom`. |
| `SILOAI_ORG` | Organisation name for `layer = "org"` (`^[a-z][a-z0-9-]{1,30}$`, not a distro name). |
| `SILOAI_DISTRO` | `debian` (default), `fedora`, or `tumbleweed`. Project builds use `silo.yaml` `distro:` instead. |
| `SILOAI_RUNTIME` | `podman` or `docker` (overrides `container_runtime`). `container` exits `2` ([details](docker-and-apple-container.md#apple-container-not-supported-yet)). |
| `SILOAI_DOCKER_CONTEXT` | Docker context exported as `DOCKER_CONTEXT` for `silo`'s Docker calls. |
| `SILOAI_DOCKER_BUILDER` | Buildx builder passed via `--builder <name>` (must use the `docker` driver). |
| `SILOAI_DOCKER_DESKTOP` | `1` or `0` to skip the `docker info` Docker Desktop probe. |
| `SILOAI_PODMAN_REMOTE` | `1` or `0` to override remote-client detection (macOS or `CONTAINER_HOST`/`CONTAINER_CONNECTION`). |
| `SILOAI_PODMAN_REMOTE_TRUST_CONFIG` | `1` accepts a manually verified podman machine config when `podman machine ssh` cannot read it. |
| `SILOAI_STACKS_DIR` | Directory of `stacks.d/` files searched after `~/.config/silo/stacks.d/` instead of repository `stacks.d/` ([shared stacks](building-images.md#shared-stacks--stacksdnamecontainerfile)). |
| `SILOAI_BUILD_EPOCH` | Stable layer timestamp (Unix seconds) for `build.sh` and `org/build.sh`. |
| `SILOAI_DATA_PROFILE` | Force `scoped`, `project`, or `legacy` (deprecated). |
| `SILOAI_DATA_IDENTITY` | Scope identity name within the project/agent scope (default `default`). |
| `SILOAI_DATA_HARDEN` | `true` enables Linux runtime hardening in `scoped` mode (refused in project mode; use variants instead). |
| `SILOAI_DATA_NETWORK` | `open`, `none`, or `gateway` in `scoped` mode (refused in project mode; use variants instead). |
| `SILOAI_GATEWAY_SOCKET` | Host Unix socket path for `network: gateway` launches. |
| `SILOAI_GATEWAY_IDLE_TIMEOUT` | Seconds without traffic before the gateway relay closes a connection (default `900`). |
| `SILOAI_GATEWAY_TOTAL_TIMEOUT` | Total connection lifetime in seconds for the gateway relay (`0` = unlimited, default `0`). |
| `SILOAI_GATEWAY_SEND_TIMEOUT` | Connect or write timeout in seconds for the gateway relay (default `120`). |
| `SILOAI_ISOLATED` | `1` selects the isolated tier (`silo x` passes `--isolated`). |
| `SILOAI_PRINT` | `1` enables one-shot print mode (`silo p` passes `--print`). |
| `SILOAI_VARIANT` | Selects a `silo.yaml` variant (`silo @<name>` passes `--variant <name>`). |
| `SILOAI_HOME_AGENT` | Selects a specific agent's home under `home_mode: per-agent` when running `silo s` or a command (refused for named agent launches). |
| `SILOAI_ENV` | Extra space-separated env var names to forward in `legacy` mode only. |
| `SILOAI_VM_MEM` / `SILOAI_VM_CPUS` | VM memory (MiB) and vCPU count. |
| `SILOAI_VM_SHARE` | `auto` (default), `virtiofs`, or `9p` for VM workspace sharing. |
| `SILOAI_VM_LAYOUT` | `auto` (default), `ext4`, or `layered`. |
| `SILOAI_VM_BROWSER` | `auto` (default), `sidecar`, or `image` for `browser: true` VM launches. |
| `SILOAI_QEMU_ACCEL` / `SILOAI_QEMU_CPU` | Override QEMU accelerator and `-cpu`. |
| `SILOAI_VM_SEED_TIMEOUT` / `SILOAI_VM_SSH_TIMEOUT` | Timeouts in seconds (default `180` each) waiting for seed consumption and SSH login. |
| `SILOAI_VM_POWEROFF_WAIT` / `SILOAI_VM_STOP_WAIT` | Seconds waiting for QEMU exit on poweroff (default `30`) or `silo stop` (default `10`). |
| `SILOAI_BROWSER_READY_TIMEOUT` | Seconds to wait for browser sidecar readiness probes (default `60`). |
| `SILOAI_SESSION_NEW` | `1` forces a fresh persistent session (set by `silo new`). |
| `SILOAI_CONFIG` | Alternate path to `config.toml`. |
| `SILOAI_NO_INIT_PROMPT` | Non-empty suppresses the interactive zero-config prompt outside a project tree. |
| `SILOAI_NO_BUILD_PROMPT` | Non-empty suppresses the interactive `Build it now? [Y/n]` prompt when a project image is missing. |
| `SILOAI_AUTH_SCAN_ROOTS` | `:`-separated directories scanned by `silo auth list` (up to two levels deep) instead of the default project directories under `~`. |
| `SILOAI_DRYRUN` | `1` prints the resolved launch plan and command without executing (ignored by `silo build`). |
| `SILOAI_DEBUG` | `1` prints a redacted resolution and argv trace to stderr. |
| `SILOAI_VERBOSE` | `1` logs every file copied by ancestor overlays and ignored runtime args. |

## Image resolution

`siloai_image` resolves images in this order:

1. `$SILOAI_IMAGE`
2. `[defaults].image`
3. Layer (`$SILOAI_LAYER` → `[defaults].layer` → `base`) combined with distro:
   - `base`: `siloai-<distro>:latest`
   - `org`: `siloai-org-<org>-<distro>:latest` (requires valid `$SILOAI_ORG` or `[defaults].org`; exits `2` if missing or invalid)
   - `custom`: the local custom layer image for `<distro>` (for Debian, falls back to the unsuffixed custom tag if present)

For ad-hoc container launches outside a project tree with no variant and no explicit `image` or `layer` pinned (`SILOAI_IMAGE`, `SILOAI_LAYER`, `[defaults].image`, `[defaults].layer`), `silo` uses a locally built custom layer image for that distro if present, and otherwise falls back to `siloai-<distro>:latest`. Set `[defaults].layer = "base"` to keep ad-hoc launches on the public base.

## llm files and credential policy

In `legacy` mode, `run.sh` selectively mounts `llm` configuration files and templates read-only rather than exposing all of `~/.config/llm`:

- **Supported files:** `default_model.txt`, `default_embedding_model.txt`, `aliases.json`, `model_options.json`, `extra-openai-models.yaml`, `mistral_models.json`, `logs-off`, and `templates/*.yaml`.
- **Credentials (`keys.json`):** mounted according to `mount_creds` (`ro` default, `rw`, or omitted with `none`). Host `logs.db`, `embeddings.db`, and unknown files are never mounted; container-local logs write inside `/home/dev/.config/llm`.
- **Symlinks (GNU Stow):** selected files or a folded `templates/` directory may be symlinks if they resolve to regular files with one hard link inside `[defaults].llm_roots`. When `llm_roots` is unset, `silo-core llm_mounts` defaults to `~/dotfiles-common` plus a second built-in private dotfiles root (see `DefaultRoots` in `core/internal/llmmounts/llmmounts.go`); any default or configured root missing on the host is ignored. Setting `llm_roots` replaces the default with your own list of `~/`-relative or absolute paths (for example `llm_roots = ["~/dotfiles-common", "~/my-dotfiles"]`); `llm_roots = []` refuses all symlinks, and a root containing all of `$HOME` is rejected. If `~/.config/llm` or `~/.config` itself is symlinked into an approved root, `keys.json` is never mounted (`mount_creds = "ro"` or `"rw"` refuses if `keys.json` is present inside the symlinked directory).
- **Refusals:** `silo-core llm_mounts` fails the launch on hard links, symlinks outside approved roots, symlinks resolving to credential/history names (`keys.json`, `*.db`, `-wal`, `-shm`, overlay deny-list paths), non-regular files, or workspaces overlapping those files.

In `project` mode, use `silo home sync` for `llm` config/templates and copy `keys.json` manually into `.silo-home/.config/llm/keys.json` (`0600`) only for projects that need it.

## Scoped data policy

Outside a project tree, `silo` defaults to `data_profile = "scoped"`. Scoped launches isolate each `(canonical project, canonical agent, data_identity)` tuple into its own home under `$XDG_STATE_HOME/siloai/scopes/` without mounting host `~/.ssh`, `~/.aws`, `~/.azure`, `~/.config/gh`, or global agent directories, and without forwarding `SILOAI_ENV` or the legacy provider allowlist.

### Explicit environment and secret grants

All explicit grants work in both `scoped` and `project` profiles (under `[defaults]` or `[agent.<name>]` in `config.toml`), respect variant `data_env` allowlists, reject reserved names (`HOME`, `XDG_*`, `LLM_USER_PATH`, `SILOAI_*`, loader/shell injection variables), and are suppressed in the isolated tier (`x`):

| Setting | Source | Behavior |
|---|---|---|
| `data_env` | Space-separated variable names (`data_env = "OPENAI_API_KEY OPENAI_BASE_URL"`) | Forwards named variables already set in the launching shell. An empty per-agent `data_env = ""` clears `[defaults]`. |
| `data_env_file` | Path to a `0600` file (`data_env_file = "~/.config/siloai/secrets.env"`) | Strict `KEY=VALUE` lines (`#` comments, blank lines, optional matching single/double quotes, no `export`, no escapes, no duplicates). Fails closed unless it is a caller-owned `0600` regular file (no final symlink) outside the workspace. |
| `data_keyring` | Space- or `;`-separated `VAR=key:val,key:val` entries | Runs `secret-tool lookup key val ...` directly (no shell; attribute values cannot contain spaces). Missing `secret-tool` or missing/empty entries print `siloai: data_keyring: VAR skipped: ...` and skip that variable. |
| `data_gh` | `true` or `false` | Reads a live token from the host `gh` helper (`GH_TOKEN`). Fails if `gh` auth is missing; dry-run never invokes `gh`. |

**Resolution order for a variable name:** launching shell value → `data_env_file` → `data_keyring` (queried only if still unset). Values pass to containers via `-e NAME` from the launcher environment (never `-e NAME=value` on `argv`) and to VMs in a `0600` file over `scp`. `SILOAI_DRYRUN=1` prints `siloai: secret grants: NAME(file|keyring|env)` without printing values or querying the keyring.

### Additional scoped settings

- **`data_identity`** (`SILOAI_DATA_IDENTITY`): separates state identities within the same project and agent (default `default`).
- **`data_require`**: comma/space list of required capabilities (`explicit-env`, `no-ambient-auth`, `scoped-state`, `runtime-hardening`, `enforced-egress`, `service-transport`). Unsatisfied or unknown requirements refuse launch.
- Raw `[podman].args` and `[qemu].args` overrides are refused in `scoped` mode.

## Project homes

A project is defined either **in-tree** (by `.silo/silo.yaml` in an ancestor directory) or **registered** (in `~/.config/siloai/projects/<name>/silo.yaml`). Launches from the project root or any subdirectory automatically select the `project` data profile unless overridden by `SILOAI_DATA_PROFILE=scoped|legacy` or the isolated tier (`x`).

Recommended in-tree layout (keeps `.silo/` and `.silo-home/` outside the writable Git repository):

```text
parent/
  .silo/silo.yaml     owner config, Containerfile, build context (never mounted)
  .silo-home/         mounted read-write as /home/dev (created 0700)
  repo/               workspace, mounted at its host path
```

`silo init [DIR]` creates `.silo/` (`0700`), `.silo/silo.yaml` (`0600`), `.silo/Containerfile` (`0600`), and `.silo-home/` (`0700`). Without `DIR`, it targets the parent of the outermost Git work tree containing `$PWD` (or `$PWD` outside Git). It refuses to overwrite an existing `silo.yaml`.

### Registered projects

`silo init --register [NAME] [DIR]` keeps all project files outside your repository tree:

- **Config directory:** `${XDG_CONFIG_HOME:-$HOME/.config}/siloai/projects/<name>/` (`silo.yaml`, `Containerfile`, `build/`, `pi-seed.json`, auth provenance) — never mounted.
- **State directory:** `${XDG_STATE_HOME:-$HOME/.local/state}/siloai/projects/<name>/` (`.silo-home/`, `.silo-homes/`).
- **`workspace_path`:** required in registered `silo.yaml` files (disallowed in in-tree `silo.yaml`). Must be an existing directory outside private host directories, the config/state registry, `/`, and directories containing `$HOME`.
- **Discovery:** compares registered `workspace_path` roots against ancestor `.silo/silo.yaml` directories; the deepest matching root wins. If both claim the exact same root, `silo` refuses and names both. Registry directories and `silo.yaml` must be caller-owned, non-symlink, and not group- or world-writable. Unrelated invalid registry entries warn on stderr and are skipped.

### Zero-config launches and `.nosilo`

Running `silo <agent>` interactively in a directory outside any configured project (and without a `.nosilo` file) prompts:

- `i` (`y`, `yes`): runs `silo init` (showing and confirming the target directory if different from `$PWD`), prints next steps, and exits `0` without launching.
- `r`, empty input, or EOF: launches ad-hoc once in `scoped` mode.
- `n`: writes a `.nosilo` marker in that exact directory (non-recursive) and launches ad-hoc.

Non-interactive runs, print mode (`silo p`), dry runs (`SILOAI_DRYRUN=1`), and `SILOAI_NO_INIT_PROMPT=1` never prompt. `.nosilo` never bypasses the workspace guard refusing `$HOME` or `/`.

### On-demand auth cloning and login management (`silo auth`)

- **`silo auth list`** discovers registered and in-tree project homes (`.silo-home/`, `.silo-homes/<name>/`) and `scoped` silos holding known login files (`AGENT_LOGIN_FILES`, credential names, `secrets.json`, `token.json`, `tokens.json`, `session.json`, and configured `auth_paths`).
- **`silo auth status [<target>]`** reports whether a silo uses `separate`, `cloned`, `host-refresh`, or `in-progress` credentials.
- **`silo auth login <agent>... [--force] [@<variant>]`** runs each agent's login command inside the current silo via `silo shell -- -c`. Skips `claude` and `vibe` with a note if `CLAUDE_CODE_OAUTH_TOKEN` or `MISTRAL_API_KEY` is already granted by host config (`--force` overrides).
- **`silo auth clone <source> [<target>] [options]`** resolves source and target silos (accepting project paths, `.silo-home` / `.silo-homes/<name>`, `scoped:<hash-prefix>`, `--agent`, `--variant`, `--identity`, `--path`, `--agent-dir`), refuses `legacy` targets, prints the full plan before writing (`--dry-run` stops after planning), serializes writes per target home with an exclusive lock, re-verifies every planned path under the lock, copies files `0600` via `O_NOFOLLOW` (using SQLite shared locks / online backup for `.db`/`.sqlite` files and refusing open or locked target databases), records provenance in `.silo/auth-source*.json` or `config/auth-source.json`, and rolls back on failure.
  - **`--safe`** (on `silo auth clone` and `silo init --auth-from`) skips rotating single-use OAuth files (`.claude/.credentials.json`, `.claude.json`, `.codex/auth.json`) so cloning does not log the source silo out. It clones non-rotating logins (`agy`, `gh`, `pi`, `llm`, `vibe`, `auth_paths`) and recommends `CLAUDE_CODE_OAUTH_TOKEN` and `codex login --device-auth` for Claude and Codex.

#### Refreshing logins from the host (`silo auth refresh`)

`silo auth refresh [<target>] [--agent <name>...] [--dry-run] [--yes] [--force]` restores stale Claude and Codex logins from host `$HOME`:

- Copies only `~/.claude/.credentials.json`, `~/.codex/auth.json`, and (if absent in an existing target `.claude.json`) the `oauthAccount` key. Never copies `pi`, `gh`, `agy`, `llm`, or `vibe` (reports their in-silo login commands instead; exits `2` if `--agent` names only unrefreshable agents).
- Prints a metadata-only status (Claude `expiresAt`, Codex `last_refresh`) and plan before writing. Replaces a target file only when the host file is dated and newer, unless `--force` is passed (which also permits a logged-out host `expiresAt: 0` file).
- Checks host and target files via `O_NOFOLLOW` (rejecting symlinks, hard links, oversized/corrupt JSON, and unsafe permissions), acquires the target home lock, writes `0600` timestamped backups (`<name>.bak-<UTC timestamp>`) of replaced files, and records `"mode": "host-refresh"` in provenance.
- Checks for running container mounts (`<runtime> ps` + `inspect`) and VM processes (`/proc/<pid>/cmdline`) using the target home and refuses unless `--yes` is given (failing closed if the runtime check fails or times out).

### `silo.yaml` v1

```yaml
version: 1                        # required; must be 1
name: myproject                   # optional; image tag silo-<name>-<tree-id>:latest
image: siloai-debian:latest       # optional; overrides derived Containerfile image
build:                            # optional inputs for silo build
  pi_acp_harness: ~/path/to/pi-acp-harness
home_mode: shared                 # shared (default) | per-agent
inherit: true                     # false disables ancestor .silo-home overlay
variants: {}                      # named policy/home/image variants
default_variant: dev              # optional default variant when none is specified
workspace: git-root               # git-root (default) | cwd
snapshot: {}                      # host dotfiles synced by silo home sync
browser: false                    # true enables Playwright / chrome-devtools sidecar
distro: debian                    # debian (default) | fedora | tumbleweed
auth_paths: [~/.myagent/session.dat] # extra home-relative files for silo auth clone
```

Unknown keys, duplicate keys, unsupported `version` values, and malformed YAML are errors. `git-root` mounts the outermost Git work tree containing `$PWD` (from a submodule, the superproject) and fails outside Git; `cwd` mounts `$PWD` only. Image precedence in a project tree is `SILOAI_IMAGE` → `silo.yaml` `image:` → `silo-<name>-<tree-id>:latest` (when a `Containerfile` exists) → host config.

#### Refusals and runtime defaults

Project launches fail closed if:

- The workspace equals, contains, or lies inside `.silo/`, `.silo-home/`, or `.silo-homes/`, contains `$HOME`, shadows `/home/dev`, or lies inside a private host directory (`~/.ssh`, `~/.config`, `~/.local`, `~/.aws`, agent directories).
- `.silo/`, `.silo-home/`, `.silo-homes/`, or the selected home is a symlink, not caller-owned, or group/world-writable.
- A tree root lies inside another tree's `.silo`, `.silo-home`, or `.silo-homes`.
- `data_harden` / `data_network` (or `SILOAI_DATA_HARDEN` / `SILOAI_DATA_NETWORK`) is set at the host level (use a variant in `silo.yaml` instead).

In project mode, host `[podman].args` and `[agent.<name>].podman_args` are ignored with a warning, persistent tmux sessions are off, and Podman launches pass `--env-host=false`, `--default-mounts-file=/dev/null` (local Podman), and an explicit `--network` (`private` for `open`, `none` for `none`/`gateway`, or `container:<id>` for `browser: true`). On first launch, if `.silo-home/.codex/config.toml` has no root-level `cli_auth_credentials_store`, the launcher writes `cli_auth_credentials_store = "file"` so Codex stores logins inside `.silo-home/`.

#### Ancestor overlay

Unless `inherit: false`, each launch copies missing regular files from ancestor `.silo-home/` directories above the tree (nearest home wins; existing files are never overwritten; symlinks and unsafe directories are skipped). The overlay never copies or creates:

- **Files:** `.claude/.credentials.json`, `.claude.json`, `.codex/auth.json`, `.pi/agent/auth.json`, `.pi/agent/mcp-auth.json`, `.vibe/.env`, `.config/gh/hosts.yml`, `.config/llm/keys.json`, `.gemini/oauth_creds.json`, `.gemini/google_accounts.json`, `.gemini/antigravity-cli/antigravity-oauth-token`, and any `*.db`, `*-wal`, or `*-shm` file.
- **Directories:** `.pi/agent/sessions/`, `.local/share/`, `.config/antigravity/`, `.local/state/`, `.cache/`, `.ssh/`, `.aws/`, `.azure/`, `.gnupg/`, `.claude/backups/`, `.npm/_cacache/`, `.npm/_logs/`, `.codex/tmp/`, `.codex/log/`, `.codex/packages/`.

### Home modes and variants

```yaml
home_mode: per-agent
inherit: false
default_variant: dev
variants:
  dev: {}
  ci:
    image: silo-myproject-ci:latest
    home: isolated            # shared | per-agent | isolated | none
    harden: true              # Linux runtime hardening (default false)
    network: none             # open (default) | none | gateway (none/gateway require harden: true)
    snapshot: true            # seed with silo home sync (default true; false for home: none)
    browser: false            # only false allowed; turns off project browser sidecar
    workspace: snapshot       # live (default) | snapshot
    workspace_exclude: [vendor/*]
    data_gh: false            # only false allowed; withholds host data_gh
    data_env: []              # allowlist subset of host data_env / data_env_file / data_keyring
  scratch:
    home: none                # ephemeral 4 GB tmpfs home (mode 0700)
```

| `home` | Mounted at `/home/dev` | Persists |
|---|---|---|
| `shared` | `<tree>/.silo-home/` | Yes |
| `per-agent` | `<tree>/.silo-homes/agent-<agent>/` | Yes |
| `isolated` | `<tree>/.silo-homes/<variant>/` (or `<variant>.agent-<agent>/` under `home_mode: per-agent`) | Yes |
| `none` | Private 4 GB `tmpfs` (`0700`, caller UID) | No |

Variant rules:

- Names must match `[a-z0-9][a-z0-9-]{0,31}`; `default` and `agent-*` are reserved; generated home directory names cannot exceed 63 characters.
- Select with `silo @<variant> <agent>` or `SILOAI_VARIANT=<variant>`; `@default` selects the project default even when `default_variant` is set. Unknown variants or variants used outside project mode fail.
- Variants can only **tighten** the project default: under `home_mode: per-agent`, `home: shared` is refused; `data_gh: true` and `browser: true` (when project default is `false`) are refused; `data_env` only filters host-granted names (`[]` withholds all `data_env`, `data_env_file`, and `data_keyring` grants).
- All policies sharing `agent-*` homes must agree on `snapshot`. `snapshot: true` with `home: none` and `snapshot: false` with `home: shared` are errors.
- `silo init` scaffolds commented `research`, `build`, and `offline` role presets.
- `SILOAI_HOME_AGENT=<agent>` lets `silo s` or raw commands enter an agent's per-agent home (for example `SILOAI_HOME_AGENT=codex silo s`).

### Workspace snapshots (`workspace: snapshot`)

A variant with `workspace: snapshot` copies selected workspace files into `$XDG_STATE_HOME/siloai/snapshots/<tree-key>/<run-id>/snapshot/workspace/` and mounts only that copy at the workspace's host path. The live tree, `.git`, baseline, staged blobs, and manifest are never mounted.

```bash
silo snapshot list                              # list snapshot runs for this project
silo snapshot review <run-id>                   # three-way comparison into <run>/review/
silo snapshot diff <run-id> > ~/agent.patch     # git-apply patch of non-conflicting text changes
silo snapshot drop <run-id>                     # delete the run directory
```

- Excludes `.git`, `.env*`, credential/key files, `.envrc`, `.dir-locals.el`, `.mcp.json`, `AGENTS.md`, `CLAUDE.md`, and empty directories; add extra workspace-relative patterns (required for submodules and nested repos) via `workspace_exclude` (max 100 entries, no leading `/` or `..`).
- `review`, `diff`, and `drop` lock the run directory with `flock`. `diff` verifies that the live project has not changed since `review` (write the patch file outside the workspace) and lists binary files and conflicts on stderr. `silo` never modifies your live workspace automatically.
- See [Security and Tiers](security-and-tiers.md#workspace-snapshots-and-reviewed-results) for bounds and race handling.

### Project tools

In-container and in-VM Nix are not supported. `silo.yaml` keys `nix`, `nix_cache`, `nix_source`, and `nix_inputs` are refused, `silo nix` exits `2`, and workspace `flake.nix` files are ignored. Place project tools from most shared to most specific:

1. **Base image:** includes pinned `mise` (`MISE_DATA_DIR=/opt/mise`, `/opt/mise/shims` on `PATH`), `uv`, `node`, `bun`, `aws`, `gh`, `ripgrep`, `neovim`, and `shellcheck`.
2. **Shared stacks (`stacks.d/<name>.Containerfile`):** heavy toolchains reused across projects (such as Chromium or TeX Live), built automatically by `silo build` ([shared stacks](building-images.md#shared-stacks--stacksdnamecontainerfile)).
3. **Project `Containerfile`:** `RUN mise use -g <tool>@<version>`, `RUN uv pip install ...`, or distro packages in a `USER root` ... `USER dev` block.

### Snapshot (`silo home sync`)

`silo home sync [--dry-run] [-v]` copies selected host dotfiles into `.silo-home/` (and existing `.silo-homes/` homes with `snapshot: true`) as regular files, resolving GNU Stow symlinks so containers never see host symlink targets. Sync runs only when invoked manually.

```yaml
snapshot:
  roots:
    - ~/dotfiles-common
    - ~/.claude/skills
  paths:
    - ~/.config/kak/
    - ~/.local/bin/validate-agent-output
    - ~/.config/llm/templates/*.yaml
  exclude:
    - ~/.agents/skills/synced
  git_identity: true     # generate .gitconfig with [user] name/email only (default false)
  vibe: true             # generate sanitized .vibe/config.toml from ~/.vibe/config.toml (default true)
```

Rules:

- Every resolved file must lie inside one of `snapshot.roots` (roots containing `$HOME` or overlapping `.silo`/`.silo-home` are errors). Paths must stay inside `~` (no `..`); globs (`*`, `?`, `[`) are allowed only in the last path component and do not recurse.
- Sync refuses files resolving outside `roots`, hard-linked files (`nlink > 1`), non-regular files, any path on the ancestor-overlay deny-list, and files named `keys.json`, `auth.json`, `credentials.json`, `.credentials.json`, `logs.db`, or `embeddings.db` — even when explicitly listed.
- `.silo/snapshot-manifest.yaml` (`0600`, outside the mounted home; per-home manifests in `.silo/snapshot-manifests/<home>.yaml`) tracks written files by SHA-256. Unselected files are removed only if unchanged since sync wrote them; user/agent-edited files are reported as `kept` and left alone.
- `git_identity: true` writes only `user.name` and `user.email` (omitting credential helpers, includes, hooks, and signing keys). Listing `.gitconfig` in `paths` while `git_identity: true` is an error.
- Project mode puts `/home/dev/.local/bin` first on `PATH`.

#### Vibe seeding (`vibe: true`)

When `snapshot:` is present, `vibe` defaults to `true`. `silo home sync` generates `.silo-home/.vibe/config.toml` (`0600`, kind `seed`) from host `~/.vibe/config.toml`, keeping only scalar fields of `active_model`, `active_transcribe_model`, `active_tts_model`, `[[providers]]`, `[[models]]`, `[[transcribe_*]]`, and `[[tts_*]]`. Secret-named fields (`api_key`, `*_token`, `*_secret`, `*_key`, headers), nested tables like `extra_headers`, `[[mcp_servers]]`, hooks, skills, and loopback providers (`localhost`) are omitted (`api_key_env_var` is kept because it holds only a variable name). Because `vibe` modifies its own config, a `seed` file is updated only while unchanged since the last sync; delete `.silo-home/.vibe/config.toml` and re-sync to reset it. Supply `MISTRAL_API_KEY` via `data_env` / `data_env_file` / `data_keyring`, or log in inside the container (`.vibe/.env`).

#### Default `silo init` profiles

- With `layer = "base"` or `custom`, `silo init` scaffolds `snapshot:` with `vibe: true`, `git_identity: true`, Rulesync agent instructions/skills (`~/.claude/CLAUDE.md`, `~/.claude/rules/`, `~/.claude/skills/`, `~/.codex/AGENTS.md`, `~/.pi/agent/AGENTS.md`, `~/.agents/skills/`), `llm` config/templates, optional host helpers, and commented `research`, `build`, and `offline` variants. Missing host paths print `missing` and are skipped.
- With `layer = "org"`, `silo init` writes the **work profile**: snapshot roots `~/dotfiles-common` and `~/dotfiles-<org>`, configured `distro:`, and `.silo/Containerfile` with `ARG BASE_IMAGE=siloai-org-<org>-${SILO_DISTRO}:latest`.

### Project images

When a `Containerfile` sits beside `silo.yaml` and `image:` is unset, `silo build [--no-cache] [--context-only]` builds `silo-<name>-<tree-id>:latest` (`<tree-id>` is derived from the resolved tree path):

- Context assembly reads only host files (never agent-writable `.silo-home/`), strips credential-like environment variables, refuses credential filenames and token patterns, and records every context file's SHA-256 in `build/build-info.json`.
- On Podman, `silo build` runs `podman --default-mounts-file=/dev/null build --pull=never` (local Podman), tags `io.siloai.project`, `io.siloai.project.tree`, and `io.siloai.distro`, verifies `/etc/os-release` matches `silo.yaml` `distro:` under a temporary tag before promoting `:latest`, and builds any referenced `siloai-stack-<name>:latest` first.
- If a launch finds the derived project image unbuilt, interactive terminals offer `Build it now? [Y/n]` (disable with `SILOAI_NO_BUILD_PROMPT=1`); non-interactive runs exit `2` with `run: silo build`. Launches verify `io.siloai.project.tree` and `io.siloai.distro` on managed tags.
- `silo images [--json]` lists all registered project images and `stacks.d/` stacks with built status (`built`, `not-built`, or `unknown` when no runtime answers) without mutating anything.

#### Optional host pi baseline and ACP harness

If the project `Containerfile` includes `RUN silo-install-pi` and your host provides optional pi baseline settings (`~/.pi/agent/models.json`, helper scripts in `~/.local/bin/`, and a clean Git checkout at `build.pi_acp_harness`), `silo build` bakes the baseline outside `/home/dev` (which `.silo-home/` shadows at run time):

- **npm packages:** installed under `/opt/pi-agent/npm/node_modules` and symlinked into `/opt/npm-global/lib/node_modules` (replacing any pre-existing global directory so native builds load cleanly; plain npm names only — see `lib/silo-install-pi.sh`).
- **Git packages and pins:** parsed by `core/internal/pisource` into `/opt/silo-pi/git-packages.json` (`spec`, `key`, `dir`, `ref`), cross-checked against pi's own parser during `RUN silo-install-pi`, and verified as canonical Git checkouts under `/opt/pi-agent/git/<host>/<path>` with a `package.json` and matching `HEAD`. Supported pins are commit SHAs (7–64 hex) or branch, tag, or remote-tracking ref names accepted by `git check-ref-format --allow-onelevel`; relative revisions (`~`, `^`, `:/msg`) and duplicate package identities or directories are refused before build (`core/internal/projectimage/context.go`, `lib/silo-install-pi.sh`).
- **Local harness and seed merge:** `git archive HEAD` of `build.pi_acp_harness` extracts to `/opt/pi-acp-harness` (refusing uncommitted tracked changes and recording `io.siloai.pi-acp-harness.commit`), and `.silo/pi-seed.json` maps baked packages and deep-merges `acp`/`powerline` into `.silo-home/.pi/agent/settings.json` once per seed digest (saving `settings.json.bak` `0600` on edits, retiring removed baseline packages on rebuild, and never touching `auth.json`, sessions, or `models.json`). On hosts or organisation projects without those optional inputs, `silo-install-pi` is a no-op.
- **Pinned ACP adapters:** organisation and custom base images install pinned `@agentclientprotocol/claude-agent-acp`, `@agentclientprotocol/codex-acp`, and `pi-acp` (labelled `io.siloai.<adapter>.version`; see `org/Containerfile`) plus a `/usr/local/bin/npx` compatibility shim for older harness commits calling `npx -y …@latest` or `antigravity-acp@1.2.0` (passing all other `npx` calls through to `/usr/bin/npx`).

### Browser sidecar

Setting `browser: true` in `silo.yaml` attaches a hardened headless browser sidecar container providing Playwright MCP (`http://127.0.0.1:8931/mcp`) and Chromium CDP (`http://127.0.0.1:9222`) over a shared container network namespace (`--network=container:<validated-id>`):

```text
agent container (silo-<name>-<tree-id>)       sidecar (silo-browser-<key>)
  claude / codex / pi                           @playwright/mcp   127.0.0.1:8931/mcp (Streamable HTTP)
  chrome-devtools-mcp (stdio via npx) ────────> Chromium CDP      127.0.0.1:9222
           └──── shared network namespace (loopback only, no host ports) ────┘
```

Resources use `<key> = <name>-<first 10 hex of sha256(tree path)>`: container `silo-browser-<key>`, image `localhost/silo-browser/<key>:latest`, volume `silo-browser-<key>-data`, network `silo-browser-<key>-net`, all labelled `io.siloai.browser.tree=<tree path>`.

| Command | Effect |
|---|---|
| `silo browser init` | Copy `templates/browser/{Containerfile,entrypoint.sh}` to `.silo/browser/` (`0700` dir, `0600` files); refuses to overwrite. |
| `silo browser build [--no-cache]` | Build `localhost/silo-browser/<key>:latest` with credential-like env vars stripped. |
| `silo browser up` | Start the sidecar if stopped and wait for CDP `/json/version` and `/mcp` `initialize` probes (`SILOAI_BROWSER_READY_TIMEOUT`, default `60` s). |
| `silo browser status` | Show container state and live probe status (`0` healthy, `1` degraded, `3` not running). |
| `silo browser down [--volume]` | Stop and remove the sidecar (refused while agent containers share its namespace) and tree network; `--volume` removes the labelled data volume. |

Key rules:

- **Hardening & isolation:** runs non-root with `--read-only`, `--cap-drop=ALL`, `no-new-privileges`, `--init`, 1 GB `/tmp`, 1024 PIDs, 2 GB memory, `--http-proxy=false`, `--env-host=false`, `--unsetenv-all`, `--default-mounts-file=/dev/null`, and mounts only its own `/data` volume on its own `silo-browser-<key>-net`. Unlabelled or mismatched containers/volumes/networks are refused.
- **Network & home constraints:** requires `network: open` and a persistent home. Variants with `network: none`, `network: gateway`, or `home: none` must set `browser: false`.
- **MCP seeding:** launches automatically merge `playwright` and `chrome-devtools` (`chrome-devtools-mcp@1.13.0` with telemetry disabled) into `.claude.json`, `.pi/agent/mcp.json`, and `.codex/config.toml` once per home identity and seed digest (tracked in `.silo/browser-mcp.applied`). Existing user entries are preserved.
- **No Compose path:** always start the sidecar with `silo browser up` or an agent launch so ownership, `--default-mounts-file`, and network checks apply.
