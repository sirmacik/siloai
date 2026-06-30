#!/usr/bin/env bash
# data-policy.sh — the data profile (legacy|scoped|project) of a launch and its policy. The plan comes from one
# lib/*.py call that also validates the launch inputs; its JSON is read with jq into DATA_* variables.
# shellcheck source=lib/launch.sh
. "$HERE/lib/launch.sh" || return 1

# siloai_data_setting <agent> <key> <default> -> [agent.<agent>].key | [defaults].key | default; a key that is
# present but empty still wins over the next level.
_siloai_data_setting_var() {
  local __ds_v
  if _siloai_config_lookup_var __ds_v "agent.$2" "$3"; then
    printf -v "$1" '%s' "$__ds_v"; return 0
  fi
  if _siloai_config_lookup_var __ds_v defaults "$3"; then
    printf -v "$1" '%s' "$__ds_v"; return 0
  fi
  printf -v "$1" '%s' "$4"
}
siloai_data_setting() {
  local _v
  _siloai_data_setting_var _v "$1" "$2" "$3"
  printf '%s\n' "$_v"
}

# siloai_data_secret_grants <agent> <grants-var> — the data_env_file and data_keyring grants of a non-isolated launch.
# Sets DATA_SECRET_FILE, DATA_SECRET_KEYRING and DATA_SECRET_LIST ("NAME source" lines) and appends the granted
# names to <grants-var>, so a variant's data_env allowlist filters them exactly like data_env names.
# WARN: this validates the file (0600, owner, no symlink, outside the workspace) and fails closed; it reads no value.
siloai_data_secret_grants() {
  local agent="$1" __sg_grants="$2" listing name source
  DATA_SECRET_FILE=""; DATA_SECRET_KEYRING=""; DATA_SECRET_LIST=""
  siloai_launch_isolated && return 0
  _siloai_data_setting_var DATA_SECRET_FILE "$agent" data_env_file ''
  _siloai_data_setting_var DATA_SECRET_KEYRING "$agent" data_keyring ''
  [ -n "$DATA_SECRET_FILE$DATA_SECRET_KEYRING" ] || return 0
  listing="$(siloai_core secrets list --home "$HOME" --project "$PWD" --env-file "$DATA_SECRET_FILE" \
    --keyring "$DATA_SECRET_KEYRING")" || return 2
  while IFS=$'\t' read -r name source; do
    [ -n "$name" ] || continue
    DATA_SECRET_LIST+="$name $source"$'\n'
    printf -v "$__sg_grants" '%s' "${!__sg_grants} $name"
  done <<< "$listing"
}

# siloai_data_secret_filter — keep only the secret sources whose name survived the plan (variant allowlist,
# isolated tier), and under SILOAI_DRYRUN print names and source kinds, never values.
siloai_data_secret_filter() {
  local kept="" name source shown="" ws
  DATA_SECRET_WORKSPACE=""
  # WARN: the file is first checked against $PWD, before the plan knows the workspace; a project launch from a
  # subdirectory mounts the tree's workspace (git root), so the file is checked again against the workspace and the
  # project home it mounts (not DATA_TREE: an ancestor tree is not mounted, and may legitimately hold the file).
  if [ -n "${DATA_SECRET_FILE:-}" ] && [ "${DATA_PROFILE:-}" = project ]; then
    [ -z "${DATA_WORKSPACE:-}" ] || DATA_SECRET_WORKSPACE="$DATA_WORKSPACE"
    for ws in "${DATA_WORKSPACE:-}" "${DATA_HOME:-}"; do
      [ -n "$ws" ] || continue
      siloai_core secrets list --home "$HOME" --project "$ws" --env-file "$DATA_SECRET_FILE" \
        --keyring "$DATA_SECRET_KEYRING" >/dev/null || return 2
    done
  fi
  while read -r name source; do
    [ -n "$name" ] || continue
    case " ${DATA_ENV_NAMES:-} " in *" $name "*) ;; *) continue ;; esac
    kept+="$name $source"$'\n'
    if [ -n "$(printenv "$name" 2>/dev/null || true)" ]; then shown+=" $name(env)"; else shown+=" $name($source)"; fi
  done <<< "${DATA_SECRET_LIST:-}"
  DATA_SECRET_LIST="$kept"
  [ -z "${SILOAI_DRYRUN:-}" ] || [ -z "$shown" ] || printf 'siloai: secret grants:%s\n' "$shown" >&2
  return 0
}

