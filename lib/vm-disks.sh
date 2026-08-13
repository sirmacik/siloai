#!/usr/bin/env bash
# vm-disks.sh — disk layout helpers for silo-vm.sh (ticket-129). Source after lib/common.sh.
#
#   siloai_vm_layout <out> <name> <arch>   VM_LAYOUT=ext4|layered, VM_GOLDEN, VM_LAYERED (SILOAI_VM_LAYOUT)
#   siloai_vm_layered_seed <dir> <seed disk> <virt-customize ops...>
#                                          write the ops of a layered launch to a per-launch seed disk;
#                                          VM_SEED_NONCE: the launch nonce the guest prints once it applied it
#   siloai_vm_direct_boot <layered dir> <arch>
#                                          VM_BOOT: verified -kernel/-initrd/-append arguments
SILOAI_VM_DISKS_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SILOAI_VM_DISKS_HERE/core.sh"

# siloai_vm_layout <out> <name> <arch> — auto picks the layered artifact when bootable.sh --layout layered built
# one, else the ext4 golden disk.
siloai_vm_layout() {
  VM_GOLDEN="$1/$2-bootable-$3.qcow2"
  VM_LAYERED="$1/$2-bootable-$3.layered"
  case "${SILOAI_VM_LAYOUT:-auto}" in
    auto|"") if [ -f "$VM_LAYERED/manifest.json" ]; then VM_LAYOUT=layered; else VM_LAYOUT=ext4; fi ;;
    ext4|layered) VM_LAYOUT="$SILOAI_VM_LAYOUT" ;;
    *) echo "silo-vm: bad SILOAI_VM_LAYOUT (auto|ext4|layered)" >&2; return 2 ;;
  esac
}

# siloai_vm_layered_seed <dir> <seed disk> <ops...> — ops are virt-customize options (--run-command,
# --copy-in SRC:DEST, --mkdir, --ssh-inject USER:file:PUB). They become seed.sh, which the image's
# siloai-launch-seed.service unpacks from the seed disk into /var/lib/siloai-seed and runs as root before sshd, in
# the same order; copied files wait in /var/lib/siloai-seed/files until their step. silo-core seed_disk writes the
# disk with Go's archive/tar only: no libguestfs, no host filesystem tools.
siloai_vm_layered_seed() {
  VM_SEED_NONCE="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  local dir="$1" disk="$2" seed files=/var/lib/siloai-seed/files index=0 op arg user key
  local copies=()
  shift 2
  seed="$dir/seed.sh"
  ( umask 077; printf '#!/bin/bash\nset -euo pipefail\n' > "$seed" ) || return 1
  while [ "$#" -gt 0 ]; do
    op="$1"; arg="${2:?silo-vm: $1 needs a value}"; shift 2
    case "$op" in
      --run-command) printf 'sh -ec %q\n' "$arg" >> "$seed" ;;
      --mkdir)       printf 'mkdir -p -- %q\n' "$arg" >> "$seed" ;;
      --copy-in)
        index=$((index + 1))
        copies+=( --file "$index=${arg%:*}" )
        printf 'cp -a -- %q %q\n' "$files/$index/." "${arg##*:}/" >> "$seed"
        ;;
      --ssh-inject)
        user="${arg%%:*}"
        case "$arg" in "$user:file:"*) ;; *) echo "silo-vm: unsupported --ssh-inject $arg" >&2; return 2 ;; esac
        key="$(cat "${arg#"$user:file:"}")" || return 1
        printf 'u=%q; h="$(getent passwd "$u" | cut -d: -f6)"; g="$(id -gn "$u")"\n' "$user" >> "$seed"
        printf 'install -d -m 700 -o "$u" -g "$g" "$h/.ssh"; printf %%s\\\\n %q >> "$h/.ssh/authorized_keys"\n' "$key" >> "$seed"
        printf 'chown "$u:$g" "$h/.ssh/authorized_keys"; chmod 600 "$h/.ssh/authorized_keys"\n' >> "$seed"
        ;;
      *) echo "silo-vm: the layered layout cannot apply $op" >&2; return 2 ;;
    esac
  done
  HERE="${SILOAI_VM_DISKS_HERE%/*}" siloai_core seed_disk build --out "$disk" --script "$seed" --nonce "$VM_SEED_NONCE" ${copies[@]+"${copies[@]}"} || return 1
  rm -f "$seed"
}

# siloai_vm_direct_boot <layered dir> <arch> — VM_BOOT: the QEMU -kernel/-initrd/-append arguments of a layered
# artifact, after silo-core layered_disk checked the extents and the kernel and initramfs SHA256 sums against the
# manifest. silo.seed=1 tells the guest's siloai-launch-seed.service to wait for the seed disk.
siloai_vm_direct_boot() {
  local tsv kernel initrd cmdline
  tsv="$(HERE="${SILOAI_VM_DISKS_HERE%/*}" siloai_core layered_disk boot "$1" --arch "$2")" || return 1
  IFS=$'\t' read -r kernel initrd cmdline <<< "$tsv"
  [ -n "$kernel" ] && [ -n "$initrd" ] && [ -n "$cmdline" ] || return 1
  VM_BOOT=( -kernel "$kernel" -initrd "$initrd" -append "$cmdline silo.seed=1" )
}
