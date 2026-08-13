#!/usr/bin/env bash
# rootfs.sh — Phase 2: export the siloai image as a rootfs tarball.
# The container, the rootfs tarball, and the qcow2 are three packagings of ONE
# root filesystem — `podman export` dumps that filesystem (no execution, so
# cross-arch export needs no qemu). Feed the output to qcow2.sh or proot-distro.
#
#   ./rootfs.sh                 # host arch -> dist/rootfs-<arch>.tar.gz
#   ./rootfs.sh --arch arm64    # specific arch (from the multi-arch manifest)
#   ./rootfs.sh --arch all      # amd64 + arm64
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/rootfs-export.sh
. "$HERE/lib/rootfs-export.sh"

IMAGE="$(siloai_image)"   # $SILOAI_IMAGE override, else auto-prefer siloai-custom
OUT="${SILOAI_DIST:-$HERE/dist}"
RT="$(siloai_runtime)"

arches=()
case "${1:-}" in
  "")            arches=("$(siloai_arch)") ;;
  --arch) case "${2:?--arch needs a value}" in
            host) arches=("$(siloai_arch)") ;;
            all)  arches=(amd64 arm64) ;;
            amd64|arm64) arches=("$2") ;;
            *) echo "rootfs.sh: bad --arch '$2' (host|amd64|arm64|all)" >&2; exit 1 ;;
          esac ;;
  *) echo "usage: rootfs.sh [--arch host|amd64|arm64|all]" >&2; exit 2 ;;
esac

mkdir -p "$OUT"

export_arch() {
  local arch="$1" tarball="$OUT/rootfs-$arch.tar.gz"
  echo "[rootfs] exporting $IMAGE ($arch) -> $tarball"
  siloai_export_rootfs "$RT" "$IMAGE" "$arch" "$tarball" || return 1
  # WHY: the .meta records which image this rootfs came from, so qcow2.sh can detect a stale tarball
  # when the source image changes (arch-only names collide).
  printf 'image=%s\nimage_id=%s\n' "$IMAGE" "$("$RT" image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null)" > "$tarball.meta"
  echo "[rootfs] $arch done: $(du -h "$tarball" | cut -f1)"
}

pids=()
for arch in "${arches[@]}"; do
  export_arch "$arch" &
  pids+=($!)
done

failed=0
for pid in "${pids[@]}"; do
  wait "$pid" || failed=1
done

exit "$failed"