# Project profile (adr-009): the nearest .silo/silo.yaml selects it automatically; its
# .silo-home is /home/dev. Same no-ambient-auth posture as scoped, never combined with it.
siloai_project_policy() {
  local agent="$1" runtime="$2" raw_args="$3" output grants gh required variant cfg_file cfg_sock h_val n_val
  ! siloai_launch_isolated || { echo "siloai: the project data profile has no isolated mode" >&2; return 2; }
  [ -z "$raw_args" ] || { echo "siloai: raw runtime arguments are unsupported with the project data profile" >&2; return 2; }
  # WHY: in project mode harden/network come only from a silo.yaml variant (ticket-096), so the
  # host-wide and env switches stay refused instead of silently mixing two policy sources.
  h_val="${SILOAI_DATA_HARDEN:-}"
  [ -n "$h_val" ] || _siloai_data_setting_var h_val "$agent" data_harden false
  n_val="${SILOAI_DATA_NETWORK:-}"
  [ -n "$n_val" ] || _siloai_data_setting_var n_val "$agent" data_network open
  if [ "$h_val" != false ] || [ "$n_val" != open ]; then
    echo "siloai: data_harden/data_network are not supported with the project data profile; set harden/network in a silo.yaml variant" >&2; return 2
  fi
  _siloai_data_setting_var grants "$agent" data_env ''
  siloai_data_secret_grants "$agent" grants || return
  _siloai_data_setting_var gh "$agent" data_gh false
  _siloai_data_setting_var required "$agent" data_require ''
  _siloai_data_setting_var cfg_sock "$agent" data_gateway_socket ''
  _siloai_config_file_var cfg_file
  variant="${LAUNCH_VARIANT-${SILOAI_VARIANT:-}}"
  local variant_flags=()
  [ -z "$variant" ] || variant_flags=( --variant "$variant" )
  output="$(siloai_core project_home plan --check-inputs --start "$PWD" --home "$HOME" --runtime "$runtime" \
    --config "$cfg_file" --env-names "$grants" --gh "$gh" --required "$required" \
    --agent "${SILOAI_HOME_AGENT:-$agent}" ${variant_flags[@]+"${variant_flags[@]}"} \
    --gateway-socket "${SILOAI_GATEWAY_SOCKET:-}" \
    --configured-socket "$cfg_sock")" || return
  DATA_PLAN_JSON="$output"
  siloai_json_vars "$output" DATA_TREE=.tree DATA_HOME=.home DATA_WORKSPACE=.workspace DATA_WORKDIR=.workdir \
    DATA_PROJECT_IMAGE=.image 'DATA_ENV_NAMES=.env_names | join(" ")' DATA_GH=.gh DATA_VARIANT=.variant \
    DATA_HOME_MODE=.home_mode DATA_HARDEN=.harden DATA_NETWORK=.network DATA_GATEWAY_SOCKET=.gateway_socket \
    DATA_SNAPSHOT=.snapshot DATA_INHERIT=.inherit DATA_DERIVED_IMAGE=.derived_image DATA_TREE_ID=.tree_id DATA_BROWSER=.browser \
    DATA_WORKSPACE_SOURCE=.workspace_source DATA_DISTRO=.distro DATA_SILO_DIR=.silo_dir 'DATA_HOME_MASKS=(.home_masks // []) | tojson' \
    'DATA_WITHHELD=[(.withheld_env // [])[], (if .gh_withheld then "gh" else empty end)] | join(" ")' || return
  siloai_data_secret_filter || return
  if [ "${DATA_HARDEN:-false}" = true ]; then
    # shellcheck source=lib/hardening.sh
    . "$HERE/lib/hardening.sh"
    siloai_hardening_check "$runtime" || return
  fi
}

