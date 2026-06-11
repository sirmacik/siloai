# build-common.sh — helpers shared by build.sh, org/build.sh and the custom layer's build.sh (ticket-132).
# Source after lib/common.sh, with BC_PREFIX (the message prefix, e.g. "build.sh:") and RT, RT_NAME set.

BC_VERSION_RE='^[0-9A-Za-z][0-9A-Za-z.+-]{0,127}$'
BC_IDS_RE='^amd64@sha256:[0-9a-f]{64},arm64@sha256:[0-9a-f]{64}$'

bc_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
# bc_ver_get <agent> / bc_ver_set <agent> <version> — one variable per agent (AGENT_VERSION_<agent>).
bc_ver_get() { eval "printf '%s' \"\${AGENT_VERSION_$1:-}\""; }
bc_ver_set() { eval "AGENT_VERSION_$1=\$2"; }

# bc_refuse_output_arg <arg> <image name hint> — only the build script names the image, so a passthrough
# flag cannot move a published tag of another distro or layer, or write layers to a remote (--cache-to).
bc_refuse_output_arg() {
  case "$1" in
    # WARN: short flags cluster (-qt NAME, -qtNAME), so any single-dash argument holding t or o is refused.
    -[!-]*[to]*|-[to]*|--tag|--tag=*|--manifest|--manifest=*|--output|--output=*|--push|--push=*|--cache-to|--cache-to=*)
      echo "$BC_PREFIX $1 is not accepted: build.sh names the image itself ($2)" >&2; exit 2 ;;
    # WHY: the build script chooses the stage and writes the ID file of each stage itself.
    --target|--target=*|--iidfile|--iidfile=*)
      echo "$BC_PREFIX $1 is not accepted: build.sh builds every stage itself" >&2; exit 2 ;;
  esac
}

# bc_builder_args — BUILDER_ARGS for Docker: a builder with the docker driver, or exit 2.
# WHY: only that driver loads images into the local store the stage tags and later layers read.
bc_builder_args() {
  BUILDER_ARGS=()
  [ "$RT_NAME" = docker ] || return 0
  local builder
  builder="$(siloai_docker_builder_args "$RT")" || exit 2
  [ -z "$builder" ] || read -r -a BUILDER_ARGS <<<"$builder"
}

# bc_pull_args <policy> — WHY: Docker's --pull is a switch (always pull); podman takes a policy.
bc_pull_args() {
  case "$RT_NAME:$1" in
    *:) ;;
    docker:always|docker:newer) echo --pull ;;
    docker:*) ;;
    *) echo "--pull=$1" ;;
  esac
}

# bc_epoch <git dir> <path...> — EPOCH: SILOAI_BUILD_EPOCH, else (unless SILOAI_STABLE_TIMESTAMP=0) the
# commit time of the newest of the given files, else empty with a warning.
# WHY: from the Containerfile's commit time, so it changes only with the Containerfile, never per run
# (ticket-126 S3: a weekly epoch gave 8 of 9 layers new digests).
bc_epoch() {
  local dir="$1"; shift
  EPOCH="${SILOAI_BUILD_EPOCH:-}"
  [ -z "$EPOCH" ] || return 0
  [ "${SILOAI_STABLE_TIMESTAMP:-1}" = 1 ] || return 0
  EPOCH="$(git -C "$dir" log -1 --format=%ct -- "$@" 2>/dev/null || true)"
  [ -n "$EPOCH" ] || siloai_warn "no git history for $*: no stable timestamp; layer digests will differ between builds"
}

# bc_time_args <epoch> — TIME_ARGS for the runtime; exit 2 on a malformed epoch.
bc_time_args() {
  TIME_ARGS=()
  [ -n "$1" ] || return 0
  [[ "$1" =~ ^[0-9]{1,12}$ ]] || { echo "$BC_PREFIX SILOAI_BUILD_EPOCH must be seconds since 1970 (got '$1')" >&2; exit 2; }
  # WARN: BuildKit sets image and history times from SOURCE_DATE_EPOCH; file times in layers are only
  # rewritten by an exporter option the build scripts do not pass (see docs/building-images.md).
  if [ "$RT_NAME" = docker ]; then TIME_ARGS=(--build-arg "SOURCE_DATE_EPOCH=$1"); else TIME_ARGS=("--timestamp=$1"); fi
}

