#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
. "$HERE/lib/core.sh"
# shellcheck source=lib/rootfs-export.sh
. "$HERE/lib/rootfs-export.sh"
# shellcheck source=lib/bootable/common.sh
. "$HERE/lib/bootable/common.sh"

OUT="${SILOAI_DIST:-$HERE/dist}"
RT="$(siloai_runtime)"
arch="$(siloai_arch)"
size="+2G"
layout=ext4
keep_rootfs=0
browser=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --size) size="${2:?--size needs a value}"; shift ;;
    --layout)
      case "${2:?--layout needs a value}" in
        ext4|layered) layout="$2" ;;
        *) echo "bootable.sh: bad --layout '$2' (ext4|layered)" >&2; exit 2 ;;
      esac
      shift
      ;;
    --keep-rootfs) keep_rootfs=1 ;;
    --browser) browser=1 ;;
    --arch)
      case "${2:?--arch needs a value}" in
        host) arch="$(siloai_arch)" ;;
        amd64|arm64) arch="$2" ;;
        *) echo "bootable.sh: bad --arch '$2' (host|amd64|arm64)" >&2; exit 1 ;;
      esac
      shift
      ;;
    *) echo "usage: bootable.sh [--arch host|amd64|arm64] [--size +NG] [--layout ext4|layered] [--keep-rootfs] [--browser]" >&2; exit 2 ;;
  esac
  shift
done

# size_mb <N[MGT]> — the size in MiB, or nothing for an unsupported value
size_mb() {
  case "$1" in
    *[0-9]M) printf '%s' "$(( 10#${1%M} ))" ;;
    *[0-9]G) printf '%s' "$(( 10#${1%G} * 1024 ))" ;;
    *[0-9]T) printf '%s' "$(( 10#${1%T} * 1024 * 1024 ))" ;;
  esac
}
# WHY: amd64 hands --size to virt-make-fs unchanged; arm64 sizes its GPT disk itself and parses the same
# grammar: +N is headroom over the rootfs, N an absolute disk size.
case "$size" in
  +*) size_value="${size#+}" ;;
  *)  size_value="$size" ;;
esac
case "$size_value" in
  ''|*[!0-9MGT]*|[MGT]*) size_value="" ;;
esac
[ "$arch" != arm64 ] || { [ -n "$size_value" ] && [ -n "$(size_mb "$size_value")" ]; } \
  || { echo "bootable.sh: bad --size '$size' for arm64 (use +NG, +NM, +NT, NG, NM or NT)" >&2; exit 2; }
if [ "$layout" = layered ]; then
  # WHY: layered images have no rootfs to grow; --size is the writable upper disk (+N and N alike).
  { [ -n "$size_value" ] && [ -n "$(size_mb "$size_value")" ]; } \
    || { echo "bootable.sh: bad --size '$size' for the layered layout (use NG, NM or NT)" >&2; exit 2; }
  [ "$keep_rootfs" = 0 ] || { echo "bootable.sh: --keep-rootfs applies to the ext4 layout only" >&2; exit 2; }
  [ "$(basename "$RT")" = podman ] || { echo "bootable.sh: the layered layout needs rootless podman (layer files must stay owned by root inside the guest)" >&2; exit 2; }
fi

have qemu-img || { echo "bootable.sh: needs qemu-img" >&2; exit 1; }
case "$layout:$arch" in
  layered:*) ;;
  ext4:amd64)
    have virt-make-fs && have virt-customize \
      || { echo "bootable.sh: amd64 needs virt-make-fs and virt-customize" >&2; exit 1; }
    ;;
  ext4:arm64)
    have guestfish || { echo "bootable.sh: arm64 needs guestfish" >&2; exit 1; }
    ;;
  *) echo "bootable.sh: unsupported arch '$arch'" >&2; exit 1 ;;
esac

