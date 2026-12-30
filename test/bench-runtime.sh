#!/usr/bin/env bash
# bench-runtime.sh — container runtime startup split into launcher, ready and teardown (ticket-188).
# Companion of bench-startup.sh (which reports whole-launch totals). Not part of test.sh. Disposable trees under a
# new temporary directory only; scoped state goes to a temporary XDG_STATE_HOME; every container uses --rm or a
# unique name removed at the end.
#   bash test/bench-runtime.sh [samples]     default 20; SILO_TEST_IMAGE picks the image (default silo-silo:latest)
#   BENCH_RT_ONLY=stages|variants|session    run one section only
# Sections:
#   stages    the real launcher (run.sh) for the project and scoped profiles, through a recording runtime shim on PATH:
#             launcher = start .. last runtime call (the final exec), ready = that call .. first output line,
#             teardown = first output .. process exit incl. --rm. Piped stdio and a pty (script(1)) per profile.
#   variants  (Podman only) the dry-run argv of a scoped launch, interleaved by sample: crun/runc, network mode,
#             keep-id forms. A variant that fails is reported with its failure count, never dropped silently.
#   session   a replica of the persistent-session path (detached silo-session + `exec -it tmux attach`) on scoped mounts.
# Limits: the pty is script(1), not a user terminal; the session row replicates the persist argv on the scoped
# profile because run.sh never persists scoped/project launches and a real agent launch needs the user's home.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true
export LC_ALL=C
[ -n "${EPOCHREALTIME:-}" ] || { echo "bench-runtime: needs Bash >= 5.0 (EPOCHREALTIME)" >&2; exit 1; }
here_dir="$(dirname "${BASH_SOURCE[0]}")"
repo="$(cd "$here_dir/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$repo/lib/common.sh"
n="${1:-20}"
image="${SILO_TEST_IMAGE:-silo-silo:latest}"
only="${BENCH_RT_ONLY:-all}"
rt="$(siloai_runtime)"
rt_bin="$(command -v "$rt")" || { echo "bench-runtime: no $rt on PATH" >&2; exit 1; }
export SILOAI_RUNTIME="$rt"
command -v script >/dev/null || { echo "bench-runtime: needs script(1) for the pty rows" >&2; exit 1; }
root="$(mktemp -d "${TMPDIR:-/tmp}/silo-benchrt-XXXXXX")"
state="$root/state"; scoped="$root/scoped"; tree="$root/tree"; cfg="$root/config.toml"
suffix="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
sess="silobenchrt-$suffix"
token="RDY$suffix"
cleanup() {
  "$rt" rm -f "$sess" >/dev/null 2>&1 || true
  chmod -R u+w "$root" 2>/dev/null || true
  rm -rf "$root"
}
trap cleanup EXIT
mkdir -p "$state" "$scoped" "$tree/.silo" "$tree/w" "$root/bin"
: > "$cfg"; chmod 600 "$cfg"
printf 'version: 1\nname: benchrt-%s\nworkspace: cwd\n' "$suffix" > "$tree/.silo/silo.yaml"
chmod 600 "$tree/.silo/silo.yaml"
printf 'bench\n' > "$scoped/README"; printf 'bench\n' > "$tree/w/README"
# WHY: a recording shim names the final runtime exec of run.sh without touching run.sh; it forwards every call.
cat > "$root/bin/$rt" <<EOF
#!/usr/bin/env bash
echo "\$EPOCHREALTIME" > "$root/last-call"
exec "$rt_bin" "\$@"
EOF
chmod +x "$root/bin/$rt"

