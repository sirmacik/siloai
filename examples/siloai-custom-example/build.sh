#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# WHY: in place the example sits two levels below the base; a fork sits beside a siloai superproject
# (base in siloai/src/siloai) or beside a clone of the base itself (siloai).
if [ -n "${SILOAI_BASE_REPO:-}" ]; then BASE_REPO="$SILOAI_BASE_REPO"
else
  BASE_REPO="$HERE/../siloai/src/siloai"
  for c in "$HERE/../.." "$HERE/../siloai/src/siloai" "$HERE/../siloai"; do
    [ -f "$c/lib/build-common.sh" ] && { BASE_REPO="$(cd "$c" && pwd)"; break; }
  done
fi
[ -f "$BASE_REPO/lib/build-common.sh" ] \
  || { echo "[custom] no siloai base checkout at $BASE_REPO; set SILOAI_BASE_REPO" >&2; exit 1; }
# shellcheck source=../../lib/common.sh
. "$BASE_REPO/lib/common.sh"
BC_PREFIX="[custom]"
# shellcheck source=../../lib/build-common.sh
. "$BASE_REPO/lib/build-common.sh"
CORE="claude codex agy"
EXTRA_AGENTS="pi"
VERSION_RE="$BC_VERSION_RE"

# WARN: DISTRO, the core stage images and versions come only from build.sh, so a passthrough cannot
# make the tags name another distro or pair the image with other agents than the base's.
pass_build_arg() {
  local kv="$1" name="${1%%=*}"
  case "$name" in
    DISTRO) echo "[custom] pass the distro with --distro, not --build-arg $kv" >&2; exit 2 ;;
    *_IMAGE*|CLAUDE_VERSION|CODEX_VERSION|AGY_VERSION)
      echo "[custom] --build-arg $name: the core agents and their stage images follow the base image" >&2; exit 2 ;;
  esac
  local a
  for a in $EXTRA_AGENTS; do
    [ "$name" = "$(bc_upper "$a")_VERSION" ] || continue
    [[ "$kv" == *=* ]] || { echo "[custom] --build-arg $kv: expected $name=<version> (or --agent-version)" >&2; exit 2; }
    set_agent_version "$a=${kv#*=}"; return 0
  done
  EXTRA+=(--build-arg "$kv")
}
set_agent_version() {
  local av="$1"
  case " $EXTRA_AGENTS " in *" ${av%%=*} "*) ;; *)
    echo "[custom] --agent-version: '${av%%=*}' is not an agent of this layer ($EXTRA_AGENTS); core agents follow the base image" >&2; exit 2 ;;
  esac
  [[ "$av" == *=* && "${av#*=}" =~ $VERSION_RE ]] || { echo "[custom] --agent-version $av: expected <agent>=<version>" >&2; exit 2; }
  bc_ver_set "${av%%=*}" "${av#*=}"
}

usage() {
  cat <<'USAGE'
usage: build.sh [--distro debian|fedora|tumbleweed] [--agent-version pi=<version>] [--build-arg NAME=VALUE]...
Builds siloai-custom-<distro>:latest (default distro: debian) FROM siloai-<distro>-tools:latest.
Build the base first: $SILOAI_BASE_REPO/build.sh --distro <distro>. Without --agent-version, pi resolves
to its newest release (needs the network). See README.md.
USAGE
}

DISTRO=debian; EXTRA=()
while [ $# -gt 0 ]; do
  case "$1" in
    --distro)        DISTRO="${2:?--distro needs debian|fedora|tumbleweed}"; shift ;;
    --debian|--fedora|--tumbleweed) DISTRO="${1#--}" ;;
    --agent-version) set_agent_version "${2:?--agent-version needs <agent>=<version>}"; shift ;;
    --build-arg)     pass_build_arg "${2:?--build-arg needs a value}"; shift ;;
    --build-arg=*)   pass_build_arg "${1#--build-arg=}" ;;
    --build-arg-file|--build-arg-file=*)
      echo "[custom] $1: pass each value with --build-arg or --agent-version, so build.sh can check it" >&2; exit 2 ;;
    # WHY: each of these can swap a FROM image or the Containerfile after the stage IDs were checked;
    # podman takes -f attached (-fFILE) and inside a short-flag cluster (-qf FILE).
    -f*|-[!-]*f*|--file|--file=*|--from|--from=*|--build-context|--build-context=*|--pull|--pull=*)
      echo "[custom] $1 is not accepted: build.sh builds Containerfile.custom on the checked base stages" >&2; exit 2 ;;
    -h|--help)       usage; exit 0 ;;
    *)               EXTRA+=("$1") ;;
  esac; shift
