#!/usr/bin/env bash
# 40-agents.sh — agent battery. Starts-clean by default; --live adds one-shot prompts.
IMG=siloai-custom:latest; have_image "$IMG" || IMG=siloai-debian:latest
have_image "$IMG" || { skip "agent battery" "no siloai image built"; return 0; }
echo "  (image: $IMG)"

# start_clean <label> <bin> [args…] — agent must launch without crash/EACCES (no API).
start_clean() {
  local label="$1"; shift; local out rc
  out="$(timeout 90 env SILOAI_DRYRUN= SILOAI_IMAGE="$IMG" "$REPO/run.sh" "$@" </dev/null 2>&1)"; rc=$?
  if grep -qiE 'EACCES|permission denied|segmentation fault|core dumped' <<<"$out"; then
    fail "start: $label" "crash/eacces"
  elif [ "$rc" = 0 ]; then ok "start: $label"
  else fail "start: $label" "exit $rc"
  fi
}

start_clean claude claude --version
start_clean codex  codex  --version
start_clean agy    agy    --version
if [ "$IMG" = siloai-custom:latest ]; then
  start_clean vibe     vibe     --version
  start_clean pi       pi       --version
fi
# ticket-143: crush, kilo and opencode left the registry; a name the image does not have fails in the runtime
# with exit 127 and a message naming it, as any missing command does.
out="$(timeout 90 env SILOAI_DRYRUN= SILOAI_IMAGE="$IMG" "$REPO/run.sh" siloai-no-such-agent --version </dev/null 2>&1)"; rc=$?
assert_eq       "start: an absent command -> exit 127" "127" "$rc"
assert_contains "start: an absent command is named" "$out" "siloai-no-such-agent"

# container persistence machinery: a managed detached session must be listed by `silo ls`,
# remain tmux-attachable (reconnect), and be torn down by `silo stop`. Exercises the real labels +
# dispatcher path without an interactive attach (the run.sh attach assembly is covered offline in
# 30-runner).
if command -v podman >/dev/null 2>&1; then
  N="siloai-test-persist-$$"
  podman rm -f "$N" >/dev/null 2>&1 || true
  podman run -d --rm --name "$N" \
    --label siloai.managed=1 --label siloai.agent=claude --label siloai.project=/tmp/silotest \
    --label siloai.runtime=podman --label siloai.distro=debian \
    "$IMG" bash -lc 'tmux new-session -d -s main "sleep 300"; while tmux has-session -t main 2>/dev/null; do sleep 1; done' >/dev/null 2>&1
  for _ in 1 2 3 4 5; do podman exec "$N" tmux has-session -t main 2>/dev/null && break; sleep 1; done
  assert "persist: silo ls lists the managed session"     bash -c "'$REPO/silo' ls 2>/dev/null | grep -F '$N' >/dev/null"
  assert "persist: session is reconnect-attachable (tmux)" podman exec "$N" tmux has-session -t main
  "$REPO/silo" stop "$N" >/dev/null 2>&1 || podman rm -f "$N" >/dev/null 2>&1
  sleep 1
  assert "persist: silo stop tears it down" bash -c "! podman ps --format '{{.Names}}' | grep -x '$N' >/dev/null"
  podman rm -f "$N" >/dev/null 2>&1 || true
else
  skip "container_persist" "no podman"
fi

# --live: real one-shot prompts (need auth; only when explicitly requested)
if [ -n "${SILOAI_LIVE:-}" ]; then
  echo "  (--live: real one-shot model calls)"
  live() { local label="$1"; shift
    if timeout 120 env SILOAI_DRYRUN= SILOAI_IMAGE="$IMG" "$REPO/run.sh" "$@" </dev/null >/dev/null 2>&1
    then ok "live: $label"; else fail "live: $label" "no response/auth?"; fi; }
  live claude claude -p "reply with the single word OK"
  live codex  codex exec --skip-git-repo-check "reply with the single word OK"
  # print mode end-to-end: SILOAI_PRINT runs the agent's own one-shot (no tmux) and exits with its output
  if timeout 120 env SILOAI_DRYRUN= SILOAI_PRINT=1 SILOAI_IMAGE="$IMG" "$REPO/run.sh" claude "reply with the single word OK" </dev/null 2>&1 | grep -a OK >/dev/null
  then ok "live: claude print mode (SILOAI_PRINT)"; else fail "live: claude print mode" "no OK / no tmux-free exit"; fi
fi
