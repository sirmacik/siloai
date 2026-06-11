#!/usr/bin/env bash
# build.sh — build the siloai image.
# Phase 1: host-arch, local, no registry push.
#
#   ./build.sh                       # Debian, host arch -> siloai-debian:latest
#   ./build.sh --debian --arch host  # explicit
#   ./build.sh --fedora              # Fedora base -> siloai-fedora:latest (also --tumbleweed)
#   ./build.sh --distro fedora       # same
#   ./build.sh --agent-version claude=2.1.329   # pin one agent; the others resolve to their newest release
#   ./build.sh --pull always         # pull the distro base first
#   ./build.sh --no-stable-timestamp # layer timestamps of the build time (default: the Containerfiles' commit times)
#   ./build.sh -- --build-arg DISTRO_REFRESH=2026-W48   # rebuild the os and tools stages
#   ./build.sh -- --build-arg ANTIGRAVITY_REQUIRED=1    # make antigravity fatal (tools; agy's stage always is)
# Multistage (ticket-127, ticket-132): the distro-neutral agent stages of Containerfile.agents first
# (siloai-agent-build:latest, siloai-agent-<agent>:<version>; an existing stage built from the same inputs
# is reused, so several distros build each agent once), then the tools stage and the final image of
# Containerfile for --distro, labelled with every stage ID. Stage tags move only once the final image is
# built. SILOAI_REBUILD_AGENTS=1 or a passthrough --no-cache builds the agent stages again.
# See docs/building-images.md.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
BC_PREFIX="build.sh:"
# shellcheck source=lib/build-common.sh
. "$HERE/lib/build-common.sh"

AGENTS="claude codex agy"
AGENT_STAGES="agent-build agent-claude agent-codex agent-agy"
# WHY: the files whose bytes make up an agent stage; a stage tagged with the hash of them is reused.
AGENT_INPUTS="Containerfile.agents lib/common.sh lib/70-npm-agents.sh lib/35-antigravity.sh"
BASE=debian
ARCH=host
PULL=""
EXTRA=()
refuse() {
  case "$1" in
    DISTRO|DISTRO=*|--build-arg=DISTRO|--build-arg=DISTRO=*) echo "build.sh: pass the distro with --distro, not --build-arg ${1#--build-arg=}" >&2; exit 2 ;;
  esac
  bc_refuse_output_arg "$1" "siloai-<distro>:latest"
}
while [ $# -gt 0 ]; do
  case "$1" in
    --debian)     BASE=debian ;;
    --fedora)     BASE=fedora ;;
    --tumbleweed) BASE=tumbleweed ;;
    --distro)     BASE="${2:?--distro needs debian|fedora|tumbleweed}"; shift ;;
    --arch)       ARCH="${2:?--arch needs a value}"; shift ;;
    --multiarch)  MULTIARCH=1 ;;
    --pull)       PULL="${2:?--pull needs always|missing|never|newer}"; shift ;;
    --stable-timestamp) SILOAI_STABLE_TIMESTAMP=1 ;;
    --no-stable-timestamp) SILOAI_STABLE_TIMESTAMP=0 ;;
    --agent-version)
      av="${2:?--agent-version needs <agent>=<version>}"; shift
      case " $AGENTS " in *" ${av%%=*} "*) ;; *) echo "build.sh: unknown agent '${av%%=*}' (claude codex agy)" >&2; exit 2 ;; esac
      [[ "$av" == *=* && "${av#*=}" =~ $BC_VERSION_RE ]] \
        || { echo "build.sh: --agent-version $av: expected <agent>=<version>" >&2; exit 2; }
      bc_ver_set "${av%%=*}" "${av#*=}" ;;
    debian|fedora|tumbleweed) BASE="$1" ;;
    --)           shift; while [ $# -gt 0 ]; do refuse "$1"; EXTRA+=("$1"); shift; done; break ;;
    *)            refuse "$1"; EXTRA+=("$1") ;;
  esac
  shift
done

