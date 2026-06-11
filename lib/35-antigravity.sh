#!/usr/bin/env bash
# 35-antigravity.sh — Antigravity CLI (`agy`), a Go binary from the upstream release manifest (NOT npm).
# Replaces Gemini. Best-effort: set ANTIGRAVITY_REQUIRED=1 to make a failure fatal.
#   ANTIGRAVITY_DIR  install directory (default /usr/local/bin; the agent-agy stage uses /out)
#   AGY_VERSION      expected version (the agent-agy stage); the manifest always names the newest release, so a
#                    mismatch means the release moved after the version was resolved
# WHY: the upstream install.sh is an unpinned remote script; this reads the same per-platform manifest
# ({version, url, sha512}), refuses a version other than AGY_VERSION before downloading, and installs the
# payload only when its SHA-512 matches. Upstream signs neither the manifest nor the payload, so the manifest's
# integrity rests on TLS to its origin; that residual risk is accepted.
set -euo pipefail
. "$(dirname "$0")/common.sh"

ANTIGRAVITY_REQUIRED="${ANTIGRAVITY_REQUIRED:-0}"
ANTIGRAVITY_DIR="${ANTIGRAVITY_DIR:-/usr/local/bin}"
AGY_VERSION="${AGY_VERSION:-latest}"
AGY_MANIFEST_BASE="${AGY_MANIFEST_BASE:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

fail() {
  siloai_warn "$1"
  if [ "$ANTIGRAVITY_REQUIRED" = "1" ]; then
    echo "[antigravity] ANTIGRAVITY_REQUIRED=1 -> failing the build" >&2
    exit 1
  fi
  siloai_warn "continuing without antigravity (set ANTIGRAVITY_REQUIRED=1 to make this fatal)"
  exit 0
}

manifest_key() { sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tmp/manifest.json" | sed -n '1p'; }

case "$(siloai_uname_m)" in
  x86_64)  platform=linux_amd64 ;;
  aarch64) platform=linux_arm64 ;;
  *) fail "antigravity: unsupported architecture $(siloai_uname_m)" ;;
esac
dl "$AGY_MANIFEST_BASE/$platform.json" "$tmp/manifest.json" || fail "antigravity: could not fetch the release manifest"
version="$(manifest_key version)"; url="$(manifest_key url)"; sha512="$(manifest_key sha512)"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "antigravity: the release manifest names no valid version"
[[ "$url" =~ ^https://[^[:space:]]+$ ]] || fail "antigravity: the release manifest names no https download"
[[ "$sha512" =~ ^[0-9a-f]{128}$ ]] || fail "antigravity: the release manifest names no SHA-512"
if [ "$AGY_VERSION" != latest ] && [ "$version" != "$AGY_VERSION" ]; then
  fail "asked for agy $AGY_VERSION, the release manifest names $version"
fi
dl "$url" "$tmp/payload" || fail "antigravity: could not download $url"
printf '%s  %s\n' "$sha512" "$tmp/payload" | sha512sum -c - >/dev/null 2>&1 \
  || fail "antigravity: $url does not match the SHA-512 of the release manifest"
case "$url" in
  *.tar.gz|*.tar.gz\?*) tar -xzf "$tmp/payload" -C "$tmp" antigravity || fail "antigravity: no binary in $url"
                        binary="$tmp/antigravity" ;;
  *) binary="$tmp/payload" ;;
esac
# WARN: check the staged binary before it replaces $ANTIGRAVITY_DIR/agy, in latest and pinned mode alike: a payload
# whose `--version` fails or names another release than the manifest keeps the old agy.
chmod 0755 "$binary"
output="$("$binary" --version 2>/dev/null)" || fail "antigravity: the downloaded agy $version does not run (--version failed)"
reported="${output%%$'\n'*}"
if [[ " $reported " != *" $version "* && "$reported" != "$version" ]]; then
  fail "the release manifest names agy $version, the downloaded binary reports '${reported:-no version}'"
fi
mkdir -p "$ANTIGRAVITY_DIR"
install -m 0755 "$binary" "$ANTIGRAVITY_DIR/.agy.$$"
mv -f "$ANTIGRAVITY_DIR/.agy.$$" "$ANTIGRAVITY_DIR/agy"
echo "[antigravity] agy $version installed at $ANTIGRAVITY_DIR/agy (SHA-512 verified)"
