#!/usr/bin/env bash
# 60-vm.sh — boot a throwaway VM; assert localhost/ssh/rw-root + an in-VM agent.
arch="${SILOAI_TEST_ARCH:-$(siloai_arch)}"
image="$(siloai_image)"
[ "$arch" = "$(siloai_arch)" ] || { skip "vm checks" "requested $arch needs a matching host or an architecture-specific boot harness"; return 0; }
[ "$arch" = amd64 ] || { skip "vm checks" "arm64 requires the QEMU/UEFI harness delivered with its provider"; return 0; }
have_cmd qemu-system-x86_64 && have_cmd qemu-img || { skip "vm checks" "need qemu-system-x86 + qemu-utils"; return 0; }
[ -e /dev/kvm ] || { skip "vm checks" "no /dev/kvm"; return 0; }
out="${SILOAI_DIST:-$REPO/dist}"
golden="$(siloai_test_artifact_path bootable "$image" "$arch" "$out")"
layered="${golden%.qcow2}.layered"
[ -f "$golden" ] || [ -f "$layered/manifest.json" ] \
  || { fail "vm golden" "no $golden or $layered (run ./bootable.sh --arch $arch [--layout layered])"; return 0; }
export SILOAI_IMAGE="$image"
# shellcheck source=60-vm-layered.sh
. "$T_HERE/60-vm-layered.sh"
[ -f "$golden" ] || { skip "vm ext4 checks" "no $golden (run ./bootable.sh --arch $arch)"; return 0; }
# WHY (ticket-130): only the ext4 golden still needs libguestfs at launch; the layered checks above run without it.
have_cmd virt-customize || { skip "vm ext4 checks" "need guestfs-tools for the ext4 golden"; return 0; }
# WHY: silo-vm.sh prefers a layered artifact when one exists; the checks below are the ext4 golden's.
export SILOAI_VM_LAYOUT=ext4
echo "  (golden: ${golden##*/})"

res="$(vm_boot_run "$golden" '
  { [ -r /etc/hosts ] && getent hosts localhost >/dev/null 2>&1; } && echo "LOCALHOST=ok" || echo "LOCALHOST=fail"
  printf "WHOAMI=%s\n" "$(whoami)"
  sudo touch /rwtest 2>/dev/null && echo "RWROOT=ok" || echo "RWROOT=fail"
  export PATH=/opt/npm-global/bin:/opt/siloai/bin:/usr/local/bin:$PATH
  claude --version >/dev/null 2>&1 && echo "AGENT=ok" || echo "AGENT=fail"
' "$arch")"; rc=$?

if [ "$rc" != 0 ]; then fail "dhcp_ssh" "VM did not boot / ssh never came up"; return 0; fi
ok "dhcp_ssh"
assert_contains "hosts_perms (localhost resolves)" "$res" "LOCALHOST=ok"
assert_contains "vm: ssh as dev"                 "$res" "WHOAMI=dev"
assert_contains "vm: rw root"                    "$res" "RWROOT=ok"
assert_contains "avx_no_segfault (agent in VM)"  "$res" "AGENT=ok"

# VM-session features via the non-interactive SILOAI_VM_EXEC seam
# silo-vm resolves the exact golden from this image and the host architecture.
echo "    (silo-vm image: $SILOAI_IMAGE)"

# (A) share: $PWD must be mapped rw into the VM (virtiofs, else 9p). Write a marker from inside and
#     see it on the host.
sproj="$(mktemp -d)"
( cd "$sproj" && SILOAI_VM_EXEC='echo "FSTYPE=$(findmnt -no FSTYPE "$PWD" 2>/dev/null)"; : > "$PWD/SILO_SHARE_MARKER"' \
    timeout 300 "$REPO/silo-vm.sh" claude >"$sproj/.out" 2>&1 ) || true
assert "vm share: \$PWD is rw-mapped into the VM (t31)" test -f "$sproj/SILO_SHARE_MARKER"
echo "    (share fstype: $(grep -oE 'FSTYPE=[a-z0-9]+' "$sproj/.out" 2>/dev/null | sed -n '1p' || echo unknown))"
rm -rf "$sproj"

# (B) persist + reconnect + stop + orphan-GC, in one persistent boot.
pcfg="$(mktemp)"; printf '[agent.claude]\npersist = "always"\n' > "$pcfg"
pproj="$(mktemp -d)"
pkey="$(cd "$pproj" && siloai_session_key claude vm 0 "$(siloai_distro)")"
preg="$(siloai_vm_regdir)/$pkey.json"
# plant a stray "orphan" qemu (matches the GC cmdline pattern); with ORPHAN_AGE=0 the boot's vm_gc reaps it
# WARN: the GC kills only a process siloai_vm_pid_is names QEMU (argv[0] qemu-system-*, -drive file=<overlay>).
bash -c 'exec -a qemu-system-x86_64 python3 -c "import time; time.sleep(600)" -drive file=/tmp/siloai-vm.fakeorphan99/overlay.qcow2,format=qcow2' & orphan=$!; sleep 0.5
# call 1: boot persistent + leave running; write a VM-LOCAL marker (NOT on the share) to prove reconnect later
( cd "$pproj" && SILOAI_CONFIG="$pcfg" SILOAI_VM_ORPHAN_AGE=0 SILOAI_VM_EXEC_KEEP=1 \
    SILOAI_VM_EXEC='echo RECON_OK > /tmp/silo-recon-marker; whoami' \
    timeout 300 "$REPO/silo-vm.sh" claude >"$pproj/.out1" 2>&1 ) || true
assert "vm-persist: session registered (t34)" test -f "$preg"
# orphan reaped? (it's our child — a SIGTERM'd sleep shows as gone or a Z zombie awaiting reap)
assert "orphan-GC: stray qemu reaped (t29)" bash -c "s=\$(ps -o stat= -p $orphan 2>/dev/null | tr -d ' '); [ -z \"\$s\" ] || [ \"\${s#Z}\" != \"\$s\" ]"
kill "$orphan" 2>/dev/null || true; wait "$orphan" 2>/dev/null || true
# call 2: reconnect MUST hit the same VM (the VM-local marker only exists if it didn't re-boot)
( cd "$pproj" && SILOAI_CONFIG="$pcfg" SILOAI_VM_EXEC='cat /tmp/silo-recon-marker 2>/dev/null' \
    timeout 180 "$REPO/silo-vm.sh" claude >"$pproj/.out2" 2>&1 ) || true
assert_contains "vm-persist: reconnect reaches the same VM (t34)" "$(cat "$pproj/.out2" 2>/dev/null)" "RECON_OK"
# stop: poweroff + registry drop
"$REPO/silo" stop "vm:${pkey:0:8}" >/dev/null 2>&1 || true; sleep 2
assert "vm-persist: silo stop powers off + drops registry (t34)" bash -c "! test -f '$preg'"
rm -rf "$pproj" "$pcfg"

# port-retry: the hostfwd :0 pick→bind window is a TOCTOU race — not deterministically
# automatable. Manual-verified this session; the retry-loop's presence is guarded statically in 30-runner.
skip "port_retry" "hostfwd :0 TOCTOU — manual-verified (F11); static guard in 30-runner"

if [ -n "${SILOAI_LIVE:-}" ]; then
  echo "  (--live: in-VM one-shot prompt)"
  lr="$(vm_boot_run "$golden" 'export PATH=/opt/npm-global/bin:/opt/siloai/bin:/usr/local/bin:$PATH; claude -p "reply with the single word OK" 2>&1 | tail -1' "$arch")"
  assert_contains "live: claude in VM" "$lr" "OK"
fi