RT="$(siloai_runtime)"
RT_NAME="$(basename "$RT")"
case "$BASE" in
  debian)     OS_BASE_DEFAULT=docker.io/library/debian:trixie-slim ;;
  fedora)     OS_BASE_DEFAULT=registry.fedoraproject.org/fedora:latest ;;
  tumbleweed) OS_BASE_DEFAULT=registry.opensuse.org/opensuse/tumbleweed:latest ;;
  *) echo "build.sh: unknown distro '$BASE' (use debian|fedora|tumbleweed)" >&2; exit 1 ;;
esac
case "$PULL" in ''|always|missing|never|newer) ;; *) echo "build.sh: --pull $PULL: use always|missing|never|newer" >&2; exit 2 ;; esac
CF="$HERE/Containerfile"
ACF="$HERE/Containerfile.agents"
TAG="siloai-$BASE:latest"
# WHY: SILOAI_BUILD_CANDIDATE=1 (the rebuild job's critical-distro mode) builds the image as
# siloai-<distro>:candidate and moves no stage tag, so nothing is published before it is verified.
CANDIDATE="${SILOAI_BUILD_CANDIDATE:-0}"
[ "$CANDIDATE" != 1 ] || TAG="siloai-$BASE:candidate"
MULTIARCH="${MULTIARCH:-0}"
[ -f "$CF" ] && [ -f "$ACF" ] || { echo "build.sh: missing $CF or $ACF" >&2; exit 1; }
[ -n "$PULL" ] || { [ "$BASE" != tumbleweed ] || PULL=always; }
# WHY: the stage tags and the custom, organisation and project builds need the images in the local store.
bc_builder_args

# Passthrough overrides: parse every --build-arg form once before resolving agent versions, OS_BASE,
# stage tags, or reuse keys so --build-arg NAME=VALUE, --build-arg=NAME=VALUE, and env-sourced
# --build-arg NAME behave identically. WARN: an input build.sh cannot hash (an args file, a secret,
# a build context, another Containerfile, a mount) turns reuse off, as --no-cache and SILOAI_REBUILD_AGENTS=1 do.
FORCE_AGENTS="${SILOAI_REBUILD_AGENTS:-0}"
AGENT_ARGS=" SOURCE_DATE_EPOCH $(sed -n 's/^ARG \([A-Za-z_][A-Za-z_0-9]*\).*/\1/p' "$ACF" | tr '\n' ' ')"
AGENT_OVERRIDES=""
os_base_given=0
n=0; for e in ${EXTRA[@]+"${EXTRA[@]}"}; do n=$((n + 1)); done
i=0
while [ "$i" -lt "$n" ]; do
  e="${EXTRA[$i]}" kv=""
  case "$e" in
    --build-arg) i=$((i + 1)); kv="${EXTRA[$i]:-}" ;;
    --build-arg=*) kv="${e#--build-arg=}" ;;
    --no-cache|--no-cache=*) FORCE_AGENTS=1 ;;
    --build-arg-file|--build-arg-file=*|--secret|--secret=*|--build-context|--build-context=*|-f|--file|--file=*|--volume|--volume=*|-v|--env-file|--env-file=*) FORCE_AGENTS=1 ;;
    *) AGENT_OVERRIDES="$AGENT_OVERRIDES $e" ;;
  esac
  if [ -n "$kv" ]; then
    name="${kv%%=*}" has_val=0 val=""
    if [[ "$kv" == *=* ]]; then
      val="${kv#*=}"; has_val=1
    elif [[ "$name" =~ ^[A-Za-z_][A-Za-z_0-9]*$ ]] && [ -n "${!name+x}" ]; then
      val="${!name}"; has_val=1
    fi
    case "$name" in
      CLAUDE_VERSION|CODEX_VERSION|AGY_VERSION)
        if [ "$has_val" = 1 ]; then
          [[ "$val" =~ $BC_VERSION_RE ]] \
            || { echo "build.sh: --build-arg $name=$val: expected a valid version" >&2; exit 2; }
          bc_ver_set "$(printf '%s' "${name%_VERSION}" | tr '[:upper:]' '[:lower:]')" "$val"
        fi ;;
      OS_BASE)
        [ "$has_val" != 1 ] || os_base_given=1 ;;
      *)
        case "$AGENT_ARGS" in *" $name "*)
          if [ "$has_val" = 1 ]; then AGENT_OVERRIDES="$AGENT_OVERRIDES --build-arg $name=$val"
          # WHY: --build-arg NAME without a set value passes empty/unset; keep it distinct in the key.
          else AGENT_OVERRIDES="$AGENT_OVERRIDES --build-arg $name="; fi ;;
        esac ;;
    esac
  fi
  i=$((i + 1))
