#!/usr/bin/env bash
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

provider="$REPO/lib/bootable/opensuse-tumbleweed.sh"
assert "Tumbleweed provider: file exists" test -f "$provider"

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
    assert_contains "Tumbleweed provider: $function_name API" "$api" "bootable_provider_$function_name"
  done

  source_text="$(cat "$provider" "$REPO/lib/bootable/common.sh")"
  for package in kernel-default dracut grub2 openssh-server systemd systemd-networkd grub2-i386-pc grub2-arm64-efi; do
    assert_contains "Tumbleweed provider: package $package" "$source_text" "$package"
  done
  assert_contains "Tumbleweed provider: non-host-only initramfs" "$source_text" "--no-hostonly"
  for driver in virtio_blk virtio_net ext4; do
    assert_contains "Tumbleweed provider: initramfs includes $driver" "$source_text" "$driver"
  done
  assert_contains "Tumbleweed provider: amd64 serial console" "$source_text" "CONFIG_SERIAL_8250_CONSOLE=y"
  assert_contains "Tumbleweed provider: arm64 serial console" "$source_text" "CONFIG_SERIAL_AMBA_PL011_CONSOLE=y"
  assert_contains "Tumbleweed provider: sshd service" "$source_text" "sshd.service"
  assert_contains "Tumbleweed provider: networkd service" "$source_text" "systemd-networkd.service"
  assert_contains "Tumbleweed provider: BIOS command" "$source_text" "grub2-install"
  assert_contains "Tumbleweed provider: GRUB config path" "$source_text" "/boot/grub2/grub.cfg"
  assert_contains "Tumbleweed provider: EFI command" "$source_text" "grub2-mkimage"
  assert_absent "Tumbleweed provider: vendor configuration remains untouched" "$source_text" "/usr/etc/"

  fixture="$(mktemp -d)"; T_TMP+=("$fixture")
  mkdir -p "$fixture/boot" "$fixture/usr/lib/modules/7.1.6-1-default"
  printf 'amd64-kernel\n' > "$fixture/boot/vmlinuz-7.1.7-1-default"
  printf 'amd64-initramfs\n' > "$fixture/boot/initrd-7.1.7-1-default"
  printf 'arm64-kernel\n' > "$fixture/usr/lib/modules/7.1.6-1-default/Image"
  printf 'arm64-initramfs\n' > "$fixture/boot/initrd-7.1.6-1-default"
  amd64_artifacts="$(BOOTABLE_ROOT="$fixture" bash -c 'source "$2"; source "$1"; bootable_provider_kernel_artifacts amd64' _ "$provider" "$REPO/lib/bootable/common.sh" 2>/dev/null)"
  arm64_artifacts="$(BOOTABLE_ROOT="$fixture" bash -c 'source "$2"; source "$1"; bootable_provider_kernel_artifacts arm64' _ "$provider" "$REPO/lib/bootable/common.sh" 2>/dev/null)"
  assert_eq "Tumbleweed provider: amd64 matched pair" $'/boot/vmlinuz-7.1.7-1-default\t/boot/initrd-7.1.7-1-default' "$amd64_artifacts"
  assert_eq "Tumbleweed provider: arm64 matched pair" $'/usr/lib/modules/7.1.6-1-default/Image\t/boot/initrd-7.1.6-1-default' "$arm64_artifacts"
else
  skip "Tumbleweed provider: API and behavior" "provider does not exist"
fi

t_summary
