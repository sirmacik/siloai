#!/usr/bin/env bash
# 60-vm-layered.sh — sourced by 60-vm.sh (ticket-129): boot the layered EROFS + VMDK layout, then a project tree
# with a shared home. Needs $layered, $REPO and the 60-vm.sh preconditions (KVM, amd64).

if [ ! -f "$layered/manifest.json" ]; then
  skip "vm layered checks" "no $layered (run ./bootable.sh --arch $arch --layout layered)"
else
echo "  (layered: ${layered##*/}, $(jq '.layers | length' "$layered/manifest.json") layers)"
lv_layers="$(jq -r '.layers | length' "$layered/manifest.json")"
lv_before="$(cd "$layered" && jq -r '.layers[].file' manifest.json | xargs stat -L -c '%n %s %Y')"
lv_proj="$(mktemp -d)"; T_TMP+=("$lv_proj")
# WHY (ticket-130): libguestfs tools on PATH fail and log, so a layered launch proves it never calls them.
lv_poison="$(mktemp -d)"; T_TMP+=("$lv_poison")
for lv_gb in guestfish virt-customize virt-make-fs guestmount; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 1\n' "$lv_gb" "$lv_poison" > "$lv_poison/$lv_gb"; chmod +x "$lv_poison/$lv_gb"
done
( cd "$lv_proj" && PATH="$lv_poison:$PATH" SILOAI_VM_LAYOUT=layered SILOAI_VM_EXEC='
    echo "CMDLINE=$(cat /proc/cmdline)"
    [ -e /dev/disk/by-id/virtio-siloseed ] && echo "SEEDDEV=present" || echo "SEEDDEV=gone"
    echo "SEEDDONE=$(sudo systemctl show -P ExecMainExitTimestampMonotonic siloai-launch-seed.service)"
    echo "SSHSTART=$(sudo systemctl show -P ExecMainStartTimestampMonotonic ssh.service)"
    echo "SEEDACTIVE=$(sudo systemctl is-active siloai-launch-seed.service 2>/dev/null)"
    echo "SEEDBYTES=$(sudo dd if=/dev/disk/by-id/virtio-siloseed bs=4096 count=1 iflag=direct 2>/dev/null | wc -c)"
    echo "ROOTFS=$(findmnt -no FSTYPE /)"
    echo "LOWERS=$(findmnt -no OPTIONS / | tr , "\n" | sed -n "s/^lowerdir=//p" | tr : "\n" | grep -c .)"
    sudo touch /rwtest && echo "RWROOT=ok"
    printf "WHOAMI=%s\n" "$(whoami)"
    { [ -r /etc/hosts ] && getent hosts localhost >/dev/null 2>&1; } && echo "LOCALHOST=ok"
    [ -e /var/lib/siloai-seed ] || echo "SEED=gone"
    systemctl is-failed --quiet siloai-launch-seed.service || echo "SEEDUNIT=ok"
    claude --version >/dev/null 2>&1 && echo "AGENT=ok"
    : > "$PWD/LAYERED_MARKER"' timeout 300 "$REPO/silo-vm.sh" claude >"$lv_proj/.out" 2>&1 ) || true
lv_out="$(cat "$lv_proj/.out")"
assert_contains "vm layered: kernel booted directly with the seed flag" "$lv_out" "silo.seed=1"
assert_absent   "vm layered: no bootloader on the boot path" "$(printf '%s\n' "$lv_out" | grep '^CMDLINE=')" "BOOT_IMAGE="
assert_contains "vm layered: the seed device is gone from the guest" "$lv_out" "SEEDDEV=gone"
lv_done="$(printf '%s\n' "$lv_out" | sed -n 's/^SEEDDONE=//p')"; lv_sshd="$(printf '%s\n' "$lv_out" | sed -n 's/^SSHSTART=//p')"
assert "vm layered: the seed unit (which ends once the device is gone) finished before sshd started ($lv_done < $lv_sshd)" \
  bash -c '[ "${1:-0}" -gt 0 ] && [ "${2:-0}" -gt "$1" ]' _ "$lv_done" "$lv_sshd"
assert_contains "vm layered: the seed unit applied the seed" "$lv_out" "SEEDACTIVE=active"
assert_contains "vm layered: the seed disk is detached from QEMU (no bytes readable)" "$lv_out" "SEEDBYTES=0"
assert          "vm layered: no libguestfs tool ran at launch" test ! -e "$lv_poison/calls"
assert_contains "vm layered: root is an overlay" "$lv_out" "ROOTFS=overlay"
assert_contains "vm layered: one EROFS lower per image layer" "$lv_out" "LOWERS=$lv_layers"
assert_contains "vm layered: rw root through the upper disk" "$lv_out" "RWROOT=ok"
assert_contains "vm layered: ssh as dev" "$lv_out" "WHOAMI=dev"
assert_contains "vm layered: localhost resolves" "$lv_out" "LOCALHOST=ok"
assert_contains "vm layered: the boot seed ran and was removed" "$lv_out" "SEED=gone"
assert_contains "vm layered: agent runs" "$lv_out" "AGENT=ok"
assert          "vm layered: \$PWD share is rw" test -f "$lv_proj/LAYERED_MARKER"
assert_eq       "vm layered: read-only layer files unchanged by the boot" "$lv_before" \
  "$(cd "$layered" && jq -r '.layers[].file' manifest.json | xargs stat -L -c '%n %s %Y')"
[ -f "$lv_proj/LAYERED_MARKER" ] || sed 's/^/    | /' "$lv_proj/.out" | tail -20

# fail closed (ticket-130): with silo.seed=1, sshd needs a seed that applied; a missing or invalid seed disk powers
# the guest off first. Both sshd activation styles: ssh.service (the image default) and ssh.socket. The socket
# variant of the upper template is made without libguestfs: debugfs whites out the ssh.service wants link and
# enables ssh.socket in the upper layer.
lv_tmp="$(mktemp -d)"; T_TMP+=("$lv_tmp")
ssh-keygen -q -t ed25519 -N '' -f "$lv_tmp/key"
qemu-img convert -O raw "$layered/upper.qcow2" "$lv_tmp/upper-service.raw"
cp "$lv_tmp/upper-service.raw" "$lv_tmp/upper-socket.raw"
# WARN: debugfs mknod takes a name in the current directory; a path argument becomes one odd entry in /.
printf '%s\n' 'cd /upper/etc/systemd/system/multi-user.target.wants' 'mknod ssh.service c 0 0' \
  'mkdir /upper/etc/systemd/system/sockets.target.wants' \
  'symlink /upper/etc/systemd/system/sockets.target.wants/ssh.socket /usr/lib/systemd/system/ssh.socket' \
  | "$(command -v debugfs || echo /sbin/debugfs)" -w -f - "$lv_tmp/upper-socket.raw" >/dev/null 2>&1
bash -c '. "$1/lib/vm-disks.sh"; siloai_vm_layered_seed "$2" "$2/seed-valid.img" --ssh-inject "dev:file:$2/key.pub"' \
  _ "$REPO" "$lv_tmp" >/dev/null
head -c 1048576 /dev/urandom > "$lv_tmp/seed-invalid.img"
lv_banner() {   # <port> — status 0 when sshd sent its banner
  python3 -c 'import socket, sys
try:
    s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1); s.settimeout(1)
    sys.exit(0 if s.recv(4).startswith(b"SSH-") else 1)
except OSError:
    sys.exit(1)' "$1"
}
# lv_manual <service|socket> <valid|held|missing|invalid> — boot by hand; print whether sshd answered, QEMU's rc
# (0 = guest poweroff, 124 = timeout) and, with a valid seed, what the guest reports over ssh. A valid seed is
# hot-unplugged over QMP on the guest's console marker, as silo-vm.sh does; `held` is the valid seed never detached.
lv_manual() {
  local d port qpid banner=no seed=() t probe="" img detached=no
  d="$(mktemp -d)"; T_TMP+=("$d")
  qemu-img create -q -f qcow2 -b "$lv_tmp/upper-$1.raw" -F raw "$d/upper.qcow2"
  img="$lv_tmp/seed-$2.img"; [ "$2" != held ] || img="$lv_tmp/seed-valid.img"
  [ "$2" = missing ] || seed=( -drive "file=$img,format=raw,if=none,id=s0,readonly=on"
                               -device virtio-blk-pci,drive=s0,id=seed0dev,serial=siloseed
                               -qmp "unix:$d/qmp.sock,server=on,wait=off" )
  port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
  timeout 240 qemu-system-x86_64 -accel kvm -cpu host -m 2048 -smp 2 -nographic -serial "file:$d/console.log" \
    -kernel "$layered/vmlinuz" -initrd "$layered/initrd.img" -append "$(jq -r .boot.cmdline "$layered/manifest.json") silo.seed=1" \
    -drive "file=$layered/disk.vmdk,format=vmdk,if=none,id=b0,readonly=on" -device virtio-blk-pci,drive=b0 \
    -drive "file=$d/upper.qcow2,format=qcow2,if=none,id=u0" -device virtio-blk-pci,drive=u0,serial=siloupper \
    ${seed[@]+"${seed[@]}"} -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 \
    >/dev/null 2>&1 &
  qpid=$!
  for t in $(seq 1 480); do
    kill -0 "$qpid" 2>/dev/null || break
    if [ "$2" = valid ] && [ "$detached" = no ] && grep -q '^siloai-seed-consumed [0-9a-f]\{32\}' "$d/console.log" 2>/dev/null; then
      "$REPO/dist/silo-core" seed_disk detach --qmp "$d/qmp.sock" --device seed0dev --drive s0 --image "$img" \
        && detached=yes || detached=failed
    fi
    if lv_banner "$port"; then
      banner=yes
      if [ "$2" = valid ]; then
        probe="$(ssh -i "$lv_tmp/key" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -o ConnectTimeout=5 -o LogLevel=ERROR dev@127.0.0.1 \
          'echo "UNITS=$(sudo systemctl is-active siloai-launch-seed.service ssh.service ssh.socket | tr "\n" ,)"
           echo "CYCLES=$(sudo journalctl -b --no-pager | grep -ci "ordering cycle")"
           [ -e /dev/disk/by-id/virtio-siloseed ] && echo "SEEDDEV=present" || echo "SEEDDEV=gone"
           sudo systemctl poweroff' 2>&1)"
        break
      fi
    fi
    sleep 0.5
  done
  wait "$qpid"; t=$?
  printf 'BANNER=%s QEMU_RC=%s DETACHED=%s\n%s\n' "$banner" "$t" "$detached" "$probe"
}
for lv_mode in service socket; do
  lv_ns="$(lv_manual "$lv_mode" valid)"
  assert_contains "vm layered $lv_mode-activated sshd (valid seed): login works" "$lv_ns" "BANNER=yes"
  assert_contains "vm layered $lv_mode-activated sshd (valid seed): no systemd ordering cycle" "$lv_ns" "CYCLES=0"
  assert_contains "vm layered $lv_mode-activated sshd (valid seed): hot-unplugged on the console marker" "$lv_ns" "DETACHED=yes"
  assert_contains "vm layered $lv_mode-activated sshd (valid seed): no seed device at login" "$lv_ns" "SEEDDEV=gone"
  if [ "$lv_mode" = socket ]; then
    assert_contains "vm layered socket-activated sshd: seed applied, ssh.service and ssh.socket up" "$lv_ns" "UNITS=active,active,active,"
  else
    assert_contains "vm layered service sshd: seed applied, ssh.service up" "$lv_ns" "UNITS=active,active,"
  fi
  lv_cases="missing invalid"; [ "$lv_mode" != service ] || lv_cases="held $lv_cases"
  for lv_case in $lv_cases; do
    lv_ns="$(lv_manual "$lv_mode" "$lv_case")"
    assert_contains "vm layered $lv_mode-activated sshd ($lv_case seed): sshd never answers" "$lv_ns" "BANNER=no"
    assert_contains "vm layered $lv_mode-activated sshd ($lv_case seed): the guest powers itself off" "$lv_ns" "QEMU_RC=0"
  done
