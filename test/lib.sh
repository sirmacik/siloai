#!/usr/bin/env bash
# lib.sh — shared helpers + counters for the siloai test suite.
# Sourced by test.sh; the phase files (NN-*.sh) are sourced after this.
set -uo pipefail
T_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$T_HERE/.." && pwd)"            # src/siloai
# shellcheck source=../lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=../lib/agents.sh
. "$REPO/lib/agents.sh"
# shellcheck source=../lib/vm-registry.sh
. "$REPO/lib/vm-registry.sh"
set +e                                       # a failing assert must NOT abort the run

# colors (only on a TTY)
if [ -t 1 ]; then C_G=$'\033[32m'; C_R=$'\033[31m'; C_Y=$'\033[33m'; C_0=$'\033[0m'; else C_G=; C_R=; C_Y=; C_0=; fi

# counters + reporting. WARN: T_COUNTS is read once and unset, so a test process started by this one
# (a nested suite) prints its own summary instead of overwriting the parent job's counters.
T_COUNTS_OUT="${T_COUNTS:-}"; unset T_COUNTS
T_PASS=0; T_FAIL=0; T_SKIP=0; T_FAILED=()
ok()   { T_PASS=$((T_PASS+1)); printf '  %s✓%s %s\n' "$C_G" "$C_0" "$1"; }
fail() { T_FAIL=$((T_FAIL+1)); T_FAILED+=("$1"); printf '  %s✗%s %s%s\n' "$C_R" "$C_0" "$1" "${2:+: $2}"; }
skip() { T_SKIP=$((T_SKIP+1)); printf '  %s–%s %s%s\n' "$C_Y" "$C_0" "$1" "${2:+ (skipped: $2)}"; }

# assert <name> <cmd...>          — pass iff cmd exits 0
assert() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else fail "$n"; fi; }
# assert_eq <name> <expected> <actual>
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected '$2' got '$3'"; fi; }
# assert_contains / assert_absent <name> <haystack> <needle>
assert_contains() { case "$2" in *"$3"*) ok "$1";; *) fail "$1" "missing '$3'";; esac; }
assert_absent()   { case "$2" in *"$3"*) fail "$1" "found '$3'";; *) ok "$1";; esac; }

# gating
have_image() { podman image inspect "$1" >/dev/null 2>&1; }

# t_nix_absent <image> — adr-012 (ticket-147): the image has no Nix binary, devShell wrapper, /etc/nix or /nix.
# WHY: freshness comes from the io.siloai.no-nix build label, never from the Nix artifacts, so a retained
# artifact always fails. Only SILOAI_TEST_ALLOW_STALE_IMAGES=1 skips an image built before the label existed.
t_nix_absent() {
  local img="$1" label found
  label="$(podman image inspect --format '{{index .Config.Labels "io.siloai.no-nix"}}' "$img" 2>/dev/null)"
  if [ "$label" != adr-012 ] && [ "${SILOAI_TEST_ALLOW_STALE_IMAGES:-0}" = 1 ]; then
    skip "$img: no in-container Nix" "no io.siloai.no-nix label (built before adr-012) and SILOAI_TEST_ALLOW_STALE_IMAGES=1"
    return 0
  fi
  found="$(podman run --rm --network none --entrypoint sh "$img" -c '
    for c in nix nix-store nix-env nix-daemon nix-build nix-shell; do command -v "$c" 2>/dev/null; done
    for p in /opt/siloai/bin/silo-nix-env /etc/nix /nix; do [ -e "$p" ] && echo "$p"; done
    true' 2>&1 | tr "\n" " " | sed "s/ $//")"
  assert_eq "$img: no Nix binary, wrapper, /etc/nix or /nix (adr-012)" "" "$found"
  if [ "$label" = adr-012 ]; then ok "$img: io.siloai.no-nix=adr-012 label"
  else fail "$img: io.siloai.no-nix=adr-012 label" \
    "missing: rebuild the image, or set SILOAI_TEST_ALLOW_STALE_IMAGES=1 to skip images built before adr-012"; fi
}
have_cmd()   { command -v "$1" >/dev/null 2>&1; }

