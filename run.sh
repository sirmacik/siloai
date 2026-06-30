#!/usr/bin/env bash
# run.sh [--isolated] [--print] [--variant <name>] [--] <agent|cmd> [args...] — run a siloai agent/command in
# the container with the caller's home config bind-mounted and host-UID file ownership.
#
#   run.sh claude            # claude (sandboxed; --dangerously-skip-permissions baked)
#   run.sh shell             # interactive bash in the container
#   run.sh <cmd> [args...]   # arbitrary command passthrough
#
# Container HOME is fixed at /home/dev; host ~/X maps to /home/dev/X, so it works
# regardless of host username. Only paths that EXIST on the host are mounted.
set -euo pipefail
_here_d="${0%/*}"; [ "$_here_d" != "$0" ] || _here_d=.
HERE="$(cd "${_here_d:-/}" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/launch.sh
. "$HERE/lib/launch.sh"
siloai_launch_cache_init
siloai_launch_options "$@" || exit
set -- ${LAUNCH_ARGV[@]+"${LAUNCH_ARGV[@]}"}

# WARN: siloai_runtime exits 2 for Apple `container` (docs/docker-and-apple-container.md); only these two are wired.
_siloai_runtime_var RT || exit $?
case "$RT" in
  podman|docker) ;;
  *) echo "run.sh: runtime '$RT' not supported — use podman or docker (SILOAI_RUNTIME)" >&2; exit 1 ;;
esac
# WHY: probe Docker Desktop once; the user mapping, the tmpfs owner and child helpers read the result.
if [ "$RT" = docker ] && [ -z "${SILOAI_DOCKER_DESKTOP:-}" ]; then
  if siloai_docker_desktop docker; then export SILOAI_DOCKER_DESKTOP=1; else export SILOAI_DOCKER_DESKTOP=0; fi
fi
if [ "$RT" = podman ] && [ -z "${SILOAI_PODMAN_REMOTE:-}" ]; then
  if siloai_podman_remote podman; then export SILOAI_PODMAN_REMOTE=1; else export SILOAI_PODMAN_REMOTE=0; fi
fi
_siloai_host_gateway_var GW "$RT"   # host-gateway hostname for this runtime

agent="${1:?usage: run.sh [--isolated] [--print] [--variant <name>] [--] <agent|cmd> [args...]}"; shift || true

# agent metadata (bin, default args, state dirs) comes from the shared registry lib/agents.sh, read
# through lib/launch.sh. A named agent gets only its own dirs (isolation); shell/regen/arbitrary cmds
# get the union.
# PERSIST_EXTRA=1 → create the agent's own state dirs on the host and mount them
# (state survives across runs + the mount is dev-owned, avoiding the EACCES from a
# bind-created root-owned parent). Off for shell/union (don't mass-create dirs).
siloai_agent_select "$agent"
canon="$LAUNCH_CANON"; bin="$LAUNCH_BIN"; extra=( ${LAUNCH_DIRS[@]+"${LAUNCH_DIRS[@]}"} ); PERSIST_EXTRA=0
case "$LAUNCH_KIND:$canon" in
  agent:*)    PERSIST_EXTRA=1 ;;
  # WHY: regen runs rulesync IN the container, where rulesync lives, so the generated hooks reference
  # container paths; it mounts the rulesync source, ~/bin and every agent's output dirs.
  *:regen)    bin=/home/dev/bin/regen-global-rulesync.sh; agent_all_dirs
              extra=( "${A_ALL_DIRS[@]}" .rulesync rulesync.jsonc bin ); PERSIST_EXTRA=1 ;;
  command:*)  agent_all_dirs; extra=( "${A_ALL_DIRS[@]}" ) ;;
esac

# config: per-agent CLI args + podman args (precedence: config > built-in)
# [agent.<canon>].args REPLACES the baked defargs; [podman].args + per-agent
# podman_args become extra `podman run` flags.
defargs=()
if [ "$LAUNCH_PRINT" != 1 ]; then
  siloai_agent_args "$canon" interactive run.sh; defargs=( ${LAUNCH_ARGS[@]+"${LAUNCH_ARGS[@]}"} )
