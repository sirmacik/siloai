#!/usr/bin/env bash
set -euo pipefail

bootable_die() {
  echo "bootable-provider: $*" >&2
  return 1
}

bootable_root_path() {
  local root="${BOOTABLE_ROOT:-}"
  printf '%s%s\n' "${root%/}" "$1"
}

bootable_normalize_arch() {
  case "${1:-$(uname -m)}" in
    amd64|x86_64) echo amd64 ;;
    arm64|aarch64) echo arm64 ;;
    *) bootable_die "unsupported architecture '${1:-$(uname -m)}'" ;;
  esac
}

bootable_enable_unit() {
  local unit="$1" target="$2" unit_path="" candidate host_path target_dir
  for candidate in "/usr/lib/systemd/system/$unit" "/lib/systemd/system/$unit"; do
    host_path="$(bootable_root_path "$candidate")"
    if [ -e "$host_path" ] || [ -L "$host_path" ]; then
      unit_path="$candidate"
      break
    fi
  done
  [ -n "$unit_path" ] || bootable_die "systemd unit not found: $unit"
  target_dir="$(bootable_root_path "/etc/systemd/system/$target.wants")"
  mkdir -p "$target_dir"
  ln -sf "$unit_path" "$target_dir/$unit"
}

bootable_configure_guest() {
  local network_dir ssh_dir home_dir ownership=()
  network_dir="$(bootable_root_path /etc/systemd/network)"
  ssh_dir="$(bootable_root_path /etc/ssh/sshd_config.d)"
  home_dir="$(bootable_root_path /home/dev/.ssh)"
  mkdir -p "$network_dir" "$ssh_dir"
  printf '[Match]\nName=en* eth*\n\n[Network]\nDHCP=yes\n' > "$network_dir/10-dhcp.network"
  [ -n "${BOOTABLE_ROOT:-}" ] || ownership=( -o dev -g dev )
  install -d -m700 "${ownership[@]}" "$home_dir"
  # WHY: no AcceptEnv; silo-vm.sh sends the environment as a 0600 file over scp, never through SSH SendEnv.
  printf 'PasswordAuthentication no\nPermitRootLogin no\n' \
    > "$ssh_dir/siloai.conf"
}

bootable_finalize_root() {
  local root_partition="$1" root_uuid hostname
  root_uuid="$(blkid -s UUID -o value "$root_partition")"
  [ -n "$root_uuid" ] || bootable_die "cannot resolve UUID for $root_partition"
  printf 'UUID=%s / ext4 defaults 0 1\n' "$root_uuid" > "$(bootable_root_path /etc/fstab)"
  hostname="$(cat "$(bootable_root_path /etc/hostname)" 2>/dev/null || echo localhost)"
  printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n127.0.1.1\t%s\n' "$hostname" \
    > "$(bootable_root_path /etc/hosts)"
  chmod 0644 "$(bootable_root_path /etc/hosts)"
}

BOOTABLE_ROOT_LABEL=siloairoot
BOOTABLE_INITRD_DRIVERS=(virtio_blk virtio_net ext4)
BOOTABLE_EFI_GRUB_MODULES=(part_gpt fat ext2 normal linux echo all_video search search_label search_fs_uuid gzio configfile boot reboot)

# bootable_finish_provision <label> <ssh-unit> — checks init, enables SSH and networkd, writes guest policy.
bootable_finish_provision() {
  local label="$1" ssh_unit="$2"
  { [ -x "$(bootable_root_path /sbin/init)" ] || [ -L "$(bootable_root_path /sbin/init)" ]; } \
    || bootable_die "$label init is missing"
  bootable_enable_unit "$ssh_unit" multi-user.target
  bootable_enable_unit systemd-networkd.service multi-user.target
  bootable_enable_unit systemd-networkd.socket sockets.target
  bootable_configure_guest
}

