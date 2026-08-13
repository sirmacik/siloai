#!/usr/bin/env bash

# WHY: the fallback for `silo-core vm_wait` when no matching core is built; same exit codes (0 ready, 1 timeout,
# 2 usage, 3 watched pid gone, 5 no banner probe so the caller tries ssh directly), polling every 50 ms.
siloai_vm_wait_shell() {
  local mode="${1:-}" path="" pid="" needle="" console="" timeout=5 n
  shift $(( $# > 0 ))
  while [ $# -ge 2 ]; do
    case "$1" in
      --path) path="$2" ;; --pid) pid="$2" ;; --needle) needle="$2" ;; --console) console="$2" ;;
      --timeout) timeout="${2%%.*}" ;; --host|--port) ;; *) return 2 ;;
    esac
    shift 2
  done
  [ $# -eq 0 ] && [[ "$timeout" =~ ^[0-9]+$ ]] && { [ "$mode" != file-match ] || [ -n "$needle" ]; } || return 2
  [ "$mode" != ssh-banner ] || return 5
  for (( n = timeout * 20; ; n-- )); do
    case "$mode" in
      socket) [ ! -S "$path" ] || break ;;
      pidfile) [ ! -s "$path" ] || return 0 ;;
      boot) [ ! -s "$console" ] || break ;;
      file-match) ! grep -qF -- "$needle" "$path" 2>/dev/null || break ;;
      *) return 2 ;;
    esac
    [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || return 3
    if [ "$n" -le 0 ]; then [ "$mode" = boot ] && break; return 1; fi
    sleep 0.05
  done
  [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || return 3
}

siloai_vm_start_virtiofsd() {
  local wait_rc=0
  "$VIRTIOFSD" --socket-path="$1" --shared-dir "$2" --sandbox "$vfs_sandbox" >>"$TMP/virtiofsd.log" 2>&1 &
  VFSD_STARTED=$!
  siloai_core vm_wait socket --path "$1" --pid "$VFSD_STARTED" --timeout 5 || wait_rc=$?
  if [ "${DATA_HARDEN:-false}" = true ] && { [ "$wait_rc" = 3 ] || ! kill -0 "$VFSD_STARTED" 2>/dev/null || [ ! -S "$1" ]; }; then
    echo 'silo-vm: virtiofs namespace sandbox could not start; refusing fallback' >&2; exit 2
  fi
}

siloai_vm_shares() {
  VIRTIOFSD=""; for c in virtiofsd /usr/libexec/virtiofsd /usr/lib/qemu/virtiofsd; do
    command -v "$c" >/dev/null 2>&1 && { VIRTIOFSD="$(command -v "$c")"; break; }
    [ -x "$c" ] && { VIRTIOFSD="$c"; break; }
  done
  share=none; sharefs=(); memobj=()
  if [ "$ISO" != 1 ]; then
    case "${SILOAI_VM_SHARE:-auto}" in
      9p) share=9p ;; virtiofs) share=virtiofs ;;
      auto|"") [ -n "$VIRTIOFSD" ] && share=virtiofs || share=9p ;;
      *) echo "silo-vm: bad SILOAI_VM_SHARE (9p|virtiofs|auto)" >&2; exit 2 ;;
    esac
    if [ "$share" = virtiofs ] && [ -z "$VIRTIOFSD" ]; then echo "[silo-vm] virtiofsd not found -> 9p" >&2; share=9p; fi
  fi
  if [ "${DATA_HARDEN:-false}" = true ] && [ "$share" = 9p ]; then
    echo 'silo-vm: hardened VM refuses 9p fallback; use sandboxed virtiofs' >&2; exit 2
  fi
  vfs_sandbox=none
  [ "${DATA_HARDEN:-false}" != true ] || vfs_sandbox=namespace
  HOME_SHARE=""
  [ "$DATA_PROFILE" != project ] || [ -z "${DATA_HOME:-}" ] || [ "$share" = none ] || HOME_SHARE="$DATA_HOME"
  if [ "$share" = virtiofs ]; then
    siloai_vm_start_virtiofsd "$TMP/vfs.sock" "$SHARE_SRC"; VFSD_PID="$VFSD_STARTED"
    sharefs=( -chardev "socket,id=vfs0,path=$TMP/vfs.sock" -device "vhost-user-fs-pci,queue-size=1024,chardev=vfs0,tag=workdir" )
    if [ -n "$HOME_SHARE" ]; then
      siloai_vm_start_virtiofsd "$TMP/vfs-home.sock" "$HOME_SHARE"; VFSD_HOME_PID="$VFSD_STARTED"
      sharefs+=( -chardev "socket,id=vfs1,path=$TMP/vfs-home.sock" -device "vhost-user-fs-pci,queue-size=1024,chardev=vfs1,tag=home" )
    fi
    memobj=( -object "memory-backend-memfd,id=mem,size=${VM_MEM}M,share=on" -numa "node,memdev=mem" )
  elif [ "$share" = 9p ]; then
    sharefs=( -virtfs "local,path=$SHARE_SRC,mount_tag=workdir,security_model=mapped-xattr,id=workdir" )
    [ -z "$HOME_SHARE" ] || sharefs+=( -virtfs "local,path=$HOME_SHARE,mount_tag=home,security_model=mapped-xattr,id=home" )
  fi
}