mkdir -p "$OUT"
stage="$(mktemp -d)"
BASE_IMAGE="$(siloai_image)"
img="${BASE_IMAGE%:*}-bootable:latest"
name="${BASE_IMAGE%:*}"
name="${name##*/}"
# WHY (ticket-129): intermediates live in a private work dir on the output filesystem and go with it; only
# --keep-rootfs publishes the rootfs tarball (for example as an mkosi BaseTrees= input).
work="$(mktemp -d "$OUT/.bootable-$name-$arch.XXXXXX")"
retained="$OUT/rootfs-bootable-$name-$arch.tar.gz"
tarball="$work/rootfs.tar.gz"
[ "$keep_rootfs" = 0 ] || tarball="$retained"
qcow="$OUT/$name-bootable-$arch.qcow2"
qcow_part="$OUT/.$(basename "$qcow").partial"
layered="$OUT/$name-bootable-$arch.layered"
layered_part="$OUT/.$(basename "$layered").partial"
LAYER_STORE="$OUT/layers"
trap 'rm -rf "$stage" "$work" "$layered_part"; rm -f "$qcow_part"' EXIT

# qcow2_finish <raw qcow2> <dest> — zstd-compressed copy, or zlib on a qemu-img without zstd qcow2 support.
qcow2_finish() {
  local opts=( -c -o compression_type=zstd )
  if ! qemu-img create -q -f qcow2 -o compression_type=zstd "$work/zstd-probe.qcow2" 1M >/dev/null 2>&1; then
    echo "[bootable] qemu-img has no zstd qcow2 compression; using zlib" >&2
    opts=( -c )
  fi
  rm -f "$work/zstd-probe.qcow2"
  qemu-img convert -O qcow2 "${opts[@]}" "$1" "$2"
}