now() { now="${EPOCHREALTIME/,/.}"; }
stats() {
  sort -n "$1" | awk '{a[NR]=$1*1000} END {
    if (!NR) { print "- - - 0"; exit }
    m = (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2
    r = int(0.95 * NR); if (r < 0.95 * NR) r++
    printf "%.1f %.1f %.1f %d\n", m, a[r], a[1], NR }'
}
row() {
  local label="$1" f="$2" s
  if [ -s "$f" ]; then s="$(stats "$f")"; else s="- - - 0"; fi
  # shellcheck disable=SC2086
  printf '%-34s %8s %8s %8s %4s\n' "$label" $s
}
hdr() { printf '\n%s\n%-34s %8s %8s %8s %4s\n' "$1" "interval (ms)" p50 p95 min n; }

# WHY: reads one character at a time so the token is found in a pty stream that has no line endings.
read_until() {
  local tok="$1" buf="" c
  while IFS= read -r -N1 -t 20 c; do
    buf+="$c"
    [ "${#buf}" -le 4096 ] || buf="${buf: -1024}"
    if [[ "$buf" == *"$tok"* ]]; then now; cat >/dev/null; return 0; fi
  done
  return 1
}

timed_stream() {
  local pre="$1" line r e s
  shift
  now; s="$now"
  { IFS= read -r line || true; now; r="$now"; cat >/dev/null; now; e="$now"; } < <("$@" </dev/null 2>/dev/null)
  [ "${line%$'\r'}" = R ] || return 1
  awk -v s="$s" -v r="$r" -v e="$e" -v p="$pre" -v root="$root" 'BEGIN {
    printf "%.6f\n", r - s >> (root "/" p ".ready"); printf "%.6f\n", e - r >> (root "/" p ".down"); printf "%.6f\n", e - s >> (root "/" p ".total") }'
}

stage_run() {
  local label="$1" dir="$2" pty="$3" s r e line last
  shift 3
  local cmd=( env -u SILOAI_DATA_PROFILE PATH="$root/bin:$PATH" SILOAI_IMAGE="$image" XDG_STATE_HOME="$state" "$@"
    "$repo/run.sh" bash -c 'echo R' )
  rm -f "$root/last-call"
  now; s="$now"
  if [ "$pty" = 1 ]; then
    # WHY: stderr is dropped inside the pty command, so launcher notices never reach the pty stream before R.
    { IFS= read -r line || true; now; r="$now"; cat >/dev/null; now; e="$now"; } \
      < <(cd "$dir" && script -qefc "$(printf '%q ' "${cmd[@]}") 2>/dev/null" /dev/null 2>/dev/null </dev/null)
  else
    { IFS= read -r line || true; now; r="$now"; cat >/dev/null; now; e="$now"; } < <(cd "$dir" && "${cmd[@]}" 2>/dev/null </dev/null)
  fi
  [ "${line%$'\r'}" = R ] || { echo "bench-runtime: $label: launch did not print R" >&2; return 1; }
  last="$(<"$root/last-call")"; last="${last/,/.}"
  awk -v s="$s" -v l="$last" -v r="$r" -v e="$e" -v p="$label" -v root="$root" 'BEGIN {
    printf "%.6f\n", l - s >> (root "/" p ".launcher"); printf "%.6f\n", r - l >> (root "/" p ".ready")
    printf "%.6f\n", e - r >> (root "/" p ".down"); printf "%.6f\n", e - s >> (root "/" p ".total") }'
}

echo "bench-runtime: runtime $rt ($("$rt" --version 2>&1 | sed -n 1p)), image $image, $n samples, load $(cut -d' ' -f1-3 /proc/loadavg)" >&2
oci="$("$rt" info --format '{{.Host.OCIRuntime.Name}} {{.Host.OCIRuntime.Version}} {{.Host.NetworkBackend}}' 2>/dev/null | sed -n 1p || true)"
echo "bench-runtime: oci runtime/network backend: ${oci:-unknown}; runc: $(command -v runc || echo absent); pasta: $(command -v pasta || echo absent); slirp4netns: $(command -v slirp4netns || echo absent)" >&2
# WHY: on Podman hosts `docker` is usually the Podman emulation; never report Docker numbers from it.
if command -v docker >/dev/null; then
  dk="$(docker --version 2>&1 || true) $(docker info 2>&1 || true)"
  if [[ "${dk,,}" == *podman* || "${dk,,}" == *"cannot connect"* || "${dk,,}" == *"error during connect"* ]]; then
    echo "bench-runtime: docker: resolves to Podman or has no daemon; no Docker numbers are reported" >&2
  else
    echo "bench-runtime: docker: real daemon found; run with SILOAI_RUNTIME=docker for Docker rows (variants are Podman only)" >&2
  fi
