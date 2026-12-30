#!/usr/bin/env bash
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

provider="$REPO/lib/bootable/fedora.sh"
assert "Fedora provider: file exists" test -f "$provider"

if [ -f "$provider" ]; then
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
  ' _ "$provider" 2>/dev/null)"
  for function_name in provision bios_install kernel_artifacts make_arm64_efi; do
    assert_contains "Fedora provider: $function_name API" "$api" "bootable_provider_$function_name"
  done

  source_text="$(cat "$provider" "$REPO/lib/bootable/common.sh")"
  for package in systemd systemd-networkd openssh-server kernel-core kernel-modules-core dracut grub2-tools grub2-pc grub2-pc-modules grub2-efi-aa64-modules; do
    assert_contains "Fedora provider: package $package" "$source_text" "$package"
  done
  assert_contains "Fedora provider: non-host-only initramfs" "$source_text" "--no-hostonly"
  for driver in virtio_blk virtio_net ext4; do
    assert_contains "Fedora provider: initramfs includes $driver" "$source_text" "$driver"
  done
  assert_contains "Fedora provider: sshd service" "$source_text" "sshd.service"
  assert_contains "Fedora provider: networkd service" "$source_text" "systemd-networkd.service"
  assert_contains "Fedora provider: BIOS command" "$source_text" "grub2-install"
  assert_contains "Fedora provider: GRUB config path" "$source_text" "/boot/grub2/grub.cfg"
  assert_contains "Fedora provider: BLS behavior explicit" "$source_text" "GRUB_ENABLE_BLSCFG=false"
  assert_contains "Fedora provider: EFI command" "$source_text" "grub2-mkimage"
  assert_contains "Fedora provider: built-in driver accepted" "$source_text" 'config_option=y'
  assert_contains "Fedora provider: compressed module accepted" "$source_text" 'xz|zst'

  fixture="$(mktemp -d)"; T_TMP+=("$fixture")
  mkdir -p "$fixture/boot"
  printf 'old-kernel\n' > "$fixture/boot/vmlinuz-6.9.1-100.fc44.x86_64"
  printf 'old-initramfs\n' > "$fixture/boot/initramfs-6.9.1-100.fc44.x86_64.img"
  printf 'new-kernel\n' > "$fixture/boot/vmlinuz-7.1.5-200.fc44.x86_64"
  printf 'new-initramfs\n' > "$fixture/boot/initramfs-7.1.5-200.fc44.x86_64.img"
  artifacts="$(BOOTABLE_ROOT="$fixture" bash -c 'source "$2"; source "$1"; bootable_provider_kernel_artifacts amd64' _ "$provider" "$REPO/lib/bootable/common.sh" 2>/dev/null)"
  assert_eq "Fedora provider: newest matched kernel pair" $'/boot/vmlinuz-7.1.5-200.fc44.x86_64\t/boot/initramfs-7.1.5-200.fc44.x86_64.img' "$artifacts"
else
  skip "Fedora provider: API and behavior" "provider does not exist"
fi

t_summary