fromimg="$BASE_IMAGE"
case "$fromimg" in
  */*) ;;
  *) "$RT" image exists "$fromimg" 2>/dev/null && fromimg="localhost/$fromimg" ;;
esac

browser_args=()
if [ "$browser" = 1 ]; then
  # WHY: the in-VM browser (ticket-129 Option B) uses the sidecar template's pins, so both browsers match.
  browser_args=( --build-arg BOOTABLE_BROWSER=1
    --build-arg "PLAYWRIGHT_VERSION=$(sed -n 's/^ARG PLAYWRIGHT_VERSION=//p' "$HERE/templates/browser/Containerfile")"
    --build-arg "PLAYWRIGHT_MCP_VERSION=$(sed -n 's/^ARG PLAYWRIGHT_MCP_VERSION=//p' "$HERE/templates/browser/Containerfile")" )
fi
echo "[bootable] 1/4 build $img (arch $arch$([ "$browser" = 0 ] || echo ', with the in-VM browser'))"
"$RT" build --platform "linux/$arch" \
  --build-arg "BASE_IMAGE=$fromimg" \
  --build-arg "BOOTABLE_ARCH=$arch" ${browser_args[@]+"${browser_args[@]}"} \
  -f "$HERE/Containerfile.bootable" -t "$img" "$HERE"

provider_id="$("$RT" run --rm --platform "linux/$arch" "$img" \
  bash /opt/siloai/lib/bootable/common.sh provider-id)"
[ -n "$provider_id" ] || { echo "bootable.sh: bootable provider preflight failed" >&2; exit 1; }

if [ "$layout" = layered ]; then
  echo "[bootable] 2/4 save $provider_id image layers"
  mkdir -p "$LAYER_STORE" "$work/image" "$work/boot"
  "$RT" save --format docker-dir --uncompressed -o "$work/image/saved" "$img" >/dev/null
  layer_json="$(siloai_core layered_disk layers "$work/image/saved")" || exit 1
  layer_specs=(); missing=()
  while IFS=$'\t' read -r layer_path layer_id; do
    layer_specs+=( "$layer_id=$LAYER_STORE/${layer_id#sha256:}-lz4hc.erofs" )
    [ -f "$LAYER_STORE/${layer_id#sha256:}-lz4hc.erofs" ] || missing+=( "$layer_path=${layer_id#sha256:}" )
  done < <(jq -r '.[] | [.path, .diffid] | @tsv' <<< "$layer_json")
  echo "[bootable] 3/4 EROFS layers: ${#missing[@]} new, $(( ${#layer_specs[@]} - ${#missing[@]} )) reused -> $LAYER_STORE"
  tool=( "$RT" run --rm --user root --network none --security-opt label=disable --platform "linux/$arch" )
  if [ "${#missing[@]}" -gt 0 ]; then
    "${tool[@]}" -v "$work/image/saved:/in:ro" -v "$LAYER_STORE:/out" "$img" \
      bash /opt/siloai/lib/bootable/common.sh layered-erofs /in /out lz4hc "${missing[@]}"
  fi
  rm -rf "$work/image"
  upper_mb="$(size_mb "$size_value")"
  "${tool[@]}" -v "$work/boot:/out" "$img" \
    bash /opt/siloai/lib/bootable/common.sh layered-boot /out "$arch" "${#layer_specs[@]}" "$upper_mb"
  echo "[bootable] 4/4 compose VMDK disk + qcow2 upper template -> $layered"
  rm -rf "$layered_part"
  asm=( siloai_core layered_disk assemble --out "$layered_part" --boot-fs "$work/boot/boot.ext4"
        --kernel "$work/boot/vmlinuz" --initrd "$work/boot/initrd.img" --arch "$arch"
        --cmdline "$(cat "$work/boot/cmdline")" )
  [ ! -f "$work/boot/core.img" ] || asm+=( --boot-img "$work/boot/boot.img" --core-img "$work/boot/core.img" )
  for spec in "${layer_specs[@]}"; do asm+=( --layer "$spec" ); done
  "${asm[@]}" >&2
  qcow2_finish "$work/boot/upper.ext4" "$layered_part/upper.qcow2"
  qemu-img info "$layered_part/disk.vmdk" >/dev/null
  siloai_core layered_disk check "$layered_part"
  if [ -e "$layered" ]; then mv -f "$layered" "$work/previous-layered"; fi
  mv -f "$layered_part" "$layered"
  # WHY: layer files are shared by every layered artifact in $OUT; prune only the ones none references.
  python3 - "$OUT" "$LAYER_STORE" <<'PY'
import json, sys
from pathlib import Path
out, store = Path(sys.argv[1]), Path(sys.argv[2])
used = set()
for manifest in out.glob("*.layered/manifest.json"):
    used.update((manifest.parent / layer["file"]).resolve() for layer in json.loads(manifest.read_text())["layers"])
for layer in store.glob("*.erofs"):
    if layer.resolve() not in used:
        layer.unlink()
        print(f"[bootable] pruned unreferenced layer {layer.name}", file=sys.stderr)
PY
  echo "[bootable] done: $layered"
  du -sh --apparent-size "$layered" "$LAYER_STORE" 2>/dev/null | sed 's/^/  /'
  # WHY: a manual boot attaches no seed disk, so it leaves silo.seed=1 off and the launch-seed unit stays inactive.
  qbin=qemu-system-x86_64; qmachine=""
  [ "$arch" != arm64 ] || { qbin=qemu-system-aarch64; qmachine=" -machine virt -cpu max"; }
  cat <<EOF
[bootable] Layered image (read-only VMDK of EROFS layers plus vmlinuz and initrd.img for direct kernel boot;
silo-vm.sh adds the writable upper and the seed disk). Manual boot:
  qemu-img create -f qcow2 -b $layered/upper.qcow2 -F qcow2 /tmp/upper.qcow2
  $qbin$qmachine -m 2048 -kernel $layered/vmlinuz -initrd $layered/initrd.img -append "$(jq -r .boot.cmdline "$layered/manifest.json")" -drive file=$layered/disk.vmdk,format=vmdk,if=none,id=b0,readonly=on -device virtio-blk-pci,drive=b0 -drive file=/tmp/upper.qcow2,if=none,id=up -device virtio-blk-pci,drive=up,serial=siloupper -nographic
EOF
  exit 0
fi

if [ "$keep_rootfs" = 0 ] && [ -e "$retained" ]; then
  echo "[bootable] removing $retained retained by an earlier build (--keep-rootfs keeps it)" >&2
  rm -f "$retained"
fi
echo "[bootable] 2/4 export $provider_id rootfs -> $tarball"
siloai_export_rootfs "$RT" "$img" "$arch" "$tarball"

disk="$work/disk.qcow2"
if [ "$arch" = amd64 ]; then
  echo "[bootable] 3/4 create MBR/ext4 disk -> $qcow"
  virt-make-fs --partition=mbr --type=ext4 --size="$size" --format=qcow2 "$tarball" "$disk"
  echo "[bootable] 4/4 install BIOS boot provider and guest filesystem policy"
  virt-customize --no-network -a "$disk" \
    --run-command 'bash /opt/siloai/lib/bootable/common.sh bios-install /dev/sda /dev/sda1'
else
  echo "[bootable] 3/4 create removable EFI image and GPT/ESP/root disk -> $qcow"
  artifacts="$("$RT" run --rm --platform "linux/$arch" "$img" \
    bash /opt/siloai/lib/bootable/common.sh kernel-artifacts "$arch")"
  IFS=$'\t' read -r kernel_path initrd_path <<< "$artifacts"
  [ -n "$kernel_path" ] && [ -n "$initrd_path" ] \
    || { echo "bootable.sh: provider returned invalid kernel artifacts" >&2; exit 1; }
  "$RT" run --rm --platform "linux/$arch" "$img" \
    bash /opt/siloai/lib/bootable/common.sh arm64-efi > "$stage/BOOTAA64.EFI"
  [ -s "$stage/BOOTAA64.EFI" ] || { echo "bootable.sh: provider produced no EFI binary" >&2; exit 1; }
  bootable_arm64_stage_files "$stage" "$kernel_path" "$initrd_path"
  uncompressed_size="$(gzip -l "$tarball" 2>/dev/null | awk 'NR==2{print $2+0}')"
  [ "${uncompressed_size:-0}" -gt 0 ] || uncompressed_size=4000000000
  # WARN: 768 MiB covers the 256 MiB ESP plus ext4 overhead; the default +2G keeps the earlier 2816 MiB margin.
  min_mb=$(( uncompressed_size / 1024 / 1024 + 768 ))
  case "$size" in
    +*) total_mb=$(( min_mb + $(size_mb "$size_value") )) ;;
    *)  total_mb="$(size_mb "$size_value")"
        [ "$total_mb" -ge "$min_mb" ] \
          || { echo "bootable.sh: --size $size is below the ${min_mb}M this rootfs needs" >&2; exit 2; } ;;
  esac
  guestfish <<GF
disk-create $disk qcow2 ${total_mb}M
add-drive $disk format:qcow2
run
part-init /dev/sda gpt
part-add /dev/sda p 2048 526335
part-add /dev/sda p 526336 -2048
part-set-gpt-type /dev/sda 1 C12A7328-F81F-11D2-BA4B-00A0C93EC93B
mkfs vfat /dev/sda1
mkfs ext4 /dev/sda2 label:$BOOTABLE_ROOT_LABEL
mount /dev/sda2 /
mkdir-p /boot/efi
mount /dev/sda1 /boot/efi
tar-in $tarball / compress:gzip
mkdir-p /boot/efi/EFI/BOOT
upload $stage/BOOTAA64.EFI /boot/efi/EFI/BOOT/BOOTAA64.EFI
upload $stage/grub.cfg /boot/efi/EFI/BOOT/grub.cfg
upload $stage/hosts /etc/hosts
chmod 0644 /etc/hosts
upload $stage/fstab /etc/fstab
chmod 0644 /etc/fstab
GF
  echo "[bootable] 4/4 arm64 EFI disk ready"
fi
[ "$keep_rootfs" = 1 ] || rm -f "$tarball"
echo "[bootable] compress golden disk (zstd) -> $qcow"
rm -f "$qcow_part"
qcow2_finish "$disk" "$qcow_part"

qemu-img info "$qcow_part" >/dev/null
mv -f "$qcow_part" "$qcow"
echo "[bootable] done: $qcow"
qemu-img info "$qcow" 2>/dev/null | sed -n '1,6s/^/  /p'
if [ "$arch" = arm64 ]; then
  cat <<EOF
[bootable] Self-booting arm64 UEFI image. Manual boot:
  qemu-system-aarch64 -machine virt -cpu max -m 2048 -drive if=pflash,format=raw,readonly=on,file=/usr/share/AAVMF/AAVMF_CODE.fd -drive file=$qcow,format=qcow2,if=virtio -nographic
EOF
else
  cat <<EOF
[bootable] Self-booting BIOS image. Manual boot:
  qemu-system-x86_64 -m 2048 -drive file=$qcow,format=qcow2,if=virtio -nographic
EOF
fi