siloai_vm_qemu_plan() {
  # WHY: the seed device is hot-unplugged before sshd starts. The amd64 `pc` root bus has ACPI hotplug; the arm64
  # `virt` root bus has none, so there the seed sits behind its own pcie-root-port.
  if [ "$VM_LAYOUT" = layered ]; then
    seedbus=(); seedon=""
    [ "$arch" != arm64 ] || { seedbus=( -device pcie-root-port,id=seedport,chassis=1 ); seedon=,bus=seedport; }
    disks=( -drive "file=$VM_LAYERED/disk.vmdk,format=vmdk,if=none,id=boot0,readonly=on" -device virtio-blk-pci,drive=boot0
            -drive "file=$OVL,format=qcow2,if=none,id=upper0" -device virtio-blk-pci,drive=upper0,serial=siloupper
            ${seedbus[@]+"${seedbus[@]}"}
            -drive "file=$SEED,format=raw,if=none,id=seed0,readonly=on"
            -device "virtio-blk-pci,drive=seed0,id=seed0dev,serial=siloseed$seedon"
            -qmp "unix:$TMP/qmp.sock,server=on,wait=off" )
  else
    disks=( -drive "file=$OVL,format=qcow2,if=virtio" )
  fi
  # WHY: -cpu host / max expose AVX; the Bun-built agents (Claude Code) segfault on the default qemu64 vCPU.
  if   [ -n "${SILOAI_QEMU_ACCEL:-}" ]; then accel=( -accel "$SILOAI_QEMU_ACCEL" -cpu "${SILOAI_QEMU_CPU:-host}" )
  elif [ -w /dev/kvm ] && [ "$arch" = "$(siloai_arch)" ]; then accel=( -accel kvm -cpu host )
  else accel=( -accel tcg -cpu max ); echo "[silo-vm] no native KVM for $arch -> TCG (slow); set SILOAI_QEMU_ACCEL to override" >&2; fi
  machine=(); fw=()
  [ "$arch" != arm64 ] || machine=( -machine virt )
  if [ "$arch" = arm64 ] && [ "$VM_LAYOUT" != layered ]; then
    siloai_arm64_uefi "$QBIN" "$FHS_SHARE" || { echo "silo-vm: arm64 UEFI firmware not found (apt install qemu-efi-aarch64; or a qemu with share/qemu/edk2-aarch64-code.fd)" >&2; exit 1; }
    if [ "$(stat -c %s "$UEFI_CODE")" -eq 67108864 ]; then
      fw=( -drive "if=pflash,format=raw,readonly=on,file=$UEFI_CODE" )
      # WARN: cp keeps the 0444 mode of a /nix/store vars file, and QEMU needs the vars pflash writable.
      [ -z "$UEFI_VARS" ] || { cp -f "$UEFI_VARS" "$TMP/efivars.fd"; chmod u+w "$TMP/efivars.fd"; fw+=( -drive "if=pflash,format=raw,file=$TMP/efivars.fd" ); }
    else
      fw=( -bios "$UEFI_CODE" )
    fi
  fi
}