done
case "$DISTRO" in
  debian|fedora|tumbleweed) ;;
  *) echo "[custom] unknown distro '$DISTRO' (use debian|fedora|tumbleweed)" >&2; exit 1 ;;
esac
for a in ${EXTRA[@]+"${EXTRA[@]}"}; do bc_refuse_output_arg "$a" "siloai-custom-<distro>:latest"; done

RT="$(siloai_runtime)" || exit $?
RT_NAME="$(basename "$RT")"
BASE="siloai-$DISTRO:latest"
TAG="siloai-custom-$DISTRO:latest"
OS_ID="$(siloai_distro_os_id "$DISTRO")"

"$RT" image inspect "$BASE" >/dev/null 2>&1 \
  || { echo "[custom] base $BASE is missing; build it first: $BASE_REPO/build.sh --distro $DISTRO" >&2; exit 1; }

SOURCE_ARGS=(); STAGE_LABELS=()
for a in $CORE; do
  v="$(bc_label "$BASE" "io.siloai.agent.$a.version")"
  if ! [[ "$v" =~ $VERSION_RE ]] || [ "$v" = latest ]; then
    echo "[custom] $BASE has no exact io.siloai.agent.$a.version label; rebuild it: $BASE_REPO/build.sh --distro $DISTRO" >&2; exit 1
  fi
  bc_ver_set "$a" "$v"
  SOURCE_ARGS+=(--build-arg "$(bc_upper "$a")_IMAGE=siloai-agent-$a:$v" --build-arg "$(bc_upper "$a")_VERSION=$v")
done
# WARN: a stage tag can name another image than the one the base was built from (a failed or newer base
# build, or a rolled-back base). Each stage this layer builds on must hold the ID the base's
# io.siloai.stage.<stage> label records, or the image would mix two bases.
check_stages() {
  local st ref want id
  STAGE_LABELS=(); STAGE_IDS=()
  for st in tools agent-build agent-claude agent-codex agent-agy; do
    case "$st" in
      tools) ref="siloai-$DISTRO-tools:latest" ;;
      agent-build) ref="siloai-agent-build:latest" ;;
      *) ref="siloai-$st:$(bc_ver_get "${st#agent-}")" ;;
    esac
    want="$(bc_label "$BASE" "io.siloai.stage.$st")"
    [ -n "$want" ] || { echo "[custom] $BASE records no io.siloai.stage.$st label; rebuild it: $BASE_REPO/build.sh --distro $DISTRO" >&2; return 1; }
    id="$("$RT" image inspect --format '{{.Id}}' "$ref" 2>/dev/null)" || id=""
    [ -n "$id" ] || { echo "[custom] stage image $ref is missing; rebuild the base: $BASE_REPO/build.sh --distro $DISTRO" >&2; return 1; }
    if [ "${id#sha256:}" != "${want#sha256:}" ]; then
      echo "[custom] stage tag $ref holds ${id#sha256:}, but $BASE was built from ${want#sha256:}; restore it with: $RT tag ${want#sha256:} $ref (or rebuild the base)" >&2; return 1
    fi
    STAGE_LABELS+=(--label "io.siloai.stage.$st=${want#sha256:}")
    STAGE_IDS+=("$ref=${id#sha256:}")
  done
}
# WARN: compared with the IDs the build was labelled with, not with the base's labels read again: a base
# rebuilt during this build moves its labels and stage tags together, and both would agree.
stages_unchanged() {
  local p id
  for p in "${STAGE_IDS[@]}"; do
    id="$("$RT" image inspect --format '{{.Id}}' "${p%%=*}" 2>/dev/null)" || id=""
    [ "${id#sha256:}" = "${p#*=}" ] && continue
    echo "[custom] stage tag ${p%%=*} moved during the build (${p#*=} -> ${id:-<missing>}); $TAG left unchanged" >&2
    return 1
  done
}
check_stages || exit 1

