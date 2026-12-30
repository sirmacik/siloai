#!/usr/bin/env bash
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

provider_dir="$REPO/lib/bootable"
common="$provider_dir/common.sh"
debian="$provider_dir/debian.sh"

assert "bootable provider: common entrypoint exists" test -f "$common"
assert "bootable provider: Debian provider exists" test -f "$debian"

if [ -f "$debian" ]; then
  api="$(bash -c '
    source "$1"
    for function_name in \
      bootable_provider_provision \
      bootable_provider_bios_install \
      bootable_provider_kernel_artifacts \
      bootable_provider_make_arm64_efi; do
      declare -F "$function_name" >/dev/null || exit 1
      printf "%s\n" "$function_name"
    done
  ' _ "$debian" 2>/dev/null)"
  assert_contains "bootable provider: provisioning API" "$api" "bootable_provider_provision"
  assert_contains "bootable provider: BIOS API" "$api" "bootable_provider_bios_install"
  assert_contains "bootable provider: kernel API" "$api" "bootable_provider_kernel_artifacts"
  assert_contains "bootable provider: arm64 EFI API" "$api" "bootable_provider_make_arm64_efi"
else
  skip "bootable provider: API functions" "Debian provider does not exist"
fi

fixture="$(mktemp -d)"; T_TMP+=("$fixture")
mkdir -p "$fixture/root/boot" "$fixture/providers"
printf 'ID=debian\n' > "$fixture/os-release"
printf 'kernel\n' > "$fixture/root/boot/vmlinuz-1.0"
printf 'initrd\n' > "$fixture/root/boot/initrd.img-1.0"

if [ -f "$common" ] && [ -f "$debian" ]; then
  cp "$debian" "$fixture/providers/debian.sh"
  provider_id="$(BOOTABLE_OS_RELEASE="$fixture/os-release" BOOTABLE_PROVIDER_DIR="$fixture/providers" \
    BOOTABLE_ROOT="$fixture/root" bash "$common" provider-id 2>/dev/null)"
  assert_eq "bootable provider: os-release dispatch" "debian" "$provider_id"

  artifacts="$(BOOTABLE_OS_RELEASE="$fixture/os-release" BOOTABLE_PROVIDER_DIR="$fixture/providers" \
    BOOTABLE_ROOT="$fixture/root" bash "$common" kernel-artifacts arm64 2>/dev/null)"
  assert_eq "bootable provider: matched kernel/initramfs" $'/boot/vmlinuz-1.0\t/boot/initrd.img-1.0' "$artifacts"

  printf '\nbootable_provider_make_arm64_efi() { printf efi > "$1"; }\n' >> "$fixture/providers/debian.sh"
  efi="$(BOOTABLE_OS_RELEASE="$fixture/os-release" BOOTABLE_PROVIDER_DIR="$fixture/providers" \
    bash "$common" arm64-efi 2>/dev/null)"
  assert_eq "bootable provider: arm64 EFI bytes survive command cleanup" "efi" "$efi"

  printf 'ID=unsupported-test\n' > "$fixture/os-release"
  before_files="$(find "$fixture" -type f -printf '%P\n' | sort)"
  unsupported="$(BOOTABLE_OS_RELEASE="$fixture/os-release" BOOTABLE_PROVIDER_DIR="$fixture/providers" \
    bash "$common" provider-id 2>&1)"; unsupported_rc=$?
  after_files="$(find "$fixture" -type f -printf '%P\n' | sort)"
  assert "bootable provider: unsupported distro rejected" test "$unsupported_rc" -ne 0
  assert_contains "bootable provider: unsupported error is explicit" "$unsupported" "unsupported distro 'unsupported-test'"
  assert_eq "bootable provider: unsupported distro publishes nothing" "$before_files" "$after_files"
else
  skip "bootable provider: dispatch tests" "provider implementation does not exist"
fi