# bootable_verify_initrd_drivers <label> <kver> <initramfs> <console-option>
# Each BOOTABLE_INITRD_DRIVERS entry must be built in (=y) or present as a module in the initramfs.
bootable_verify_initrd_drivers() {
  local label="$1" kver="$2" initramfs="$3" console_option="$4" kernel_config contents driver config_option
  kernel_config="/usr/lib/modules/$kver/config"
  [ -r "$kernel_config" ] || kernel_config="/boot/config-$kver"
  [ -r "$kernel_config" ] || bootable_die "$label kernel config not found for $kver"
  contents="$(lsinitrd "$initramfs")"
  for driver in "${BOOTABLE_INITRD_DRIVERS[@]}"; do
    case "$driver" in ext4) config_option=CONFIG_EXT4_FS ;; *) config_option="CONFIG_${driver^^}" ;; esac
    if ! grep -qx "$config_option=y" "$kernel_config" \
      && ! grep -Eq "/${driver}\.ko(\.(xz|zst))?([[:space:]]|$)" <<< "$contents"; then
      bootable_die "$label kernel/initramfs is missing $driver"
    fi
  done
  grep -qx "$console_option" "$kernel_config" \
    || bootable_die "$label kernel lacks required serial console: $console_option"
}

# bootable_write_grub_defaults <file> [extra-line...] — serial console, no menu; replaces earlier values.
bootable_write_grub_defaults() {
  local grub_defaults="$1" line key
  shift
  local lines=(
    'GRUB_CMDLINE_LINUX="console=ttyS0"'
    'GRUB_TIMEOUT=0'
    'GRUB_TIMEOUT_STYLE=hidden'
    'GRUB_TERMINAL=serial'
    'GRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200"'
    "$@"
  )
  mkdir -p "$(dirname "$grub_defaults")"
  touch "$grub_defaults"
  for line in "${lines[@]}"; do
    key="${line%%=*}"
    sed -i "/^${key}=/d" "$grub_defaults"
  done
  printf '%s\n' "${lines[@]}" >> "$grub_defaults"
}

# bootable_write_grub2_mbr <disk> <root-partition> [extra-grub-default...] — BIOS GRUB 2 for grub2-* distros.
bootable_write_grub2_mbr() {
  local disk="$1" root_partition="$2"
  shift 2
  mkdir -p /boot/grub2
  bootable_write_grub_defaults /etc/default/grub "$@"
  grub2-install --target=i386-pc "$disk"
  grub2-mkconfig -o /boot/grub2/grub.cfg
  bootable_finalize_root "$root_partition"
}