fi
_pg=(); _pga=()
_siloai_config_get_var _pg_raw podman args
[ -z "$_pg_raw" ] || read -r -a _pg <<< "$_pg_raw"
_siloai_config_get_var _pga_raw "agent.$canon" podman_args
[ -z "$_pga_raw" ] || read -r -a _pga <<< "$_pga_raw"
podargs=( ${_pg[@]+"${_pg[@]}"} ${_pga[@]+"${_pga[@]}"} )
if [ -n "${SILOAI_HOME_AGENT:-}" ]; then
  # WHY: per-agent homes are keyed by the agent; a shell or one-off command (logins, inspection)
  # borrows a named agent's home instead of getting a home of its own.
  _home_agent="$(agent_resolve "$SILOAI_HOME_AGENT" 2>/dev/null)" && [ "$_home_agent" != shell ] \
    || { echo "siloai: SILOAI_HOME_AGENT must name an agent (claude, codex, pi, …), not '$SILOAI_HOME_AGENT'" >&2; exit 2; }
  [ "$PERSIST_EXTRA" = 0 ] \
    || { echo "siloai: SILOAI_HOME_AGENT applies to shell and plain commands, not to the agent '$canon'" >&2; exit 2; }
  export SILOAI_HOME_AGENT="$_home_agent"
fi
# shellcheck source=lib/data-policy.sh
. "$HERE/lib/data-policy.sh"
siloai_data_profile "$canon"
if { [ "$DATA_PROFILE" = project ] || [ "$DATA_PROFILE_DEFAULT" = 1 ]; } && [ "${#podargs[@]}" -gt 0 ]; then
  # WHY: host-wide runtime flags (e.g. a tool mount) predate project images and the scoped default
  # (ticket-138); project mode bakes such tools into silo-<name> instead, so the flags are dropped rather
  # than failing the launch. An explicitly selected scoped profile still refuses them.
  _ignored=()
  [ "${#_pg[@]}" -eq 0 ] || _ignored+=( "[podman].args" )
  [ "${#_pga[@]}" -eq 0 ] || _ignored+=( "[agent.$canon].podman_args" )
  _siloai_config_file_var _cfg_file
  if [ "$DATA_PROFILE" = project ]; then
    siloai_raw_args_notice "siloai: project: ignoring ${_ignored[*]} from $_cfg_file (raw runtime args are not used in project mode)"
  else
    siloai_raw_args_notice "siloai: scoped: ignoring ${_ignored[*]} from $_cfg_file (raw runtime args apply only to an explicit data_profile = \"legacy\")"
  fi
  podargs=()
fi
# image precedence: SILOAI_IMAGE > silo.yaml image > host config layer/distro resolution.
# WARN: a project resolves the fallback only after its plan, so a pinned silo.yaml image
# works even where the host's layer/distro resolution would fail.
IMAGE=""
if [ "$DATA_PROFILE" != project ]; then _siloai_image_var IMAGE || exit $?; fi
siloai_data_policy "$canon" "$RT" "$IMAGE" "${podargs[*]-}"
if [ "$DATA_PROFILE" = project ]; then
  IMAGE="${SILOAI_IMAGE:-$DATA_PROJECT_IMAGE}"
  if [ -z "$IMAGE" ]; then _siloai_image_var IMAGE || exit $?; fi
  # WHY: only the tag `silo build` produces for this tree can be fixed by `silo build`, wherever it
  # was configured; any other ref is left to the runtime to pull.
  if [ -z "${SILOAI_DRYRUN:-}" ] && [ -n "$DATA_DERIVED_IMAGE" ] && [ "$IMAGE" = "$DATA_DERIVED_IMAGE" ]; then
    # WHY (ticket-195): the image belongs to the .silo tree, not to the directory the launch started in, so
    # every refusal names that tree; a missing image is offered a build only on a terminal.
    _siloai_image_hint() {
      echo "siloai: project image $IMAGE $1; run: silo build (from $DATA_TREE or below)" >&2
      echo "siloai: the image belongs to the project config at ${DATA_SILO_DIR:-$DATA_TREE/.silo} and is shared by every directory below $DATA_TREE" >&2
    }
    _siloai_inspect_image() {
      "$RT" image inspect --format '{{.Id}} {{index .Config.Labels "io.siloai.project.tree"}} {{index .Config.Labels "io.siloai.distro"}}' "$IMAGE" 2>/dev/null
    }
    if ! _binding="$(_siloai_inspect_image)"; then
      _siloai_image_hint "is not built"
      if [ -t 0 ] && [ -t 2 ] && [ -z "${SILOAI_NO_BUILD_PROMPT:-}" ]; then
        printf 'siloai: Build it now? [Y/n] ' >&2
        _ans=""; read -r _ans || _ans=n
        case "$_ans" in
          ""|[Yy]|[Yy][Ee][Ss]) ;;
          *) exit 2 ;;
        esac
        # WARN: the same entry point as `silo build`, run from the owning tree so it resolves that tree.
        (cd "$DATA_TREE" && "$HERE/silo" build >&2) || exit $?
        _binding="$(_siloai_inspect_image)" || { _siloai_image_hint "is still not built after silo build"; exit 2; }
      else
        exit 2
      fi
    fi
    read -r _image_id _tree_id _built <<< "$_binding"
    if [ -z "$_image_id" ] || [ "$_tree_id" != "$DATA_TREE_ID" ]; then
      _siloai_image_hint "is not bound to this tree"; exit 2
    fi
    if [ "$_built" != "$DATA_DISTRO" ]; then
      echo "siloai: project image $IMAGE was built on $_built, but silo.yaml selects distro: $DATA_DISTRO; run: silo build (from $DATA_TREE or below)" >&2
      echo "siloai: the image belongs to the project config at ${DATA_SILO_DIR:-$DATA_TREE/.silo} and is shared by every directory below $DATA_TREE" >&2
      exit 2
    fi
    IMAGE="$_image_id"
  fi
