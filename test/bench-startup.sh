#!/usr/bin/env bash
# bench-startup.sh — warm launch timings of disposable trees (ticket-136; Nix rows removed by adr-012; scoped
# row, portable timer, runtime selection and helper row added by ticket-173 for the Go Phase 0 gate).
# Not part of test.sh. It uses disposable fixture trees under a new temporary directory, never a user tree,
# home or a copy of one; scoped state goes to a temporary XDG_STATE_HOME; all of it is removed at the end.
#   bash test/bench-startup.sh [runs]        SILO_TEST_IMAGE picks the image (default silo-silo:latest)
#   SILOAI_RUNTIME=docker bash test/bench-startup.sh   the runtime (siloai_runtime: SILOAI_RUNTIME, else
#                                            [defaults] container_runtime, else podman, then docker)
#   BENCH_NONGIT_MB=300 bash test/bench-startup.sh   a non-Git project workspace (workspace: cwd) with a
#                                            synthetic data file of that size, as in a large data tree
#   BENCH_BROWSER=1 bash test/bench-startup.sh   browser: true; builds the tree's sidecar image (silo browser
#                                            build), adds a `probe` row without the readiness stamp, removes it all
# Rows: project (a warm launch of a .silo/ project tree), scoped (a warm launch of a plain directory without
# .silo/, scoped data profile, empty config), probe (BENCH_BROWSER=1: a project launch that re-probes the sidecar), helpers
# (the two scoped-profile host helpers, siloai_core data_policy --check-inputs and siloai_core state_store prepare, run
# directly with the argv of a default-config scoped launch, no runtime involved).
# Timing uses Bash's $EPOCHREALTIME (Bash >= 5.0), else perl Time::HiRes (Bash 4), never GNU `date +%N`.
set -euo pipefail
# WHY: inherit_errexit exists from Bash 4.4; Bash 4.0-4.3 must reach the perl timer instead of exiting here.
shopt -s inherit_errexit 2>/dev/null || true
export LC_ALL=C
here_dir="$(dirname "${BASH_SOURCE[0]}")"
repo="$(cd "$here_dir/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$repo/lib/common.sh"
HERE="$repo"
. "$HERE/lib/launch.sh"
runs="${1:-5}"
image="${SILO_TEST_IMAGE:-silo-silo:latest}"
rt="$(siloai_runtime)"
# WHY: every launch of this run must use the runtime measured here, whatever a later config lookup says.
export SILOAI_RUNTIME="$rt"
root="$(mktemp -d "${TMPDIR:-/tmp}/silo-bench-XXXXXX")"
tree="$root/tree"
scoped="$root/scoped"
state="$root/state"
scoped_config="$root/config.toml"
# WHY: a project name of its own per invocation, so the sidecar and its image of this run never share a name
# with another tree or a concurrent benchmark.
suffix="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
project="silobench-$suffix"
browser_image=""; browser_image_id=""
cleanup() {
  if [ "${BENCH_BROWSER:-0}" = 1 ] && [ -d "$tree/w" ]; then
    (cd "$tree/w" && env -u SILOAI_DATA_PROFILE "$repo/silo" browser down --volume >/dev/null 2>&1) || true
    # WARN: only the image this invocation built (by ID, and only while the tag still names it).
    if [ -n "$browser_image_id" ]; then
      local current
      current="$("$rt" image inspect --format '{{.Id}}' "$browser_image" 2>/dev/null)" || current=""
      [ "$current" != "$browser_image_id" ] || "$rt" rmi "$browser_image" >/dev/null 2>&1 || true
    fi
  fi
  # WARN: scoped state homes can hold read-only directories; make them writable so rm -rf removes everything.
  chmod -R u+w "$root" 2>/dev/null || true
  rm -rf "$root"
}
trap cleanup EXIT

# now — sets `now` to the wall clock in seconds with microseconds ("1797545635.786703").
if [ -n "${EPOCHREALTIME:-}" ]; then
  now() { now="${EPOCHREALTIME/,/.}"; }
else
  command -v perl >/dev/null || { echo "bench: Bash < 5.0 needs perl (Time::HiRes) for the timer" >&2; exit 1; }
  now() { now="$(perl -MTime::HiRes=time -e 'printf "%.6f\n", time')"; }
fi

mkdir -p "$tree/.silo" "$tree/w" "$scoped" "$state"
# WHY: scoped launches refuse raw runtime arguments ([podman].args), so the scoped and helpers rows measure a
# default-config launch with an empty config of their own; the project row keeps the user's config.
: > "$scoped_config"; chmod 600 "$scoped_config"
nongit_mb="${BENCH_NONGIT_MB:-0}"
browser=false; [ "${BENCH_BROWSER:-0}" != 1 ] || browser=true
printf 'version: 1\nname: %s\nworkspace: cwd\nbrowser: %s\n' "$project" "$browser" > "$tree/.silo/silo.yaml"
chmod 600 "$tree/.silo/silo.yaml"
printf 'bench\n' > "$tree/w/README"
printf 'bench\n' > "$scoped/README"
if [ "$nongit_mb" -gt 0 ]; then
  mkdir -p "$tree/w/data"
  head -c "$((nongit_mb * 1024 * 1024))" /dev/urandom > "$tree/w/data/blob.bin"