# bootable_latest_kernel_pair <label> <kernel-template> <initrd-template>
# Templates hold one %v for the kernel version, for example /boot/vmlinuz-%v and /boot/initrd-%v.
# Prints the newest version whose kernel and initramfs both exist and are non-empty.
bootable_latest_kernel_pair() {
  local label="$1" kernel_template="$2" initrd_template="$3" root="${BOOTABLE_ROOT:-}"
  local prefix="${kernel_template%%%v*}" suffix="${kernel_template#*%v}"
  local candidate version kernel_path="" initrd_path="" candidates=()
  shopt -s nullglob
  candidates=("${root%/}$prefix"*"$suffix")
  shopt -u nullglob
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    version="${candidate#"${root%/}$prefix"}"
    version="${version%"$suffix"}"
    case "$version" in ""|*/*) continue ;; esac
    if [ -s "$candidate" ] && [ -s "${root%/}${initrd_template//%v/$version}" ]; then
      kernel_path="${kernel_template//%v/$version}"
      initrd_path="${initrd_template//%v/$version}"
    fi
  done < <(printf '%s\n' "${candidates[@]}" | sort -V)
  [ -n "$kernel_path" ] || bootable_die "$label provider found no matched kernel/initramfs pair"
  printf '%s\t%s\n' "$kernel_path" "$initrd_path"
}

# bootable_make_arm64_efi <grub-mkimage-command> <output> — removable-media EFI GRUB with a /EFI/BOOT prefix.
bootable_make_arm64_efi() {
  "$1" -O arm64-efi -p /EFI/BOOT -o "$2" "${BOOTABLE_EFI_GRUB_MODULES[@]}"
}

# bootable_arm64_stage_files <dir> <kernel> <initrd> — host side: grub.cfg, hosts and fstab for the
# arm64 GPT/ESP disk that bootable.sh assembles with guestfish.
bootable_arm64_stage_files() {
  local dir="$1" kernel_path="$2" initrd_path="$3"
  printf 'set timeout=0\nsearch --no-floppy --label %s --set root\nlinux %s root=LABEL=%s console=ttyAMA0 rw\ninitrd %s\nboot\n' \
    "$BOOTABLE_ROOT_LABEL" "$kernel_path" "$BOOTABLE_ROOT_LABEL" "$initrd_path" > "$dir/grub.cfg"
  printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n' > "$dir/hosts"
  printf 'LABEL=%s / ext4 defaults 0 1\n' "$BOOTABLE_ROOT_LABEL" > "$dir/fstab"
}

# bootable_trim — drop package caches, logs, temporary files and documentation from the bootable rootfs.
# WHY: the ext4 export flattens the image, so these files cost disk in every golden image while the guest never
# reads them; package databases, licences (copyright) and locale data stay.
bootable_trim() {
  local root="${BOOTABLE_ROOT:-}"
  root="${root%/}"
  find "$root/var/cache/apt" "$root/var/cache/dnf" "$root/var/cache/zypp" "$root/var/cache/man" \
       "$root/var/cache/ldconfig" "$root/var/lib/apt/lists" "$root/tmp" "$root/var/tmp" \
       "$root/usr/share/man" "$root/usr/share/info" \
       -mindepth 1 -maxdepth 1 ! -name lock ! -name partial ! -name auxfiles -exec rm -rf {} + 2>/dev/null || true
  find "$root/var/log" -type f -delete 2>/dev/null || true
  find "$root/usr/share/doc" -mindepth 2 ! -type d ! -name 'copyright' -delete 2>/dev/null || true
}

BOOTABLE_LAYERED_HOOK=/etc/initramfs-tools/scripts/init-bottom/siloai-layered

# WHY: udev trigger+settle is the largest initramfs stage; the marker pair around it, and the switch-root hook, attribute it without changing it.
bootable_initramfs_trace_hook() {
  local prereq="$1" event="$2" dest="$3"
  install -d -m 0755 "${dest%/*}"
  cat > "$dest" <<HOOK
#!/bin/sh
PREREQ="$prereq"
prereqs() { echo "\$PREREQ"; }
case "\${1:-}" in prereqs) prereqs; exit 0 ;; esac
_ts=""
if [ -r /proc/uptime ]; then IFS=' ' read -r _ts _ </proc/uptime || true; fi
if [ -w /dev/kmsg ]; then printf '<6>siloai-trace %s up=%s\\n' "$event" "\$_ts" >/dev/kmsg 2>/dev/null || true; fi
exit 0
HOOK
  chmod 0755 "$dest"
}

# bootable_initramfs_tools_layered — install the layered-root init-bottom script and the erofs/overlay modules
# into an initramfs-tools system, then rebuild every initramfs. The script is a no-op without silo.layers=.
bootable_initramfs_tools_layered() {
  local modules=/etc/initramfs-tools/modules module
  install -D -m 0755 "$(dirname "${BASH_SOURCE[0]}")/layered-init-bottom.sh" "$BOOTABLE_LAYERED_HOOK"
  bootable_initramfs_trace_hook "" init-top-start /etc/initramfs-tools/scripts/init-top/00-siloai-trace-start
  bootable_initramfs_trace_hook udev udev-settled /etc/initramfs-tools/scripts/init-top/siloai-trace-udev-done
  bootable_initramfs_trace_hook "udev siloai-layered" switch-root /etc/initramfs-tools/scripts/init-bottom/zz-siloai-trace-switch-root
  touch "$modules"
  for module in erofs overlay; do grep -qx "$module" "$modules" || printf '%s\n' "$module" >> "$modules"; done
  # WHY: update-initramfs otherwise records the build host's swap as the resume device, and every boot waits
  # about 30 s for it.
  printf 'RESUME=none\n' > /etc/initramfs-tools/conf.d/resume
  update-initramfs -u -k all
}

BOOTABLE_LAYERED_UNIT=siloai-launch-seed.service
BOOTABLE_LAYERED_SEED=/usr/local/lib/siloai/launch-seed

# bootable_layered_seed_unit — the unit that applies silo-vm.sh's per-launch seed disk (silo-core seed_disk) in a
# layered guest before sshd. silo-vm.sh adds silo.seed=1 to the kernel command line when it attaches the disk.
# WARN: the unit takes no Requires= on the seed device: a failed dependency cancels the job before ExecStart and
# skips FailureAction. The script waits for the disk itself, so a missing, unreadable or invalid seed fails
# ExecStart and powers the guest off; bootable_layered_ssh_dropin also makes sshd require this unit.
bootable_layered_seed_unit() {
  cat <<EOF
[Unit]
Description=siloai per-launch guest setup (seed disk)
ConditionKernelCommandLine=silo.seed=1
After=local-fs.target systemd-sysusers.service
Before=ssh.service sshd.service systemd-user-sessions.service
FailureAction=poweroff-force

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BOOTABLE_LAYERED_SEED

[Install]
WantedBy=multi-user.target
EOF
}

# bootable_layered_seed_script — $BOOTABLE_LAYERED_SEED: unpack the seed disk's tar archive into a root-only
# directory, run seed.sh, delete the unpacked copy, then hand the disk back: print the seed's per-launch nonce on
# the serial console as `siloai-seed-consumed <nonce>` and wait until the device is gone from /sys/block.
# The disk is attached read-only and has no filesystem, so nothing is mounted; the guest needs only tar.
# WARN: the unit is Before= sshd, so sshd starts only after silo-vm.sh hot-unplugged the seed device (QMP
# device_del on the marker). A device still present after SILOAI_SEED_DETACH_WAIT fails the unit, which powers the
# guest off: no login is ever possible while the seed bytes are readable.
bootable_layered_seed_script() {
  cat <<'EOF'
#!/bin/bash
set -euo pipefail
# WHY: guest monotonic markers (kernel log and /run/siloai-boot-trace) attribute boot time; they never gate the seed.
trace() {
  local ts=""
  if [ -r /proc/uptime ]; then IFS=' ' read -r ts _ < /proc/uptime || true; fi
  if [ -w /dev/kmsg ]; then printf '<6>siloai-trace %s up=%s\n' "$1" "$ts" > /dev/kmsg 2>/dev/null || true; fi
  if [ -d /run ] && [ -w /run ]; then printf '%s\t%s\n' "${ts:-0}" "$1" >> /run/siloai-boot-trace 2>/dev/null || true; fi
}
trace seed-start
disk=/dev/disk/by-id/virtio-siloseed
dir=/var/lib/siloai-seed
trap 'rm -rf "$dir"' EXIT
rm -rf "$dir"
for _ in $(seq 1 ${SILOAI_SEED_WAIT:-300}); do [ -e "$disk" ] && break; sleep 0.1; done
[ -e "$disk" ] || { echo "siloai-launch-seed: silo.seed=1 but no seed disk at $disk" >&2; exit 1; }
trace seed-disk-ready
dev="$(readlink -f "$disk")"; sysdev=/sys/block/${dev##*/}
install -d -m 0700 -o root -g root "$dir"
tar -x --no-same-owner --no-overwrite-dir -f "$disk" -C "$dir"
blockdev --flushbufs "$disk" 2>/dev/null || true
trace seed-unpacked
[ -f "$dir/seed.sh" ] || { echo "siloai-launch-seed: $disk has no seed.sh" >&2; exit 1; }
nonce="$(cat "$dir/nonce" 2>/dev/null || true)"
[[ "$nonce" =~ ^[0-9a-f]{32}$ ]] || { echo "siloai-launch-seed: $disk has no valid launch nonce" >&2; exit 1; }
# WHY: kernel printk shares the serial line and can split a console write, so the nonce may arrive with kernel text
# inside it. Repeat the whole line every 0.3 s until the host unplugs the device: the host matches the exact nonce
# and one intact copy is enough. A mangled copy never satisfies the match, so nothing is accepted loosely.
marker() { printf '\nsiloai-seed-consumed %s\n' "$nonce" > /dev/console; }
bash -e "$dir/seed.sh"
rm -rf "$dir"
trace seed-applied
marker
for n in $(seq 1 ${SILOAI_SEED_DETACH_WAIT:-1200}); do
  [ -e "$sysdev" ] || break
  [ $(( n % 3 )) -ne 0 ] || marker
  sleep 0.1
