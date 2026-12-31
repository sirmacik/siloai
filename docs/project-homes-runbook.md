# Project Homes Runbook

Take any repository from zero to a working project silo with persistent logins, pinned project tools, variants, snapshots, and optional browser automation. For schema details, see [Configuration](configuration.md#project-homes). For trust boundaries, see [Security and Tiers](security-and-tiers.md#project-homes).

- [Layouts: in-tree vs. registered](#layouts-in-tree-vs-registered)
- [One-time setup](#one-time-setup)
- [Daily use](#daily-use)
- [Logins inside the container](#logins-inside-the-container)
- [Per-agent homes and variants](#per-agent-homes-and-variants)
- [Running an agent on a workspace snapshot](#running-an-agent-on-a-workspace-snapshot)
- [Delegation from pi](#delegation-from-pi)
- [Browser sidecar](#browser-sidecar)
- [Project tools](#project-tools)
- [Refresh, rebuild, and distro switches](#refresh-rebuild-and-distro-switches)
- [Resetting logins and project homes](#resetting-logins-and-project-homes)
- [Known limits](#known-limits)

## Layouts: in-tree vs. registered

Choose either an **in-tree** parent directory or the **host project registry** (which leaves your repository directory completely untouched):

```text
# In-tree layout (silo init)
parent/
  .silo/          owner config: silo.yaml, Containerfile, build context (never mounted)
  .silo-home/     mounted read-write as /home/dev
  repo/           workspace, mounted at its host path

# Registered layout (silo init --register)
~/.config/siloai/projects/<name>/        silo.yaml, Containerfile, build context (never mounted)
~/.local/state/siloai/projects/<name>/   .silo-home/ (and .silo-homes/)
/path/to/repo/                           workspace (untouched)
```

## One-time setup

Build the base image first if it does not exist ([Building Images](building-images.md)):

```bash
./build.sh --distro debian     # siloai-debian:latest (default; or --distro fedora | tumbleweed)
```

### Option A: Register a repository in place (recommended)

```bash
cd /path/to/repo
silo init --register                   # or: silo init --register myproject /path/to/repo
$EDITOR ~/.config/siloai/projects/<name>/silo.yaml
silo home sync --dry-run
silo home sync
silo build
```

### Option B: In-tree `.silo/` beside the repository

```bash
cd parent/repo
silo init                              # creates ../.silo/{silo.yaml,Containerfile} and ../.silo-home/
$EDITOR ../.silo/silo.yaml             # set name:, trim snapshot.paths to your dotfiles
silo home sync --dry-run
silo home sync
silo build
```

`silo init` never overwrites an existing `silo.yaml`. Use `silo init --containerfile` to add a `Containerfile` to an older tree.

### List registered images and stacks

```bash
silo images            # table of registered project tags, built status, and stacks.d/ stacks
silo images --json     # machine-readable output
```

`silo images` is read-only and prints exact `silo-<name>-<tree-id>:latest` tags for use in `FROM` lines or diagnostics.

## Daily use

Run commands from the repository root or any subdirectory:

```bash
cd /path/to/repo
silo c                        # Claude Code
silo cx                       # Codex
silo a                        # Antigravity (agy)
silo v                        # Mistral Vibe
silo pi                       # pi (when installed in your layer)
silo s                        # interactive bash shell in the same image and home
silo p c -- "summarize tests" # one-shot non-interactive prompt
```

Every launch uses `silo-<name>-<tree-id>:latest`, mounts the project home as `/home/dev`, and mounts the outermost Git work tree at its host path. Preview any launch without side effects using `SILOAI_DRYRUN=1 silo c`.

## Logins inside the container

Log in once per project; credentials persist in `.silo-home/` across container recreations and image rebuilds. Because containers have no local browser, use device-code or copy-URL flows and open the printed URL on the host.

| Tool | Start | Command inside | Stored in `.silo-home/` |
|---|---|---|---|
| Claude Code | `silo c` | `/login` (or `claude auth login` in `silo s`) | `.claude/.credentials.json`, `.claude.json` |
| Codex | `silo s` | `codex login --device-auth` | `.codex/auth.json` |
| GitHub CLI | `silo s` | `gh auth login` | `.config/gh/hosts.yml` |
| pi providers | `silo pi` | `/login` (or `pi auth login <provider> --no-browser`) | `.pi/agent/auth.json` |
| Mistral Vibe | `silo v` | `MISTRAL_API_KEY` via `data_env`/`data_env_file`/`data_keyring`, or `vibe` login | `.vibe/.env` (models in `.vibe/config.toml`) |
| Antigravity | `silo s` | `agy` (open printed URL, paste authorization code) | `.gemini/antigravity-cli/antigravity-oauth-token` |

### Auth shortcuts and cloning

- **Interactive login helper:** `silo auth login codex agy gh pi vibe claude` (or any subset, with optional `@<variant>`) runs each tool's login command inside the current silo. It automatically skips `claude` and `vibe` when `CLAUDE_CODE_OAUTH_TOKEN` or `MISTRAL_API_KEY` is already granted by host config (`--force` runs anyway).
- **Safe cloning between silos:** `silo auth clone --safe <source> <target>` (or `silo init --auth-from <source> --safe`) copies non-rotating logins (`agy`, `gh`, `pi`, `llm`, `vibe`, `auth_paths`) while skipping Claude and Codex OAuth files, whose single-use refresh tokens rotate and log the source silo out. For Claude and Codex in a new silo, supply `CLAUDE_CODE_OAUTH_TOKEN` via `data_env_file`/`data_env` or run `codex login --device-auth` inside the silo.
- **Refreshing stale Claude/Codex logins from host `$HOME`:**
  ```bash
  silo auth refresh <project> --dry-run
  silo auth refresh <project> --yes          # add --force if the silo's newer file is already broken
  ```
  `silo auth refresh` copies only `~/.claude/.credentials.json`, `~/.codex/auth.json`, and the `oauthAccount` key of `.claude.json`, keeping `0600` timestamped backups. Because refreshing re-shares one refresh token with the host, prefer an in-silo login for long-lived projects.
- **llm API keys:** `silo home sync` never copies credentials. To grant `llm` keys to one project, copy the file manually on the host:
  ```bash
  install -m 0600 -D ~/.config/llm/keys.json /path/to/.silo-home/.config/llm/keys.json
  ```

Notes:

- Codex writes `auth.json` because the first launch sets `cli_auth_credentials_store = "file"` in `.silo-home/.codex/config.toml`. Use `--device-auth` because plain `codex login` expects a `localhost` callback unreachable from the host browser. Verify with `codex login status`.
- Verify Claude with `claude auth status` and GitHub CLI with `gh auth status`.
- Antigravity (`agy`) requires `network: open` during login for the OAuth code exchange and stores its token in `.gemini/antigravity-cli/antigravity-oauth-token` because the container has no D-Bus session bus.

## Per-agent homes and variants

Edit `silo.yaml` to isolate agents from each other or add constrained variants ([Configuration](configuration.md#home-modes-and-variants)):

```yaml
home_mode: per-agent
variants:
  ci:
    home: isolated
    harden: true
    network: none
    data_gh: false
    data_env: []
  scratch:
    home: none
```

Launch with `@<variant>` or `SILOAI_VARIANT`:

```bash
SILOAI_DRYRUN=1 silo @ci c        # inspect effective policy before running
silo @ci c
SILOAI_VARIANT=scratch silo cx
silo @default c                   # project default even if default_variant is set
```

- Each new `per-agent` or `isolated` home is created `0700` on first launch; run `silo home sync` afterwards to populate it with dotfiles.
- Logins are per home. Under `home_mode: per-agent`, a plain `silo s` enters `agent-shell`; use `SILOAI_HOME_AGENT=codex silo s` to log in to `codex` or `gh` inside Codex's home.
- `data_env`, `data_env_file`, and `data_keyring` grants are all filtered by a variant's `data_env` allowlist (`data_env: []` withholds all of them).
- `harden: true` requires rootless Podman with cgroup v2 or rootless Docker on Linux and refuses enforcing SELinux. `network: none` cuts all outbound access including model APIs; `network: gateway` permits only a granted host Unix socket (`SILOAI_GATEWAY_SOCKET` or `data_gateway_socket`).

## Running an agent on a workspace snapshot

Use a `workspace: snapshot` variant to keep an agent completely off your live repository:

```yaml
variants:
  review:
    workspace: snapshot
    workspace_exclude: [vendor/*]   # also exclude any submodules or nested repos
```

Run, inspect, and decide whether to apply the resulting patch:

```bash
SILOAI_DRYRUN=1 silo @review c                 # preview snapshot paths without creating anything
silo @review c                                 # prints: workspace snapshot <run-id>
silo snapshot list
silo snapshot review <run-id>                  # run after the agent exits
silo snapshot diff <run-id> > ~/agent.patch    # write patch OUTSIDE the workspace
less ~/agent.patch
git apply ~/agent.patch                        # your choice; silo never modifies the live tree
silo snapshot drop <run-id>
```

Write the patch outside the workspace: creating a file inside the workspace modifies the live tree and causes `diff` to refuse until you re-run `review`. Concurrent edits to the same file are flagged as conflicts under `review/guest-conflicts/`. Because `.git`, `.env*`, `AGENTS.md`, and `CLAUDE.md` are excluded from the snapshot, pass any task instructions in your prompt.

## Delegation from pi

When `pi` and the `pi-acp-harness` are baked into your layer or project image, `dispatch`, `pair`, `dispatch_status`, `steer`, `cancel`, and `board` launch sibling agents over ACP inside the same container using pinned adapters (`claude-agent-acp`, `codex-acp`, `pi-acp`, and `agy acp`) with no runtime downloads.

Each delegated agent requires its own login in the project home before running real tasks (for example `/login` in Claude, `codex login --device-auth`, `agy` login, and pi provider `/login`). To update adapter versions, change the corresponding `ARG` in your image `Containerfile` and rebuild.

## Browser sidecar

Give `claude`, `codex`, and `pi` headless Playwright MCP (`http://127.0.0.1:8931/mcp`) and chrome-devtools MCP (stdio via `chrome-devtools-mcp@1.13.0` to CDP `127.0.0.1:9222`):

```bash
silo browser init                 # copies templates to .silo/browser/
# add `browser: true` to silo.yaml
silo browser build                # builds localhost/silo-browser/<key>:latest (~1.2 GB)
silo c                            # starts sidecar automatically and seeds MCP configs
silo browser status               # check container and probe health
silo browser down                 # stop sidecar (refused while an agent container is attached)
silo browser up                   # restart sidecar without launching an agent
```

Verify MCP registration inside the container with `claude mcp list`, `codex mcp list`, or `pi mcp list`.

Key constraints:

- Requires `network: open` and a persistent home (`network: none`, `network: gateway`, and `home: none` variants must set `browser: false`).
- All agents in the tree share one sidecar. Playwright isolates each client context; chrome-devtools shares one Chromium instance (tabs and cookies).
- Playwright file outputs land in the sidecar volume (`silo-browser-<key>-data`), not the workspace; use `browser_snapshot`, inline screenshots, or chrome-devtools `take_screenshot` with `filePath`.
- Disabling `browser: false` leaves previously seeded MCP entries in the home; remove them with `claude mcp remove -s user playwright`, `codex mcp remove playwright`, `pi mcp remove playwright` (and `chrome-devtools`).

## Project tools

Put project toolchains in your project `Containerfile` (`RUN mise use -g <tool>@<version>`, `RUN uv pip install ...`, or distro packages in `USER root` ... `USER dev`) or in a shared `stacks.d/<name>.Containerfile` stack, then run `silo build`. In-container Nix is not supported; `nix*` keys in `silo.yaml` are refused.

## Refresh, rebuild, and distro switches

| Event | Command |
|---|---|
| Host dotfiles changed | `silo home sync` |
| Project `Containerfile` or helper scripts changed | `silo build` |
| Refetch npm packages in project image | `silo build --no-cache` |
| Base or organisation image rebuilt | Rebuild base/org image, then `silo build` |
| `distro:` changed in `silo.yaml` | Ensure that distro's base image exists, then `silo build` |
| Inspect assembled build context without building | `silo build --context-only` |
| Compare project `Containerfile` against shipped template | `diff -u <config-dir>/Containerfile <siloai-repo>/templates/project/Containerfile` |

Switching `distro:` in `silo.yaml` replaces only the image on the next `silo build`; `.silo-home/` (logins, sessions, settings) stays intact. Reinstall any distro-specific binaries stored inside `.silo-home/` if needed.

## Resetting logins and project homes

To sign out of a single tool, run its logout command inside the container (`claude auth logout`, `codex logout`, `gh auth logout`, `pi auth logout <provider>`, or `/logout` in `agy`) or delete its credential file from `.silo-home/` on the host. `silo home sync` never writes or deletes login files.

To reset the entire project home (keeping an archive until verified):

```bash
mv /path/to/.silo-home /path/to/.silo-home.old
silo home sync         # recreates .silo-home/ (0700) with dotfiles; logins start fresh
```

Delete `.silo-home.old` once you no longer need it. For per-agent or isolated homes, move the corresponding directory under `.silo-homes/` aside the same way.

## Known limits

- `silo vm` in a project tree boots the golden disk for `silo.yaml`'s `distro` (or `SILOAI_IMAGE` / `[defaults].image`); `.silo/Containerfile` and `silo.yaml` `image:` apply to containers only.
- Host `[podman].args` and `[agent.<name>].podman_args` are ignored in project mode; bake extra tools into the project `Containerfile`.
- Persistent tmux sessions are off in project mode.
- Variants select `image:` by reference only (no per-variant `Containerfile` build).
- `home: none` receives no dotfile sync, pi baseline merge, or Codex file-store setup.
- `workspace: snapshot` excludes `.git` and empty directories, caps at 16 MiB per file / 256 MiB total / 10,000 entries, rejects symlinks and hard links, and compares whole files rather than three-way line merging.
