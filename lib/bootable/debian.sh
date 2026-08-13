#!/usr/bin/env bash

bootable_provider_provision() {
  local arch="$1"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  case "$arch" in
    amd64)
      echo 'grub-pc grub-pc/install_devices_empty boolean true' | debconf-set-selections
      apt-get install -y --no-install-recommends systemd-sysv systemd linux-image-amd64 grub-pc openssh-server \
        e2fsprogs erofs-utils
      ;;
    arm64)
      apt-get install -y --no-install-recommends systemd-sysv systemd linux-image-arm64 grub-efi-arm64 openssh-server \
        e2fsprogs erofs-utils
      ;;
    *) bootable_die "Debian provider does not support architecture '$arch'" ;;
  esac
  bootable_finish_provision Debian ssh.service
  bootable_initramfs_tools_layered
  rm -rf /var/lib/apt/lists/*
}

# bootable_provider_layered_initrd <initramfs> — status 0 when the initramfs carries the layered-root hook.
bootable_provider_layered_initrd() {
  # WARN: grep reads the whole listing; grep -q would stop early and the SIGPIPE fails the pipefail pipeline.
  lsinitramfs "$1" | grep -x "${BOOTABLE_LAYERED_HOOK#/etc/initramfs-tools/}" >/dev/null
}

bootable_provider_bios_install() {
  local disk="$1" root_partition="$2"
  grub-install --target=i386-pc "$disk"
  bootable_write_grub_defaults /etc/default/grub
  update-grub
  bootable_finalize_root "$root_partition"
}

bootable_provider_kernel_artifacts() {
  case "$1" in amd64|arm64) ;; *) bootable_die "Debian provider does not support architecture '$1'" ;; esac
  bootable_latest_kernel_pair Debian /boot/vmlinuz-%v /boot/initrd.img-%v
}

bootable_provider_make_arm64_efi() {
  bootable_make_arm64_efi grub-mkimage "$1"
}
