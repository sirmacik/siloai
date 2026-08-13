#!/usr/bin/env bash

# WHY: Tumbleweed ships the arm64 kernel only as /usr/lib/modules/<kver>/Image, not in /boot.
bootable_tumbleweed_kernel_template() {
  case "$1" in
    amd64) echo /boot/vmlinuz-%v ;;
    arm64) echo /usr/lib/modules/%v/Image ;;
    *) bootable_die "Tumbleweed provider does not support architecture '$1'" ;;
  esac
}

bootable_provider_provision() {
  local arch="$1" kver kernel_path initramfs_path console_option
  local packages=(kernel-default dracut grub2 openssh-server systemd systemd-networkd e2fsprogs)
  case "$arch" in
    amd64)
      packages+=(grub2-i386-pc)
      console_option=CONFIG_SERIAL_8250_CONSOLE=y
      ;;
    arm64)
      packages+=(grub2-arm64-efi)
      console_option=CONFIG_SERIAL_AMBA_PL011_CONSOLE=y
      ;;
    *) bootable_die "Tumbleweed provider does not support architecture '$arch'" ;;
  esac

  zypper --non-interactive refresh
  zypper --non-interactive install --no-recommends "${packages[@]}"
  kver="$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)"
  [ -n "$kver" ] || bootable_die "Tumbleweed provider found no installed kernel modules"
  kernel_path="$(bootable_tumbleweed_kernel_template "$arch")"
  kernel_path="${kernel_path//%v/$kver}"
  [ -s "$kernel_path" ] || bootable_die "Tumbleweed kernel not found: $kernel_path"
  initramfs_path="/boot/initrd-$kver"
  dracut --force --no-hostonly --add-drivers "${BOOTABLE_INITRD_DRIVERS[*]}" "$initramfs_path" "$kver"
  bootable_verify_initrd_drivers Tumbleweed "$kver" "$initramfs_path" "$console_option"
  bootable_finish_provision Tumbleweed sshd.service
  zypper clean --all
}

bootable_provider_bios_install() {
  bootable_write_grub2_mbr "$1" "$2"
}

bootable_provider_kernel_artifacts() {
  local kernel_template
  kernel_template="$(bootable_tumbleweed_kernel_template "$1")" || return 1
  bootable_latest_kernel_pair Tumbleweed "$kernel_template" /boot/initrd-%v
}

bootable_provider_make_arm64_efi() {
  bootable_make_arm64_efi grub2-mkimage "$1"
}

# bootable_provider_browser_deps — Chromium runtime libraries for the in-VM browser (ticket-129 Option B).
bootable_provider_browser_deps() {
  zypper --non-interactive install --no-recommends libnspr4 mozilla-nss libnss3 libatk-1_0-0 libatk-bridge-2_0-0 \
    libpango-1_0-0 libcairo2 libasound2 libdrm2 libxkbcommon0 libX11-6 libXcomposite1 libXdamage1 libXext6 \
    libXfixes3 libXrandr2 libgbm1 mesa-libGL1 libcups2 libdbus-1-3 libexpat1 libglib-2_0-0
  zypper clean --all
}
