# The `silo` Command

`silo` is the composable CLI entrypoint for `siloai`. It resolves where to run (container or VM, normal or isolated tier, distro, project variant) and what to run (agent or command), then dispatches to `run.sh` (containers) or `silo-vm.sh` (VMs).

- [Launch grammar](#launch-grammar)
- [Environment tokens](#environment-tokens)
- [Agents](#agents)
- [Examples](#examples)
- [Project commands](#project-commands)
- [Auth commands](#auth-commands)
- [Scoped data and diagnostics](#scoped-data-and-diagnostics)
- [Persistent sessions](#persistent-sessions)
- [Utility flags and environment controls](#utility-flags-and-environment-controls)
- [Wrappers and dispatch precedence](#wrappers-and-dispatch-precedence)
- [Exit codes](#exit-codes)

## Launch grammar

```text
silo [env…] <agent> [-- agent-args]
```

The **last selector token** chooses the agent; earlier tokens modify the environment. Arguments after `--` pass verbatim to the agent.

## Environment tokens

| Token | Meaning |
|---|---|
| `c` / `container` | Run in a rootless OCI container (default). |
| `vm` | Run in a throwaway QEMU VM (Linux only). |
| `x` / `iso` | Isolated tier: pristine sandbox with no host workspace or credentials ([Security and Tiers](security-and-tiers.md#isolated-tier)). |
| `p` / `print` | Print mode: run the agent's non-interactive one-shot command (`claude -p`, `codex exec`, etc.) and exit with no tmux, TTY, or persistence. |
| `deb` / `debian` | Use the Debian image family. |
| `fed` / `fedora` | Use the Fedora image family. |
| `tw` / `tumbleweed` | Use the openSUSE Tumbleweed image family. |
| `@<variant>` | Select a named `silo.yaml` variant (same as `SILOAI_VARIANT=<variant>`; `@default` selects the project default). Requires a project tree ([Configuration](configuration.md#home-modes-and-variants)). |

Environment tokens are optional and order-independent. Unset axes fall back to `config.toml`, then built-in defaults.

## Agents

Select an agent by canonical name or short letter:

| Agent | Name | Letter(s) | In-container binary |
|---|---|---|---|
| Claude Code | `claude` | `c` | `claude` (default arg: `--dangerously-skip-permissions`) |
| Codex | `codex` | `cx` | `codex` |
| Antigravity | `antigravity` | `a`, `agy` | `agy` |
| Vibe | `vibe` | `v` | `vibe` |
| Vibe (ACP) | `vibe-acp` | `va` | `vibe-acp` |
| Pi | `pi` | — | `pi` (when installed in a custom or project layer) |
| Shell | `shell` | `s`, `sh`, `bash` | `bash` (interactive login shell) |

Any token outside this table runs as a raw command inside the container or VM (for example `silo node -- --version`). If the image lacks that binary, the runtime exits `127` with a "not found" message naming it.

## Examples

```bash
silo v                                # container Vibe
silo c                                # container Claude Code
silo vm c                             # VM Claude Code
silo x v                              # isolated container Vibe
silo x vm cx                          # isolated VM Codex
silo fed c                            # Claude Code on Fedora
silo tw c                             # Claude Code on openSUSE Tumbleweed
silo p c -- "fix the failing test"    # one-shot Claude Code; prints answer and exits
silo @ci c                            # Claude Code in the project tree's `ci` variant
silo claude -- --version              # pass --version to claude
silo node -- -e 'console.log(1)'      # arbitrary command passthrough
```

## Project commands

Run these commands from an in-tree or registered project root or any subdirectory below it. See [Configuration](configuration.md#project-homes) and the [Project Homes Runbook](project-homes-runbook.md) for details.

```bash
silo init [--containerfile] [--auth-from <src> [--safe]] [DIR]   # scaffold .silo/{silo.yaml,Containerfile} and .silo-home/
silo init --register [NAME] [DIR]                                # register a workspace under ~/.config/siloai/projects/<name>/
silo home sync [--dry-run] [-v]                                  # snapshot approved host dotfiles into the project home(s)
silo build [--no-cache] [--context-only]                         # build silo-<name>-<tree-id>:latest from the project Containerfile
silo images [--json]                                             # list registered project images and stacks.d stacks (read-only)
silo browser init|build|up|down|status                           # manage the Playwright / chrome-devtools sidecar (browser: true)
silo browser build [--no-cache]                                  # build the tree's sidecar image
silo browser down [--volume]                                     # stop the sidecar and optionally remove its data volume
silo snapshot list|review <run>|diff <run>|drop <run>            # manage runs of workspace: snapshot variants
```

`silo images [--json]` is read-only and never builds, tags, or writes files. It lists every registered project entry with its exact `silo-<name>-<tree-id>:latest` tag (or explicit `image:`), distro, built status, and `workspace_path`, followed by every discovered `stacks.d/` stack. Invalid registry entries or missing workspaces are reported inline (`!` in table output, `status: error` in JSON) without aborting the listing.

`silo nix` is not supported and exits `2`; project toolchains belong in `.silo/Containerfile`, a `stacks.d/` stack, or `mise`.

## Auth commands

Manage per-silo logins without sharing ambient host credentials:

```bash
silo auth list                                                                                                 # list silos holding login files
silo auth status [<target>]                                                                                    # show separate, cloned, host-refresh, or in-progress status
silo auth clone <source> [<target>] [--agent <name>] [--variant <name>] [--identity <name>] [--path <relpath>] [--agent-dir <name>] [--dry-run] [--safe] [--yes]
silo auth login <agent>... [--force] [@<variant>]                                                              # run in-silo login flow(s)
silo auth refresh [<target>] [--agent <name>...] [--dry-run] [--yes] [--force]                                 # refresh Claude/Codex logins from host $HOME
```

- **`silo auth login`** runs each requested agent's login command inside the current silo via `silo shell -- -c`: `codex login --device-auth`, `agy login`, `gh auth login`, `pi` (with a `/login` hint), `vibe`, or `claude auth login` (aliases `cx`, `a`, `v`, `c` are accepted). For `vibe` and `claude`, it skips the interactive login and prints a note when `MISTRAL_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN` is already granted by `data_env`, `data_env_file`, or `data_keyring` (respecting variant `data_env` allowlists; `legacy` never counts as granted; `--force` runs the login anyway). Each login sets `SILOAI_HOME_AGENT` to the target agent (except `gh`) so `home_mode: per-agent` trees log into `agent-<agent>`. Missing or unknown agent names exit `2`.
- **`silo auth clone`** plans the copy before writing, refuses `legacy` targets, serializes clones per target home, writes files `0600` via `O_NOFOLLOW`, and records provenance. Pass `--safe` to skip rotating OAuth files (`.claude/.credentials.json`, `.claude.json`, `.codex/auth.json`) so cloning does not log the source silo out.
- **`silo auth refresh`** restores stale Claude and Codex login files from host `$HOME`, keeps `0600` timestamped backups of replaced files, and refuses when a live session holds the target home unless `--yes` is passed.

Full rules and provenance formats are in [Configuration](configuration.md#on-demand-auth-cloning-and-login-management-silo-auth).

## Scoped data and diagnostics

```bash
silo data <agent>                                               # print scoped home and config paths for <agent>
silo data <agent> import <source-file> <home-relative-target>   # copy one regular file into the scoped config store (mounted :ro)
silo diagnostics <agent> [vm]                                   # emit sanitized protection metadata JSON for the resolved policy
silo scan --stdin | --root PATH                                 # scan explicitly selected bytes or files for secret-like patterns
```

See [Configuration](configuration.md#scoped-data-policy) and [Security and Tiers](security-and-tiers.md#safe-diagnostics-and-opt-in-scanning).

## Persistent sessions

A persistent session survives detaching (terminal close, dropped SSH, or remote VPS use) and reconnects on the next launch, while cleaning up automatically when the agent exits normally.

### Session policy (`persist`)

Configure `[defaults].persist` or `[agent.<name>].persist` in `config.toml`:

| Value | Behavior |
|---|---|
| `smart` *(default)* | Persist interactive (TTY) sessions only; piped, print-mode, and CI invocations remain ephemeral. |
| `always` | Persist regardless of TTY. |
| `never` | Destroy on exit (`run --rm`). |

Limits on persistence:

- The isolated tier (`x` / `iso`) never persists.
- Raw `shell` and arbitrary commands do not persist.
- `scoped` and `project` launches currently force `persist=never` (one-shot containers/VMs); persistent tmux sessions apply only to the deprecated `legacy` profile.
- **Session key:** `project($PWD) + agent + runtime + tier + distro`. Re-running the same `silo <agent>` in the same project reconnects to that session; changing project, agent, runtime, or distro opens a separate session.

### Containers and VMs

- **Containers:** A persistent container runs detached with `rootfs/opt/siloai/bin/silo-session` (mounted read-only over the baked copy) managing a `tmux` server and a hold loop. Detach with `Ctrl-b d` to keep the container running; when the agent exits, the hold loop ends and `--rm` removes the container. Container labels (`siloai.managed=1`, `siloai.agent`, `siloai.project`, etc.) back `silo ls`.
- **VMs:** QEMU daemonizes into its own session and writes metadata (`qemu` PID, SSH port, overlay path, helper PIDs) to `~/.local/state/siloai/vms/<key>.json`. On reconnect, `silo vm <agent>` re-attaches to the running VM's `tmux` session. When the attach returns, `silo-vm.sh` checks whether the `tmux` session still exists: if so, the VM stays up; otherwise, the guest powers off and the overlay and registry entry are removed after QEMU exits (`SILOAI_VM_POWEROFF_WAIT`, default `30` s). A QEMU process that does not exit cleanly or cannot be inspected retains its registry entry so `silo ls` and `silo stop` still find it. `silo stop` waits `SILOAI_VM_STOP_WAIT` seconds (default `10`) after signalling QEMU before reporting it as still running.

### Managing sessions

```bash
silo ls                    # list live container and VM sessions
silo attach [name]         # attach (0 sessions -> error, 1 -> auto-attach, N -> interactive picker)
silo stop <name>           # stop one container session
silo stop vm:<key8>        # stop one VM session
silo stop --all            # stop all live sessions
silo new <env…> <agent>    # force a fresh session (sets SILOAI_SESSION_NEW=1), skipping reconnect
```

A session selector must be a session name, a full container ID, or a unique prefix of 12–64 lowercase hex digits; anything else is refused. `silo stop --all` stops the exact container IDs it listed without re-resolving names and exits non-zero if any session fails to stop.

## Utility flags and environment controls

```bash
silo config                # print the resolved config.toml path and whether it exists
silo --version             # also -V: pack PACK-INFO.json version, Git revision, or "unknown"
silo --help                # usage summary
```

- **`SILOAI_DRYRUN=1`** prints the resolved launch plan and full container or QEMU command without executing anything (secret values redacted). It covers agent launches only; `silo build` ignores it (use `silo build --context-only` instead).
- **`SILOAI_DEBUG=1`** prints a redacted one-line resolution and argv trace to stderr.

## Wrappers and dispatch precedence

`wrappers/install.sh` generates one short and one long alias for every `{agent} x {normal | iso} x {container | vm}` combination (`sc`, `xsc`, `svmc`, `xsvmc`, `silo-claude`, `silo-iso-claude`, `silo-vm-claude`, `silo-vm-iso-claude`). Wrappers simply `exec silo <selectors> -- "$@"`.

For each axis (`runtime`, `tier`, `distro`, `persist`), precedence is:

1. Environment variable override (`SILOAI_*`)
2. Explicit CLI token (`vm`, `x`, `fed`, `@variant`, etc.)
3. `[agent.<name>]` in `config.toml`
4. `[defaults]` in `config.toml`
5. Built-in default

`silo` exports `SILOAI_DISTRO` and executes `run.sh` or `silo-vm.sh` with `--isolated`, `--print`, and `--variant <name>` as needed. Both runners also accept `SILOAI_ISOLATED`, `SILOAI_PRINT`, and `SILOAI_VARIANT` directly.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success (or agent exited cleanly). |
| `1` | Runtime, build, or general execution failure; degraded status in `silo browser status`; secret pattern match in `silo scan`. |
| `2` | Usage error, invalid configuration, policy or security refusal (for example unsupported runtime, missing base/project image, unsafe path, or refused variant). |
| `3` | Sidecar not running (`silo browser status`), incomplete scan coverage (`silo scan`), or missing optional gate tool (`shellcheck-gate.sh`). |
| `127` | Unrecognized command token passed through as a raw binary that does not exist inside the image. |

Agent runs propagate the agent's own exit code when the agent executes.