done
missing=""
for a in $AGENTS; do [ -n "$(bc_ver_get "$a")" ] || missing="$missing $a"; done
if [ -n "$missing" ]; then
  # shellcheck disable=SC2086
  resolved="$("$HERE/lib/resolve-agent-versions.sh" ${SILOAI_AGENT_COOLDOWN_DAYS:+--cooldown-days "$SILOAI_AGENT_COOLDOWN_DAYS"} \
    --arch "$([ "$ARCH" = host ] && siloai_arch || echo "$ARCH")" $missing)" \
    || { echo "build.sh: cannot resolve the versions of$missing; pass --agent-version <agent>=<version>" >&2; exit 1; }
  while IFS='=' read -r a v; do bc_ver_set "$a" "$v"; done <<<"$resolved"
fi
VERSION_ARGS=()
for a in $AGENTS; do VERSION_ARGS+=(--build-arg "$(bc_upper "$a")_VERSION=$(bc_ver_get "$a")"); done
echo "[build] agents: $(for a in $AGENTS; do printf '%s=%s ' "$a" "$(bc_ver_get "$a")"; done)"

# WHY: OS_BASE selects the distro's base image; a passthrough OS_BASE (the rebuild job's exact digest) wins.
DISTRO_ARGS=(--build-arg "DISTRO=$BASE")
[ "$os_base_given" = 1 ] || DISTRO_ARGS+=(--build-arg "OS_BASE=$OS_BASE_DEFAULT")

# A stable timestamp keeps unchanged layers byte-identical when a stage before them is rebuilt. Each file
# has its own: the agent stages take Containerfile.agents' commit time, so an os change never moves them.
# WHY: on by default since the ticket-127 .pyc start test passed with lib/90-pyc-hash.sh (checked-hash .pyc);
# --no-stable-timestamp or SILOAI_STABLE_TIMESTAMP=0 turns it off. SILOAI_BUILD_EPOCH sets both, and
# SILOAI_AGENTS_BUILD_EPOCH the agent stages' (bootstrap.sh passes both from PACK-INFO.json).
bc_epoch "$HERE" Containerfile; BASE_EPOCH="$EPOCH"
if [ -n "${SILOAI_AGENTS_BUILD_EPOCH:-}" ]; then EPOCH="$SILOAI_AGENTS_BUILD_EPOCH"; else bc_epoch "$HERE" Containerfile.agents; fi
AGENT_EPOCH="$EPOCH"
bc_time_args "$AGENT_EPOCH"; AGENT_TIME_ARGS=(${TIME_ARGS[@]+"${TIME_ARGS[@]}"})
bc_time_args "$BASE_EPOCH"; BASE_TIME_ARGS=(${TIME_ARGS[@]+"${TIME_ARGS[@]}"})

