#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
# WHY: the same base lookup as ../build.sh, one directory deeper.
if [ -n "${SILOAI_BASE_REPO:-}" ]; then BASE="$SILOAI_BASE_REPO"
else
  BASE="$HERE/../../siloai/src/siloai"
  for c in "$HERE/../../.." "$HERE/../../siloai/src/siloai" "$HERE/../../siloai"; do
    [ -x "$c/wrappers/install.sh" ] && { BASE="$c"; break; }
  done
fi
[ -x "$BASE/wrappers/install.sh" ] || { echo "custom install: base generator not found at $BASE/wrappers/install.sh; set SILOAI_BASE_REPO" >&2; exit 1; }
exec "$BASE/wrappers/install.sh" --layer custom "$@"
