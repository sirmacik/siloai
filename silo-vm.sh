#!/usr/bin/env bash
# silo-vm.sh [--isolated] [--print] [--variant <name>] [--] <agent> [args...] — boot the bootable image as a
# throwaway QEMU VM, SSH in, attach to tmux running the agent. Fresh VM per call.
#
# Design: a per-call qcow2 overlay on the golden bootable disk (ext4 layout), or a per-call qcow2 upper disk
# under the read-only VMDK of EROFS layers (layered layout, bootable.sh --layout layered; ticket-129). The
# caller's SSH pubkey + the small per-agent config dirs (~/.claude, …) are baked into the overlay with
# virt-customize (ext4), or travel on a per-call read-only seed disk that the guest applies before sshd (layered;
# ticket-130: QEMU -kernel/-initrd direct boot, no libguestfs at launch). Real files = correct auth, no 9p perms
# headache; the working dir ($PWD) is live-shared over virtiofs or 9p so edits persist to the host. A project tree
# (.silo/silo.yaml) shares its workspace and home instead.
# Same env passthrough as run.sh (localhost -> 10.0.2.2 QEMU gateway). VM is
# destroyed on exit.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/launch.sh
. "$HERE/lib/launch.sh"
siloai_launch_options "$@" || exit
set -- ${LAUNCH_ARGV[@]+"${LAUNCH_ARGV[@]}"}

OUT="${SILOAI_DIST:-$HERE/dist}"
FHS_SHARE="${SILOAI_TEST_FHS_SHARE:-/usr/share}"
arch="$(siloai_arch)"
case "$arch" in
  amd64) QBIN=qemu-system-x86_64 ;;
  arm64) QBIN=qemu-system-aarch64 ;;                    # arm64 VM = -machine virt + edk2 UEFI
  *) echo "silo-vm: unsupported arch '$arch'" >&2; exit 1 ;;
esac
# boot prerequisites — skipped under SILOAI_DRYRUN (no actual boot then).
[ -n "${SILOAI_DRYRUN:-}" ] || have "$QBIN" || { echo "silo-vm: needs $QBIN (apt install qemu-system-x86 / qemu-system-arm)" >&2; exit 1; }

BASE_IMAGE="$(siloai_image)"

agent="${1:?usage: silo-vm.sh [--isolated] [--print] [--variant <name>] [--] <agent> [args...]}"; shift || true
# shellcheck source=lib/vm-registry.sh
. "$HERE/lib/vm-registry.sh"
# agent metadata from the shared registry (lib/agents.sh via lib/launch.sh); an arbitrary command gets
# claude's dirs, a shell every agent's.
siloai_agent_select "$agent"
canon="$LAUNCH_CANON"; bin="$LAUNCH_BIN"; dirs=( ${LAUNCH_DIRS[@]+"${LAUNCH_DIRS[@]}"} )
[ "$LAUNCH_KIND" != command ] || dirs=(.claude .claude.json)
ISO="$LAUNCH_ISOLATED"

# config: [agent.X].args replaces baked defargs; qemu args + vm resources.
# (precedence: env SILOAI_VM_* > config > built-in)
siloai_agent_args "$canon" interactive silo-vm; defargs=( ${LAUNCH_ARGS[@]+"${LAUNCH_ARGS[@]}"} )
read -r -a _qg  <<< "$(siloai_config_get qemu args)" || true
read -r -a _qga <<< "$(siloai_config_get "agent.$canon" qemu_args)" || true
qemuargs=( ${_qg[@]+"${_qg[@]}"} ${_qga[@]+"${_qga[@]}"} )
. "$HERE/lib/data-policy.sh"
siloai_data_profile "$canon" || exit $?
if { [ "$DATA_PROFILE_DEFAULT" = 1 ] || [ "$DATA_PROFILE" = project ]; } && [ "${#qemuargs[@]}" -gt 0 ]; then
  # WHY (ticket-138): as run.sh, the scoped default and project mode drop configured raw qemu args instead of
  # refusing.
  siloai_raw_args_notice "silo-vm: $DATA_PROFILE: ignoring [qemu].args / [agent.$canon].qemu_args from $(siloai_config_file) (raw runtime args apply only to an explicit data_profile = \"legacy\")"
  qemuargs=()