missing=""
for a in $EXTRA_AGENTS; do [ -n "$(bc_ver_get "$a")" ] || missing="$missing $a"; done
if [ -n "$missing" ]; then
  # shellcheck disable=SC2086
  resolved="$("$BASE_REPO/lib/resolve-agent-versions.sh" ${SILOAI_AGENT_COOLDOWN_DAYS:+--cooldown-days "$SILOAI_AGENT_COOLDOWN_DAYS"} $missing)" \
    || { echo "[custom] cannot resolve the versions of$missing; pass --agent-version <agent>=<version>" >&2; exit 1; }
  while IFS='=' read -r a v; do
    case " $EXTRA_AGENTS " in *" $a "*) ;; *) continue ;; esac
    [[ "$v" =~ $VERSION_RE ]] || { echo "[custom] resolved an invalid version '$v' for $a; pass --agent-version $a=<version>" >&2; exit 1; }
    bc_ver_set "$a" "$v"
  done <<<"$resolved"
  for a in $missing; do
    [ -n "$(bc_ver_get "$a")" ] || { echo "[custom] no version resolved for $a; pass --agent-version $a=<version>" >&2; exit 1; }
  done
fi
VERSION_ARGS=()
for a in $EXTRA_AGENTS; do VERSION_ARGS+=(--build-arg "$(bc_upper "$a")_VERSION=$(bc_ver_get "$a")"); done
echo "[custom] agents: $(for a in $CORE $EXTRA_AGENTS; do printf '%s=%s ' "$a" "$(bc_ver_get "$a")"; done)"

bc_epoch "$HERE" Containerfile.custom
bc_time_args "$EPOCH"
bc_builder_args
# WHY: every FROM is a local stage image checked above; podman must never resolve one in a registry.
PULL_ARGS=(); [ "$RT_NAME" = docker ] || PULL_ARGS=(--pull=never)

# WHY: a passthrough flag or a stage image of another distro can still change what gets built.
verify_built() {
  local label os
  label="$(bc_label "$1" io.siloai.distro)"
  os="$(siloai_image_os_id "$RT" "$1")" || os=""
  [ "$label" = "$DISTRO" ] && [ "$os" = "$OS_ID" ] && return 0
  echo "[custom] built image has label io.siloai.distro=${label:-<none>} and os-release ID=${os:-<none>}, expected $DISTRO/$OS_ID; $TAG left unchanged" >&2
  return 1
}

# WHY: a temporary name no image has yet: build -t "$TAG" would move the published tag before the checks.
TMP_TAG="$(bc_fresh_name "${TAG}-building-$$-" "")" || { echo "[custom] no free temporary name for $TAG" >&2; exit 1; }
# WARN: --no-prune, so removing this run's name never deletes dangling parents other images share.
trap '"$RT" rmi --no-prune "$TMP_TAG" >/dev/null 2>&1 || true' EXIT
"$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} ${PULL_ARGS[@]+"${PULL_ARGS[@]}"} --platform "linux/$(siloai_arch)" \
  --build-arg "DISTRO=$DISTRO" -f "$HERE/Containerfile.custom" "${SOURCE_ARGS[@]}" "${VERSION_ARGS[@]}" \
  ${TIME_ARGS[@]+"${TIME_ARGS[@]}"} "${STAGE_LABELS[@]}" -t "$TMP_TAG" ${EXTRA[@]+"${EXTRA[@]}"} "$HERE"
verify_built "$TMP_TAG" || exit 1
stages_unchanged || exit 1
"$RT" tag "$TMP_TAG" "$TAG"
echo "[custom] done: $TAG"