done
unset -f lv_manual lv_banner

# project tree: writable shared home, workspace + working dir; no /nix disk (adr-012)
lv_tree() {
  mkdir -p "$1/.silo" "$1/app/sub"
  printf 'version: 1\n' > "$1/.silo/silo.yaml"
  chmod 600 "$1/.silo/silo.yaml"
  git init -q "$1/app"
}
lv_run() {
  ( cd "$1" && env -u SILOAI_DATA_PROFILE SILOAI_VM_EXEC="$2" timeout 400 "$REPO/silo-vm.sh" claude 2>&1 )
}
lv_root="$(mktemp -d)"; T_TMP+=("$lv_root")
lv_tree "$lv_root/a"; lv_tree "$lv_root/b"
mkdir -p "$lv_root/a/.silo-home"; chmod 700 "$lv_root/a/.silo-home"
printf 'SYNTHETIC_SENTINEL_CREDENTIAL\n' > "$lv_root/a/.silo-home/silo-sentinel"
lv_probe='echo "HOME=$HOME PWD=$PWD"; echo "NIXMOUNT=$(findmnt -no FSTYPE /nix || echo none)"
  echo "AGENT_SEES_HOME=$([ -e "$HOME/silo-sentinel" ] && echo yes || echo no)"
  echo vm > "$HOME/vm-home-marker"'
