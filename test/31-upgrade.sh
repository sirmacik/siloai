#!/usr/bin/env bash

upgrade_test_standalone=0
if ! declare -F assert_eq >/dev/null 2>&1; then
  upgrade_test_standalone=1
  upgrade_test_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=lib.sh
  . "$upgrade_test_here/lib.sh"
fi

run_upgrade_case() {
  local distro="$1" failing_command="${2:-}" tmp bin lib
  tmp="$(mktemp -d)"
  T_TMP+=("$tmp")
  bin="$tmp/bin"
  lib="$tmp/lib"
  mkdir -p "$bin" "$lib/custom"
  printf 'ID=%s\n' "$distro" > "$tmp/os-release"

  cat > "$lib/common.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
siloai_warn() { printf '[siloai][WARN] %s\n' "$*" >&2; }
EOF

  cat > "$bin/command-stub" <<'EOF'
#!/usr/bin/env bash
command_name="${0##*/}"
{
  printf '%s' "$command_name"
  printf ' [%s]' "$@"
  printf '\n'
} >> "$SILOAI_TEST_TRACE"
[ "$command_name" != "${SILOAI_TEST_FAIL_COMMAND:-}" ] || exit 37
EOF
  chmod +x "$bin/command-stub"
  for command_name in apt-get dnf zypper uv; do
    ln -s command-stub "$bin/$command_name"
  done

  cat > "$bin/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
  chmod +x "$bin/sudo"

  cat > "$lib/70-npm-agents.sh" <<'EOF'
#!/usr/bin/env bash
printf 'npm-agents\n' >> "$SILOAI_TEST_TRACE"
exit "${SILOAI_TEST_NPM_RC:-0}"
EOF
  cat > "$lib/35-antigravity.sh" <<'EOF'
#!/usr/bin/env bash
printf 'antigravity\n' >> "$SILOAI_TEST_TRACE"
EOF
  cat > "$lib/custom/10-hook.sh" <<'EOF'
#!/usr/bin/env bash
printf 'custom-hook\n' >> "$SILOAI_TEST_TRACE"
EOF
  chmod +x "$lib/70-npm-agents.sh" "$lib/35-antigravity.sh" "$lib/custom/10-hook.sh"

  : > "$tmp/trace"
  UPGRADE_OUTPUT="$(PATH="$bin:$PATH" SILOAI_LIB="$lib" SILOAI_OS_RELEASE="$tmp/os-release" SILOAI_TEST_TRACE="$tmp/trace" SILOAI_TEST_FAIL_COMMAND="$failing_command" bash "$REPO/lib/upgrade-all.sh" 2>&1)"
  UPGRADE_RC=$?
  UPGRADE_TRACE="$(cat "$tmp/trace")"
}

run_upgrade_case debian
assert_eq "upgrade: Debian apt update argv" "apt-get [update]" "$(printf '%s\n' "$UPGRADE_TRACE" | grep '^apt-get \[update\]$')"
assert_eq "upgrade: Debian apt upgrade argv" "apt-get [-y] [upgrade]" "$(printf '%s\n' "$UPGRADE_TRACE" | grep '^apt-get \[-y\] \[upgrade\]$')"
assert_contains "upgrade: successful common phases run custom hook" "$UPGRADE_TRACE" "custom-hook"
assert_eq "upgrade: Debian succeeds" "0" "$UPGRADE_RC"

run_upgrade_case fedora
assert_eq "upgrade: Fedora DNF argv" "dnf [-y] [upgrade]" "$(printf '%s\n' "$UPGRADE_TRACE" | grep '^dnf \[-y\] \[upgrade\]$')"
assert_absent "upgrade: Fedora does not invoke apt" "$UPGRADE_TRACE" "apt-get"
assert_absent "upgrade: Fedora does not invoke zypper" "$UPGRADE_TRACE" "zypper"
assert_eq "upgrade: Fedora succeeds" "0" "$UPGRADE_RC"

run_upgrade_case opensuse-tumbleweed
assert_eq "upgrade: Tumbleweed zypper dup argv" "zypper [--non-interactive] [dup]" "$(printf '%s\n' "$UPGRADE_TRACE" | grep '^zypper \[--non-interactive\] \[dup\]$')"
assert_absent "upgrade: Tumbleweed does not invoke apt" "$UPGRADE_TRACE" "apt-get"
assert_absent "upgrade: Tumbleweed does not invoke DNF" "$UPGRADE_TRACE" "dnf"
assert_eq "upgrade: Tumbleweed succeeds" "0" "$UPGRADE_RC"

run_upgrade_case alpine
assert_eq "upgrade: unsupported distro fails closed" "2" "$UPGRADE_RC"
assert_contains "upgrade: unsupported distro is named" "$UPGRADE_OUTPUT" "unsupported distro: alpine"
assert_absent "upgrade: unsupported distro does not mutate packages" "$UPGRADE_TRACE" "apt-get"
assert_absent "upgrade: unsupported distro does not start later phases" "$UPGRADE_TRACE" "npm-agents"

for failing_case in 'debian apt-get' 'fedora dnf' 'opensuse-tumbleweed zypper'; do
  set -- $failing_case
  run_upgrade_case "$1" "$2"
  assert_eq "upgrade: $1 package failure preserves status" "37" "$UPGRADE_RC"
  assert_absent "upgrade: $1 package failure stops later phases" "$UPGRADE_TRACE" "npm-agents"
  assert_absent "upgrade: $1 package failure skips custom hook" "$UPGRADE_TRACE" "custom-hook"
done

SILOAI_TEST_NPM_RC=23
export SILOAI_TEST_NPM_RC
run_upgrade_case debian
unset SILOAI_TEST_NPM_RC
assert_eq "upgrade: required common agent failure is non-zero" "1" "$UPGRADE_RC"
assert_contains "upgrade: required common agent failure is reported" "$UPGRADE_OUTPUT" "npm agent refresh failed"
assert_absent "upgrade: required common agent failure skips custom hook" "$UPGRADE_TRACE" "custom-hook"

if [ "$upgrade_test_standalone" -eq 1 ]; then
  t_summary
fi
