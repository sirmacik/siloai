#!/usr/bin/env bash
# 70-npm-agents.sh — CORE npm agents into $NPM_CONFIG_PREFIX (/opt/npm-global).
#   70-npm-agents.sh                    # every core agent @latest (upgrade-all, in a running image)
#   70-npm-agents.sh <package> <version> # exactly one agent: an agent stage of a Containerfile.<distro>
# Only the universal core agents live in the lean base. Custom agents (pi/rulesync) are added by the
# separate custom layer.
set -euo pipefail
. "$(dirname "$0")/common.sh"

: "${NPM_CONFIG_PREFIX:=/opt/npm-global}"
export NPM_CONFIG_PREFIX
mkdir -p "$NPM_CONFIG_PREFIX"

if [ "$#" -eq 0 ]; then
  npm install -g --no-fund --no-audit \
    @anthropic-ai/claude-code \
    @openai/codex
  for b in claude codex; do
    command -v "$b" >/dev/null 2>&1 || siloai_warn "npm agent binary '$b' not on PATH"
  done
  exit 0
fi

[ "$#" -eq 2 ] || { echo "usage: $0 [<package> <version>]" >&2; exit 2; }
pkg="$1" version="$2"
case "$version" in
  latest) ;;
  ''|*[!0-9A-Za-z.+-]*) echo "70-npm-agents: invalid version '$version' for $pkg" >&2; exit 2 ;;
esac
# WHY (ticket-137): the agent stages set NPM_CONFIG_MIN_RELEASE_AGE (Containerfile.agents); the agent itself
# is exempt because its version was already chosen, so the window holds back only its dependencies.
read -r -d '' -a excludes < <(npm_release_age_excludes "$pkg") || true
npm install -g --no-fund --no-audit "${excludes[@]}" "$pkg@$version"
installed="$(node -p "require(process.argv[1]).version" "$NPM_CONFIG_PREFIX/lib/node_modules/$pkg/package.json")"
if [ "$version" != latest ] && [ "$installed" != "$version" ]; then
  echo "70-npm-agents: asked for $pkg@$version, npm installed $installed" >&2; exit 1
fi
# WHY: every agent stage is copied into the one /opt/npm-global of the final image; npm's hidden
# lockfile there would hold only the agent copied last.
rm -f "$NPM_CONFIG_PREFIX/lib/node_modules/.package-lock.json"
echo "[npm-agents] $pkg $installed"