# stage_tag <stage> — agents by version (the custom layer copies them by that tag), the others :latest.
stage_tag() {
  case "$1" in
    agent-build) echo "siloai-agent-build:latest" ;;
    agent-*) echo "siloai-$1:$(bc_ver_get "${1#agent-}")" ;;
    *) echo "siloai-$BASE-$1:latest" ;;
  esac
}
# stage_ref <stage> / stage_ref_set <stage> <ref> — the name later builds reach an agent stage by.
stage_ref() { eval "printf '%s' \"\${STAGE_REF_${1//-/_}:-}\""; }
stage_ref_set() { eval "STAGE_REF_${1//-/_}=\$2"; }
image_args() {
  IMAGE_ARGS=()
  for a in $AGENTS; do IMAGE_ARGS+=(--build-arg "$(bc_upper "$a")_IMAGE=$(stage_ref "agent-$a")"); done
}
# agent_key <stage> <platform> — the inputs of an agent stage: its files, version, platform, timestamp and
# the passthrough overrides that reach it (AGENT_OVERRIDES).
agent_key() {
  local v="-"
  [ "$1" = agent-build ] || v="$(bc_ver_get "${1#agent-}")"
  { printf '%s\n' "$1" "$v" "$2" "${AGENT_EPOCH:-none}" "overrides:$AGENT_OVERRIDES"; for f in $AGENT_INPUTS; do cat "$HERE/$f"; done; } | bc_sha256
}
# agent_reused <ref> <key> — prints the image ID when the stage tag holds an image built from these inputs.
agent_reused() {
  local found id key
  [ "$FORCE_AGENTS" != 1 ] || return 1
  found="$("$RT" image inspect --format '{{.Id}} {{index .Config.Labels "io.siloai.agent-inputs"}}' "$1" 2>/dev/null)" || return 1
  read -r id key <<<"$found"
  [ -n "$id" ] && [ "$key" = "$2" ] || return 1
  printf '%s' "${id#sha256:}"
}
# agent_reused_list <ref> <key> — prints "amd64@<digest>,arm64@<digest>" when the stage tag is a two-platform
# manifest list whose two images were both built from these inputs (--multiarch).
agent_reused_list() {
  local ids listing pair id
  [ "$FORCE_AGENTS" != 1 ] || return 1
  ids="$(bc_manifest_ids "$1")"
  [[ "$ids" =~ $BC_IDS_RE ]] || return 1
  listing="$("$RT" images -a --digests --format '{{.Digest}} {{.ID}}' 2>/dev/null)" || return 1
  for pair in ${ids//,/ }; do
    id="$(awk -v d="${pair#*@}" '$1 == d { print $2; exit }' <<<"$listing")"
    [ -n "$id" ] && [ "$(bc_label "$id" io.siloai.agent-inputs)" = "$2" ] || return 1
  done
  printf '%s' "$ids"
}
# stage_pull <stage> — WARN: tools pulls the distro base and every agent stage at least "missing" for its
# pinned Debian digest (a digest never moves, and a clean store must fetch it even in a --pull never run);
# the final build sees only what these fetched.
stage_pull() {
  case "$1" in
    tools) bc_pull_args "$PULL" ;;
    agent-*) bc_pull_args missing ;;
    *) bc_pull_args never ;;
  esac
}

