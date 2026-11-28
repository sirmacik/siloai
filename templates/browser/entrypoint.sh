#!/bin/bash
# silo-browser — sidecar entrypoint: one headless Chromium with CDP for chrome-devtools-mcp and the
# Playwright MCP server (its own isolated browser per client session). Exits when either one exits.
# WARN: both listen on 127.0.0.1 only. Agents share this container's network namespace, so binding a
# wider address would expose the CDP endpoint (full browser control) on the container network.
set -euo pipefail

CDP_PORT="${SILO_BROWSER_CDP_PORT:-9222}"
MCP_PORT="${SILO_BROWSER_MCP_PORT:-8931}"
chrome="$(ls -d "${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}"/chromium-*/chrome-linux*/chrome 2>/dev/null | sort -V | tail -n 1)"
[ -x "$chrome" ] || { echo "silo-browser: no Playwright Chromium under ${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}" >&2; exit 1; }
mkdir -p /data/playwright-output

# WHY --no-sandbox: the container (no capabilities, no-new-privileges, read-only root) is the sandbox;
# Chromium's own namespace sandbox cannot start without CAP_SYS_ADMIN or unprivileged user namespaces.
"$chrome" --headless --no-sandbox --disable-gpu --disable-dev-shm-usage --no-first-run \
  --no-default-browser-check --disable-background-networking --disable-sync --metrics-recording-only \
  --remote-debugging-address=127.0.0.1 --remote-debugging-port="$CDP_PORT" \
  --user-data-dir=/tmp/cdp-profile about:blank &
cdp=$!
playwright-mcp --headless --isolated --browser chromium --executable-path "$chrome" \
  --host 127.0.0.1 --port "$MCP_PORT" --output-dir /data/playwright-output &
mcp=$!

trap 'kill "$cdp" "$mcp" 2>/dev/null || true' TERM INT
status=0
wait -n "$cdp" "$mcp" || status=$?
kill "$cdp" "$mcp" 2>/dev/null || true
wait || true
exit "$status"