else
  echo "bench-runtime: docker: absent" >&2
fi

# WARN: a dry run plans without creating the scoped state home, so one real launch of each profile comes first.
stage_run warm-project "$tree/w" 0 SILOAI_CONFIG="$cfg" || true
stage_run warm-scoped "$scoped" 0 SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$cfg" || true
rm -f "$root"/warm-*
if [ "$only" = all ] || [ "$only" = stages ]; then
  for ((i = 0; i < n; i++)); do
    stage_run project-pipe "$tree/w" 0 SILOAI_CONFIG="$cfg" || true
    stage_run scoped-pipe "$scoped" 0 SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$cfg" || true
    stage_run project-pty "$tree/w" 1 SILOAI_CONFIG="$cfg" || true
    stage_run scoped-pty "$scoped" 1 SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$cfg" || true
  done
  hdr "stages (run.sh; launcher = start to final runtime exec, ready = exec to first output, teardown = first output to exit+rm)"
  for p in project-pipe scoped-pipe project-pty scoped-pty; do
    for k in launcher ready down total; do
      lbl="$k"; [ "$k" != down ] || lbl=teardown
      row "$p $lbl" "$root/$p.$k"
    done
  done
fi

# WHY: stdin is /dev/null so the planned argv does not depend on whether this script has a tty (-i, not -it).
plan() { (cd "$scoped" && env -u SILOAI_DATA_PROFILE SILOAI_DRYRUN=1 SILOAI_IMAGE="$image" XDG_STATE_HOME="$state" \
  SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$cfg" "$repo/run.sh" "$@" 2>/dev/null </dev/null); }

if [ "$only" = all ] || [ "$only" = variants ]; then
  if [ "$rt" != podman ]; then
    echo "bench-runtime: variants need Podman (global --runtime, --userns=keep-id); section skipped for $rt" >&2
  else
    line="$(plan bash -c 'echo R')"
    eval "base=( $line )"
    names=(); v_argv=()
    # WHY: Podman takes --runtime as a global flag, so "global" args go right after the binary; "post" args go after `run`.
    add_variant() {
      local name="$1" where="$2" userns="$3" a out=()
      shift 3
      for a in "${base[@]}"; do
        if [ "${#out[@]}" = 0 ]; then
          out+=( "$a" )
          if [ "$where" = global ]; then out+=( "$@" ); fi
          continue
        fi
        case "$a" in
          --userns=keep-id*)
            case "$userns" in keep) out+=( "$a" ) ;; plain) out+=( --userns=keep-id ) ;; esac
            continue ;;
        esac
        out+=( "$a" )
        if [ "$a" = run ] && [ "$where" = post ]; then out+=( "$@" ); fi
      done
      names+=( "$name" )
      v_argv+=( "$(printf '%q ' "${out[@]}")" )
    }
    add_variant base post keep
    add_variant crun-explicit global keep --runtime crun
    if command -v runc >/dev/null; then add_variant runc global keep --runtime runc; else echo "bench-runtime: runc absent; runc row not measured" >&2; fi
    add_variant net-none post keep --network=none
    if command -v pasta >/dev/null; then add_variant net-pasta post keep --network=pasta; fi
    if command -v slirp4netns >/dev/null; then add_variant net-slirp4netns post keep --network=slirp4netns; fi
    add_variant keep-id-plain post plain
    add_variant no-userns-flag post none
    fails=(); for nm in "${names[@]}"; do fails+=( 0 ); done
    for ((r = -1; r < n; r++)); do
      for ((k = 0; k < ${#names[@]}; k++)); do
        eval "argv=( ${v_argv[$k]} )"
        if [ "$r" -lt 0 ]; then
          timed_stream "warm-${names[k]}" "${argv[@]}" || echo "bench-runtime: variant ${names[k]} failed warm-up" >&2
        else
          timed_stream "var-${names[k]}" "${argv[@]}" || fails[k]=$(( fails[k] + 1 ))
        fi
      done
    done
    hdr "variants (scoped argv, direct runtime call; ready = exec to first output, teardown = first output to exit+rm)"
    for ((k = 0; k < ${#names[@]}; k++)); do
      nm="${names[k]}"
      for m in ready down total; do
        lbl="$m"; [ "$m" != down ] || lbl=teardown
        row "$nm $lbl" "$root/var-$nm.$m"
      done
      [ "${fails[k]}" = 0 ] || echo "bench-runtime: variant $nm: ${fails[k]} of $n samples FAILED" >&2
    done
  fi
fi

if [ "$only" = all ] || [ "$only" = session ]; then
  line="$(plan bash -c 'echo R')"
  eval "base=( $line )"
  # WARN: -d --name replace -i only; every other isolation flag of the planned scoped argv is kept as planned.
  sargv=(); have_i=0
  for a in "${base[@]}"; do
    if [ "$a" = "$image" ]; then break; fi
    if [ "$a" = -i ]; then sargv+=( -d --name "$sess" ); have_i=1; continue; fi
    sargv+=( "$a" )
  done
  if [ "$have_i" != 1 ]; then echo "bench-runtime: planned argv has no -i; session section skipped" >&2; exit 1; fi
  sargv+=( -v "$repo/rootfs/opt/siloai/bin/silo-session:/opt/siloai/bin/silo-session:ro" "$image"
    /opt/siloai/bin/silo-session bash -c "echo $token; sleep 3" )
  for ((i = -1; i < n; i++)); do
    "$rt" rm -f "$sess" >/dev/null 2>&1 || true
    now; s="$now"
    "${sargv[@]}" >/dev/null 2>"$root/err" || { echo "bench-runtime: session start failed:" >&2; cat "$root/err" >&2; exit 1; }
    now; c="$now"
    # WARN: silo-session creates tmux session main after the container starts; attach is timed only once it exists.
    for ((w = 0; w < 200; w++)); do
      if "$rt" exec "$sess" tmux has-session -t main 2>/dev/null; then break; fi
      sleep 0.05
    done
    now; a0="$now"
    read_until "$token" \
      < <(script -qefc "stty rows 24 cols 80; $(printf '%q ' "$rt" exec -it "$sess" tmux attach -t main)" /dev/null 2>/dev/null </dev/null) \
      || { echo "bench-runtime: session attach never showed the token" >&2; exit 1; }
    r="$now"
    now; d="$now"
    for ((w = 0; w < 1500; w++)); do
      if ! "$rt" container inspect "$sess" >/dev/null 2>&1; then break; fi
      sleep 0.02
    done
    now; g="$now"
    if [ "$w" -ge 1500 ]; then echo "bench-runtime: session container not reaped within 30 s" >&2; exit 1; fi
    [ "$i" -ge 0 ] || continue
    awk -v s="$s" -v c="$c" -v a0="$a0" -v r="$r" -v d="$d" -v g="$g" -v root="$root" 'BEGIN {
      printf "%.6f\n", c - s >> (root "/ses.create"); printf "%.6f\n", r - a0 >> (root "/ses.attach")
      printf "%.6f\n", g - d >> (root "/ses.reap") }'
  done
  hdr "session replica (scoped mounts; create = detached run returns, attach = exec -it tmux attach to first output, reap = attach end to container gone)"
  row "session create (run -d)" "$root/ses.create"
  row "session first output (attach)" "$root/ses.attach"
  row "session reap after exit" "$root/ses.reap"
fi