fi
siloai_data_policy "$canon" vm "$BASE_IMAGE" "${qemuargs[*]-}"
if [ "$DATA_PROFILE" = project ]; then
  # WHY (ticket-129, decision 4): a VM boots the golden disk of the base image for silo.yaml's distro; the
  # project image (image:, .silo/Containerfile) applies to container launches only (adr-012: no in-VM Nix).
  [ -n "${SILOAI_IMAGE:-}" ] || [ -z "${DATA_DISTRO:-}" ] || BASE_IMAGE="$(SILOAI_DISTRO="$DATA_DISTRO" siloai_image)" || exit 2
  if [ -n "${DATA_PROJECT_IMAGE:-}" ] || [ -f "${DATA_SILO_DIR:-$DATA_TREE/.silo}/Containerfile" ]; then
    echo "silo-vm: project: boots the $BASE_IMAGE golden disk; silo.yaml image and ${DATA_SILO_DIR:-.silo}/Containerfile apply to container launches only" >&2
  fi
fi
name="${BASE_IMAGE%:*}"; name="${name##*/}"
# shellcheck source=lib/vm-disks.sh
. "$HERE/lib/vm-disks.sh"
siloai_vm_layout "$OUT" "$name" "$arch" || exit 2
GOLDEN="$VM_GOLDEN"
VM_BOOT=()
if [ "$VM_LAYOUT" = layered ] && { [ -z "${SILOAI_DRYRUN:-}" ] || [ -f "$VM_LAYERED/manifest.json" ]; }; then
  # WHY (ticket-130): the layered launch needs no libguestfs; the extents and the SHA256 of the kernel and the
  # initramfs are checked before QEMU boots them directly.
  siloai_vm_direct_boot "$VM_LAYERED" "$arch" \
    || { echo "silo-vm: $VM_LAYERED is incomplete or changed — rebuild it: ./bootable.sh --layout layered" >&2; exit 1; }
fi
if [ -z "${SILOAI_DRYRUN:-}" ]; then
  if [ "$VM_LAYOUT" != layered ]; then
    have virt-customize || { echo "silo-vm: needs virt-customize (apt install guestfs-tools)" >&2; exit 1; }
    [ -f "$GOLDEN" ] || { echo "silo-vm: missing $GOLDEN — build it first: ./bootable.sh" >&2; exit 1; }
  fi
fi
# browser: true (ticket-129): Option A bridges the host's sidecar (podman/docker) into the guest over ssh -R;
# Option B starts the browser baked into the VM image (bootable.sh --browser) on a host without a container runtime.
BROWSER_MODE=""; BRT=""
if [ -n "${DATA_BROWSER:-}" ]; then
  _host_rt=0
  BRT="$(siloai_runtime 2>/dev/null)" && have "$BRT" && [ "$(basename "$BRT")" != container ] && _host_rt=1
  case "${SILOAI_VM_BROWSER:-auto}" in
    auto|"") BROWSER_MODE=image; [ "$_host_rt" = 0 ] || BROWSER_MODE=sidecar ;;
    sidecar) [ "$_host_rt" = 1 ] || { echo "silo-vm: SILOAI_VM_BROWSER=sidecar needs podman or docker on this host" >&2; exit 2; }
             BROWSER_MODE=sidecar ;;
    image)   BROWSER_MODE=image ;;
    *) echo "silo-vm: bad SILOAI_VM_BROWSER (auto|sidecar|image)" >&2; exit 2 ;;
  esac
fi
if [ "$DATA_PROFILE" = scoped ] && [ "$ISO" != 1 ]; then
  state_flags=()
  [ -z "${SILOAI_DRYRUN:-}" ] || state_flags+=( --dry-run )
  siloai_core state_store prepare --home "$DATA_HOME" --config "$DATA_CONFIG" \
    --runtime vm ${state_flags[@]+"${state_flags[@]}"} >/dev/null
