#!/usr/bin/env bash
# vm-registry.sh — the persistent VM session registry: one source of truth for the
# $(siloai_vm_regdir)/<key>.json files that record live QEMU sessions. Sourced by silo-vm.sh
# (writer + GC) and silo (ls/stop). Assumes lib/common.sh is already sourced (siloai_vm_regdir,
# siloai_reg_get). Mutations run under an flock so concurrent `silo` calls don't race the GC.
[ -n "${_SILOAI_VM_REGISTRY_SH:-}" ] && return 0
_SILOAI_VM_REGISTRY_SH=1
# WARN: assigned here, never read from the environment; only the offline tests point it at a fake /proc.
_SILOAI_PROC=/proc

# siloai_reg_locked <cmd...> — run a registry-mutating command under an exclusive lock. Falls back
# to running unlocked if flock is unavailable (e.g. minimal hosts) rather than skipping the work.
siloai_reg_locked() {
  local d; d="$(siloai_vm_regdir)"; mkdir -p "$d"
  if command -v flock >/dev/null 2>&1; then ( flock 9; "$@" ) 9>"$d/.lock"
  else "$@"; fi
}

# siloai_managed_containers [format] — the container-session backend: names (default) or a custom
# `--format` of live `siloai.managed=1` containers. The container analog of siloai_reg_live_files, so
# `silo ls/attach/stop` query both session backends through one helper each (DC-02).
siloai_managed_containers() {
  local rt; rt="$(siloai_runtime)"
  "$rt" ps --no-trunc --filter label=siloai.managed=1 --format "${1:-{{.Names}}}" 2>/dev/null || true
}

# siloai_managed_container_id <name|id> — the full ID of the live `siloai.managed=1` container <name> selects.
# WARN: a selector is an exact name, a full ID, or the 12-64 lowercase hex prefix of exactly one full ID; anything
# else fails, so `silo stop`/`attach` never touch an unmanaged container or guess between two.
siloai_managed_container_id() {
  local want="$1" id names n prefix="" hits=0
  local -a ids=()
  [ -n "$want" ] || return 1
  while IFS=$'\t' read -r id names; do
    [ -n "$id" ] || continue
    for n in ${names//,/ }; do [ "$n" = "$want" ] && { printf '%s\n' "$id"; return 0; }; done
    ids+=( "$id" )
  done < <(siloai_managed_containers '{{.ID}}\t{{.Names}}')
  for id in ${ids[@]+"${ids[@]}"}; do [ "$id" = "$want" ] && { printf '%s\n' "$id"; return 0; }; done
  [[ "$want" =~ ^[0-9a-f]{12,64}$ ]] || return 1
  for id in ${ids[@]+"${ids[@]}"}; do
    [ "${id#"$want"}" != "$id" ] || continue
    prefix="$id"; hits=$((hits + 1))
  done
  [ "$hits" = 1 ] || return 1
  printf '%s\n' "$prefix"
}

# WARN: a missing /proc/<pid> does not prove a process gone, since procfs can hide a live one (hidepid, another pid
# namespace); only kill -0 reporting ESRCH does, and EPERM or any other answer counts as alive.
_siloai_pid_absent() {
  local err LC_ALL=C
  err="$(kill -0 "$1" 2>&1)" && return 1
  case "$err" in *"No such process"*) return 0 ;; esac
  return 1
}

