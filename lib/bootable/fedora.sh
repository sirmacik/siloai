#!/usr/bin/env bash

bootable_provider_provision() {
  local arch="$1" kver console_option
  local packages=(systemd systemd-networkd openssh-server kernel-core kernel-modules-core dracut grub2-tools e2fsprogs)
  case "$arch" in
    amd64)
      packages+=(grub2-pc grub2-pc-modules)
      console_option=CONFIG_SERIAL_8250_CONSOLE=y
      ;;
    arm64)
      packages+=(grub2-efi-aa64-modules)
      console_option=CONFIG_SERIAL_AMBA_PL011_CONSOLE=y
      ;;
    *) bootable_die "Fedora provider does not support architecture '$arch'" ;;
  esac

  dnf -y install --setopt=install_weak_deps=False "${packages[@]}"
  kver="$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)"
  [ -n "$kver" ] || bootable_die "Fedora provider found no installed kernel modules"
  [ -s "/boot/vmlinuz-$kver" ] || bootable_die "Fedora kernel not found: /boot/vmlinuz-$kver"
  dracut --force --no-hostonly --add-drivers "${BOOTABLE_INITRD_DRIVERS[*]}" "/boot/initramfs-$kver.img" "$kver"
  bootable_verify_initrd_drivers Fedora "$kver" "/boot/initramfs-$kver.img" "$console_option"
  bootable_finish_provision Fedora sshd.service
  dnf clean all
}

bootable_provider_bios_install() {
  bootable_write_grub2_mbr "$1" "$2" GRUB_ENABLE_BLSCFG=false
}

bootable_provider_kernel_artifacts() {
  case "$1" in amd64|arm64) ;; *) bootable_die "Fedora provider does not support architecture '$1'" ;; esac
  bootable_latest_kernel_pair Fedora /boot/vmlinuz-%v /boot/initramfs-%v.img
}

bootable_provider_make_arm64_efi() {
  bootable_make_arm64_efi grub2-mkimage "$1"
}

# bootable_provider_browser_deps — Chromium runtime libraries for the in-VM browser (ticket-129 Option B).
bootable_provider_browser_deps() {
  dnf -y install --setopt=install_weak_deps=False nspr nss at-spi2-core at-spi2-atk atk pango cairo alsa-lib \
    libdrm libxkbcommon libX11 libXcomposite libXdamage libXext libXfixes libXrandr mesa-libgbm libxcb cups-libs \
    libXScrnSaver
  dnf clean all
}