siloai_vm_boot() {
  # WHY (F11): a port raced away between pick and bind kills QEMU with a hostfwd error; each retry picks a new port.
  QEMU_PID=""
  NETWORK_RESTRICT=""
  [ "${DATA_NETWORK:-open}" = open ] || NETWORK_RESTRICT=,restrict=on
  local boot_rc
  for _try in 1 2 3; do
    PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
    echo "[silo-vm] booting $name VM (ssh port $PORT, agent $agent$([ "$ISO" = 1 ] && echo ', ISOLATED'))…" >&2
    QEMU_ARGV=( "$QBIN" ${machine[@]+"${machine[@]}"} "${accel[@]}" -m "$VM_MEM" -smp "$VM_CPUS"
      ${fw[@]+"${fw[@]}"} ${VM_BOOT[@]+"${VM_BOOT[@]}"}
      ${memobj[@]+"${memobj[@]}"} ${qemuargs[@]+"${qemuargs[@]}"}
      "${disks[@]}"
      -netdev "user,id=n0${NETWORK_RESTRICT},hostfwd=tcp:127.0.0.1:$PORT-:22" -device virtio-net-pci,netdev=n0
      ${sharefs[@]+"${sharefs[@]}"}
      -nographic -serial "file:$TMP/console.log" )
    : > "$TMP/console.log"; : > "$TMP/qemu.err"
    if [ "$persist" != never ]; then
      # WHY: setsid lets the VM survive a terminal HUP, but it may fork, so $! is unreliable; the pidfile holds QEMU's pid.
      rm -f "$TMP/qemu.pid"
      setsid bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$TMP/qemu.pid" "${QEMU_ARGV[@]}" </dev/null >/dev/null 2>"$TMP/qemu.err" &
      siloai_core vm_wait pidfile --path "$TMP/qemu.pid" --timeout 3 || true
      QEMU_PID="$(cat "$TMP/qemu.pid" 2>/dev/null || true)"
    else
      "${QEMU_ARGV[@]}" >/dev/null 2>"$TMP/qemu.err" &
      QEMU_PID=$!
    fi
    # WHY: QEMU binds the hostfwd port (or writes the console) only after netdev setup, so either one rules out the
    # port race; a live QEMU that shows neither is accepted after the old fixed 1 s bound.
    boot_rc=3
    if [ -n "$QEMU_PID" ]; then
      boot_rc=0
      siloai_core vm_wait boot --pid "$QEMU_PID" --port "$PORT" --console "$TMP/console.log" --timeout 1 || boot_rc=$?
    fi
    { [ "$boot_rc" = 0 ] && kill -0 "$QEMU_PID" 2>/dev/null; } && break
    if grep -qiE 'host forwarding|Address already in use' "$TMP/qemu.err" 2>/dev/null; then
      echo "[silo-vm] ssh port $PORT was raced — retrying with a new port" >&2; continue
    fi
    break
  done
  if { [ -z "$QEMU_PID" ] || ! kill -0 "$QEMU_PID" 2>/dev/null; } \
     && grep -qiE 'host forwarding|Address already in use' "$TMP/qemu.err" 2>/dev/null; then
    echo "[silo-vm] couldn't get a free SSH port after 3 tries — try again" >&2; exit 1
  fi
}

siloai_vm_wait_ready() {
  SSH_TRUST=( -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null )
  if [ "${DATA_HARDEN:-false}" = true ]; then
    printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat "$TMP/ssh_host_ed25519_key.pub")" > "$TMP/known_hosts"
    SSH_TRUST=( -F /dev/null -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$TMP/known_hosts"
      -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o ForwardAgent=no -o ForwardX11=no
      -o ControlMaster=no -o ControlPath=none -o ControlPersist=no )
  fi
  SSHOPT=(-i "$KEY" -p "$PORT" "${SSH_TRUST[@]}" -o ConnectTimeout=3 -o LogLevel=ERROR)
  # WARN: the seed disk can hold agent configs and a hardened launch's host key. The guest consumes it before sshd,
  # prints the nonce and waits for the device to vanish; no SSH is tried until it is unplugged and the host file removed.
  if [ "$VM_LAYOUT" = layered ]; then
    echo "[silo-vm] waiting for the guest to consume the seed disk…" >&2
    local seed_timeout="${SILOAI_VM_SEED_TIMEOUT:-180}" seed_rc=0
    siloai_core vm_wait file-match --path "$TMP/console.log" --needle "siloai-seed-consumed $VM_SEED_NONCE" \
      --pid "$QEMU_PID" --timeout "$seed_timeout" || seed_rc=$?
    if [ "$seed_rc" = 3 ] || ! kill -0 "$QEMU_PID" 2>/dev/null; then
      save_console; echo "[silo-vm] VM exited before it consumed the seed disk; console: $LASTLOG" >&2; exit 1
    fi
    if [ "$seed_rc" != 0 ]; then
      save_console; echo "[silo-vm] the guest never consumed the seed disk (${seed_timeout}s); console: $LASTLOG" >&2; exit 1
    fi
    rm -f "$SEED"
    siloai_core seed_disk detach --qmp "$TMP/qmp.sock" --device seed0dev --drive seed0 --image "$SEED" \
      --timeout "${SILOAI_VM_SEED_DETACH_TIMEOUT:-30}" \
      || { save_console; echo "silo-vm: could not detach the seed disk from the VM; stopping it" >&2; exit 1; }
  fi
  echo "[silo-vm] waiting for sshd…" >&2
  local ssh_timeout="${SILOAI_VM_SSH_TIMEOUT:-180}" ssh_deadline ssh_rem banner_rc ssh_backoff_ms=50
  ssh_deadline=$(( SECONDS + ssh_timeout ))
  ok=0
  while :; do
    kill -0 "$QEMU_PID" 2>/dev/null || { save_console; echo "[silo-vm] VM exited early; console: $LASTLOG" >&2; exit 1; }
    ssh_rem=$(( ssh_deadline - SECONDS ))
    [ "$ssh_rem" -gt 0 ] || break
    banner_rc=0
    siloai_core vm_wait ssh-banner --host 127.0.0.1 --port "$PORT" --pid "$QEMU_PID" --timeout "$ssh_rem" || banner_rc=$?
    if [ "$banner_rc" = 3 ]; then
      save_console; echo "[silo-vm] VM exited early; console: $LASTLOG" >&2; exit 1
    fi
    [ "$banner_rc" != 1 ] || break
    kill -0 "$QEMU_PID" 2>/dev/null || { save_console; echo "[silo-vm] VM exited early; console: $LASTLOG" >&2; exit 1; }
    ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" true 2>/dev/null && { ok=1; break; }
    [ "$SECONDS" -lt "$ssh_deadline" ] || break
    sleep "$(printf '0.%03d' "$ssh_backoff_ms")"
    [ "$ssh_backoff_ms" -ge 500 ] || ssh_backoff_ms=$(( ssh_backoff_ms * 2 ))
    [ "$ssh_backoff_ms" -le 500 ] || ssh_backoff_ms=500
  done
  [ "$ok" = 1 ] || { save_console; echo "[silo-vm] sshd never came up (${ssh_timeout}s); console: $LASTLOG" >&2; exit 1; }
}