# siloai_data_profile <agent> — sets DATA_PROFILE: env > discovered project tree > config > scoped
# WHY (ticket-138, Option 2A): outside a .silo/ tree the default is scoped, with no ambient host credentials;
# legacy (the host's ~/.ssh, cloud CLI config, gh and API keys) stays as a deprecated, explicit opt-in:
# SILOAI_DATA_PROFILE=legacy or data_profile = "legacy" in config.toml.
siloai_data_profile() {
  local agent="$1" rc=0 _ft
  DATA_PROFILE_DEFAULT=0
  if [ -n "${SILOAI_DATA_PROFILE:-}" ]; then
    DATA_PROFILE="$SILOAI_DATA_PROFILE"
  elif siloai_launch_isolated; then
    siloai_data_profile_setting "$agent"
  else
    _siloai_find_tree_var _ft "$PWD" || rc=$?
    case "$rc" in
      0) DATA_PROFILE=project ;;
      1) siloai_data_profile_setting "$agent" ;;
      *) return 2 ;;
    esac
  fi
}

# siloai_data_profile_setting <agent> — DATA_PROFILE from [agent.<agent>] or [defaults] data_profile, else
# scoped with DATA_PROFILE_DEFAULT=1.
siloai_data_profile_setting() {
  if _siloai_config_lookup_var DATA_PROFILE "agent.$1" data_profile \
     || _siloai_config_lookup_var DATA_PROFILE defaults data_profile; then
    return 0
  fi
  DATA_PROFILE=scoped; DATA_PROFILE_DEFAULT=1
}

# siloai_raw_args_notice <message> — the note that configured raw runtime args were dropped.
# WHY (ticket-142): it is printed only in a dry run or with SILOAI_VERBOSE=1, not on every launch.
siloai_raw_args_notice() {
  [ -n "${SILOAI_DRYRUN:-}" ] || [ "${SILOAI_VERBOSE:-0}" = 1 ] || return 0
  echo "$1" >&2
}

# WARN: legacy mounts $PWD read-write at the same path, so $HOME or a private host directory would hand the
# container every credential on the host; the same guards as scoped refuse it.
siloai_legacy_workspace_check() {
  siloai_launch_isolated && return 0
  siloai_core data_policy --workspace-only --home "$HOME" --project "$PWD" --agent legacy
}

# WHY: the zero-config prompt is offered only where a non-isolated launch would pass the workspace guards of
# its profile; this check writes nothing, so a refused directory never gets a .nosilo.
siloai_workspace_precheck() {
  local agent="$1" cfg_file
  siloai_data_profile "$agent" || return
  case "$DATA_PROFILE" in
    legacy) siloai_legacy_workspace_check ;;
    scoped)
      _siloai_config_file_var cfg_file
      siloai_core data_policy --home "$HOME" --project "$PWD" --agent "$agent" \
        --state-root "${XDG_STATE_HOME:-$HOME/.local/state}/siloai/scopes" --config "$cfg_file" >/dev/null ;;
    *) return 0 ;;
  esac
}