bc_sha256() {
  siloai_sha256
}

# bc_label <image> <key> — one label of a local image; empty when unset or the image is missing.
bc_label() {
  local v
  v="$("$RT" image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null)" || v=""
  [ "$v" != "<no value>" ] || v=""
  printf '%s' "$v"
}

# bc_manifest_ids <list> — "amd64@<digest>,arm64@<digest>": the image of each platform in a local manifest list.
bc_manifest_ids() {
  "$RT" manifest inspect "$1" 2>/dev/null | grep -oE '"(digest|architecture)": *"[^"]+"' \
    | sed -E 's/^"([a-z]+)": *"([^"]+)"$/\1 \2/' \
    | awk '$1 == "digest" { d = $2 } $1 == "architecture" && d != "" { print $2 "@" d; d = "" }' | sort | tr '\n' ',' | sed 's/,$//'
}

# bc_list_id <ref> — the ID of the image or manifest list a name points at now (empty when it names nothing).
bc_list_id() { "$RT" images --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' 2>/dev/null | awk -v r="localhost/$1" '$2 == r { id = $1 } END { print id }'; }

# bc_fresh_name <prefix> <suffix> — "<prefix><n><suffix>" for the first n no image or list has yet.
# WHY: build -t would move a name someone else owns and build --manifest would add to an existing list;
# only a name this run created is ever removed.
bc_fresh_name() {
  local n=0
  while [ "$n" -lt 100 ]; do
    "$RT" image exists "$1$n$2" 2>/dev/null || { echo "$1$n$2"; return 0; }
    n=$((n + 1))
  done
  return 1
}

# bc_move_tags <source=destination>... — moves every destination name to its source image or list.
# WARN: every destination is read before any tag moves, so a failed lookup moves nothing. tag only moves a
# name; if one fails, the names moved so far go back to what the snapshot recorded, and it returns 1.
bc_move_tags() {
  local p src ref prev snap="" moved="" r pv e
  for p in "$@"; do
    ref="${p#*=}"
    prev="$(bc_list_id "$ref")" || { echo "$BC_PREFIX cannot read what $ref names now; no tag moved" >&2; return 1; }
    snap="$snap $ref=${prev:--}"
  done
  for p in "$@"; do
    src="${p%%=*}" ref="${p#*=}"
    if ! "$RT" tag "$src" "$ref"; then
      echo "$BC_PREFIX cannot tag $src as $ref; restoring the names already moved" >&2
      for r in $moved; do
        pv=""; for e in $snap; do [ "${e%%=*}" != "$r" ] || pv="${e#*=}"; done
        # WHY: "-" = the name did not exist before this run, so the run created it and drops it again.
        if [ "$pv" = - ]; then "$RT" manifest rm "$r" >/dev/null 2>&1 || true
        else "$RT" tag "${pv#sha256:}" "$r" || echo "$BC_PREFIX could not restore $r to ${pv#sha256:}" >&2; fi
      done
      return 1
    fi
    moved="$moved $ref"
  done
}

# bc_drop_name <name> — removes a temporary name this run created, never the image behind another name.
# WARN: a list name can be removed only with manifest rm (rmi --no-prune answers "tag not known" for a
# manifest list in podman 5.4.2, measured); --no-prune keeps dangling parents other images share.
bc_drop_name() {
  "$RT" manifest rm "$1" >/dev/null 2>&1 || "$RT" rmi --no-prune "$1" >/dev/null 2>&1 || true
}

# bc_drop_tag <name> — removes a temporary single-image tag and keeps the image: podman untags it, so a
# later promotion by ID still finds it; Docker has no untag and removes the image unless it has another name.
bc_drop_tag() {
  if [ "$RT_NAME" = docker ]; then "$RT" rmi --no-prune "$1" >/dev/null 2>&1 || true
  else "$RT" untag "$1" "$1" >/dev/null 2>&1 || true; fi
}
