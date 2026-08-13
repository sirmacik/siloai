#!/usr/bin/env bash
# qcow2.sh — Phase 3: build a QCOW2 disk from the rootfs tarball.
# Rootless, Red-Hat-free path: virt-make-fs (libguestfs) turns the tar straight
# into a GPT+ext4 qcow2 in one shot. The image has NO bootloader (lean by
# design) — boot it via QEMU with an external kernel (see --help notes), or build
# a separate bootable variant later.
#
#   ./qcow2.sh                 # host arch; auto-runs rootfs.sh if tarball missing
#   ./qcow2.sh --arch arm64
#   ./qcow2.sh --size +4G      # extra free space over rootfs content (default +2G)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/rootfs-export.sh
. "$HERE/lib/rootfs-export.sh"

OUT="${SILOAI_DIST:-$HERE/dist}"
arch="$(siloai_arch)"; size="+2G"; FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) case "${2:?}" in host) :;; amd64|arm64) arch="$2";; *) echo "bad --arch" >&2; exit 1;; esac; shift ;;
    --size)  size="${2:?}"; shift ;;
    --force) FORCE=1 ;;                                  # always re-export the rootfs
    --image) export SILOAI_IMAGE="${2:?--image needs a ref}"; shift ;;
    *) echo "usage: qcow2.sh [--arch host|amd64|arm64] [--size +NG] [--force] [--image REF]" >&2; exit 2 ;;
  esac
  shift
done

have virt-make-fs || { echo "qcow2.sh: virt-make-fs missing — install: sudo apt install guestfs-tools" >&2; exit 1; }

IMAGE="$(siloai_image)"; RT="$(siloai_runtime)"
iname="${IMAGE%:*}"; iname="${iname##*/}"   # siloai-debian / siloai-custom-debian / siloai-fedora
tarball="$OUT/rootfs-$arch.tar.gz"
qcow="$OUT/$iname-$arch.qcow2"
# (re)export the rootfs if missing, forced, or its provenance doesn't match $IMAGE.
rebuild=0; [ "$FORCE" = 1 ] && rebuild=1; [ -f "$tarball" ] || rebuild=1
if [ "$rebuild" = 0 ]; then
  want="$("$RT" image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null || true)"
  have="$(sed -n 's/^image_id=//p' "$tarball.meta" 2>/dev/null || true)"
  if [ -n "$want" ] && [ "$want" != "$have" ]; then
    echo "[qcow2] $tarball is from a different image (have ${have:-none}, want $want) — re-exporting" >&2; rebuild=1
  fi
fi
[ "$rebuild" = 1 ] && { echo "[qcow2] exporting rootfs for $IMAGE"; SILOAI_IMAGE="$IMAGE" "$HERE/rootfs.sh" --arch "$arch"; }
# validate the tarball is a complete, readable gzip before building a disk from it
"$(siloai_gzip_tool)" -t "$tarball" || { echo "qcow2.sh: $tarball is corrupt/incomplete — rebuild: ./rootfs.sh --arch $arch" >&2; exit 1; }

echo "[qcow2] virt-make-fs $tarball -> $qcow (gpt/ext4, size $size)"
virt-make-fs --partition=gpt --type=ext4 --size="$size" --format=qcow2 "$tarball" "$qcow"
echo "[qcow2] done: $qcow"
qemu-img info "$qcow" 2>/dev/null | sed 's/^/  /' || true
cat <<EOF
[qcow2] No bootloader baked in (lean image). Boot e.g.:
  qemu-system-$( [ "$arch" = arm64 ] && echo aarch64 || echo x86_64 ) \\
    -kernel <vmlinuz> -initrd <initrd.img> \\
    -append "root=/dev/sda1 rw console=ttyS0" \\
    -drive file=$qcow,format=qcow2
EOF
