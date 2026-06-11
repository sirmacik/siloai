#!/usr/bin/env bash
# 25-mise.sh — mise into /usr/local/bin from the pinned upstream release archive (adr-012). Stable layer.
# Tools a project installs with mise go to MISE_DATA_DIR=/opt/mise at build time; the Containerfile puts
# /opt/mise/shims on PATH, so they run offline without shell activation. System config: MISE_CONFIG_DIR=/etc/mise.
# WARN: bump MISE_VERSION and both hashes together (SHASUMS256.txt next to the release archives).
set -euo pipefail
. "$(dirname "$0")/common.sh"

MISE_VERSION=2026.11.14
m="$(siloai_uname_m)"
case "$m" in
  x86_64)  arch=x64;   sha=42a3ff51c24b4315d679a07bbc598e299dda12fea0dfc0d6f90a543495834831 ;;
  aarch64) arch=arm64; sha=6afd537b39e2b1fe6594d4448318293d7e8c85469cbb51a6a01b28a6f26fbaf5 ;;
  *) echo "siloai: no pinned mise for $m" >&2; exit 1 ;;
esac
name="mise-v$MISE_VERSION-linux-$arch.tar.gz"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
dl_cached "https://github.com/jdx/mise/releases/download/v$MISE_VERSION/$name" "$tmp/mise.tar.gz" "$sha"
tar -xzf "$tmp/mise.tar.gz" -C "$tmp" mise/bin/mise
install -m 0755 "$tmp/mise/bin/mise" /usr/local/bin/mise
# WHY: project Containerfiles run `mise use -g` as dev (the template's USER); it writes the global config
# /etc/mise/config.toml and installs under /opt/mise, so dev owns both directories.
install -d -m 0755 -o 1000 -g 1000 /opt/mise /opt/mise/shims /etc/mise

got="$(MISE_DATA_DIR=/opt/mise MISE_CONFIG_DIR=/etc/mise mise --version 2>/dev/null)"; got="${got%%$'\n'*}"
case "$got" in "$MISE_VERSION "*) ;; *) echo "siloai: expected mise $MISE_VERSION, got: $got" >&2; exit 1 ;; esac
echo "mise $got"
