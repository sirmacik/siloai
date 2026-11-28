#!/usr/bin/env bash
# org/build.sh — build the organisation layer siloai-org-<org>-<distro>:latest FROM siloai-<distro>:latest.
#
#   org/build.sh --org acme --distro tumbleweed --from ~/dotfiles-acme/siloai-org
#   org/build.sh --org acme                      # no organisation directory: labels and the CA file only
#   org/build.sh --org acme --dry-run            # print the build command; call no runtime
#
# The organisation directory may hold ca/*.crt (PEM root certificates) and packages.<distro>.txt (one distro
# package per line; comments allowed). Only the certificates and the validated package names enter the context. See docs/building-images.md.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$REPO/lib/common.sh"
BC_PREFIX="org/build.sh:"
# shellcheck source=../lib/build-common.sh
. "$REPO/lib/build-common.sh"
# shellcheck source=../lib/core.sh
. "$REPO/lib/core.sh"

ORG=""; DISTRO=""; FROM_DIR=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --org)     ORG="${2:?--org needs a name}"; shift ;;
    --distro)  DISTRO="${2:?--distro needs debian|fedora|tumbleweed}"; shift ;;
    --from)    FROM_DIR="${2:?--from needs a directory}"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "org/build.sh: unknown arg '$1'" >&2; exit 2 ;;
  esac; shift
done
[ -n "$ORG" ] || { echo "org/build.sh: --org <name> is required" >&2; exit 2; }
siloai_org_name_ok "$ORG" \
  || { echo "org/build.sh: --org '$ORG' must match ^[a-z][a-z0-9-]{1,30}\$ and not be a distro name" >&2; exit 2; }
if [ -n "$DISTRO" ]; then export SILOAI_DISTRO="$DISTRO"; fi
if DISTRO="$(siloai_distro)"; then :; else exit 2; fi
if [ -n "$FROM_DIR" ]; then
  [ -d "$FROM_DIR" ] && [ ! -L "$FROM_DIR" ] || { echo "org/build.sh: --from $FROM_DIR is not a directory" >&2; exit 2; }
fi

RT="$(siloai_runtime)" || exit $?
RT_NAME="$(basename "$RT")"
case "$RT_NAME" in podman|docker) ;; *) echo "org/build.sh: runtime '$RT' not supported (podman or docker)" >&2; exit 2 ;; esac
BASE_IMAGE="siloai-$DISTRO:latest"
TAG="siloai-org-$ORG-$DISTRO:latest"