if grep -Eq 'apt-get|dnf|zypper|dpkg|linux-image|grub-pc|grub-efi|ssh(d)?\.service' "$REPO/Containerfile.bootable"; then
  fail "bootable provider: Containerfile is distro-neutral" "found package or service details"
else
  ok "bootable provider: Containerfile is distro-neutral"
fi

if grep -Eq 'grub-install|grub2-install|update-grub|grub2-mkconfig|grub-mkimage|grub2-mkimage|update-initramfs|dracut|mkinitcpio' "$REPO/bootable.sh"; then
  fail "bootable provider: orchestrator is distro-neutral" "found GRUB or initramfs details"
else
  ok "bootable provider: orchestrator is distro-neutral"
fi
# negative check: a GRUB command or an initramfs generator added to a scratch copy must trip the same pattern
neutral_scratch="$(mktemp -d)"; T_TMP+=("$neutral_scratch")
for neutral_bad in 'grub-install /dev/vda' 'update-initramfs -u'; do
  { cat "$REPO/bootable.sh"; printf '%s\n' "$neutral_bad"; } > "$neutral_scratch/bootable.sh"
  if grep -Eq 'grub-install|grub2-install|update-grub|grub2-mkconfig|grub-mkimage|grub2-mkimage|update-initramfs|dracut|mkinitcpio' "$neutral_scratch/bootable.sh"; then
    ok "bootable provider: neutrality check flags '$neutral_bad'"
  else
    fail "bootable provider: neutrality check flags '$neutral_bad'" "pattern missed it"
  fi
done

assert "bootable provider: boot pipeline calls provider interface" bash -c \
  "grep -q 'provider-id' '$REPO/bootable.sh' && grep -q 'bios-install' '$REPO/bootable.sh' && grep -q 'kernel-artifacts' '$REPO/bootable.sh' && grep -q 'arm64-efi' '$REPO/bootable.sh'"
assert "bootable provider: requested architecture reaches the image build" bash -c \
  "grep -q 'BOOTABLE_ARCH=\$arch' '$REPO/bootable.sh' && grep -q 'common.sh provision' '$REPO/Containerfile.bootable'"
assert "bootable provider: arm64 keeps guestfish-only disk construction" bash -c \
  "grep -q '^  guestfish <<GF' '$REPO/bootable.sh' && grep -q 'BOOTAA64.EFI' '$REPO/bootable.sh' && grep -q 'bootable_arm64_stage_files' '$REPO/bootable.sh'"

# Shared helpers in lib/bootable/common.sh (ticket-135)
stage="$(mktemp -d)"; T_TMP+=("$stage")
bash -c 'source "$1"; bootable_arm64_stage_files "$2" /boot/vmlinuz-9 /boot/initrd.img-9' _ "$common" "$stage" 2>/dev/null
assert_contains "bootable common: arm64 grub.cfg kernel line" "$(cat "$stage/grub.cfg" 2>/dev/null)" \
  "linux /boot/vmlinuz-9 root=LABEL=siloairoot console=ttyAMA0 rw"
assert_contains "bootable common: arm64 grub.cfg initrd line" "$(cat "$stage/grub.cfg" 2>/dev/null)" "initrd /boot/initrd.img-9"
assert_eq "bootable common: arm64 fstab" "LABEL=siloairoot / ext4 defaults 0 1" "$(cat "$stage/fstab" 2>/dev/null)"
assert_contains "bootable common: arm64 hosts" "$(cat "$stage/hosts" 2>/dev/null)" "127.0.0.1"