done
[ ! -e "$sysdev" ] || { echo "siloai-launch-seed: the seed device ${dev##*/} is still attached" >&2; exit 1; }
trace seed-detached
EOF
}

# bootable_layered_ssh_dropin — a drop-in for every sshd daemon unit: sshd runs only after the seed unit succeeded.
# WHY: Before= orders jobs only; Requires= fails the sshd job when the seed fails. Without silo.seed=1 the seed
# unit's condition is false, which counts as success, so a manual boot still gets sshd.
# WARN: only service units get it. ssh.socket is Before=sockets.target, which is before basic.target, and the seed
# unit is After=basic.target: ordering a socket after the seed is a cycle. A socket-activated sshd (ssh.socket ->
# ssh.service, or sshd@.service per connection) still waits, because the daemon unit carries the drop-in.
bootable_layered_ssh_dropin() {
  printf '[Unit]\nRequires=%s\nAfter=%s\n' "$BOOTABLE_LAYERED_UNIT" "$BOOTABLE_LAYERED_UNIT"
}
BOOTABLE_LAYERED_SSH_UNITS=(ssh.service sshd.service ssh@.service sshd@.service)

# bootable_layered_ssh_trace_dropin — a drop-in for the sshd daemon units that logs the last pre-SSH trace marker.
# WHY: sshd is Type=notify, so ExecStartPost runs after it listens; `ssh-listening` closes the boot trace. The leading
# '-' and the shell's `|| true` keep a failed write from failing sshd. systemd needs $$ for $ and %% for %.
# Per-connection ssh@/sshd@ units get no marker: each connection would append one.
bootable_layered_ssh_trace_dropin() {
  cat <<'EOF2'
[Service]
ExecStartPost=-/bin/sh -c 'read -r ts _ </proc/uptime || ts=; { printf "<6>siloai-trace ssh-listening up=%%s\n" "$$ts" >/dev/kmsg; } 2>/dev/null || true; { printf "%%s\tssh-listening\n" "$${ts:-0}" >>/run/siloai-boot-trace; } 2>/dev/null || true'
EOF2
}
BOOTABLE_LAYERED_SSH_TRACE_UNITS=(ssh.service sshd.service)