# siloai_vm_pid_is <pid> <role> <path> — true while <pid> is this session's <role> process:
#   qemu       argv[0] qemu-system-*, `-drive file=<path>,...` (<path> = the overlay) as one option and its value
#   virtiofsd  argv[0] virtiofsd, `--socket-path=<path>/vfs.sock` or `<path>/vfs-home.sock`
#   helper     virtiofsd as above, the Go or Python browser bridge with `--socket <path>/browser-<port>.sock`,
#              or `ssh ... -R 127.0.0.1:<port>:<path>/browser-<port>.sock`
# WARN: a registry outlives a reboot, and the kernel reuses pids; never trust or signal a recorded pid without
# this check. It reads the NUL-separated argv, so a process that merely names the path in an argument (a file
# viewer, a backup) never matches. Without /proc (no VM support there) nothing matches.
# WARN: status 0 is a match, 1 a pid confirmed gone or another process, 2 a process that could not be inspected
# (procfs hid it or its argv read failed); a caller must never treat 2 as a stale session.
siloai_vm_pid_is() {
  local pid="$1" role="$2" path="$3" a="" i prog cmdline size bytes=0 LC_ALL=C
  local -a argv=()
  case "$pid" in ""|*[!0-9]*) return 1 ;; esac
  case "$path" in /?*) ;; *) return 1 ;; esac
  [ -d "$_SILOAI_PROC/self" ] || return 1
  [ -e "$_SILOAI_PROC/$pid" ] || { _siloai_pid_absent "$pid" && return 1; return 2; }
  cmdline="$_SILOAI_PROC/$pid/cmdline"
  # WHY: `mapfile -d` needs Bash 4.4; the host floor is Bash 4.0 (lib/common.sh).
  # WARN: `read` reports a read error after the open like the end of the file, so the argv read is trusted only when
  # its byte count equals a second, error-checked read (wc -c); anything else is inconclusive (2), never a mismatch.
  if ! { while IFS= read -r -d '' a; do argv+=( "$a" ); bytes=$((bytes + ${#a} + 1)); done < "$cmdline"; } 2>/dev/null; then
    [ -e "$_SILOAI_PROC/$pid" ] || ! _siloai_pid_absent "$pid" || return 1
    return 2
  fi
  [ -z "$a" ] || { argv+=( "$a" ); bytes=$((bytes + ${#a})); }
  if ! size="$(wc -c < "$cmdline" 2>/dev/null)" || [ "${size//[[:space:]]/}" != "$bytes" ]; then
    [ -e "$_SILOAI_PROC/$pid" ] || ! _siloai_pid_absent "$pid" || return 1
    return 2
  fi
  # WHY: an exited but unreaped process (a zombie) has an empty cmdline; it no longer runs the session.
  [ "${#argv[@]}" -gt 0 ] || return 1
  prog="${argv[0]##*/}"
  case "$role" in
    qemu)
      case "$prog" in qemu-system-*) ;; *) return 1 ;; esac
      for ((i = 1; i < ${#argv[@]} - 1; i++)); do
        [ "${argv[i]}" = -drive ] || continue
        case "${argv[i+1]}" in "file=$path,"*|"file=$path") return 0 ;; esac
      done ;;
    virtiofsd|helper)
      if [ "$prog" = virtiofsd ]; then
        for a in "${argv[@]:1}"; do
          case "$a" in "--socket-path=$path/vfs.sock"|"--socket-path=$path/vfs-home.sock") return 0 ;; esac
        done
        return 1
      fi
      [ "$role" = helper ] || return 1
      case "$prog" in
        python3*|silo-core)
          case "$prog" in
            silo-core) [ "${argv[1]:-}" = vm_browser_bridge ] || return 1 ;;
            *)
              local bridge=0
              for a in "${argv[@]:1}"; do case "$a" in */vm_browser_bridge.py|vm_browser_bridge.py) bridge=1 ;; esac; done
              [ "$bridge" = 1 ] || return 1 ;;
          esac
          for ((i = 1; i < ${#argv[@]} - 1; i++)); do
            [ "${argv[i]}" = --socket ] && [[ "${argv[i+1]}" =~ ^"$path"/browser-[0-9]+\.sock$ ]] && return 0
          done ;;
        ssh)
          for ((i = 1; i < ${#argv[@]} - 1; i++)); do
            [ "${argv[i]}" = -R ] && [[ "${argv[i+1]}" =~ ^127\.0\.0\.1:[0-9]+:"$path"/browser-[0-9]+\.sock$ ]] && return 0
          done ;;
      esac ;;
  esac
  return 1
}

# siloai_vm_qemu_live <regfile> — the recorded QEMU is running and still boots this session's overlay.
# WARN: status 2 (from siloai_vm_pid_is) is a process that could not be inspected, never a dead session.
siloai_vm_qemu_live() {
  local o; o="$(siloai_reg_get "$1" overlay)"
  case "$o" in /*) ;; *) return 1 ;; esac
  siloai_vm_pid_is "$(siloai_reg_get "$1" qemu_pid)" qemu "$o"
}

# siloai_vm_session_dir <regfile> — the per-launch directory holding the overlay (empty when unusable).
siloai_vm_session_dir() {
  local o d; o="$(siloai_reg_get "$1" overlay)"
  case "$o" in /*) ;; *) return 0 ;; esac
  d="$(dirname "$o")"
  case "$d" in /|.) return 0 ;; esac
  printf '%s\n' "$d"
}

# siloai_reg_live_files — emit (stdout, one per line) each registry file whose QEMU is still alive.
# The single iterator that ls/stop/GC all share (was duplicated 4x).
siloai_reg_live_files() {
  local f
  for f in "$(siloai_vm_regdir)"/*.json; do
    [ -e "$f" ] || continue
    siloai_vm_qemu_live "$f" && printf '%s\n' "$f"
  done
  return 0
}

# siloai_vm_write <regfile> <json> — persist a registry entry (under the lock).
_siloai_vm_write_impl() { printf '%s\n' "$2" > "$1"; }
siloai_vm_write() { siloai_reg_locked _siloai_vm_write_impl "$1" "$2"; }

# siloai_vm_kill_helpers <regfile> — stop the session's helper processes (the project-home virtiofsd and the
# browser bridges, ticket-129) recorded in helper_pids.
# WARN: a pid is signalled only while siloai_vm_pid_is still identifies it as one of this session's helpers.
siloai_vm_kill_helpers() {
  local f="$1" dir pid
  dir="$(siloai_vm_session_dir "$f")"
  [ -n "$dir" ] || return 0
  for pid in $(siloai_reg_get "$f" helper_pids); do
    siloai_vm_pid_is "$pid" helper "$dir" && { kill "$pid" 2>/dev/null || true; }
  done
  return 0
}

# siloai_vm_drop_session <regfile> — stop virtiofsd and the helpers, then remove the overlay, the host copy of
# the secret env file and the registry entry. The caller has already dealt with QEMU.
siloai_vm_drop_session() {
  local f="$1" dir vf o
  dir="$(siloai_vm_session_dir "$f")"; vf="$(siloai_reg_get "$f" vfsd_pid)"; o="$(siloai_reg_get "$f" overlay)"
  if [ -n "$dir" ]; then
    siloai_vm_pid_is "$vf" virtiofsd "$dir" && { kill "$vf" 2>/dev/null || true; }
    siloai_vm_kill_helpers "$f"
    rm -f "$o" "$dir/vmenv" 2>/dev/null || true
  fi
  rm -f "$f"
}

siloai_vm_await_exit() {
  local f="$1" n=$(( $2 * 10 )) rc
  while :; do
    rc=0; siloai_vm_qemu_live "$f" || rc=$?
    [ "$rc" = 1 ] && return 0
    [ "$n" -gt 0 ] || return 1
    n=$((n - 1)); sleep 0.1
  done
}

# WARN: after a guest poweroff the session is dropped only once its QEMU is confirmed gone (stopping the verified
# QEMU after SILOAI_VM_POWEROFF_WAIT seconds); while it runs, the registry entry is the only record that lets
# `silo stop` end it, so a failure keeps the entry and the overlay.
siloai_vm_end_session() {
  local f="$1" grace="${2:-${SILOAI_VM_POWEROFF_WAIT:-30}}"
  if ! siloai_vm_await_exit "$f" "$grace"; then
    siloai_vm_qemu_live "$f" && { kill "$(siloai_reg_get "$f" qemu_pid)" 2>/dev/null || true; }
    if ! siloai_vm_await_exit "$f" 10; then
      echo "silo-vm: the QEMU of vm:$(basename "$f" .json | cut -c1-8) still runs or cannot be inspected; its overlay and registry entry are kept (silo stop vm:$(basename "$f" .json | cut -c1-8))" >&2
      return 1
    fi
  fi
  siloai_reg_locked siloai_vm_drop_session "$f"
}

# siloai_vm_stop_file <regfile> — hard-stop a VM from its registry file: kill qemu, virtiofsd and the helpers,
# drop the overlay + the registry entry (under the lock). Prints `stopped vm:<key8>`.
# WARN: a QEMU that cannot be inspected, or still runs SILOAI_VM_STOP_WAIT seconds after the signal, keeps its entry.
_siloai_vm_stop_impl() {
  local f="$1" rc=0 key
  key="$(basename "$f" .json | cut -c1-8)"
  siloai_vm_qemu_live "$f" || rc=$?
  [ "$rc" != 0 ] || kill "$(siloai_reg_get "$f" qemu_pid)" 2>/dev/null || true
  if [ "$rc" = 2 ] || { [ "$rc" = 0 ] && ! siloai_vm_await_exit "$f" "${SILOAI_VM_STOP_WAIT:-10}"; }; then
    echo "silo: the QEMU of vm:$key still runs or cannot be inspected; its registry entry is kept" >&2
    return 1
  fi
  siloai_vm_drop_session "$f"
  echo "stopped vm:$key"
}
siloai_vm_stop_file() { siloai_reg_locked _siloai_vm_stop_impl "$1"; }

# siloai_vm_gc — reap dead sessions (under the lock):
#   1) registry entries whose qemu is dead -> drop the json + overlay (+ orphan virtiofsd);
#   2) ORPHAN qemu (overlay under /tmp/siloai-vm.*) running but in NO registry and older than
#      ${SILOAI_VM_ORPHAN_AGE:-180}s — a boot that died after launch but before the registry write.
#      The age guard leaves a VM still booting in another session alone.
# WARN: a registry entry whose recorded QEMU runs but cannot be inspected (siloai_vm_pid_is status 2) is kept, and
# its pid is never treated as an orphan; a candidate that exits between pgrep and ps is skipped, not fatal.
_siloai_vm_gc_impl() {
  local f p known=" " pid args otmp age thr="${SILOAI_VM_ORPHAN_AGE:-180}" d hp rc
  d="$(siloai_vm_regdir)"
  for f in "$d"/*.json; do [ -e "$f" ] || continue
    rc=0; siloai_vm_qemu_live "$f" || rc=$?
    case "$rc" in
      1) siloai_vm_drop_session "$f" ;;
      *) p="$(siloai_reg_get "$f" qemu_pid)"; known+="$p " ;;
    esac
  done
  for pid in $(pgrep -f '/tmp/siloai-vm\.[^ ]*/overlay\.qcow2' 2>/dev/null || true); do
    case "$known" in *" $pid "*) continue ;; esac
    age="$(ps -p "$pid" -o etimes= 2>/dev/null)" || continue
    age="${age//[[:space:]]/}"
    case "$age" in ""|*[!0-9]*) continue ;; esac
    [ "$age" -lt "$thr" ] && continue
    args="$(ps -p "$pid" -o args= 2>/dev/null)" || continue
    otmp="$(printf '%s' "$args" | grep -oE '/tmp/siloai-vm\.[^/ ]+' | sed -n '1p')" || true
    # WARN: pgrep -f also matches any process that merely names the overlay (a viewer, a backup).
    { [ -n "$otmp" ] && siloai_vm_pid_is "$pid" qemu "$otmp/overlay.qcow2"; } || continue
    kill "$pid" 2>/dev/null || true
    # WARN: pgrep -f only nominates candidates; each is signalled only once siloai_vm_pid_is names it a helper.
    for hp in $(pgrep -f "$otmp/" 2>/dev/null || true); do
      siloai_vm_pid_is "$hp" helper "$otmp" && { kill "$hp" 2>/dev/null || true; }
    done
    rm -rf "$otmp" 2>/dev/null || true
  done
}
siloai_vm_gc() { siloai_reg_locked _siloai_vm_gc_impl; }
