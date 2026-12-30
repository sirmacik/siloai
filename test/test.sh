#!/usr/bin/env bash
# test.sh — siloai test suite. On-demand, NEVER run by build.sh.
#   ./test.sh [quick|security|agents|artifacts|vm|matrix|all] [--arch host|amd64|arm64] [--live]
#   quick (default): offline runner checks + image content + agent starts (no VM/API)
#   security/agents/artifacts/vm: those phases only.   all: quick + artifacts + vm.
#   matrix: print-mode one-shot across every agent (dry by default; --live = real model calls).
#   --live: also make real one-shot model calls (authed agents). Default = starts-clean.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

phase=quick
while [ $# -gt 0 ]; do
  case "$1" in
    quick|security|agents|artifacts|vm|matrix|all) phase="$1" ;;
    --arch)
      case "${2:?--arch needs host|amd64|arm64}" in
        host) export SILOAI_TEST_ARCH="$(siloai_arch)" ;;
        amd64|arm64) export SILOAI_TEST_ARCH="$2" ;;
        *) echo "test.sh: bad --arch '$2' (host|amd64|arm64)" >&2; exit 2 ;;
      esac
      shift
      ;;
    --live) export SILOAI_LIVE=1 ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "test.sh: unknown arg '$1'" >&2; exit 2 ;;
  esac; shift
done

run_phase() { echo; echo "== $1 =="; . "$HERE/$2"; }
# quick_phase <title> <file> — under quick, a phase is a t_job: a subshell with its own counters, temp
# files and exported settings, run next to the others and printed in this order. WHY (ticket-134): the
# phases share no state, and the image checks wait on podman, not the CPU. SILOAI_TEST_SERIAL=1 sources
# them one after the other in this shell, as before.
quick_phase() {
  if [ "${SILOAI_TEST_SERIAL:-}" = 1 ]; then run_phase "$@"; else t_job "$1" run_phase "$@"; fi
}

# matrix is a standalone runner (its own output format) — dispatch + exit before the assert phases.
if [ "$phase" = matrix ]; then
  margs=(--dry); [ -n "${SILOAI_LIVE:-}" ] && margs=()
  exec bash "$HERE/agentic-matrix.sh" ${margs[@]+"${margs[@]}"}
fi

case "$phase" in
  quick|all) quick_phase "runner (offline)" 30-runner.sh
             quick_phase "launch argv"      32-launch-argv.sh
             quick_phase "config semantics" 33-config-semantics.sh
             quick_phase "vm launch trace (offline)" 34-vm-trace.sh
             quick_phase "project home"     35-project-home.sh
             quick_phase "home sync"        36-home-sync.sh
             quick_phase "project image"    37-project-image.sh
             quick_phase "build context"    38-project-build-context.sh
             quick_phase "project variants" 39-project-variants.sh
             SILOAI_SNAPSHOT_OFFLINE=1 quick_phase "project snapshot (offline)" 42-project-snapshot.sh
             quick_phase "vm disk layout (offline)" 45-vm-layout.sh
             quick_phase "stacks.d and mise (offline)" 46-stacks.sh
             quick_phase "organisation layer" 48-org-layer.sh
             quick_phase "data secrets (offline)" 61-secrets.sh
            quick_phase "project registry" 52-project-registry.sh
            quick_phase "images listing" 53-images-listing.sh
             quick_phase "example custom layer" 58-custom-example.sh
             quick_phase "agent skill (offline)" 59-skill.sh
             quick_phase "podman remote"      49-podman-remote.sh
             quick_phase "auth clone & zero-config" 51-auth-clone-and-zeroconfig.sh
             quick_phase "nixos host (maintenance mode)" 41-nixos-host.sh
             quick_phase "security suites and shellcheck" 47-security.sh
             SILOAI_BROWSER_OFFLINE=1 quick_phase "browser sidecar (offline)" 40-browser-sidecar.sh
             quick_phase "base image"       10-base.sh
             quick_phase "custom image"     20-custom.sh
             t_jobs_wait
             # WARN: the agent starts run under a timeout and list every session; they run alone.
             run_phase "agents (start)"   40-agents.sh ;;
esac
case "$phase" in
  security)  run_phase "security suites and shellcheck" 47-security.sh ;;
  agents)    run_phase "agents"           40-agents.sh ;;
  artifacts) run_phase "artifacts"        50-artifacts.sh ;;
  vm)        run_phase "vm"               60-vm.sh ;;
  all)       run_phase "artifacts"        50-artifacts.sh
             run_phase "vm"               60-vm.sh ;;
esac

t_summary
