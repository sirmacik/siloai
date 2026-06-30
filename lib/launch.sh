#!/usr/bin/env bash
# launch.sh — launcher steps shared by run.sh, silo-vm.sh and silo: launch options, agent
# selection and arguments, the persist policy, environment and gh forwarding, container base flags and the
# JSON boundary to the lib/*.py backend. Needs bash >= 4 and jq; source after lib/common.sh.
[ -n "${_SILOAI_LAUNCH_SH:-}" ] && return 0
_SILOAI_LAUNCH_SH=1
_SILOAI_SECRET_NAMES=""
# shellcheck source=lib/agents.sh
. "$HERE/lib/agents.sh" || return 1

. "$HERE/lib/core.sh" || return 1

# siloai_launch_options "$@" — leading --isolated, --print, --variant <name>|--variant=<name> and `--`.
# Sets LAUNCH_ISOLATED, LAUNCH_PRINT, LAUNCH_VARIANT (defaults: SILOAI_ISOLATED, SILOAI_PRINT, SILOAI_VARIANT,
# which stay user-facing overrides) and LAUNCH_ARGV[] (the agent and its arguments).
siloai_launch_options() {
  LAUNCH_ISOLATED="${SILOAI_ISOLATED:-0}"; LAUNCH_PRINT="${SILOAI_PRINT:-0}"; LAUNCH_VARIANT="${SILOAI_VARIANT:-}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --isolated)  LAUNCH_ISOLATED=1 ;;
      --print)     LAUNCH_PRINT=1 ;;
      --variant=*) LAUNCH_VARIANT="${1#--variant=}" ;;
      --variant)   [ "$#" -ge 2 ] || { echo "siloai: --variant needs a variant name" >&2; return 2; }
                   LAUNCH_VARIANT="$2"; shift ;;
      --)          shift; break ;;
      *)           break ;;
    esac
    shift
  done
  LAUNCH_ARGV=( "$@" )
}

# siloai_launch_isolated / siloai_launch_variant — the launch's tier and variant, also for callers (silo data,
# diagnostics) that never ran siloai_launch_options.
siloai_launch_isolated() { [ "${LAUNCH_ISOLATED:-${SILOAI_ISOLATED:-0}}" = 1 ]; }
siloai_launch_variant()  { printf '%s' "${LAUNCH_VARIANT-${SILOAI_VARIANT:-}}"; }

_SILOAI_TREE_CACHE_ENABLED=0
_SILOAI_TREE_CACHED_DIR=""
_SILOAI_TREE_CACHED_RC=1
_SILOAI_TREE_CACHED_VAL=""
siloai_launch_cache_init() {
  siloai_config_load
  _SILOAI_TREE_CACHE_ENABLED=1
  _SILOAI_TREE_CACHED_DIR=""
}