siloai_test_artifact_path() {
  local kind="$1" image="$2" arch="$3" out="${4:-${SILOAI_DIST:-$REPO/dist}}" name
  name="${image%:*}"
  name="${name##*/}"
  case "$kind" in
    rootfs)   printf '%s/rootfs-%s.tar.gz\n' "$out" "$arch" ;;
    meta)     printf '%s/rootfs-%s.tar.gz.meta\n' "$out" "$arch" ;;
    qcow2)    printf '%s/%s-%s.qcow2\n' "$out" "$name" "$arch" ;;
    bootable) printf '%s/%s-bootable-%s.qcow2\n' "$out" "$name" "$arch" ;;
    *) return 2 ;;
  esac
}

# temp tracking + cleanup
T_TMP=()
t_cleanup() { local f; for f in ${T_TMP[@]+"${T_TMP[@]}"}; do rm -rf "$f"; done; }
trap t_cleanup EXIT

# hermetic config: the suite must NEVER read the caller's real ~/.config/siloai/config.toml (which
# may set layer/image/distro/…). Default SILOAI_CONFIG to an empty temp file so siloai_* see only
# built-in defaults; mk_cfg overrides per-test, clr_cfg restores THIS empty file (not the user's).
T_EMPTY_CFG="$(mktemp)"; T_TMP+=("$T_EMPTY_CFG"); export SILOAI_CONFIG="$T_EMPTY_CFG"
# A real .silo/silo.yaml above the checkout would switch every runner check to the project
# profile; pin legacy here. 35-project-home.sh unsets it to exercise discovery.
export SILOAI_DATA_PROFILE="${SILOAI_DATA_PROFILE:-legacy}"
# A caller's variant selection would make every legacy runner check fail closed.
unset SILOAI_VARIANT SILOAI_HOME_AGENT

# mk_cfg  — read a TOML config from stdin into a temp file, point SILOAI_CONFIG at it
mk_cfg()  { local f; f="$(mktemp)"; cat > "$f"; T_TMP+=("$f"); export SILOAI_CONFIG="$f"; }
clr_cfg() { export SILOAI_CONFIG="$T_EMPTY_CFG"; }

# dryrun convenience (no podman/qemu)
dr_run()  { SILOAI_DRYRUN=1 "$REPO/run.sh"     "$@" 2>&1; }   # full podman argv (%q)
dr_vm()   { SILOAI_DRYRUN=1 "$REPO/silo-vm.sh" "$@" 2>&1; }   # "silo-vm: …" summary
dr_silo() { SILOAI_DRYRUN=1 "$REPO/silo"       "$@" 2>&1; }   # "<run.sh|silo-vm.sh> <agent> …"

# vm_boot_run <golden.qcow2> <remote-script> [arch]
# Boot a throwaway VM (overlay on golden, inject ssh key, -cpu host), run the
# script over ssh, tear down. Prints the script's stdout; returns nonzero if the
# VM never came up. Mirrors silo-vm.sh's proven sequence.
vm_boot_run() {
  local golden="$1" script="$2" arch="${3:-$(siloai_arch)}" tmp ovl key pub port qpid="" i ok=0 out=""
  [ "$arch" = amd64 ] && [ "$arch" = "$(siloai_arch)" ] || return 2
  tmp="$(mktemp -d /tmp/siloai-test-vm.XXXXXX)"; T_TMP+=("$tmp"); ovl="$tmp/ovl.qcow2"
  qemu-img create -q -f qcow2 -b "$golden" -F qcow2 "$ovl" 2>/dev/null || return 1
  key=""; for k in id_ed25519 id_rsa; do [ -f "$HOME/.ssh/$k" ] && { key="$HOME/.ssh/$k"; break; }; done
  if [ -z "$key" ]; then ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"; key="$tmp/key"; fi
  pub="$key.pub"; [ -f "$pub" ] || { ssh-keygen -y -f "$key" > "$tmp/key.pub"; pub="$tmp/key.pub"; }
  virt-customize -a "$ovl" --ssh-inject "dev:file:$pub" --run-command 'chown -R dev:dev /home/dev' >/dev/null 2>&1 || return 1
  port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
  qemu-system-x86_64 -accel kvm -cpu host -m "${SILOAI_VM_MEM:-8192}" -smp "${SILOAI_VM_CPUS:-2}" \
    -drive "file=$ovl,format=qcow2,if=virtio" \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 \
    -nographic -serial "file:$tmp/console.log" >/dev/null 2>&1 &
  qpid=$!
  local sshopt=(-i "$key" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o LogLevel=ERROR)
  for i in $(seq 1 90); do
    kill -0 "$qpid" 2>/dev/null || break
    ssh "${sshopt[@]}" dev@127.0.0.1 true 2>/dev/null && { ok=1; break; }; sleep 2
  done
  [ "$ok" = 1 ] && out="$(ssh "${sshopt[@]}" dev@127.0.0.1 "$script" 2>/dev/null)"
  kill "$qpid" 2>/dev/null || true
  printf '%s' "$out"
  [ "$ok" = 1 ]
}