[ -n "${SILOAI_DEBUG:-}" ] && set -x
IID="$(mktemp)"; trap 'rm -f "$IID"' EXIT
if [ "$MULTIARCH" = "1" ]; then
  # docker can't build a LOCAL multiarch manifest (buildx must --push to a registry);
  # podman/buildah can. Fail clearly rather than producing a wrong image.
  [ "$CANDIDATE" != 1 ] || { echo "build.sh: SILOAI_BUILD_CANDIDATE does not apply to --multiarch" >&2; exit 2; }
  [ "$RT_NAME" = docker ] && { echo "build.sh: docker multiarch needs a registry (buildx --push) — use podman for a local manifest, or push to a registry." >&2; exit 1; }
  # local amd64+arm64 manifests (arm64 builds under qemu — needs qemu-user-static + binfmt): each stage,
  # then the image, into TEMP manifests; the tags move only after every manifest holds both platforms,
  # so a failed (often emulated-arm64) build never destroys the previous working images.
  echo "[build] runtime=$RT  base=$BASE  MULTI-ARCH(amd64,arm64)  manifest=$TAG"
  PLATFORM_ARGS=(--platform linux/amd64,linux/arm64)
  # WARN: a local tag names one platform's image only (the last one pulled), so --pull=never makes the other
  # platform's FROM fail with "image not known"; every build here uses at least "missing", which takes
  # the image of the build's own platform.
  [ "$PULL" != never ] || siloai_warn "--pull never does not apply to --multiarch: using missing"
  # WARN: created holds only the exact temporary names this run made; the EXIT trap removes those and
  # nothing else.
  pairs="" created="" LABELS=()
  trap 'rm -f "$IID"; for c in $created; do "$RT" manifest rm "$c" >/dev/null 2>&1 || true; done' EXIT
  for stage in $AGENT_STAGES tools -; do
    case "$stage" in
      agent-*) ref="$(stage_tag "$stage")"; key="$(agent_key "$stage" "${PLATFORM_ARGS[1]}")"
               if ids="$(agent_reused_list "$ref" "$key")"; then
                 echo "[build] stage $ref $ids (reused: built from the same inputs)"
                 LABELS+=(--label "io.siloai.stage.$stage=$ids"); stage_ref_set "$stage" "$ref"; continue
               fi
               args=(-f "$ACF" "${VERSION_ARGS[@]}" ${AGENT_TIME_ARGS[@]+"${AGENT_TIME_ARGS[@]}"} --label "io.siloai.agent-inputs=$key" --target "$stage") ;;
      tools) ref="$(stage_tag tools)"; image_args
             args=(-f "$CF" "${DISTRO_ARGS[@]}" "${VERSION_ARGS[@]}" "${IMAGE_ARGS[@]}" ${BASE_TIME_ARGS[@]+"${BASE_TIME_ARGS[@]}"} --target tools) ;;
      -) ref="$TAG"; args=(-f "$CF" "${DISTRO_ARGS[@]}" "${VERSION_ARGS[@]}" "${IMAGE_ARGS[@]}" ${BASE_TIME_ARGS[@]+"${BASE_TIME_ARGS[@]}"} "${LABELS[@]}") ;;
    esac
    pull="$(stage_pull "$stage")"
    [ "$pull" != "$(bc_pull_args never)" ] || pull="$(bc_pull_args missing)"
    tmp="$(bc_fresh_name "${ref%%:*}:building-$$-" "-${ref#*:}")" || { echo "build.sh: no free temporary name for $ref" >&2; exit 1; }
    created="$created $tmp"
    # shellcheck disable=SC2086
    "$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} $pull "${PLATFORM_ARGS[@]}" "${args[@]}" --manifest "$tmp" ${EXTRA[@]+"${EXTRA[@]}"} "$HERE"
    pairs="$pairs $tmp=$ref"
    ids="$(bc_manifest_ids "$tmp")"
    [[ "$ids" =~ $BC_IDS_RE ]] || { echo "build.sh: manifest $tmp holds '${ids}', not one amd64 and one arm64 image" >&2; exit 1; }
    # WHY: the custom --multiarch build checks each stage tag against these per-platform IDs, so a rolled-back
    # base or a moved stage tag can never pair this image's labels with other stage contents.
    [ "$stage" = - ] || LABELS+=(--label "io.siloai.stage.$stage=$ids")
    case "$stage" in agent-*) stage_ref_set "$stage" "$tmp" ;; esac
  done
  # shellcheck disable=SC2086
  bc_move_tags $pairs || exit 1