lv_a1="$(lv_run "$lv_root/a/app/sub" "$lv_probe")"
assert_contains "vm project: home is /home/dev, starts in the launch dir" "$lv_a1" "HOME=/home/dev PWD=$lv_root/a/app/sub"
assert_contains "vm project: no /nix disk is mounted" "$lv_a1" "NIXMOUNT=none"
assert_eq       "vm project: writes to the home persist in .silo-home" "vm" "$(cat "$lv_root/a/.silo-home/vm-home-marker" 2>/dev/null)"
assert          "vm project: no key file written to .silo-home" test ! -e "$lv_root/a/.silo-home/.ssh/authorized_keys"
assert          "vm project: no secret env file left in .silo-home" test ! -e "$lv_root/a/.silo-home/.silovmenv"
assert_contains "vm project: the agent has its home" "$lv_a1" "AGENT_SEES_HOME=yes"
case "$lv_a1" in *NIXMOUNT=none*) ;; *) printf '%s\n' "$lv_a1" | sed 's/^/    | /' | tail -25 ;; esac

# persistent layered VM: legacy mode honors persist=always (project/scoped force persist=never in launch.sh:90)
lv_cfg="$(mktemp)"; T_TMP+=("$lv_cfg"); printf '[agent.claude]\npersist = "always"\n' > "$lv_cfg"
( cd "$lv_root/b/app" && SILOAI_DATA_PROFILE=legacy SILOAI_VM_LAYOUT=layered SILOAI_CONFIG="$lv_cfg" \
    SILOAI_VM_EXEC_KEEP=1 SILOAI_VM_EXEC=true timeout 400 "$REPO/silo-vm.sh" claude >/dev/null 2>&1 ) || true
