#!/usr/bin/env bash
# 80-uv-tools.sh — uv-managed tools: mistral-vibe (binaries `vibe`, `vibe-acp`).
# Installed into a SHARED, world-accessible location: the build runs as root, but
# the `dev` user must be able to run (and later upgrade) these. Default uv would
# stage venvs under /root/.local/share/uv (0700) — invisible to dev.
set -euo pipefail
. "$(dirname "$0")/common.sh"

export UV_TOOL_DIR=/opt/uv/tools       # venvs live here (not /root)
export UV_TOOL_BIN_DIR=/usr/local/bin  # symlinks onto PATH
export UV_PYTHON_INSTALL_DIR=/opt/uv/python
mkdir -p "$UV_TOOL_DIR"
# WHY (ticket-137): a release-age cooldown for every package of the tool (the same window as npm in the agent
# stages), and wheels only, so no sdist build script runs as root. Both are kept in the uv receipt, so a later
# `uv tool upgrade` applies them too. Every tool here and in the custom 62-llm.sh resolved wheel-only on
# x86_64 and aarch64 (manylinux_2_28, Python 3.13) on 2026-12-03.
: "${SILOAI_UV_MIN_RELEASE_AGE_DAYS:=7}"
[[ "$SILOAI_UV_MIN_RELEASE_AGE_DAYS" =~ ^[0-9]{1,3}$ ]] || { echo "siloai: SILOAI_UV_MIN_RELEASE_AGE_DAYS must be whole days" >&2; exit 2; }
UV_SAFE=( --no-build --exclude-newer "P${SILOAI_UV_MIN_RELEASE_AGE_DAYS}D" )

uv tool install --force --python 3.13 "${UV_SAFE[@]}" mistral-vibe

# WHY: third-party Python package test suites (e.g. mistralai/extra/tests) carry placeholder key strings
# whose SHA-256 changes on package updates and causes false secret-scan-drift failures.
find "$UV_TOOL_DIR/mistral-vibe" -path '*/site-packages/*' -type d \( -name tests -o -name test \) -prune -exec rm -rf {} +

# readable/runnable for all; owned by dev so upgrade-all can refresh in place
chmod -R a+rX /opt/uv
id dev >/dev/null 2>&1 && chown -R dev:dev /opt/uv || true

vibe --version >/dev/null 2>&1 || siloai_warn "vibe not resolvable after uv tool install"