siloai_registry_dir() {
  local base="${XDG_CONFIG_HOME:-}"
  case "$base" in /*) ;; *) base="${HOME:-}/.config" ;; esac
  printf '%s/siloai/projects\n' "$base"
}

# WHY: preserve the shell-only lookup when no registry exists, including zero-config launches.
_siloai_find_tree_var() {
  local __ft_out="$1" __ft_target="${2:-.}" __ft_d __ft_rc=1 __ft_val="" __ft_reg
  if [ "$_SILOAI_TREE_CACHE_ENABLED" = 1 ] && [ "$__ft_target" = "$_SILOAI_TREE_CACHED_DIR" ]; then
    printf -v "$__ft_out" '%s' "$_SILOAI_TREE_CACHED_VAL"
    return "$_SILOAI_TREE_CACHED_RC"
  fi
  __ft_d="$(cd "$__ft_target" 2>/dev/null && pwd -P)" || { printf -v "$__ft_out" '%s' ""; return 2; }
  __ft_reg="$(siloai_registry_dir)"
  if [ -e "$__ft_reg" ] || [ -L "$__ft_reg" ]; then
    __ft_rc=0
    __ft_val="$(siloai_core project_home find --start "$__ft_d")" || __ft_rc=$?
  else
    while :; do
      if [ -f "$__ft_d/.silo/silo.yaml" ] || [ -L "$__ft_d/.silo/silo.yaml" ]; then
        __ft_val="$__ft_d"; __ft_rc=0; break
      fi
      [ "$__ft_d" != / ] || break
      __ft_d="${__ft_d%/*}"; [ -n "$__ft_d" ] || __ft_d=/
    done
  fi
  if [ "$_SILOAI_TREE_CACHE_ENABLED" = 1 ]; then
    _SILOAI_TREE_CACHED_DIR="$__ft_target"
    _SILOAI_TREE_CACHED_RC="$__ft_rc"
    _SILOAI_TREE_CACHED_VAL="$__ft_val"
  fi
  printf -v "$__ft_out" '%s' "$__ft_val"
  return "$__ft_rc"
}
siloai_find_tree() {
  local _ft_v _ft_rc=0
  _siloai_find_tree_var _ft_v "${1:-.}" || _ft_rc=$?
  [ "$_ft_rc" != 0 ] || printf '%s\n' "$_ft_v"
  return "$_ft_rc"
}

# agent_known <canonical> — status 0 for a real agent of the registry (not shell, regen or a command).
agent_known() { case " ${SILOAI_AGENTS[*]} " in *" $1 "*) return 0 ;; esac; return 1; }

# siloai_agent_canon <token> — the canonical agent name of a name, alias or letter; any other token as is.
_siloai_agent_canon_var() {
  local __ac_t="${2:-}"
  if [ -n "$__ac_t" ] && [ -n "${SILOAI_AGENT_BIN[$__ac_t]:-}" ]; then
    printf -v "$1" '%s' "$__ac_t"
  elif [ -n "$__ac_t" ] && [ -n "${SILOAI_AGENT_ALIAS[$__ac_t]:-}" ]; then
    printf -v "$1" '%s' "${SILOAI_AGENT_ALIAS[$__ac_t]}"
  else
    printf -v "$1" '%s' "$__ac_t"
  fi
}
siloai_agent_canon() {
  local _v
  _siloai_agent_canon_var _v "${1:-}"
  printf '%s\n' "$_v"
}

# siloai_agent_select <token> — LAUNCH_CANON (canonical name, else the token), LAUNCH_KIND (agent|shell|command),
# LAUNCH_BIN, LAUNCH_DEFARGS[] and LAUNCH_DIRS[] (agent: its own dirs; shell: every agent's; command: none).
siloai_agent_select() {
  _siloai_agent_canon_var LAUNCH_CANON "$1"
  LAUNCH_DEFARGS=(); LAUNCH_DIRS=()
  if agent_known "$LAUNCH_CANON"; then
    agent_spec "$LAUNCH_CANON"; LAUNCH_KIND=agent; LAUNCH_BIN="$A_BIN"
    LAUNCH_DEFARGS=( ${A_DEFARGS[@]+"${A_DEFARGS[@]}"} ); LAUNCH_DIRS=( ${A_DIRS[@]+"${A_DIRS[@]}"} )
  elif [ "$LAUNCH_CANON" = shell ]; then
    agent_all_dirs; LAUNCH_KIND=shell; LAUNCH_BIN=bash; LAUNCH_DIRS=( "${A_ALL_DIRS[@]}" )
  else
    LAUNCH_KIND=command; LAUNCH_BIN="$1"
  fi
}

# siloai_agent_args <canonical> <interactive|print> <who> — LAUNCH_ARGS[]: the agent's arguments before the
# caller's. interactive: [agent.<canon>].args, else the registry defaults; print: [agent.<canon>].print_args,
# else the registry's one-shot invocation, else an error (status 2).
siloai_agent_args() {
  local configured
  if [ "$2" = print ]; then
    _siloai_config_get_var configured "agent.$1" print_args
    if [ -n "$configured" ]; then read -r -a LAUNCH_ARGS <<< "$configured"
    elif agent_print_args "$1"; then LAUNCH_ARGS=( ${A_PRINT[@]+"${A_PRINT[@]}"} )
    else echo "$3: '$1' has no non-interactive print mode — use an interactive run, or another agent" >&2; return 2; fi
  else
    _siloai_config_get_var configured "agent.$1" args
    if [ -n "$configured" ]; then read -r -a LAUNCH_ARGS <<< "$configured"
    else LAUNCH_ARGS=( ${LAUNCH_DEFARGS[@]+"${LAUNCH_DEFARGS[@]}"} ); fi
  fi
}

# siloai_launch_persist <canonical> — LAUNCH_PERSIST: [agent]/[defaults] persist (smart|always|never, default
# smart). Only real agents persist; the isolated tier, scoped/project profiles and print mode never do, and
# smart persists only an interactive (TTY) session.
siloai_launch_persist() {
  case "${DATA_PROFILE:-legacy}" in scoped|project) LAUNCH_PERSIST=never; return 0 ;; esac
  if ! agent_known "$1" || siloai_launch_isolated || [ "${LAUNCH_PRINT:-0}" = 1 ]; then
    LAUNCH_PERSIST=never; return 0
  fi
  _siloai_setting_var LAUNCH_PERSIST "$1" persist smart
  if [ "$LAUNCH_PERSIST" = smart ] && ! { [ -t 0 ] && [ -t 1 ]; }; then LAUNCH_PERSIST=never; fi
}

# siloai_launch_session_key <canonical> <runtime> [distro] — the session key of this project, agent and tier;
# SILOAI_SESSION_NEW (silo new) makes it unique.
siloai_launch_session_key() {
  local nonce="" tier=0 d="${3:-}"
  [ -z "${SILOAI_SESSION_NEW:-}" ] || nonce="$(siloai_session_nonce)"
  ! siloai_launch_isolated || tier=1
  [ -n "$d" ] || _siloai_distro_var d || return $?
  siloai_session_key "$1" "$2" "$tier" "$d" "$nonce"
}

# siloai_env_names — the names a non-isolated launch may forward: the data profile's grants (scoped,
# project), else the legacy allowlist plus SILOAI_ENV.
siloai_env_names() {
  case "${DATA_PROFILE:-legacy}" in
    scoped|project) printf '%s\n' "${DATA_ENV_NAMES:-}" ;;
    *) printf '%s\n' "ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_API_KEY \
OPENAI_BASE_URL OPENAI_API_KEY GOOGLE_GENAI_BASE_URL GEMINI_API_KEY CS_AI_API_KEY NPM_TOKEN ${SILOAI_ENV:-}" ;;
  esac
}

# siloai_env_collect <gateway-host> — ENV_SET[]: the forwardable names that have a value, each exported with
# a *URL* value's localhost rewritten to <gateway-host>; ENV_NEEDHOST=1 when a rewrite happened. Status 2 when a
# data_env_file or data_keyring value cannot be resolved (fail closed).
# WHY: callers forward ENV_SET by name (-e NAME, or the VM's 0600 file), so no secret value reaches an argv.
# WARN: a value that came from data_env_file or data_keyring is NOT exported here: it is kept in a private
# variable and exported only inside siloai_secret_exec/siloai_secret_run, so gh, browser and podman helpers and a
# VM's qemu and virtiofsd never inherit it. Read it with siloai_env_value_var.
siloai_env_collect() {
  local names v val new n rest="" listed="" secret_done=0 pv=0
  local -A secret_vals=()
  ENV_SET=(); ENV_NEEDHOST=0; _SILOAI_SECRET_NAMES=""
  case "${DATA_PROFILE:-legacy}" in
    scoped|project) names="${DATA_ENV_NAMES:-}" ;;
    *) names="ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_API_KEY OPENAI_BASE_URL OPENAI_API_KEY GOOGLE_GENAI_BASE_URL GEMINI_API_KEY CS_AI_API_KEY NPM_TOKEN ${SILOAI_ENV:-}" ;;
  esac
  [ -n "$names" ] || return 0
  # WHY: precedence is host env > data_env_file > data_keyring. printenv sees only the inherited environment, so
  # a script global such as IMAGE or TMP never counts as a host value; only names without one are resolved, so a
  # keyring is never queried for a variable the launching shell sets, and a dry run reads no value.
  if [ -n "${DATA_SECRET_LIST:-}" ]; then
    rest=""
    while read -r n _; do
      [ -n "$n" ] || continue
      listed+=" $n"
      [ -n "$(printenv "$n" 2>/dev/null || true)" ] || rest+=" $n"
    done <<< "$DATA_SECRET_LIST"
    [ -z "${SILOAI_DRYRUN:-}" ] || rest=""
    if [ -n "$rest" ]; then
      # WHY: a process substitution hides the exit status, so the helper ends its output with a "." record and a
      # missing record means the lookup failed.
      secret_done=0
      while IFS= read -r -d '' n; do
        if [ "$n" = . ]; then secret_done=1; break; fi
        IFS= read -r -d '' val || break
        secret_vals[$n]="$val"
      done < <(siloai_core secrets resolve --home "$HOME" --project "${DATA_SECRET_WORKSPACE:-$PWD}" \
        --env-file "${DATA_SECRET_FILE:-}" --keyring "${DATA_SECRET_KEYRING:-}" --names "$rest")
      [ "$secret_done" = 1 ] || { echo "siloai: data_env_file/data_keyring: could not resolve the granted secrets" >&2; return 2; }
    fi
  fi
  for v in $names; do
    pv=0
    case "$listed " in *" $v "*) val="$(printenv "$v" 2>/dev/null || true)"
      if [ -z "$val" ]; then val="${secret_vals[$v]:-}"; pv=1; fi ;;
    *) val="${!v:-}" ;; esac
    [ -n "$val" ] || continue
    case "$v" in
      *URL*) case "$val" in
               *localhost*|*127.0.0.1*)
                 new="$(siloai_rewrite_host "$val" "$1")"
                 [ "$new" = "$val" ] || { val="$new"; ENV_NEEDHOST=1; } ;;
             esac ;;
    esac
    if [ "$pv" = 1 ]; then
      printf -v "_SILOAI_SECRET_VAL_$v" '%s' "$val"; _SILOAI_SECRET_NAMES+=" $v"
    else
      export "$v=$val"
    fi
    ENV_SET+=( "$v" )
  done
}

# siloai_env_value_var <out-var> <name> — the value siloai_env_collect resolved for <name>.
siloai_env_value_var() {
  local __ev_src="_SILOAI_SECRET_VAL_$2"
  case "$_SILOAI_SECRET_NAMES " in
    *" $2 "*) printf -v "$1" '%s' "${!__ev_src}" ;;
    *) printf -v "$1" '%s' "${!2:-}" ;;
  esac
}

# siloai_secret_exec <command...> / siloai_secret_run <command...> — exec or run a container runtime command with the
# resolved secrets exported for that one process only (the runtime reads them for its `-e NAME` flags).
_siloai_secret_export() {
  local n src
  for n in $_SILOAI_SECRET_NAMES; do src="_SILOAI_SECRET_VAL_$n"; export "$n=${!src}"; done
}
siloai_secret_exec() { _siloai_secret_export; exec "$@"; }
siloai_secret_run() ( _siloai_secret_export; exec "$@" )

# siloai_gh_token <required:true|false> — export GH_TOKEN from the host's gh login (its keyring is unreachable
# from a container or VM). Status 1 when unavailable and optional; 2 with a message when required.
siloai_gh_token() {
  local token=""
  if ! command -v gh >/dev/null 2>&1; then
    [ "$1" != true ] || { echo "siloai: explicit GitHub credential grant needs gh" >&2; return 2; }
    return 1
  fi
  token="$(gh auth token 2>/dev/null)" || token=""
  if [ -z "$token" ]; then
    [ "$1" != true ] || { echo "siloai: explicit GitHub credential grant failed" >&2; return 2; }
    return 1
  fi
  export GH_TOKEN="$token"
}

# siloai_launch_host_defaults_off — status 0 when the launch must not take environment or mounts from the
# runtime's host defaults (containers.conf env_host, mounts.conf): the scoped and project profiles, including a
# scoped isolated launch.
# WHY: legacy (deprecated, explicit opt-in, isolated tier included) is out of scope for ticket-159 and keeps the
# runtime's defaults as before; the isolated tier selects scoped unless legacy is chosen explicitly.
siloai_launch_host_defaults_off() {
  [ "${DATA_PROFILE:-legacy}" != legacy ]
}

# siloai_container_base <runtime> <host-defaults-off:0|1> — RT_GLOBAL[] (flags before `run`), RT_USER[] (uid
# mapping) and RT_DEFAULTS[] (run flags) of a container launch. With 1, containers.conf/mounts.conf defaults
# cannot add environment or mounts (siloai_podman_isolation_globals/_run_flags).
siloai_container_base() {
  local flag rt_base
  RT_GLOBAL=(); RT_USER=(); RT_DEFAULTS=()
  _siloai_run_user_args_var flag "$1"; [ -z "$flag" ] || RT_USER=( "$flag" )
  [ "$2" = 1 ] || return 0
  _siloai_basename_var rt_base "$1"
  if [ "$rt_base" = podman ] && ! siloai_podman_remote "$1"; then
    RT_GLOBAL=( --default-mounts-file=/dev/null )
    RT_DEFAULTS=( --env-host=false )
  fi
}

# siloai_container_security <runtime> — RT_HARDEN[] (DATA_HARDEN=true: the hardened limits) and
# RT_BIND_SECURITY[] (podman without hardening: SELinux separation off for the home binds). Status 2 when
# hardening is refused.
# WHY: :Z would relabel the host's own config dirs, so separation is disabled instead.
siloai_container_security() {
  RT_HARDEN=(); RT_BIND_SECURITY=()
  if [ "${DATA_HARDEN:-false}" = true ]; then
    # shellcheck source=lib/hardening.sh
    . "$HERE/lib/hardening.sh"
    siloai_hardening_run_args "$1" || return 2
    RT_HARDEN=( "${HARDEN_RUN_ARGS[@]}" )
  elif [ "$1" = podman ]; then
    RT_BIND_SECURITY=( --security-opt label=disable )
  fi
}

# WARN: reads the CTR_* globals the caller sets; run and session share every isolation flag (host defaults off,
# hardening, network), so extending persist to another profile cannot drop the isolation.
siloai_container_argv() {
  local mode="$1" head=()
  shift
  case "$mode" in
    run)     head=( run --rm ${CTR_TTY[@]+"${CTR_TTY[@]}"} ) ;;
    session) head=( run -d --rm --name "$CTR_SESSION_NAME" ${CTR_SESSION_LABELS[@]+"${CTR_SESSION_LABELS[@]}"} ) ;;
    *) echo "siloai_container_argv: mode must be run or session" >&2; return 2 ;;
  esac
  CONTAINER_ARGV=( "$CTR_RUNTIME" ${CTR_GLOBAL[@]+"${CTR_GLOBAL[@]}"} "${head[@]}"
    ${CTR_USER[@]+"${CTR_USER[@]}"} ${CTR_DEFAULTS[@]+"${CTR_DEFAULTS[@]}"}
    -e HOME=/home/dev
    ${CTR_HARDEN[@]+"${CTR_HARDEN[@]}"}
    ${CTR_NETWORK[@]+"${CTR_NETWORK[@]}"}
    ${CTR_BIND_SECURITY[@]+"${CTR_BIND_SECURITY[@]}"}
    ${CTR_ENV[@]+"${CTR_ENV[@]}"} ${CTR_ADDHOST[@]+"${CTR_ADDHOST[@]}"}
    ${CTR_MOUNTS[@]+"${CTR_MOUNTS[@]}"}
    ${CTR_EXTRA[@]+"${CTR_EXTRA[@]}"} )
  # WHY: a detached session has no attached stdin, so the TTY and detach-key flags belong to run only.
  [ "$mode" = session ] || CONTAINER_ARGV+=( ${CTR_STDIN[@]+"${CTR_STDIN[@]}"} )
  CONTAINER_ARGV+=( -w "$CTR_WORKDIR" "$CTR_IMAGE" ${CTR_TRANSPORT[@]+"${CTR_TRANSPORT[@]}"} )
  [ "$mode" = run ] || CONTAINER_ARGV+=( bash -l "$CTR_SESSION_HELPER" )
  CONTAINER_ARGV+=( "$@" )
}

# siloai_project_network <runtime> — the explicit network of an open project container.
# WHY: explicit, so netns="host" in containers.conf cannot put the agent on the host's network.
_siloai_project_network_var() {
  case "$2" in
    podman) printf -v "$1" '%s' '--network=private' ;;
    docker) printf -v "$1" '%s' '--network=bridge' ;;
    *)      printf -v "$1" '%s' '' ;;
  esac
}
siloai_project_network() {
  local _v
  _siloai_project_network_var _v "$1"
  [ -z "$_v" ] || printf '%s' "$_v"
}

# siloai_json_vars <json> <VAR=jq-path>... — set each VAR from one jq read of <json>; null reads as empty.
siloai_json_vars() {
  local json="$1" spec program="" sep="" assignments
  shift
  for spec in "$@"; do program+="$sep${spec%%=*}=\\(${spec#*=} | if . == null then \"\" else tostring end)"; sep=" "; done
  assignments="$(jq -r "@sh \"$program\"" <<< "$json")" || { echo "siloai: unreadable launch plan from lib/*.py" >&2; return 2; }
  eval "$assignments"
}