siloai_vm_gateway() {
  if [ "${DATA_NETWORK:-open}" = gateway ]; then
    ssh "${SSHOPT[@]}" -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
      -N -R "127.0.0.1:18080:$DATA_GATEWAY_SOCKET" "$SSH_USER@127.0.0.1" >/dev/null 2>"$TMP/gateway.err" &
    GATEWAY_PID=$!
    gateway_ready=0
    for _ in $(seq 1 20); do
      kill -0 "$GATEWAY_PID" 2>/dev/null || break
      if ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "python3 -c 'import socket; s=socket.create_connection((\"127.0.0.1\",18080),2); s.close()'" 2>/dev/null; then
        gateway_ready=1; break
      fi
      sleep 0.1
    done
    [ "$gateway_ready" = 1 ] || { echo 'silo-vm: gateway transport unavailable' >&2; exit 2; }
  fi
}

siloai_vm_browser() {
  if [ -n "$browser_id" ]; then
    local bridge_pid
    for bport in 9222 8931; do
      SILOAI_CORE_EXEC=1 siloai_core vm_browser_bridge --runtime "$BRT" --container "$browser_id" --port "$bport" \
        --socket "$TMP/browser-$bport.sock" >/dev/null 2>"$TMP/browser-$bport.err" &
      bridge_pid=$!
      BRIDGE_PIDS+=( "$bridge_pid" )
      siloai_core vm_wait socket --path "$TMP/browser-$bport.sock" --pid "$bridge_pid" --timeout 5 || true
      ssh "${SSHOPT[@]}" -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
        -N -R "127.0.0.1:$bport:$TMP/browser-$bport.sock" "$SSH_USER@127.0.0.1" >/dev/null 2>>"$TMP/browser-$bport.err" &
      BRIDGE_PIDS+=( "$!" )
    done
    browser_ready=0
    for _ in $(seq 1 50); do
      if ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "python3 -c 'import socket; [socket.create_connection((\"127.0.0.1\", p), 2).close() for p in (9222, 8931)]'" 2>/dev/null; then
        browser_ready=1; break
      fi
      sleep 0.2
    done
    [ "$browser_ready" = 1 ] || { echo "silo-vm: browser: the sidecar bridge to $DATA_BROWSER did not come up" >&2; exit 2; }
    echo "siloai: project: browser sidecar $DATA_BROWSER bridged into the VM (127.0.0.1:9222, 127.0.0.1:8931)" >&2
  elif [ "$BROWSER_MODE" = image ]; then
    ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" 'systemctl cat silo-browser.service >/dev/null 2>&1' \
      || { echo "silo-vm: browser: this VM image has no in-VM browser; rebuild it with ./bootable.sh --browser, or run with podman or docker on the host (Option A)" >&2; exit 2; }
    ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" 'sudo systemctl start silo-browser.service' \
      || { echo "silo-vm: browser: silo-browser.service did not start in the VM" >&2; exit 2; }
    browser_ready=0
    for _ in $(seq 1 120); do
      if ssh "${SSHOPT[@]}" "$SSH_USER@127.0.0.1" "python3 -c 'import socket; [socket.create_connection((\"127.0.0.1\", p), 2).close() for p in (9222, 8931)]'" 2>/dev/null; then
        browser_ready=1; break
      fi
      sleep 0.5
    done
    [ "$browser_ready" = 1 ] || { echo "silo-vm: browser: the in-VM browser did not listen on 127.0.0.1:9222 and :8931" >&2; exit 2; }
    echo "siloai: project: in-VM browser started (127.0.0.1:9222, 127.0.0.1:8931)" >&2
  fi
}
