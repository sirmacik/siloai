#!/usr/bin/env bash
# agents.sh — single source of agent metadata, shared by run.sh, silo-vm.sh and silo.
# Sourced (defines tables + helper functions, no side effects). Replaces the
# duplicated `case "$agent"` blocks that used to live in run.sh and silo-vm.sh.
#
#   agent_resolve <token>   name|alias|letter -> canonical name on stdout (nonzero if unknown)
#   agent_spec    <canon>   sets A_BIN, A_DEFARGS[] (array), A_DIRS[] (array)
#   agent_all_dirs          sets A_ALL_DIRS[] = union of every agent's dirs (for `shell`)
[ -n "${_SILOAI_AGENTS_SH:-}" ] && return 0
_SILOAI_AGENTS_SH=1

# WHY: the `declare -A` tables below need bash >= 4. lib/common.sh already refuses older shells for every
# host script, bootstrap.sh included; this guard covers a caller that sources agents.sh on its own.
if [ "${BASH_VERSINFO:-0}" -lt 4 ]; then
  echo "siloai: bash >= 4 required (you have bash ${BASH_VERSION:-unknown}); on macOS: brew install bash" >&2
  return 1 2>/dev/null || exit 1
fi

# canonical agent -> in-container binary
declare -A SILOAI_AGENT_BIN=(
  [claude]=claude   [codex]=codex     [antigravity]=agy [vibe]=vibe   [vibe-acp]=vibe-acp
  [pi]=pi
  [shell]=bash
)
# canonical agent -> default args (space-joined; empty if none)
declare -A SILOAI_AGENT_DEFARGS=(
  [claude]="--dangerously-skip-permissions"
)
# canonical agent -> non-interactive "print" invocation: a one-shot that emits a response and exits
# without awaiting a human. REPLACES the agent's default args; the prompt is the trailing "$@".
# An agent absent here has no non-interactive mode (e.g. vibe-acp is ACP-protocol-only) -> print
# mode errors instead of hanging. Flags verified against each binary's --help.
declare -A SILOAI_AGENT_PRINT=(
  [claude]="--dangerously-skip-permissions -p"
  [codex]="exec --skip-git-repo-check"
  [antigravity]="--dangerously-skip-permissions -p"
  [vibe]="-p"
  [pi]="-p"
)
# canonical agent -> host state dirs/files (space-joined, ~-relative)
declare -A SILOAI_AGENT_DIRS=(
  [claude]=".claude .claude.json"
  [codex]=".codex"
  [antigravity]=".antigravitycli .antigravity .gemini"
  [vibe]=".vibe .config/mistral-vibe .local/share/mistral-vibe"
  [vibe-acp]=".vibe .config/mistral-vibe .local/share/mistral-vibe"
  [pi]=".pi/agent"
)
# short letter / alternate name -> canonical (drives the silo grammar + the generator)
declare -A SILOAI_AGENT_ALIAS=(
  [c]=claude  [cx]=codex
  [a]=antigravity [agy]=antigravity
  [v]=vibe    [va]=vibe-acp
  [s]=shell   [sh]=shell   [bash]=shell
)
# the "real" agents (iteration order for generators; excludes the `shell` pseudo-agent)
SILOAI_AGENTS=(claude codex antigravity vibe vibe-acp pi)

# agent_resolve <token> -> canonical name (stdout); nonzero on miss
agent_resolve() {
  local t="${1:-}"
  [ -n "${SILOAI_AGENT_BIN[$t]:-}" ] && { printf '%s\n' "$t"; return 0; }   # already canonical
  [ -n "${SILOAI_AGENT_ALIAS[$t]:-}" ] && { printf '%s\n' "${SILOAI_AGENT_ALIAS[$t]}"; return 0; }
  return 1
}

# agent_spec <canonical> -> A_BIN, A_DEFARGS[], A_DIRS[]
agent_spec() {
  local a="$1"
  A_BIN="${SILOAI_AGENT_BIN[$a]:-$a}"
  read -r -a A_DEFARGS <<< "${SILOAI_AGENT_DEFARGS[$a]:-}"
  read -r -a A_DIRS    <<< "${SILOAI_AGENT_DIRS[$a]:-}"
}

# agent_print_args <canonical> -> A_PRINT[] (non-interactive one-shot invocation). Returns nonzero
# (and A_PRINT empty) when the agent has no print mode, so callers can fail with a clear message.
agent_print_args() {
  local a="$1"
  if [ -n "${SILOAI_AGENT_PRINT[$a]+x}" ]; then
    read -r -a A_PRINT <<< "${SILOAI_AGENT_PRINT[$a]}"; return 0
  fi
  A_PRINT=(); return 1
}

# agent_all_dirs -> A_ALL_DIRS[] : deduped union of every real agent's dirs (for `shell`/union)
agent_all_dirs() {
  A_ALL_DIRS=(); local a d x; local -A seen=()
  for a in "${SILOAI_AGENTS[@]}"; do
    read -r -a d <<< "${SILOAI_AGENT_DIRS[$a]:-}"
    for x in ${d[@]+"${d[@]}"}; do
      [ -n "${seen[$x]:-}" ] && continue
      seen[$x]=1; A_ALL_DIRS+=( "$x" )
    done
  done
}