fi

# print mode (--print / SILOAI_PRINT=1): swap the agent's default args for its non-interactive one-shot
# invocation, so it answers the prompt ("$@") and exits without awaiting input. The run is direct —
# no tmux, no TTY, no persist. [agent.<canon>].print_args overrides the built-in.
PRINT="$LAUNCH_PRINT"
if [ "$PRINT" = 1 ]; then
  siloai_agent_args "$canon" print run.sh || exit
  defargs=( ${LAUNCH_ARGS[@]+"${LAUNCH_ARGS[@]}"} )
fi

# shared bindings (host ~/X -> /home/dev/X), mounted only if present on host.
# WHY: ~/.rulesync is not mounted: it is the rulesync *source*, a Stow link farm whose
# targets dangle in the container. Agents read their own generated dirs (~/.claude, ~/.codex, …).
shared=( .serena .claude-mem \
         .config/nvim .local/share/nvim .local/state/nvim \
         .cache .npm .local/share/uv )
# sensitive credential dirs — default READ-ONLY (agents only read them; writing risks key/
# authorized_keys tampering). Policy via [agent.<name>]/[defaults].mount_creds = ro (default) |
# rw | none (don't mount at all). .gnupg is deliberately NOT mounted.
creds=( .config/gh .config/git .gitconfig .aws .ssh .azure )

mounts=(); envargs=(); addhost=(); harden=(); bind_security=(); workdir="$PWD"; _ensured_id=""
if [ "$LAUNCH_ISOLATED" = 1 ]; then
  # tier 3: full sandbox — mount NOTHING, forward NO secrets, clean workdir
  # (silo x / --isolated, or SILOAI_ISOLATED=1 from the xs*/xsvm* wrappers). Network stays on so
  # the agent can reach the API; auth is a fresh login inside the ephemeral box.
  harden=( --cap-drop=ALL --security-opt=no-new-privileges )
  workdir=/home/dev
