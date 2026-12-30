#!/usr/bin/env bash

nx_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  nx_test_standalone=1
  # shellcheck source=lib.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

nx_root="$(mktemp -d)"; T_TMP+=("$nx_root")
nx_root="$(cd "$nx_root" && pwd -P)"

# Fake Nix qemu: a store tree reached through a profile symlink, like /run/current-system/sw/bin.
nx_store="$nx_root/store/qemu-10.2.4"
nx_qprofile="$nx_root/qemu-profile/bin"
mkdir -p "$nx_store/bin" "$nx_store/share/qemu" "$nx_qprofile" "$nx_root/fhs-empty" \
  "$nx_root/fhs-debian/AAVMF" "$nx_root/fhs-efi/qemu-efi-aarch64"
printf '#!/bin/sh\nexit 0\n' > "$nx_store/bin/qemu-system-aarch64"; chmod +x "$nx_store/bin/qemu-system-aarch64"
ln -s "$nx_store/bin/qemu-system-aarch64" "$nx_qprofile/qemu-system-aarch64"
truncate -s 64M "$nx_store/share/qemu/edk2-aarch64-code.fd" "$nx_store/share/qemu/edk2-arm-vars.fd"
: > "$nx_root/fhs-debian/AAVMF/AAVMF_CODE.fd"; : > "$nx_root/fhs-debian/AAVMF/AAVMF_VARS.fd"
: > "$nx_root/fhs-efi/qemu-efi-aarch64/QEMU_EFI.fd"
nx_uefi() {
  (PATH="$nx_qprofile:$PATH"; siloai_arm64_uefi qemu-system-aarch64 "$1" && printf '%s|%s\n' "$UEFI_CODE" "$UEFI_VARS" \
    || echo none)
}
nx_q="$nx_store/share/qemu"
assert_eq "uefi: Nix qemu share/qemu found by resolving the binary" \
  "$nx_q/edk2-aarch64-code.fd|$nx_q/edk2-arm-vars.fd" "$(nx_uefi "$nx_root/fhs-empty")"
assert_eq "uefi: Debian AAVMF pair wins over the Nix qemu tree" \
  "$nx_root/fhs-debian/AAVMF/AAVMF_CODE.fd|$nx_root/fhs-debian/AAVMF/AAVMF_VARS.fd" "$(nx_uefi "$nx_root/fhs-debian")"
assert_eq "uefi: qemu-efi-aarch64 wins over the Nix qemu tree, no vars" \
  "$nx_root/fhs-efi/qemu-efi-aarch64/QEMU_EFI.fd|" "$(nx_uefi "$nx_root/fhs-efi")"
: > "$nx_q/edk2-aarch64-vars.fd"
assert_eq "uefi: QEMU 11 edk2-aarch64-vars.fd preferred" \
  "$nx_q/edk2-aarch64-code.fd|$nx_q/edk2-aarch64-vars.fd" "$(nx_uefi "$nx_root/fhs-empty")"
rm -f "$nx_q/edk2-aarch64-vars.fd"
assert_eq "uefi: no firmware anywhere fails" none \
  "$(PATH=/usr/bin:/bin; siloai_arm64_uefi qemu-system-aarch64-absent "$nx_root/fhs-empty" && echo "$UEFI_CODE" || echo none)"

# silo-vm.sh dry run on a fake arm64 host (uname -m reports aarch64).
mkdir -p "$nx_root/arm64-bin"
fake_uname "$nx_root/arm64-bin" -m aarch64
nx_vm() { PATH="$nx_root/arm64-bin:$nx_qprofile:$PATH" SILOAI_TEST_FHS_SHARE="$1" dr_vm claude; }
assert_contains "vm dry run: arm64 selects the Nix qemu firmware" "$(nx_vm "$nx_root/fhs-empty")" \
  "silo-vm: uefi code=$nx_q/edk2-aarch64-code.fd vars=$nx_q/edk2-arm-vars.fd"
assert_contains "vm dry run: Debian firmware still wins" "$(nx_vm "$nx_root/fhs-debian")" \
  "silo-vm: uefi code=$nx_root/fhs-debian/AAVMF/AAVMF_CODE.fd vars=$nx_root/fhs-debian/AAVMF/AAVMF_VARS.fd"
if [ -f /usr/share/AAVMF/AAVMF_CODE.fd ]; then
  assert_contains "vm dry run: this host's /usr/share/AAVMF wins by default" \
    "$(PATH="$nx_root/arm64-bin:$nx_qprofile:$PATH" dr_vm claude)" "silo-vm: uefi code=/usr/share/AAVMF/AAVMF_CODE.fd"
else
  skip "vm dry run: this host's /usr/share/AAVMF wins by default" "no /usr/share/AAVMF on this host"
fi
if [ "$(siloai_arch)" = amd64 ]; then
  assert_absent "vm dry run: amd64 stays on BIOS (no UEFI lookup)" "$(dr_vm claude)" "silo-vm: uefi"
fi

if [ "$nx_test_standalone" = 1 ]; then
  t_summary
  exit $?
fi