fi
VM_MEM="${SILOAI_VM_MEM:-$(siloai_setting "$canon" vm_mem 8192)}"
VM_CPUS="${SILOAI_VM_CPUS:-$(siloai_setting "$canon" vm_cpus 2)}"
if [ "${DATA_HARDEN:-false}" = true ]; then
  [[ "$VM_MEM" =~ ^[0-9]+$ ]] && [[ "$VM_CPUS" =~ ^[0-9]+$ ]] &&
    [ "$VM_MEM" -ge 256 ] && [ "$VM_MEM" -le 65536 ] && [ "$VM_CPUS" -ge 1 ] && [ "$VM_CPUS" -le 32 ] || {
      echo 'silo-vm: invalid bounded VM resource settings' >&2; exit 2;
    }
  qemuargs+=( -no-user-config -nodefaults -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny )
fi

# print mode (--print / SILOAI_PRINT=1): build the agent's non-interactive one-shot and route it through the
# SILOAI_VM_EXEC seam (boots, runs, powers off — no tmux, rc propagated). persist is never in print mode.
if [ "$LAUNCH_PRINT" = 1 ]; then
  siloai_agent_args "$canon" print silo-vm || exit
  SILOAI_VM_EXEC="$(printf '%q ' "$bin" ${LAUNCH_ARGS[@]+"${LAUNCH_ARGS[@]}"} "$@")"; export SILOAI_VM_EXEC
fi

# persistent VM sessions: survive-detach / clean-on-agent-exit, mirroring the container path
# (siloai_launch_persist). State: $REGDIR/<key>.json {qemu_pid,ssh_port,overlay,vfsd_pid,…}; the registry
# lives in lib/vm-registry.sh. No side effects here, so SILOAI_DRYRUN stays clean.
siloai_launch_persist "$canon"; persist="$LAUNCH_PERSIST"
REGDIR="$(siloai_vm_regdir)"
vmkey=""; REG=""
if [ "$persist" != never ]; then
  vmkey="$(siloai_launch_session_key "$canon" vm)"
  REG="$REGDIR/$vmkey.json"
fi

# SILOAI_DRYRUN: print the resolved boot config and stop (no overlay/qemu). For tests.
if [ -n "${SILOAI_DRYRUN:-}" ]; then
  printf 'silo-vm: agent=%s bin=%s iso=%s mem=%s cpus=%s defargs=[%s] qemu=[%s]\n' \
    "$agent" "$bin" "$ISO" "$VM_MEM" "$VM_CPUS" "${defargs[*]-}" "${qemuargs[*]-}"
  [ "$LAUNCH_PRINT" != 1 ] || printf 'silo-vm: print exec=[%s]\n' "${SILOAI_VM_EXEC:-}"
  [ "$DATA_PROFILE" != scoped ] || printf 'silo-vm: data=scoped env_names=[%s] gh=%s fingerprint=%s\n' "$DATA_ENV_NAMES" "$DATA_GH" "$DATA_FINGERPRINT"
  printf 'silo-vm: layout=%s disk=%s\n' "$VM_LAYOUT" "$([ "$VM_LAYOUT" = layered ] && echo "$VM_LAYERED/disk.vmdk" || echo "$GOLDEN")"
  [ "${#VM_BOOT[@]}" = 0 ] || printf 'silo-vm: boot=direct %s\n' "${VM_BOOT[*]}"
  if [ "$DATA_PROFILE" = project ]; then
    printf 'silo-vm: project: tree=%s home=%s workspace=%s workdir=%s variant=%s harden=%s network=%s browser=%s\n' \
      "$DATA_TREE" "${DATA_HOME:-none (ephemeral)}" "$DATA_WORKSPACE" "$DATA_WORKDIR" "${DATA_VARIANT:-default}" \
      "$DATA_HARDEN" "$DATA_NETWORK" "${DATA_BROWSER:-off}"
    printf 'silo-vm: project: grants env=%s gh=%s withheld=%s\n' "${DATA_ENV_NAMES:-none}" "$DATA_GH" "${DATA_WITHHELD:-none}"
    case "$BROWSER_MODE" in
      sidecar) printf 'silo-vm: project: browser sidecar %s over ssh -R 127.0.0.1:9222 and 127.0.0.1:8931\n' "$DATA_BROWSER" ;;
      image)   echo 'silo-vm: project: browser in the VM image (silo-browser.service on 127.0.0.1:9222 and 127.0.0.1:8931)' ;;
    esac
  fi
  if [ "$arch" = arm64 ] && [ "$VM_LAYOUT" != layered ]; then
    siloai_arm64_uefi "$QBIN" "$FHS_SHARE" || UEFI_CODE=none
    printf 'silo-vm: uefi code=%s vars=%s\n' "$UEFI_CODE" "${UEFI_VARS:-none}"
  fi
  exit 0