elif [ "$DATA_PROFILE" = scoped ] || [ "$DATA_PROFILE" = project ]; then
  # WARN: the launch input check skips the home's caches; each cache directory holding a socket, pipe, device or
  # browser profile (DATA_HOME_MASKS, silo-core trusted_inputs cache_masks) is hidden under an empty tmpfs.
  home_masks=()
  if [ -n "${DATA_HOME_MASKS:-}" ] && [ "$DATA_HOME_MASKS" != "[]" ]; then
    mapfile -t home_masks < <(jq -r '.[]' <<< "$DATA_HOME_MASKS")
  fi
  for _mask in ${home_masks[@]+"${home_masks[@]}"}; do
    echo "siloai: trusted inputs: hiding ~/$_mask from the agent (a socket, pipe or browser profile in a cache)" >&2
  done
  _tmpfs_owner=""
  if [ "${#home_masks[@]}" -gt 0 ] || { [ "$DATA_PROFILE" = project ] && [ -z "$DATA_HOME" ]; }; then
    _siloai_tmpfs_owner_var _tmpfs_owner "$RT"
  fi
  state_flags=()
  [ -z "${SILOAI_DRYRUN:-}" ] || state_flags+=( --dry-run )
  if [ "$DATA_PROFILE" = project ]; then
    if [ -n "$DATA_HOME" ]; then
      # WHY (ticket-136): the sidecar ensure runs in the prepare process when nothing has to be checked first;
      # a podman remote client checks the machine's configuration before any container starts, so it keeps
      # the separate ensure below.
      _ensure=()
      _browser_flag=false
      if [ -n "${DATA_BROWSER:-}" ]; then
        _browser_flag=true
        if [ "${DATA_NETWORK:-open}" = open ] && [ -z "${SILOAI_DRYRUN:-}" ] && [ "${SILOAI_PODMAN_REMOTE:-0}" != 1 ]; then
          _ensure=( --browser-ensure --runtime "$RT" )
        fi
      fi
      _ensured_id="$(siloai_core project_home prepare --tree "$DATA_TREE" --project-home "$DATA_HOME" \
        --inherit "$DATA_INHERIT" --seed "$DATA_SNAPSHOT" --browser "$_browser_flag" \
        ${state_flags[@]+"${state_flags[@]}"} ${_ensure[@]+"${_ensure[@]}"})"
      mounts+=( -v "$DATA_HOME:/home/dev" )
      for _mask in ${home_masks[@]+"${home_masks[@]}"}; do
        mounts+=( --tmpfs "/home/dev/$_mask:rw,nosuid,nodev,exec,size=4g,mode=0700,$_tmpfs_owner" )
      done
    else
      # home: none — nothing persists; the owner option makes the tmpfs writable by the run user.
      mounts+=( --tmpfs "/home/dev:rw,nosuid,nodev,exec,size=4g,mode=0700,$_tmpfs_owner" )
    fi
    if [ -n "${SILOAI_DRYRUN:-}" ]; then
      printf 'siloai: project: tree=%s home=%s workspace=%s image=%s\n' \
        "$DATA_TREE" "${DATA_HOME:-tmpfs}" "$DATA_WORKSPACE" "$IMAGE" >&2
      printf 'siloai: project: variant=%s home_mode=%s harden=%s network=%s snapshot=%s inherit=%s browser=%s\n' \
        "${DATA_VARIANT:-default}" "$DATA_HOME_MODE" "$DATA_HARDEN" "$DATA_NETWORK" "$DATA_SNAPSHOT" "$DATA_INHERIT" \
        "${DATA_BROWSER:-off}" >&2
      printf 'siloai: project: grants env=%s gh=%s withheld=%s\n' "${DATA_ENV_NAMES:-none}" "$DATA_GH" "${DATA_WITHHELD:-none}" >&2
    fi
    if [ "$DATA_WORKSPACE_SOURCE" = snapshot ]; then
      # WARN: only the snapshot's workspace/ is mounted; the live tree, baseline/, staged/ and
      # manifest.json stay host-only, and a failed snapshot never falls back to the live mount.
      _snap_op=create; [ -z "${SILOAI_DRYRUN:-}" ] || _snap_op=plan
      _snap="$(printf '%s\n' "$DATA_PLAN_JSON" | siloai_core project_snapshot "$_snap_op" --agent "$canon")" || exit 2
      siloai_json_vars "$_snap" _snap_run=.run _snap_ws=.workspace || exit 2
      if [ -n "${SILOAI_DRYRUN:-}" ]; then
        printf 'siloai: project: workspace=snapshot would create %s (mounted: %s); nothing created in a dry run\n' \
          "$_snap_run" "$_snap_ws" >&2
      else
        printf 'siloai: project: workspace snapshot %s; review with: silo snapshot review %s\n' "$_snap_run" "$_snap_run" >&2
      fi
      mounts+=( -v "$_snap_ws:$DATA_WORKSPACE" )
    else
      mounts+=( -v "$DATA_WORKSPACE:$DATA_WORKSPACE" )
    fi
    envargs+=( -e "PATH=$SILOAI_CONTAINER_PATH" )
    workdir="$DATA_WORKDIR"
  else
    selected_config="$(siloai_core state_store prepare --home "$DATA_HOME" --config "$DATA_CONFIG" \
      --runtime "$RT" ${state_flags[@]+"${state_flags[@]}"})"
    mounts+=( -v "$DATA_HOME:/home/dev" -v "$PWD:$PWD" )
    for _mask in ${home_masks[@]+"${home_masks[@]}"}; do
      mounts+=( --tmpfs "/home/dev/$_mask:rw,nosuid,nodev,exec,size=4g,mode=0700,$_tmpfs_owner" )
    done
    while IFS= read -r config_mount; do
      [ -z "$config_mount" ] || mounts+=( -v "$config_mount" )
    done <<< "$selected_config"
  fi
  envargs+=( -e XDG_CONFIG_HOME=/home/dev/.config -e XDG_DATA_HOME=/home/dev/.local/share \
             -e XDG_STATE_HOME=/home/dev/.local/state -e XDG_CACHE_HOME=/home/dev/.cache \
             -e LLM_USER_PATH=/home/dev/.config/llm )
  # WHY: granted names are forwarded by name only, so a URL carrying a key never reaches the argv;
  # a *URL* value still gets the localhost -> host-gateway rewrite the legacy profile applies.
  siloai_env_collect "$GW" || exit 2
  for v in ${ENV_SET[@]+"${ENV_SET[@]}"}; do envargs+=( -e "$v" ); done
  # WARN: --add-host is refused with --network=none and with a joined (browser) network namespace.
  if [ "$ENV_NEEDHOST" = 1 ] && [ "${DATA_NETWORK:-open}" = open ] && [ -z "${DATA_BROWSER:-}" ]; then
    addhost=( "--add-host=$GW:host-gateway" )
  fi
  if [ "$DATA_GH" = true ]; then
    [ -n "${SILOAI_DRYRUN:-}" ] || siloai_gh_token true || exit 2
    envargs+=( -e GH_TOKEN )
  fi