lv_reg="$(grep -lF "\"project\":\"$lv_root/b/app\"" "$(siloai_vm_regdir)"/*.json 2>/dev/null | sed -n '1p')"
lv_qemu="$( [ -n "$lv_reg" ] && siloai_reg_get "$lv_reg" qemu_pid)"
assert "vm persist: detached layered VM registers qemu_pid" test -n "$lv_qemu"
assert "vm persist: detached layered VM is running" bash -c "kill -0 ${lv_qemu:-999999} 2>/dev/null"
[ -z "$lv_reg" ] || "$REPO/silo" stop "vm:$(basename "$lv_reg" .json | cut -c1-8)" >/dev/null 2>&1 || true
sleep 2
assert "vm persist: silo stop powers the layered VM off" bash -c "! kill -0 ${lv_qemu:-999999} 2>/dev/null"

# Option B: the browser baked into the VM image (bootable.sh --browser) for a host without a container runtime
mkdir -p "$lv_root/c/.silo" "$lv_root/c/app"
printf 'version: 1\nworkspace: cwd\nbrowser: true\n' > "$lv_root/c/.silo/silo.yaml"; chmod 600 "$lv_root/c/.silo/silo.yaml"
lv_c="$( cd "$lv_root/c/app" && env -u SILOAI_DATA_PROFILE SILOAI_VM_BROWSER=image SILOAI_VM_EXEC='
    python3 -c "import json,urllib.request; print(\"CDP=\" + (\"ok\" if \"Browser\" in json.load(urllib.request.urlopen(\"http://127.0.0.1:9222/json/version\", timeout=10)) else \"bad\"))"
    python3 -c "import socket; socket.create_connection((\"127.0.0.1\", 8931), 5).close(); print(\"MCP=ok\")"
    echo "UNIT_USER=$(systemctl show -p User --value silo-browser.service)"
    echo "UNIT_HARDENING=$(systemctl show -p NoNewPrivileges -p ProtectHome -p PrivateTmp --value silo-browser.service | tr "\n" ,)"' \
    timeout 400 "$REPO/silo-vm.sh" claude 2>&1 )"
case "$lv_c" in
  *"has no in-VM browser"*) skip "vm Option B browser" "the layered image was built without --browser" ;;
  *)
    assert_contains "vm Option B: CDP answers in the VM" "$lv_c" "CDP=ok"
    assert_contains "vm Option B: Playwright MCP listens in the VM" "$lv_c" "MCP=ok"
    assert_contains "vm Option B: runs as the dedicated silo-browser user" "$lv_c" "UNIT_USER=silo-browser"
    assert_contains "vm Option B: NoNewPrivileges, ProtectHome, PrivateTmp" "$lv_c" "UNIT_HARDENING=yes,yes,yes,"
    assert_contains "vm Option B: MCP configuration seeded into the project home" "$(grep -rl 8931 "$lv_root/c/.silo-home" 2>/dev/null | sed -n '1p')" ".silo-home"
    case "$lv_c" in *CDP=ok*) ;; *) printf '%s\n' "$lv_c" | sed 's/^/    | /' | tail -25 ;; esac ;;
esac
unset -f lv_tree lv_run
fi