fi

if [ "$DATA_PROFILE" = scoped ] && [ "$ISO" != 1 ]; then
  TMP="$(siloai_core state_store runtime-dir --home "$DATA_HOME" --project "$PWD")"
else
  TMP="$(mktemp -d /tmp/siloai-vm.XXXXXX)"
fi
QEMU_PID=""; VFSD_PID=""; VFSD_HOME_PID=""; GATEWAY_PID=""; BRIDGE_PIDS=(); KEEP_VM=0
cleanup() {
  [ "$KEEP_VM" = 1 ] && return 0   # persistent VM: leave qemu + virtiofsd + overlay running
  local p; for p in "$GATEWAY_PID" ${BRIDGE_PIDS[@]+"${BRIDGE_PIDS[@]}"} "$QEMU_PID" "$VFSD_PID" "$VFSD_HOME_PID"; do
    [ -n "$p" ] && kill "$p" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM
[ "$persist" != never ] && siloai_vm_gc   # reap dead sessions before (re)connecting (locked)
# cleanup() deletes $TMP (incl. the serial console log); on a boot failure, copy it to a
# stable path first so the user can actually read what we point them at.
LASTLOG="${TMPDIR:-/tmp}/siloai-vm-last-console.log"
save_console() {
  if [ "$DATA_PROFILE" != legacy ]; then LASTLOG='not retained (private session logs removed)'; return; fi
  { [ -f "$TMP/console.log" ] && cp -f "$TMP/console.log" "$LASTLOG"; } 2>/dev/null || true
  [ -s "$TMP/qemu.err" ] && { printf '\n--- qemu stderr ---\n'; cat "$TMP/qemu.err"; } >> "$LASTLOG" 2>/dev/null || true
}

# ssh key — reuse the caller's, else a throwaway pair for this VM
SSH_USER=dev
[ "${DATA_HARDEN:-false}" != true ] || SSH_USER=silo-control
KEY=""
if [ "${DATA_HARDEN:-false}" != true ]; then
  for k in id_ed25519 id_rsa; do [ -f "$HOME/.ssh/$k" ] && { KEY="$HOME/.ssh/$k"; break; }; done
fi
if [ -z "$KEY" ]; then ssh-keygen -q -t ed25519 -N '' -f "$TMP/key"; KEY="$TMP/key"; fi
PUB="$KEY.pub"; [ -f "$PUB" ] || { ssh-keygen -y -f "$KEY" > "$TMP/key.pub"; PUB="$TMP/key.pub"; }

# WARN: the launch input check skips the project home's caches; each cache directory it flagged (DATA_HOME_MASKS,
# silo-core trusted_inputs cache_masks) is hidden under an empty guest tmpfs by the guest launcher, on a fresh launch
# and again on every reconnect, because the cache may have changed since the VM booted.
MASK_ARGS=()
if [ "$DATA_PROFILE" = project ] && [ -n "${DATA_HOME:-}" ] && [ "$ISO" != 1 ]; then
  while IFS= read -r _mask; do
    [ -n "$_mask" ] || continue
    echo "siloai: trusted inputs: hiding ~/$_mask from the agent (a socket, pipe or browser profile in a cache)" >&2
    MASK_ARGS+=( --home-mask "$_mask" )
  done < <(jq -r '.[]' <<< "${DATA_HOME_MASKS:-[]}")
fi

# shellcheck source=lib/vm-session.sh
. "$HERE/lib/vm-session.sh"
# shellcheck source=lib/vm-prepare.sh
. "$HERE/lib/vm-prepare.sh"
# shellcheck source=lib/vm-boot.sh
. "$HERE/lib/vm-boot.sh"
# WARN: each step runs once, in this order, as a plain command: called in a condition, errexit would be off inside it.
siloai_vm_reconnect
siloai_vm_project_prepare
siloai_vm_disk_prepare
siloai_vm_env_collect
siloai_vm_shares
siloai_vm_qemu_plan
siloai_vm_boot
siloai_vm_wait_ready
siloai_vm_gateway
siloai_vm_browser
siloai_vm_register
siloai_vm_run "$@"