else
  # shared dirs: mount only if present on host (never create).
  for rel in "${shared[@]}"; do
    [ -e "$HOME/$rel" ] || continue
    mounts+=( -v "$HOME/$rel:/home/dev/$rel" )
  done
  # credential dirs per mount_creds policy: ro (default, agents never need to write them) |
  # rw | none.
  _siloai_setting_var mount_creds "$canon" mount_creds ro
  case "$mount_creds" in ro|rw|none) ;; *) siloai_warn "mount_creds '$mount_creds' invalid -> ro"; mount_creds=ro ;; esac
  if [ "$mount_creds" != none ]; then
    _cflag=""; [ "$mount_creds" = ro ] && _cflag=":ro"
    for rel in "${creds[@]}"; do
      [ -e "$HOME/$rel" ] || continue
      mounts+=( -v "$HOME/$rel:/home/dev/$rel$_cflag" )
    done
  fi
  # agent state dirs: existing files mount as-is (.claude.json, rulesync.jsonc);
  # dirs are created on host when PERSIST_EXTRA (persist + dev-owned mount).
  for rel in "${extra[@]}"; do
    if [ -f "$HOME/$rel" ]; then
      mounts+=( -v "$HOME/$rel:/home/dev/$rel" )
    else
      [ "$PERSIST_EXTRA" = 1 ] && mkdir -p "$HOME/$rel"
      [ -d "$HOME/$rel" ] && mounts+=( -v "$HOME/$rel:/home/dev/$rel" )
    fi
  done
  # optional large local-model dir (read-only)
  [ -e "$HOME/csync/ai-models" ] && mounts+=( -v "$HOME/csync/ai-models:/home/dev/csync/ai-models:ro" )
  # working dir = current dir (host path, owned by host uid == dev inside)
  mounts+=( -v "$PWD:$PWD" )

  llm_sources=()
  for ((i=1; i<${#mounts[@]}; i+=2)); do llm_sources+=( "${mounts[i]}" ); done
  _siloai_config_file_var _cfg_file
  llm_plan="$(siloai_core llm_mounts --config "$_cfg_file" "$HOME" "$mount_creds" "${llm_sources[@]}")"
  while IFS= read -r llm_mount; do
    [ -z "$llm_mount" ] || mounts+=( -v "$llm_mount" )
  done <<< "$llm_plan"

  # env passthrough: forward agent/proxy env the per-project direnv exports (legacy allowlist, extra
  # vars via SILOAI_ENV="FOO BAR"). *_URL pointing at host localhost is rewritten to the host gateway
  # so a host-run proxy (bifrost) is reachable.
  # Every value is forwarded by NAME (`-e VAR`, inherited from this process's env, rewritten *_URL
  # included) so it never lands on the `podman run` argv (world-readable via `ps`/cmdline).
  # WHY: a URL may carry a key (`?key=`, `user:token@`), so a *_URL is no safer to show than a token.
  siloai_env_collect "$GW" || exit 2
  for v in ${ENV_SET[@]+"${ENV_SET[@]}"}; do envargs+=( -e "$v" ); done
  [ "$ENV_NEEDHOST" != 1 ] || addhost=( "--add-host=$GW:host-gateway" )

  # gh keeps its token in the host OS keyring, which the container can't reach — gh
  # would fall back to the (tokenless) mounted hosts.yml and 401. Forward the live
  # token so in-container `gh` works. (host must have gh + be logged in)
  if siloai_gh_token false; then envargs+=( -e GH_TOKEN ); fi   # inherit, off the argv
fi

# Podman's default MCS label cannot access arbitrary home-directory bind mounts under enforcing SELinux;
# a hardened launch gets its limits instead (siloai_container_security). The isolated tier mounts nothing,
# so it keeps the labels and its own cap-drop unless its policy hardens it.
if [ "$LAUNCH_ISOLATED" != 1 ] || [ "${DATA_HARDEN:-false}" = true ]; then
  siloai_container_security "$RT" || exit 2
  harden=( ${RT_HARDEN[@]+"${RT_HARDEN[@]}"} ); bind_security=( ${RT_BIND_SECURITY[@]+"${RT_BIND_SECURITY[@]}"} )
fi

# interactive TTY only when attached to one — never in print mode (one-shot, non-interactive).
# Without a TTY, stdin is still forwarded (-i) so stdio protocols work: an editor driving an ACP
# adapter (`silo claude-agent-acp`, `silo va`) or an MCP server speaks JSON-RPC over the pipe.
ttyflag=(); stdinkeys=()
if [ "$PRINT" != 1 ]; then
  if [ -t 0 ] && [ -t 1 ]; then ttyflag=(-it); elif [ ! -t 0 ]; then ttyflag=(-i); fi
  # WHY: Podman's attach scans stdin for the detach keys (default ctrl-p,ctrl-q) even without a TTY,
  # so a piped byte stream (ACP, MCP) could lose those bytes; an empty sequence disables detaching.
  # WARN: it goes after the configured podman args (the last --detach-keys wins), so they cannot re-enable it.
  _siloai_basename_var _rt_base "$RT"
  if [ ! -t 0 ] && [ "$_rt_base" = podman ]; then stdinkeys=( --detach-keys= ); fi
fi

# assemble the run invocation as an array so SILOAI_DRYRUN can print it.
# runtime-specific uid mapping: podman keep-id, docker --user.
network=(); transport=(); browser_id=""
# WARN: scoped, project and isolated launches grant environment and files only explicitly, so
# containers.conf and mounts.conf defaults must not add more: env_host=true would copy the launcher's whole
# environment, and mounts.conf entries (host secrets, subscriptions) are added to every container. Podman's
# *_proxy forwarding stays on: existing launches depend on a proxy the user exported on purpose.
# A remote client (podman machine) rejects both flags; the machine's own configuration is checked instead.
# Only an explicit legacy launch keeps the runtime's defaults (siloai_launch_host_defaults_off).
host_defaults_off=0; ! siloai_launch_host_defaults_off || host_defaults_off=1
siloai_container_base "$RT" "$host_defaults_off"
uargs=( ${RT_USER[@]+"${RT_USER[@]}"} ); rtglobal=( ${RT_GLOBAL[@]+"${RT_GLOBAL[@]}"} )
rtdefaults=( ${RT_DEFAULTS[@]+"${RT_DEFAULTS[@]}"} )
if [ "$host_defaults_off" = 1 ] && [ -z "${SILOAI_DRYRUN:-}" ]; then
  siloai_podman_remote_policy_check "$RT" || exit 2
fi
if [ "${DATA_NETWORK:-open}" != open ]; then
  network=( --network=none )
elif [ -n "${DATA_BROWSER:-}" ]; then
  # WARN: the plan only allows this with network: open; the sidecar's namespace has ordinary egress.
  network=( "--network=container:$DATA_BROWSER" )
  if [ -z "${SILOAI_DRYRUN:-}" ]; then
    # WHY: ensure validates one container; joining that container's ID, not the name, means a
    # container that takes over the name afterwards is never joined.
    if [ -n "${_ensured_id:-}" ]; then
      browser_id="$_ensured_id"
    else
      browser_id="$(cd "$DATA_TREE" && siloai_core browser ensure --runtime "$RT")" || exit 2
    fi
    [[ "$browser_id" =~ ^[0-9a-f]{12,64}$ ]] \
      || { echo "siloai: browser: ensure returned no container ID for $DATA_BROWSER" >&2; exit 2; }
    network=( "--network=container:$browser_id" )
  else
    echo "siloai: project: joins browser sidecar $DATA_BROWSER (started by the launch when not running)" >&2
  fi
elif [ "$DATA_PROFILE" = project ]; then
  _siloai_project_network_var _pnet "$RT"
  [ -z "$_pnet" ] || network=( "$_pnet" )
fi
if [ "${DATA_NETWORK:-open}" = gateway ]; then
  # WHY: the gateway is a host Unix socket bind-mounted into the container; a socket on the macOS host is not
  # expected to work through the Docker Desktop or podman machine VM file sharing (docs/macos.md).
  _siloai_uname_s_var _os
  if [ "$_os" = Darwin ] || [ "${SILOAI_DOCKER_DESKTOP:-0}" = 1 ]; then
    echo "siloai: network: gateway is not supported on macOS or Docker Desktop (a host Unix socket does not cross the VM);" \
         "use network: open or none for this variant" >&2
    exit 2
  fi
  mounts+=( -v "$DATA_GATEWAY_SOCKET:/run/siloai-gateway.sock:ro"
    -v "$HERE/lib/transport.py:/opt/siloai-transport.py:ro" )
  transport=( python3 /opt/siloai-transport.py run --socket /run/siloai-gateway.sock )
  [ -n "${SILOAI_GATEWAY_IDLE_TIMEOUT:-}" ] && transport+=( "--idle-timeout=$SILOAI_GATEWAY_IDLE_TIMEOUT" )
  [ -n "${SILOAI_GATEWAY_TOTAL_TIMEOUT:-}" ] && transport+=( "--total-timeout=$SILOAI_GATEWAY_TOTAL_TIMEOUT" )
  [ -n "${SILOAI_GATEWAY_SEND_TIMEOUT:-}" ] && transport+=( "--send-timeout=$SILOAI_GATEWAY_SEND_TIMEOUT" )
  transport+=( -- )
fi
CTR_RUNTIME="$RT"; CTR_IMAGE="$IMAGE"; CTR_WORKDIR="$workdir"
CTR_GLOBAL=( ${rtglobal[@]+"${rtglobal[@]}"} ); CTR_USER=( ${uargs[@]+"${uargs[@]}"} )
CTR_DEFAULTS=( ${rtdefaults[@]+"${rtdefaults[@]}"} ); CTR_HARDEN=( ${harden[@]+"${harden[@]}"} )
CTR_BIND_SECURITY=( ${bind_security[@]+"${bind_security[@]}"} ); CTR_NETWORK=( ${network[@]+"${network[@]}"} )
CTR_ENV=( ${envargs[@]+"${envargs[@]}"} ); CTR_ADDHOST=( ${addhost[@]+"${addhost[@]}"} )
CTR_MOUNTS=( ${mounts[@]+"${mounts[@]}"} ); CTR_EXTRA=( ${podargs[@]+"${podargs[@]}"} )
CTR_TRANSPORT=( ${transport[@]+"${transport[@]}"} ); CTR_TTY=( ${ttyflag[@]+"${ttyflag[@]}"} )
CTR_STDIN=( ${stdinkeys[@]+"${stdinkeys[@]}"} )
siloai_container_argv run "$bin" ${defargs[@]+"${defargs[@]}"} "$@"
cmd=( "${CONTAINER_ARGV[@]}" )

# print the podman argv with secret env VALUES redacted — never leak tokens to stderr/
# logs, even under SILOAI_DEBUG. Non-secret args (incl. *_URL) are shown verbatim.
_print_cmd() {
  local a
  for a in "${cmd[@]}"; do
    case "$a" in
      # redact any NAME=value whose NAME *looks* secret — heuristic, not a static list, so a
      # SILOAI_ENV-forwarded secret can't slip through. Most secrets are now passed by
      # name via `-e VAR` (no value here at all — t37/SEC-02); this is belt-and-suspenders.
      *TOKEN=*|*KEY=*|*SECRET*=*|*PASSWORD*=*|*PASSWD*=*|*HEADERS=*|*CREDENTIAL*=*)
        printf '%q ' "${a%%=*}=REDACTED" ;;
      *) printf '%q ' "$a" ;;
    esac
  done; printf '\n'
}
# persistent sessions: survive detach, clean on agent-exit (persist = smart|always|never, default smart;
# siloai_launch_persist). Model: a detached container whose main process (rootfs silo-session) runs the
# agent in tmux and holds the container until the agent's session ends — then `--rm` reaps it. Detaching
# (tmux Ctrl-b d) leaves it running; a later `silo <agent>` re-attaches.
siloai_launch_persist "$canon"; persist="$LAUNCH_PERSIST"
# WHY: re-attaching is `exec -it … tmux attach`, which needs a terminal; a piped stdio launch (an editor
# driving an ACP adapter) runs directly even when persist = "always".
[ -t 0 ] || persist=never
if [ "$persist" != never ]; then
  _siloai_distro_var _session_distro || exit $?
  key="$(siloai_launch_session_key "$canon" "$RT" "$_session_distro")"
  # WARN: the -llm2-<mount_creds> suffix is kept: a session started by an earlier launcher is found again only by
  # this exact name, and `silo ls`/`silo attach` show it to the user.
  name="siloai-$key-llm2-$mount_creds"
  attach=( "$RT" exec -it "$name" tmux attach -t main )
  running=0
  if [ -z "${SILOAI_SESSION_NEW:-}" ] \
     && "$RT" ps --filter "name=^${name}$" --filter status=running --format '{{.Names}}' 2>/dev/null | grep -x "$name" >/dev/null; then
    running=1
  fi
  # WHY: the host copy is mounted over the baked one, so images built before silo-session keep working.
  CTR_SESSION_HELPER=/opt/siloai/bin/silo-session; CTR_SESSION_NAME="$name"
  CTR_SESSION_LABELS=( --label siloai.managed=1 --label "siloai.agent=$canon"
          --label "siloai.project=$PWD" --label "siloai.runtime=$RT"
          --label "siloai.distro=$_session_distro" )
  CTR_MOUNTS+=( -v "$HERE/rootfs$CTR_SESSION_HELPER:$CTR_SESSION_HELPER:ro" )
  siloai_container_argv session "$bin" ${defargs[@]+"${defargs[@]}"} "$@"
  start=( "${CONTAINER_ARGV[@]}" )
  if [ -n "${SILOAI_DRYRUN:-}" ]; then
    if [ "$running" = 0 ]; then cmd=( "${start[@]}" ); _print_cmd; fi
    printf '%q ' "${attach[@]}"; printf '\n'; exit 0
  fi
  if [ "$running" = 0 ]; then
    "$RT" rm "$name" >/dev/null 2>&1 || true     # clear a stale name from an unclean host crash
    [ -n "${SILOAI_DEBUG:-}" ] && { cmd=( "${start[@]}" ); _print_cmd >&2; }
    siloai_secret_run "${start[@]}" >/dev/null
  fi
  exec "${attach[@]}"
fi

if [ -n "${SILOAI_DRYRUN:-}" ]; then _print_cmd; exit 0; fi
[ -n "${SILOAI_DEBUG:-}" ] && _print_cmd >&2     # redacted trace; NO `set -x` (it would expand the secret -e args)
if [ -n "${browser_id:-}" ] \
   && [ "$("$RT" container inspect --format '{{.Id}}' "$DATA_BROWSER" 2>/dev/null || true)" != "$browser_id" ]; then
  echo "siloai: browser: $DATA_BROWSER is no longer the sidecar container validated for this launch" \
       "(${browser_id:0:12}); not joining it. Run the launch again, or: silo browser status" >&2
  exit 2
fi
siloai_secret_exec "${cmd[@]}"
