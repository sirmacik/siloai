#!/usr/bin/env bash
# agentic-matrix.sh — run the SAME non-interactive (print-mode) prompt across multiple agents in the
# configured siloai sandbox and report a pass/fail matrix. This is the "agentic test environment"
# use-case made concrete: observe what each agent does with one prompt, same tier/distro/mounts.
#
#   agentic-matrix.sh [--dry] [--vm] [--agents a,b,c] [--prompt "..."]
#     --dry            resolve + print each agent's invocation only (no model calls)
#     --vm             run in a throwaway VM instead of a container
#     --agents a,b     comma-separated subset (default: every agent with a print mode)
#     --prompt "..."   the canary prompt (default: reply with OK)
#
# LIVE runs need each agent's auth; an unauthed/unsupported agent simply shows up as a FAIL row — the
# point is to see the whole matrix at a glance. Timeout per agent: $SILOAI_MATRIX_TIMEOUT (default 120).
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"   # src/siloai
# shellcheck source=../lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=../lib/agents.sh
. "$HERE/lib/agents.sh"

dry=0; vm=0; agents=""; prompt="Reply with exactly the two characters: OK"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry)     dry=1 ;;
    --vm)      vm=1 ;;
    --agents)  agents="${2:-}"; shift ;;
    --prompt)  prompt="${2:-}"; shift ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "agentic-matrix: unknown arg '$1'" >&2; exit 2 ;;
  esac; shift
done

# agent set: explicit list, else every agent that has a configured print invocation
if [ -n "$agents" ]; then IFS=, read -r -a list <<< "$agents"
else list=(); for a in "${SILOAI_AGENTS[@]}"; do [ -n "${SILOAI_AGENT_PRINT[$a]+x}" ] && list+=("$a"); done
fi

target="$HERE/run.sh"; where=container
[ "$vm" = 1 ] && { target="$HERE/silo-vm.sh"; where=VM; }
echo "# agentic matrix — ${#list[@]} agents · $where · $([ "$dry" = 1 ] && echo DRY || echo LIVE)"
printf '%-12s %-4s %s\n' AGENT RC RESULT
pass=0; fail=0
for a in "${list[@]}"; do
  out="$(
    export SILOAI_PRINT=1
    [ "$dry" = 1 ] && export SILOAI_DRYRUN=1
    timeout "${SILOAI_MATRIX_TIMEOUT:-120}" "$target" "$a" "$prompt" </dev/null 2>&1
  )"; rc=$?
  if [ "$dry" = 1 ]; then
    # show just the agent invocation: container = "<image> <bin> …"; VM = "print exec=[…]"
    printf '%-12s %-4s %s\n' "$a" "$rc" "$(printf '%s' "$out" | grep -oE 'print exec=\[.*\]|[a-z0-9-]+:latest .*' | sed -n '1p')"
  else
    last="$(printf '%s' "$out" | grep -v '^\[silo' | grep -v '^silo' | tail -1)"
    if [ "$rc" = 0 ] && grep -q 'OK' <<<"$out"; then
      printf '%-12s %-4s %s\n' "$a" "$rc" "ok — $last"; pass=$((pass+1))
    else
      printf '%-12s %-4s %s\n' "$a" "$rc" "FAIL — ${last:-<no output>}"; fail=$((fail+1))
    fi
  fi
done
[ "$dry" = 1 ] || echo "# $pass ok, $fail fail"
[ "$fail" = 0 ]