else
  git -c init.defaultBranch=main -C "$tree/w" init -q
  git -C "$tree/w" add README
  git -c user.name=bench -c user.email=bench@example.invalid -C "$tree/w" commit -qm init
fi

# launch <dir> [VAR=value...] — one launch of a plain command from <dir>
launch() {
  local dir="$1"; shift
  (cd "$dir" && env -u SILOAI_DATA_PROFILE SILOAI_IMAGE="$image" XDG_STATE_HOME="$state" "$@" \
    "$repo/run.sh" bash -c true </dev/null >/dev/null 2>"$root/err")
}
# record <label> <start> — appends the time since <start> to the label's row
record() {
  now
  awk -v l="$1" -v s="$2" -v e="$now" 'BEGIN { printf "%s %.3f\n", l, e - s }' >> "$root/times"
}
# timed <label> <dir> [VAR=value...] — one launch; aborts the benchmark on a failed launch
timed() {
  local label="$1" start
  shift
  now; start="$now"
  if ! launch "$@"; then
    echo "bench: $label failed:" >&2; cat "$root/err" >&2; exit 1
  fi
  record "$label" "$start"
}
helper_policy() {
  (cd "$scoped" && siloai_core data_policy --check-inputs --home "$HOME" --project "$PWD" \
    --agent shell --identity default --env-names "" --gh false --required "" --state-root "$state/siloai/scopes" \
    --runtime "$rt" --harden false --network open --image "$image" --config "$scoped_config" 2>"$root/err") \
    || { echo "bench: helpers: data policy failed:" >&2; cat "$root/err" >&2; exit 1; }
}
helpers() {
  local start
  now; start="$now"
  helper_policy >/dev/null
  siloai_core state_store prepare --home "$helper_home" --config "$helper_config" --runtime "$rt" >/dev/null 2>"$root/err" \
    || { echo "bench: helpers: state preparation failed:" >&2; cat "$root/err" >&2; exit 1; }
  record helpers "$start"
}
median() { grep "^$1 " "$root/times" | cut -d' ' -f2 | sort -n | awk '{a[NR]=$1} END {print (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2}'; }

command -v jq >/dev/null || { echo "bench: needs jq" >&2; exit 1; }
echo "bench: runtime $rt, image $image" >&2
if [ "$browser" = true ]; then
  echo "bench: building the disposable tree's browser sidecar image" >&2
  (cd "$tree/w" && env -u SILOAI_DATA_PROFILE "$repo/silo" browser init >/dev/null)
  browser_image="localhost/silo-browser/$project-$(printf '%s' "$tree" | sha256sum | cut -c1-10):latest"
  if "$rt" image inspect "$browser_image" >/dev/null 2>&1; then echo "bench: $browser_image already exists; not touching it" >&2; exit 1; fi
  (cd "$tree/w" && env -u SILOAI_DATA_PROFILE "$repo/silo" browser build >/dev/null 2>"$root/err") \
    || { echo "bench: browser build failed:" >&2; cat "$root/err" >&2; exit 1; }
  browser_image_id="$("$rt" image inspect --format '{{.Id}}' "$browser_image")"
fi
echo "bench: one cold launch per tree to warm the image and the homes" >&2
timed cold "$tree/w"
timed cold "$scoped" SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$scoped_config"
for ((i = 0; i < runs; i++)); do timed project "$tree/w"; done
for ((i = 0; i < runs; i++)); do timed scoped "$scoped" SILOAI_DATA_PROFILE=scoped SILOAI_CONFIG="$scoped_config"; done
if [ "$browser" = true ]; then
  for ((i = 0; i < runs; i++)); do rm -f "$tree/.silo/browser-ready.json"; timed probe "$tree/w"; done
fi
# WHY: scope and config are fixed across runs, so JSON decoding can stay outside the helper timing.
helper_plan="$(helper_policy)"
helper_home="$(jq -er .state_home <<< "$helper_plan")"
helper_config="$(jq -er .config_root <<< "$helper_plan")"
for ((i = 0; i < runs; i++)); do helpers; done
for label in project scoped probe helpers; do
  grep -q "^$label " "$root/times" || continue
  value="$(median "$label")"
  all="$(grep "^$label " "$root/times" | cut -d' ' -f2 | tr '\n' ' ')"
  printf '%-7s median %.3f s  (%s)\n' "$label" "$value" "$all"
done