CTX="$(mktemp -d)"; TMP_TAG=""
cleanup() {
  rm -rf "$CTX"
  # WARN: --no-prune, so dropping this run's name never deletes dangling parents other images share.
  [ -z "$TMP_TAG" ] || "$RT" rmi --no-prune "$TMP_TAG" >/dev/null 2>&1 || true
}
trap cleanup EXIT
mkdir -p "$CTX/org/ca"
n=0
if [ -n "$FROM_DIR" ]; then
  for c in "$FROM_DIR"/ca/*.crt; do
    [ -e "$c" ] || continue
    # WHY: a symlink could pull any host file into the context; certificates are copied as regular files only.
    [ -f "$c" ] && [ ! -L "$c" ] || { echo "org/build.sh: $c is not a regular file" >&2; exit 2; }
    grep -q -- '-----BEGIN CERTIFICATE-----' "$c" || { echo "org/build.sh: $c holds no PEM certificate" >&2; exit 2; }
    if grep -q -- 'PRIVATE KEY' "$c"; then echo "org/build.sh: $c holds a private key; only certificates belong here" >&2; exit 2; fi
    n=$((n + 1)); cp "$c" "$CTX/org/ca/$(printf '%03d' "$n").crt"
  done
  pk="$FROM_DIR/packages.$DISTRO.txt"
  if [ -e "$pk" ]; then
    [ -f "$pk" ] && [ ! -L "$pk" ] || { echo "org/build.sh: $pk is not a regular file" >&2; exit 2; }
    # WARN: install.sh word-splits packages.txt into package-manager arguments. Only the validated tokens
    # are staged, one per line; comments and anything else of the source file never enter the context.
    set -f
    : > "$CTX/org/packages.txt"
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"
      for word in $line; do
        [[ "$word" =~ ^[A-Za-z0-9][A-Za-z0-9+._:=~-]*$ ]] \
          || { echo "org/build.sh: $pk: '$word' is not a package name" >&2; exit 2; }
        printf '%s\n' "$word" >> "$CTX/org/packages.txt"
      done
    done < "$pk"
    set +f
  fi
fi
cp "$HERE/install.sh" "$CTX/org/install.sh"
# WHY: the same credential rules as `silo build`: a credential name or a token shape fails the build.
if ! out="$(HERE="$REPO" siloai_core project_image --check-org-context "$CTX" 2>&1)"; then
  printf 'org/build.sh: refused: %s\n' "$out" >&2
  exit 2
fi

bc_epoch "$HERE" Containerfile
bc_time_args "$EPOCH"

PULL_ARGS=(); [ "$RT_NAME" != podman ] || PULL_ARGS=(--pull=never)
BUILDER_ARGS=()
[ "$DRY" = 1 ] || bc_builder_args
TMP_NAME="siloai-org-$ORG-$DISTRO:building-$$-${RANDOM:-0}"
cmd=( "$RT" build ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} ${PULL_ARGS[@]+"${PULL_ARGS[@]}"} --platform "linux/$(siloai_arch)"
      -f "$HERE/Containerfile" --build-arg "BASE_IMAGE=$BASE_IMAGE" --build-arg "ORG=$ORG" --build-arg "DISTRO=$DISTRO"
      ${TIME_ARGS[@]+"${TIME_ARGS[@]}"} -t "$TMP_NAME" "$CTX" )
echo "[org] runtime=$RT org=$ORG distro=$DISTRO base=$BASE_IMAGE tag=$TAG ca=$n"
if [ "$DRY" = 1 ]; then printf '%q ' "${cmd[@]}"; printf '\n'; exit 0; fi

[ "$(bc_label "$BASE_IMAGE" io.siloai.distro)" = "$DISTRO" ] \
  || { echo "org/build.sh: base image $BASE_IMAGE is missing or not labelled io.siloai.distro=$DISTRO; build it with ./build.sh --distro $DISTRO" >&2; exit 2; }
# WHY (ticket-139): the ACP adapter stage builds on the base build's distro-neutral agent builder; podman builds
# with --pull=never, so a missing builder is named here rather than as a pull failure.
"$RT" image inspect --format '{{.Id}}' siloai-agent-build:latest >/dev/null 2>&1 \
  || { echo "org/build.sh: siloai-agent-build:latest is missing (it holds the ACP adapter build); build it with ./build.sh --distro $DISTRO" >&2; exit 2; }
TMP_TAG="$TMP_NAME"
"${cmd[@]}"
# WHY: the final tag moves only after the labels and the image's own os-release agree with the request.
[ "$(bc_label "$TMP_TAG" io.siloai.org)" = "$ORG" ] && [ "$(bc_label "$TMP_TAG" io.siloai.distro)" = "$DISTRO" ] \
  || { echo "org/build.sh: the built image does not carry io.siloai.org=$ORG io.siloai.distro=$DISTRO; $TAG unchanged" >&2; exit 1; }
os_id="$(siloai_os_id_distro "$(siloai_image_os_id "$RT" "$TMP_TAG")")"
[ "$os_id" = "$DISTRO" ] || { echo "org/build.sh: the built image runs '${os_id:-unknown}', not $DISTRO; $TAG unchanged" >&2; exit 1; }
"$RT" tag "$TMP_TAG" "$TAG"
echo "[org] done: $TAG"