printf 'GRUB_DEFAULT=0\nGRUB_TIMEOUT=5\nGRUB_CMDLINE_LINUX=""\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "$stage/grub"
bash -c 'source "$1"; bootable_write_grub_defaults "$2" GRUB_ENABLE_BLSCFG=false; bootable_write_grub_defaults "$2" GRUB_ENABLE_BLSCFG=false' _ "$common" "$stage/grub" 2>/dev/null
grub_defaults="$(cat "$stage/grub" 2>/dev/null)"
assert_eq "bootable common: grub defaults replace, not duplicate" "1" "$(grep -c '^GRUB_TIMEOUT=' "$stage/grub")"
assert_contains "bootable common: grub serial console" "$grub_defaults" 'GRUB_CMDLINE_LINUX="console=ttyS0"'
assert_contains "bootable common: grub extra line" "$grub_defaults" "GRUB_ENABLE_BLSCFG=false"
assert_contains "bootable common: grub unrelated lines kept" "$grub_defaults" 'GRUB_CMDLINE_LINUX_DEFAULT="quiet"'

efi_args="$(bash -c 'source "$1"; fake_mkimage(){ printf "%s " "$@"; }; bootable_make_arm64_efi fake_mkimage /out.efi' _ "$common" 2>/dev/null)"
assert_contains "bootable common: EFI image prefix and output" "$efi_args" "-O arm64-efi -p /EFI/BOOT -o /out.efi part_gpt"
assert_eq "bootable common: 14 EFI GRUB modules" "14" "$(bash -c 'source "$1"; echo "${#BOOTABLE_EFI_GRUB_MODULES[@]}"' _ "$common")"

mkdir -p "$stage/root/boot"
printf 'k\n' > "$stage/root/boot/vmlinuz-6.10"; printf 'i\n' > "$stage/root/boot/initrd.img-6.10"
printf 'k\n' > "$stage/root/boot/vmlinuz-6.9";  printf 'i\n' > "$stage/root/boot/initrd.img-6.9"
printf 'k\n' > "$stage/root/boot/vmlinuz-7.0"   # no initramfs: skipped
pair="$(BOOTABLE_ROOT="$stage/root" bash -c 'source "$1"; bootable_latest_kernel_pair Test /boot/vmlinuz-%v /boot/initrd.img-%v' _ "$common" 2>/dev/null)"
assert_eq "bootable common: newest complete kernel pair" $'/boot/vmlinuz-6.10\t/boot/initrd.img-6.10' "$pair"
missing="$(BOOTABLE_ROOT="$stage/empty" bash -c 'source "$1"; bootable_latest_kernel_pair Test /boot/vmlinuz-%v /boot/initrd.img-%v' _ "$common" 2>&1)"
assert_contains "bootable common: no kernel pair is explicit" "$missing" "Test provider found no matched kernel/initramfs pair"

# siloai_export_rootfs: publishes a validated tarball, removes the container, leaves nothing on failure
ex="$(mktemp -d)"; T_TMP+=("$ex"); mkdir -p "$ex/out"
printf '#!/bin/sh\necho "$*" >> %q\ncase "$1" in\n  create) [ -n "${EX_CREATE_FAIL:-}" ] && exit 1; echo cid1 ;;\n  export) printf rootfs; [ -n "${EX_FAIL:-}" ] && exit 1 ;;\n  image) echo sha256:fake ;;\nesac\nexit 0\n' \
  "$ex/calls" > "$ex/rt"
chmod +x "$ex/rt"
bash -c 'source "$1"; siloai_export_rootfs "$2" img:1 arm64 "$3"' _ "$REPO/lib/rootfs-export.sh" "$ex/rt" "$ex/out/r.tar.gz" 2>/dev/null
assert_eq "rootfs export: tarball content" "rootfs" "$(gzip -dc "$ex/out/r.tar.gz" 2>/dev/null)"
assert_contains "rootfs export: platform passed" "$(cat "$ex/calls" 2>/dev/null)" "create --platform linux/arm64 img:1"
assert_contains "rootfs export: container removed" "$(cat "$ex/calls" 2>/dev/null)" "rm -f cid1"
mkdir -p "$ex/fail"
EX_FAIL=1 bash -c 'source "$1"; siloai_export_rootfs "$2" img:1 arm64 "$3"' _ "$REPO/lib/rootfs-export.sh" "$ex/rt" "$ex/fail/r.tar.gz" 2>/dev/null; ex_rc=$?
assert "rootfs export: failed export returns non-zero" test "$ex_rc" -ne 0
assert_eq "rootfs export: failed export publishes nothing" "" "$(ls -A "$ex/fail")"

# WHY: rootfs.sh calls the exporter as `... || return 1`, which disables errexit; a runtime that
# streams partial data and then fails must still fail and keep the previous tarball.
mkdir -p "$ex/keep"; printf 'previous' | gzip -c > "$ex/keep/r.tar.gz"
for mode in EX_FAIL EX_CREATE_FAIL; do
  env "$mode=1" bash -c 'set -euo pipefail; source "$1"
    run() { siloai_export_rootfs "$2" img:1 amd64 "$3" || return 1; echo published; }
    run "$@"' _ "$REPO/lib/rootfs-export.sh" "$ex/rt" "$ex/keep/r.tar.gz" >"$ex/keep.out" 2>/dev/null; keep_rc=$?
  assert "rootfs export ($mode, conditional call): returns non-zero" test "$keep_rc" -ne 0
  assert_absent "rootfs export ($mode, conditional call): nothing reported as published" "$(cat "$ex/keep.out")" "published"
  assert_eq "rootfs export ($mode, conditional call): previous tarball survives" "previous" "$(gzip -dc "$ex/keep/r.tar.gz" 2>/dev/null)"
  assert_eq "rootfs export ($mode, conditional call): no partial left" "r.tar.gz" "$(ls -A "$ex/keep")"
done

# rootfs.sh end to end with the same failing runtime: non-zero exit, previous tarball and .meta kept
mkdir -p "$ex/bin" "$ex/dist"; cp "$ex/rt" "$ex/bin/podman"
printf 'previous' | gzip -c > "$ex/dist/rootfs-amd64.tar.gz"; printf 'image=old\nimage_id=old\n' > "$ex/dist/rootfs-amd64.tar.gz.meta"
EX_FAIL=1 PATH="$ex/bin:$PATH" SILOAI_RUNTIME=podman SILOAI_IMAGE=img:1 SILOAI_DIST="$ex/dist" \
  "$REPO/rootfs.sh" --arch amd64 >/dev/null 2>&1; rootfs_rc=$?
assert "rootfs.sh: failed export exits non-zero" test "$rootfs_rc" -ne 0
assert_eq "rootfs.sh: failed export keeps the previous tarball" "previous" "$(gzip -dc "$ex/dist/rootfs-amd64.tar.gz" 2>/dev/null)"
assert_eq "rootfs.sh: failed export keeps the previous .meta" "image_id=old" "$(sed -n 2p "$ex/dist/rootfs-amd64.tar.gz.meta")"
PATH="$ex/bin:$PATH" SILOAI_RUNTIME=podman SILOAI_IMAGE=img:1 SILOAI_DIST="$ex/dist" \
  "$REPO/rootfs.sh" --arch amd64 >/dev/null 2>&1; rootfs_rc=$?
assert_eq "rootfs.sh: successful export exits 0" "0" "$rootfs_rc"
assert_eq "rootfs.sh: successful export publishes the new tarball" "rootfs" "$(gzip -dc "$ex/dist/rootfs-amd64.tar.gz" 2>/dev/null)"
assert_eq "rootfs.sh: successful export records the image id" "image_id=sha256:fake" "$(sed -n 2p "$ex/dist/rootfs-amd64.tar.gz.meta")"

for script in rootfs.sh bootable.sh; do
  if grep -Eq '"\$RT" export|compressor -c' "$REPO/$script"; then
    fail "rootfs export: $script uses the shared exporter" "inline export found"
  else
    ok "rootfs export: $script uses the shared exporter"
  fi
done

t_summary