siloai_data_policy() {
  local agent="$1" runtime="$2" image="$3" raw_args="$4" output identity grants gh required variant cfg_file _lg_f _lg_k
  # WARN: legacy sets none of these and scoped not DATA_BROWSER; a value exported by the launching
  # shell would otherwise harden, cut off or join a launch the policy never asked for.
  DATA_HARDEN=""; DATA_NETWORK=""; DATA_GATEWAY_SOCKET=""; DATA_BROWSER=""; DATA_WORKSPACE_SOURCE=live
  DATA_DISTRO=""; DATA_HOME_MASKS="[]"; DATA_SECRET_LIST=""; DATA_SECRET_WORKSPACE=""
  siloai_data_profile "$agent" || return
  variant="${LAUNCH_VARIANT-${SILOAI_VARIANT:-}}"
  if [ -n "$variant" ] && [ "$DATA_PROFILE" != project ]; then
    echo "siloai: variant '$variant' needs a project tree (.silo/silo.yaml) and the project data profile; this launch uses $DATA_PROFILE" >&2
    return 2
  fi
  case "$DATA_PROFILE" in
    legacy) siloai_legacy_workspace_check || return
      _siloai_data_setting_var _lg_f "$agent" data_env_file ''
      _siloai_data_setting_var _lg_k "$agent" data_keyring ''
      [ -z "$_lg_f$_lg_k" ] || echo "siloai: data_env_file and data_keyring apply to the scoped and project data profiles only; ignored under legacy" >&2
      return 0 ;;
    scoped) ;;
    project) siloai_project_policy "$agent" "$runtime" "$raw_args"; return ;;
    *) echo "siloai: data_profile must be legacy, scoped or project" >&2; return 2 ;;
  esac
  [ -z "$raw_args" ] || { echo "siloai: raw runtime arguments are unsupported with scoped data" >&2; return 2; }
  identity="${SILOAI_DATA_IDENTITY:-}"
  [ -n "$identity" ] || _siloai_data_setting_var identity "$agent" data_identity default
  DATA_HARDEN="${SILOAI_DATA_HARDEN:-}"
  [ -n "$DATA_HARDEN" ] || _siloai_data_setting_var DATA_HARDEN "$agent" data_harden false
  DATA_NETWORK="${SILOAI_DATA_NETWORK:-}"
  [ -n "$DATA_NETWORK" ] || _siloai_data_setting_var DATA_NETWORK "$agent" data_network open
  DATA_GATEWAY_SOCKET="${SILOAI_GATEWAY_SOCKET:-}"
  [ -n "$DATA_GATEWAY_SOCKET" ] || _siloai_data_setting_var DATA_GATEWAY_SOCKET "$agent" data_gateway_socket ''
  _siloai_data_setting_var grants "$agent" data_env ''
  siloai_data_secret_grants "$agent" grants || return
  _siloai_data_setting_var gh "$agent" data_gh false
  _siloai_data_setting_var required "$agent" data_require ''
  _siloai_config_file_var cfg_file
  local flags=()
  [ -z "$DATA_GATEWAY_SOCKET" ] || flags+=( --gateway-socket "$DATA_GATEWAY_SOCKET" )
  ! siloai_launch_isolated || flags+=( --isolated )
  output="$(siloai_core data_policy --check-inputs --home "$HOME" --project "$PWD" --agent "$agent" \
    --identity "$identity" --env-names "$grants" --gh "$gh" --required "$required" \
    --state-root "${XDG_STATE_HOME:-$HOME/.local/state}/siloai/scopes" \
    --runtime "$runtime" --harden "$DATA_HARDEN" --network "$DATA_NETWORK" --image "$image" --config "$cfg_file" \
    ${flags[@]+"${flags[@]}"})" || return
  DATA_PLAN_JSON="$output"
  siloai_json_vars "$output" DATA_HOME=.state_home DATA_CONFIG=.config_root DATA_FINGERPRINT=.fingerprint \
    'DATA_HOME_MASKS=(.home_masks // []) | tojson' \
    'DATA_ENV_NAMES=.env_names | join(" ")' DATA_GH=.gh || return
  siloai_data_secret_filter || return
  if [ "${DATA_HARDEN:-false}" = true ]; then
    # shellcheck source=lib/hardening.sh
    . "$HERE/lib/hardening.sh"
    siloai_hardening_check "$runtime" || return
  fi
}
