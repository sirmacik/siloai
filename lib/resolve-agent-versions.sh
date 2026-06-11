#!/usr/bin/env bash
# resolve-agent-versions.sh — exact agent versions for a build, printed as <agent>=<version> lines.
#   resolve-agent-versions.sh [--cooldown-days N] [--arch amd64|arm64] <agent>...
# Agents: claude codex agy (base), pi rulesync (custom). npm agents resolve to dist-tags.latest, or with
# a cooldown to the newest release published at least N days ago. agy has no per-version feed: it is the
# version the upstream installer's manifest serves now, and the cooldown does not apply to it.
# Runs on the host (curl + jq); the version becomes the build arg that keys the agent stage's cache.
# WARN: GNU or BSD date (macOS). Needs Bash 4 or later, as every host script (ticket-143).
set -euo pipefail
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  echo "resolve-agent-versions: bash >= 4 required (you have bash ${BASH_VERSION:-unknown}); on macOS: brew install bash" >&2; exit 1
fi
REGISTRY="${SILOAI_NPM_REGISTRY:-https://registry.npmjs.org}"
AGY_MANIFESTS="${SILOAI_AGY_MANIFESTS:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests}"
COOLDOWN=0
case "$(uname -m)" in aarch64|arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac

die() { echo "resolve-agent-versions: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --cooldown-days) COOLDOWN="${2:-}"; shift ;;
    --arch) ARCH="${2:-}"; shift ;;
    -*) die "unknown option $1" ;;
    *) break ;;
  esac
  shift
done
[[ "$COOLDOWN" =~ ^[0-9]{1,3}$ ]] || die "--cooldown-days must be a whole number of days (got '$COOLDOWN')"
case "$ARCH" in amd64|arm64) ;; *) die "--arch must be amd64 or arm64 (got '$ARCH')" ;; esac
[ $# -gt 0 ] || die "name at least one agent (claude codex agy pi rulesync)"

npm_package() {
  case "$1" in
    claude) echo @anthropic-ai/claude-code ;; codex) echo @openai/codex ;;
    pi) echo @earendil-works/pi-coding-agent ;; rulesync) echo rulesync ;;
    *) return 1 ;;
  esac
}

valid() { [[ "$1" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]{0,127}$ ]]; }

resolve_npm() {
  local pkg="$1" doc cutoff
  doc="$(curl -fsSL --retry 2 "$REGISTRY/$(printf '%s' "$pkg" | sed 's|/|%2f|')")" || return 1
  if [ "$COOLDOWN" = 0 ]; then
    jq -er '."dist-tags".latest' <<<"$doc"
  else
    # WHY: GNU date takes -d @<epoch>, BSD date (macOS) -r <epoch>; both get the same arithmetic cutoff.
    cutoff=$(( $(date -u +%s) - 10#$COOLDOWN * 86400 ))
    cutoff="$(date -u -d "@$cutoff" +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -r "$cutoff" +%Y-%m-%dT%H:%M:%S 2>/dev/null)" || cutoff=""
    # WARN: an empty cutoff would silently select nothing; name the missing prerequisite instead.
    [[ "$cutoff" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] \
      || { echo "resolve-agent-versions: --cooldown-days needs GNU date (-d @<seconds>) or BSD date (-r <seconds>)" >&2; return 1; }
    jq -er --arg cutoff "$cutoff" '.time | to_entries
      | map(select((.key | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and .value[0:19] <= $cutoff))
      | max_by(.value) | .key' <<<"$doc"
  fi
}

for agent in "$@"; do
  if [ "$agent" = agy ]; then
    version="$(curl -fsSL --retry 2 "$AGY_MANIFESTS/linux_$ARCH.json" | jq -er .version)" || die "cannot read the agy release manifest"
  elif pkg="$(npm_package "$agent")"; then
    version="$(resolve_npm "$pkg")" || die "cannot resolve $pkg from $REGISTRY"
  else
    die "unknown agent '$agent' (claude codex agy pi rulesync)"
  fi
  valid "$version" || die "$agent resolved to an unusable version '$version'"
  echo "$agent=$version"
done