# bootable_layered_erofs <saved image dir> <out dir> <compression> <path=diffid-hex>... — one EROFS per layer tar.
# WHY: --aufs turns OCI whiteouts into overlayfs whiteouts, so the guest stacks the layers as overlayfs lowers.
bootable_layered_erofs() {
  local saved="$1" out="$2" compression="$3" spec path hex part
  shift 3
  command -v mkfs.erofs >/dev/null || bootable_die "mkfs.erofs is missing (erofs-utils)"
  for spec in "$@"; do
    path="${spec%%=*}"; hex="${spec#*=}"
    case "$hex" in ""|*[!0-9a-f]*) bootable_die "bad layer id '$hex'" ;; esac
    case "$path" in ""|/*|*..*) bootable_die "bad layer path '$path'" ;; esac
    part="$out/.$hex-$compression.erofs.partial"
    mkfs.erofs --quiet --tar=f --aufs -z"$compression" -T0 "$part" "$saved/$path" \
      || { rm -f "$part"; bootable_die "mkfs.erofs failed for layer $hex"; }
    mv -f "$part" "$out/$hex-$compression.erofs"
  done
}

# bootable_layered_boot <out dir> <arch> <layer count> <upper MiB> — for silo-core layered_disk: boot.ext4 (kernel,
# initramfs; on amd64 also the GRUB config and modules), vmlinuz and initrd.img for direct kernel boot, cmdline,
# on amd64 core.img and boot.img; and upper.ext4, the empty upper template with the launch-seed unit.
# WHY: arm64 gets no GRUB here; silo-vm.sh boots it through QEMU -kernel without UEFI firmware.
bootable_layered_boot() {
  local out="$1" arch="$2" layers="$3" upper_mb="$4" artifacts kernel initrd stage grubdir mkimage cmdline size_mb
  local console=ttyS0 wants
  [ "$arch" != arm64 ] || console=ttyAMA0
  declare -F bootable_provider_layered_initrd >/dev/null \
    || bootable_die "provider '$BOOTABLE_PROVIDER_ID' has no layered initramfs support; use the ext4 layout"
  artifacts="$(bootable_kernel_artifacts "$arch")" || return 1
  IFS=$'\t' read -r kernel initrd <<< "$artifacts"
  bootable_provider_layered_initrd "$initrd" \
    || bootable_die "$initrd lacks the layered-root hook; rebuild the bootable image"
  command -v mke2fs >/dev/null || bootable_die "mke2fs is missing (e2fsprogs)"
  cmdline="root=PARTLABEL=silo-boot ro fsck.mode=skip console=$console silo.layers=$layers"
  stage="$(mktemp -d)"
  wants="$stage/upper/upper/etc/systemd/system/multi-user.target.wants"
  install -d "$stage/boot" "$wants" "$stage/upper/upper${BOOTABLE_LAYERED_SEED%/*}" "$stage/upper/work"
  cp "$kernel" "$stage/boot/vmlinuz"
  cp "$initrd" "$stage/boot/initrd.img"
  rm -f "$out/boot.ext4" "$out/upper.ext4" "$out/core.img" "$out/boot.img"
  if [ "$arch" = amd64 ]; then
    grubdir=/usr/lib/grub/i386-pc
    [ -f "$grubdir/boot.img" ] || grubdir=/usr/lib/grub2/i386-pc
    [ -f "$grubdir/boot.img" ] || bootable_die "GRUB i386-pc boot.img not found"
    mkimage="$(command -v grub-mkimage || command -v grub2-mkimage)" || bootable_die "grub-mkimage not found"
    install -d "$stage/boot/grub/i386-pc"
    cp "$grubdir"/*.mod "$grubdir"/*.lst "$stage/boot/grub/i386-pc/"
    printf 'set timeout=0\nserial --unit=0 --speed=115200\nterminal_input serial\nterminal_output serial\nlinux /vmlinuz %s\ninitrd /initrd.img\nboot\n' \
      "$cmdline" > "$stage/boot/grub/grub.cfg"
    printf 'search --no-floppy --label silo-boot --set root\nset prefix=($root)/grub\n' > "$stage/early.cfg"
    "$mkimage" -O i386-pc -o "$out/core.img" -c "$stage/early.cfg" -p /grub \
      biosdisk part_gpt ext2 search search_label normal linux echo serial terminal configfile test
    cp "$grubdir/boot.img" "$out/boot.img"
  fi
  size_mb=$(( $(du -sm "$stage/boot" | cut -f1) + 32 ))
  mke2fs -q -F -t ext4 -L silo-boot -d "$stage/boot" "$out/boot.ext4" "${size_mb}M"
  cp "$kernel" "$out/vmlinuz"
  cp "$initrd" "$out/initrd.img"
  bootable_layered_seed_unit > "$stage/upper/upper/etc/systemd/system/$BOOTABLE_LAYERED_UNIT"
  ln -s "/etc/systemd/system/$BOOTABLE_LAYERED_UNIT" "$wants/$BOOTABLE_LAYERED_UNIT"
  bootable_layered_seed_script > "$stage/upper/upper$BOOTABLE_LAYERED_SEED"
  chmod 0755 "$stage/upper/upper$BOOTABLE_LAYERED_SEED"
  local ssh_unit
  for ssh_unit in "${BOOTABLE_LAYERED_SSH_UNITS[@]}"; do
    install -d "$stage/upper/upper/etc/systemd/system/$ssh_unit.d"
    bootable_layered_ssh_dropin > "$stage/upper/upper/etc/systemd/system/$ssh_unit.d/10-siloai-seed.conf"
  done
  for ssh_unit in "${BOOTABLE_LAYERED_SSH_TRACE_UNITS[@]}"; do
    bootable_layered_ssh_trace_dropin > "$stage/upper/upper/etc/systemd/system/$ssh_unit.d/20-siloai-trace.conf"
  done
  printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n' > "$stage/upper/upper/etc/hosts"
  chmod 0644 "$stage/upper/upper/etc/hosts"
  mke2fs -q -F -t ext4 -L silo-upper -d "$stage/upper" "$out/upper.ext4" "${upper_mb}M"
  printf '%s\n' "$cmdline" > "$out/cmdline"
  rm -rf "$stage"
}

# bootable_browser_unit — the in-VM browser of a `browser: true` VM launch without a container runtime (Option B).
# Not enabled at boot: silo-vm.sh starts it for such a launch only.
bootable_browser_unit() {
  cat <<'EOF'
[Unit]
Description=siloai in-VM browser (CDP 127.0.0.1:9222, Playwright MCP 127.0.0.1:8931)
After=network-online.target

[Service]
User=silo-browser
Group=silo-browser
Environment=PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright HOME=/data XDG_CACHE_HOME=/data/.cache XDG_CONFIG_HOME=/data/.config
Environment=PATH=/opt/silo-browser/bin:/usr/local/bin:/usr/bin:/bin
BindPaths=/var/lib/silo-browser:/data
ExecStart=/usr/local/bin/silo-browser
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/silo-browser
NoNewPrivileges=yes
PrivateTmp=yes
EOF
}

# bootable_browser_install <playwright version> <@playwright/mcp version> — Option B of ticket-129: the sidecar's
# Chromium and Playwright MCP, at the sidecar template's pins, run by the dedicated silo-browser user.
# WHY: Debian takes Playwright's --with-deps; Fedora and Tumbleweed list the runtime libraries in their provider
# (bootable_provider_browser_deps), where --with-deps is unsupported.
bootable_browser_install() {
  local playwright="$1" mcp="$2" with_deps=() nologin
  case "$playwright$mcp" in ""|*[!0-9.]*) bootable_die "browser-install needs numeric Playwright and MCP versions" ;; esac
  command -v npx >/dev/null && command -v npm >/dev/null || bootable_die "the in-VM browser needs node, npm and npx in the image"
  if declare -F bootable_provider_browser_deps >/dev/null; then bootable_provider_browser_deps; else with_deps=( --with-deps ); fi
  nologin="$(command -v nologin || echo /usr/sbin/nologin)"
  id silo-browser >/dev/null 2>&1 \
    || useradd --system --create-home --home-dir /var/lib/silo-browser --shell "$nologin" silo-browser
  chmod 0700 /var/lib/silo-browser
  install -d -m 0755 /data
  PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright npx --yes "playwright@$playwright" install ${with_deps[@]+"${with_deps[@]}"} --no-shell chromium
  npm install -g --prefix /opt/silo-browser --no-fund --no-audit "@playwright/mcp@$mcp"
  npm cache clean --force >/dev/null 2>&1 || true
  rm -rf /root/.npm /root/.cache
  install -m 0755 "$(dirname "${BASH_SOURCE[0]}")/browser-entrypoint.sh" /usr/local/bin/silo-browser
  bootable_browser_unit > /etc/systemd/system/silo-browser.service
  bootable_trim
}

bootable_load_provider() {
  local os_release provider_dir provider_file function_name
  os_release="${BOOTABLE_OS_RELEASE:-$(bootable_root_path /etc/os-release)}"
  [ -r "$os_release" ] || bootable_die "cannot read $os_release"
  local ID=""
  # shellcheck disable=SC1090
  . "$os_release"
  case "$ID" in
    ""|*[!A-Za-z0-9._-]*) bootable_die "invalid distro ID '$ID'" ;;
  esac
  provider_dir="${BOOTABLE_PROVIDER_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
  provider_file="$provider_dir/$ID.sh"
  [ -r "$provider_file" ] || bootable_die "unsupported distro '$ID' (missing $provider_file)"
  # shellcheck disable=SC1090
  . "$provider_file"
  for function_name in \
    bootable_provider_provision \
    bootable_provider_bios_install \
    bootable_provider_kernel_artifacts \
    bootable_provider_make_arm64_efi; do
    declare -F "$function_name" >/dev/null || bootable_die "provider '$ID' is missing $function_name"
  done
  BOOTABLE_PROVIDER_ID="$ID"
}

bootable_kernel_artifacts() {
  local arch="$1" output kernel_path initrd_path extra host_kernel host_initrd
  output="$(bootable_provider_kernel_artifacts "$arch")"
  IFS=$'\t' read -r kernel_path initrd_path extra <<< "$output"
  [ -n "$kernel_path" ] && [ -n "$initrd_path" ] && [ -z "${extra:-}" ] \
    || bootable_die "provider '$BOOTABLE_PROVIDER_ID' returned invalid kernel artifacts"
  case "$kernel_path" in /*) ;; *) bootable_die "kernel artifact path must be absolute" ;; esac
  case "$initrd_path" in /*) ;; *) bootable_die "initramfs artifact path must be absolute" ;; esac
  case "$kernel_path$initrd_path" in *[[:space:]]*) bootable_die "kernel artifact paths must not contain whitespace" ;; esac
  host_kernel="$(bootable_root_path "$kernel_path")"
  host_initrd="$(bootable_root_path "$initrd_path")"
  [ -s "$host_kernel" ] || bootable_die "kernel not found: $kernel_path"
  [ -s "$host_initrd" ] || bootable_die "initramfs not found: $initrd_path"
  printf '%s\t%s\n' "$kernel_path" "$initrd_path"
}

bootable_main() {
  local command="${1:-}" arch output
  [ -n "$command" ] || bootable_die "usage: common.sh <provider-id|provision|bios-install|kernel-artifacts|arm64-efi|browser-install|layered-erofs|layered-boot>"
  shift || true
  bootable_load_provider
  case "$command" in
    provider-id)
      [ "$#" -eq 0 ] || bootable_die "provider-id takes no arguments"
      printf '%s\n' "$BOOTABLE_PROVIDER_ID"
      ;;
    provision)
      [ "$#" -le 1 ] || bootable_die "provision takes at most one architecture"
      arch="$(bootable_normalize_arch "${1:-}")"
      bootable_provider_provision "$arch"
      bootable_trim
      ;;
    browser-install)
      [ "$#" -eq 2 ] || bootable_die "browser-install needs the Playwright and @playwright/mcp versions"
      bootable_browser_install "$1" "$2"
      ;;
    layered-erofs)
      [ "$#" -ge 3 ] || bootable_die "layered-erofs needs a saved image dir, an output dir, a compression and layers"
      bootable_layered_erofs "$@"
      ;;
    layered-boot)
      [ "$#" -eq 4 ] || bootable_die "layered-boot needs an output dir, architecture, layer count and upper size in MiB"
      case "$3$4" in ""|*[!0-9]*) bootable_die "layered-boot: layer count and upper size must be numbers" ;; esac
      bootable_layered_boot "$1" "$(bootable_normalize_arch "$2")" "$3" "$4"
      ;;
    bios-install)
      [ "$#" -eq 2 ] || bootable_die "bios-install needs disk and root partition"
      bootable_provider_bios_install "$1" "$2"
      ;;
    kernel-artifacts)
      [ "$#" -le 1 ] || bootable_die "kernel-artifacts takes at most one architecture"
      arch="$(bootable_normalize_arch "${1:-}")"
      bootable_kernel_artifacts "$arch"
      ;;
    arm64-efi)
      [ "$#" -eq 0 ] || bootable_die "arm64-efi takes no arguments"
      output="$(mktemp)"
      bootable_provider_make_arm64_efi "$output"
      [ -s "$output" ] || bootable_die "provider '$BOOTABLE_PROVIDER_ID' produced an empty EFI image"
      cat "$output"
      rm -f "$output"
      ;;
    *) bootable_die "unknown command '$command'" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  bootable_main "$@"
fi
