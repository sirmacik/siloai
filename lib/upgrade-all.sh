#!/usr/bin/env bash
set -euo pipefail

LIB="${SILOAI_LIB:-/opt/siloai/lib}"
# shellcheck source=/dev/null
. "$LIB/common.sh"

SUDO=()
[ "$(id -u)" -ne 0 ] && SUDO=(sudo)

os_release_id() {
  local os_release="${SILOAI_OS_RELEASE:-/etc/os-release}"

  if [ ! -r "$os_release" ]; then
    siloai_warn "cannot read distro metadata: $os_release"
    return 2
  fi

  (
    unset ID
    # shellcheck source=/dev/null
    . "$os_release"
    [ -n "${ID:-}" ] || exit 2
    printf '%s\n' "$ID"
  )
}

upgrade_distro_packages() {
  local distro distro_rc

  if distro="$(os_release_id)"; then
    :
  else
    distro_rc=$?
    return "$distro_rc"
  fi

  case "$distro" in
    debian)
      "${SUDO[@]}" apt-get update && "${SUDO[@]}" apt-get -y upgrade
      ;;
    fedora)
      "${SUDO[@]}" dnf -y upgrade
      ;;
    opensuse-tumbleweed)
      "${SUDO[@]}" zypper --non-interactive dup
      ;;
    *)
      siloai_warn "unsupported distro: $distro"
      return 2
      ;;
  esac
}

echo "== [1/4] distro packages =="
if upgrade_distro_packages; then
  :
else
  package_rc=$?
  siloai_warn "distro package upgrade failed"
  exit "$package_rc"
fi

echo "== [2-4/4] parallelizing core npm agents, uv tools, antigravity =="
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

( bash "$LIB/70-npm-agents.sh" > "$tmp_dir/npm.log" 2>&1 ) & pid_npm=$!
( UV_TOOL_DIR="${UV_TOOL_DIR:-/opt/uv/tools}" uv tool upgrade --all > "$tmp_dir/uv.log" 2>&1 ) & pid_uv=$!
( "${SUDO[@]}" env ANTIGRAVITY_REQUIRED=0 SILOAI_LIB="$LIB" "$LIB/35-antigravity.sh" > "$tmp_dir/agy.log" 2>&1 ) & pid_agy=$!

fail=0
if wait "$pid_npm"; then npm_rc=0; else npm_rc=$?; fi
cat "$tmp_dir/npm.log"
if [ "$npm_rc" -ne 0 ]; then
  siloai_warn "npm agent refresh failed"
  fail=1
fi

if wait "$pid_uv"; then :; else siloai_warn "uv tool refresh had issues"; fi
cat "$tmp_dir/uv.log"

if wait "$pid_agy"; then :; else siloai_warn "antigravity refresh had issues"; fi
cat "$tmp_dir/agy.log"

if [ "$fail" -eq 0 ] && compgen -G "$LIB/custom/*.sh" >/dev/null 2>&1; then
  for hook in "$LIB"/custom/*.sh; do
    echo "== [custom] $(basename "$hook") =="
    if ! "${SUDO[@]}" env SILOAI_LIB="$LIB" bash "$hook"; then
      siloai_warn "custom upgrade $(basename "$hook") had issues"
    fi
  done
fi

if [ "$fail" -eq 0 ]; then
  echo "upgrade-all: done"
else
  echo "upgrade-all: done WITH ERRORS" >&2
fi
exit "$fail"