# fake_runtime <path> [sh body] — an executable /bin/sh stub (a podman, docker or other tool on a test
# PATH) running <sh body>, which defaults to `exit 0`. Its parent directory is created.
fake_runtime() {
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\n%s\n' "${2:-exit 0}" > "$1" && chmod +x "$1"
}
# fake_uname <dir> <option> <output> — <dir>/uname prints <output> for `uname <option>` and runs the
# real uname otherwise, so a dry run on a test PATH sees another OS (-s) or architecture (-m).
fake_uname() {
  fake_runtime "$1/uname" "[ \"\${1:-}\" = $2 ] && { echo $3; exit 0; }
exec $(command -v uname) \"\$@\""
}

# Parallel jobs. t_job <name> <command...> runs a shell command (a sourced phase) in the background, in a
# subshell with its own counters and its own T_TMP, so its temp files are removed when the job ends and
# never while a sibling still uses a shared one. t_job_proc <name> <command...> runs a separate test
# process that sources this file; it hands its counters back through T_COUNTS (see t_summary).
# t_jobs_wait prints each job's output in start order and adds its counters; a job that ends without
# counters counts as one failure.
# WARN: one array per field, so a TMPDIR or a job name with spaces cannot shift the fields.
T_JOB_PIDS=(); T_JOB_DIRS=(); T_JOB_NAMES=()
t_counts_write() {
  { printf '%s %s %s\n' "$T_PASS" "$T_FAIL" "$T_SKIP"; [ "${#T_FAILED[@]}" = 0 ] || printf '%s\n' "${T_FAILED[@]}"; } >"$1"
}
t_job_dir() { T_JOB_D="$(mktemp -d "${TMPDIR:-/tmp}/siloai-test-job.XXXXXX")" && T_TMP+=("$T_JOB_D"); }
t_job_add() { T_JOB_PIDS+=("$1"); T_JOB_DIRS+=("$T_JOB_D"); T_JOB_NAMES+=("$2"); }
t_job() {
  local name="$1"; shift
  t_job_dir || { fail "job $name" "no job directory"; return; }
  (
    T_TMP=(); trap t_cleanup EXIT
    T_PASS=0; T_FAIL=0; T_SKIP=0; T_FAILED=()
    "$@"
    t_counts_write "$T_JOB_D/counts"
  ) >"$T_JOB_D/out" 2>&1 </dev/null &
  t_job_add "$!" "$name"
}
t_job_proc() {
  local name="$1"; shift
  t_job_dir || { fail "job $name" "no job directory"; return; }
  T_COUNTS="$T_JOB_D/counts" "$@" >"$T_JOB_D/out" 2>&1 </dev/null &
  t_job_add "$!" "$name"
}
t_jobs_wait() {
  local i d p f s line
  for i in ${T_JOB_PIDS[@]+"${!T_JOB_PIDS[@]}"}; do
    d="${T_JOB_DIRS[$i]}"
    wait "${T_JOB_PIDS[$i]}"
    cat "$d/out"
    if [ -s "$d/counts" ] && { read -r p f s; } <"$d/counts"; then
      T_PASS=$((T_PASS + p)); T_FAIL=$((T_FAIL + f)); T_SKIP=$((T_SKIP + s))
      while IFS= read -r line; do T_FAILED+=("$line"); done < <(tail -n +2 "$d/counts")
    else
      fail "job ${T_JOB_NAMES[$i]}" "ended without counters"
    fi
  done
  T_JOB_PIDS=(); T_JOB_DIRS=(); T_JOB_NAMES=()
}

# summary (call at the end; returns nonzero iff any failure). Under t_job with a separate process
# (T_COUNTS set when this file was sourced), it hands the counters to the parent instead of printing them.
t_summary() {
  if [ -n "$T_COUNTS_OUT" ]; then t_counts_write "$T_COUNTS_OUT"; [ "$T_FAIL" = 0 ]; return; fi
  printf '\n%d passed, %d failed, %d skipped\n' "$T_PASS" "$T_FAIL" "$T_SKIP"
  if [ "$T_FAIL" != 0 ]; then printf '%sfailed:%s %s\n' "$C_R" "$C_0" "${T_FAILED[*]}"; return 1; fi
  return 0
}