else
  # Always pin --platform (even for host): a cached multi-arch base image would
  # otherwise let podman pick the wrong variant (e.g. arm64 on an amd64 host).
  case "$ARCH" in
    host)        PLATFORM="linux/$(siloai_arch)" ;;
    amd64|arm64) PLATFORM="linux/$ARCH" ;;
    *) echo "build.sh: unknown --arch '$ARCH' (use host|amd64|arm64)" >&2; exit 1 ;;
  esac
  PLATFORM_ARGS=(--platform "$PLATFORM")
  echo "[build] runtime=$RT  base=$BASE  arch=$ARCH  tag=$TAG"
  # WARN: temporary tags name the agent stages this run built until the final image exists; podman untags
  # them (the images stay for promotion by ID); Docker cannot untag, so a candidate keeps them.
  LABELS=(); built="" tmp_tags=""
  if [ "$CANDIDATE" = 1 ] && [ "$RT_NAME" = docker ]; then trap 'rm -f "$IID"' EXIT
  else trap 'rm -f "$IID"; for t in $tmp_tags; do bc_drop_tag "$t"; done' EXIT; fi
  for stage in $AGENT_STAGES; do
    ref="$(stage_tag "$stage")"; key="$(agent_key "$stage" "$PLATFORM")"
    if id="$(agent_reused "$ref" "$key")"; then
      echo "[build] stage $ref $id (reused: built from the same inputs)"
      stage_ref_set "$stage" "$ref"
    else
      # shellcheck disable=SC2046
      "$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} $(stage_pull "$stage") "${PLATFORM_ARGS[@]}" -f "$ACF" "${VERSION_ARGS[@]}" \
        ${AGENT_TIME_ARGS[@]+"${AGENT_TIME_ARGS[@]}"} --label "io.siloai.agent-inputs=$key" --target "$stage" --iidfile "$IID" \
        ${EXTRA[@]+"${EXTRA[@]}"} "$HERE"
      id="$(sed 's/^sha256://' "$IID")"
      [ -n "$id" ] || { echo "build.sh: $RT wrote no image ID for stage $stage" >&2; exit 1; }
      tmp="$(bc_fresh_name "${ref%%:*}:building-$$-" "-${ref#*:}")" || { echo "build.sh: no free temporary name for $ref" >&2; exit 1; }
      "$RT" tag "$id" "$tmp"; tmp_tags="$tmp_tags $tmp"
      stage_ref_set "$stage" "$tmp"
      built="$built $stage=$id"
    fi
    LABELS+=(--label "io.siloai.stage.$stage=$id")
  done
  image_args
  BASE_ARGS=("${PLATFORM_ARGS[@]}" -f "$CF" "${DISTRO_ARGS[@]}" "${VERSION_ARGS[@]}" "${IMAGE_ARGS[@]}" ${BASE_TIME_ARGS[@]+"${BASE_TIME_ARGS[@]}"})
  # shellcheck disable=SC2046
  "$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} $(stage_pull tools) "${BASE_ARGS[@]}" --target tools --iidfile "$IID" ${EXTRA[@]+"${EXTRA[@]}"} "$HERE"
  id="$(sed 's/^sha256://' "$IID")"
  [ -n "$id" ] || { echo "build.sh: $RT wrote no image ID for stage tools" >&2; exit 1; }
  LABELS=(--label "io.siloai.stage.tools=$id" "${LABELS[@]}")
  built="tools=$id$built"
  # shellcheck disable=SC2046
  "$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} $(stage_pull -) "${BASE_ARGS[@]}" "${LABELS[@]}" -t "$TAG" ${EXTRA[@]+"${EXTRA[@]}"} "$HERE"
  # WARN: the stage tags move only now: a failed final build must not leave tools:latest or an agent's
  # version tag on images the published base was not built from (the custom build checks they match).
  for p in $built; do
    ref="$(stage_tag "${p%%=*}")"
    [ "$CANDIDATE" = 1 ] || "$RT" tag "${p#*=}" "$ref"
    echo "[build] stage $ref ${p#*=}"
    # WHY: the rebuild job registers every stage it built (ticket-123 ledger), so superseded stage
    # images stay removable; a stage reached by COPY is never an ancestor of the final image.
    [ -z "${SILOAI_STAGE_LEDGER:-}" ] || printf '%s %s\n' "$ref" "${p#*=}" >>"$SILOAI_STAGE_LEDGER"
  done
fi
{ set +x; } 2>/dev/null
echo "[build] done: $TAG"
