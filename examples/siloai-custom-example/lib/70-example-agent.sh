#!/usr/bin/env bash
set -euo pipefail
. /build/common.sh

[ "$#" -eq 2 ] || { echo "usage: $0 <package> <version>" >&2; exit 2; }
pkg="$1" version="$2"
case "$version" in
  latest) ;;
  ''|*[!0-9A-Za-z.+-]*) echo "70-example-agent: invalid version '$version' for $pkg" >&2; exit 2 ;;
esac
: "${NPM_CONFIG_PREFIX:=/opt/npm-global}"
export NPM_CONFIG_PREFIX
# WHY: the release-age window holds back the dependencies only; the agent's own version was chosen by build.sh.
read -r -d '' -a excludes < <(npm_release_age_excludes "$pkg") || true
# WHY: --ignore-scripts is pi's documented install flag; drop it for an agent that needs its install scripts.
npm install -g --no-fund --no-audit --ignore-scripts "${excludes[@]}" "$pkg@$version"
installed="$(node -p "require(process.argv[1]).version" "$NPM_CONFIG_PREFIX/lib/node_modules/$pkg/package.json")"
if [ "$version" != latest ] && [ "$installed" != "$version" ]; then
  echo "70-example-agent: asked for $pkg@$version, npm installed $installed" >&2; exit 1
fi
# WHY: every agent stage is copied into the one /opt/npm-global of the final image; npm's hidden
# lockfile there would hold only the agent copied last.
rm -f "$NPM_CONFIG_PREFIX/lib/node_modules/.package-lock.json"
echo "[example-agent] $pkg $installed"
