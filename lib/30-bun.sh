#!/usr/bin/env bash
# 30-bun.sh — bun into /usr/local/bin from the pinned upstream release archive. Requires `unzip` (distro
# layer). Stable layer.
# WHY (ticket-137): the bun.sh installer script ran unpinned as root; the release archive is pinned by
# version and sha256 per arch and cached by hash (dl_cached). On x86_64 the CPU picks the build as the
# installer does: the baseline build when the build host has no AVX2.
# WARN: bump BUN_VERSION and every hash together (SHASUMS256.txt of the release).
set -euo pipefail
. "$(dirname "$0")/common.sh"

BUN_VERSION=1.4.5
case "$(siloai_uname_m)" in
  x86_64)
    if grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
      target=x64;          sha=94559b3b528995a49452f9f2404cec74f2efd7d06e0a000a8cd214b02c3666eb
    else
      target=x64-baseline; sha=dcb23a18a1c2fff12d57bcef696dbbb42eb67fde29f43816ecb595459a24c463
    fi ;;
  aarch64) target=aarch64; sha=18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84 ;;
  *) echo "siloai: no pinned bun for $(siloai_uname_m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
dl_cached "https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION/bun-linux-$target.zip" "$tmp/bun.zip" "$sha"
unzip -q "$tmp/bun.zip" -d "$tmp"
install -m 0755 "$tmp/bun-linux-$target/bun" /usr/local/bin/bun
ln -sfn /usr/local/bin/bun /usr/local/bin/bunx

got="$(bun --version)"
[ "$got" = "$BUN_VERSION" ] || { echo "siloai: expected bun $BUN_VERSION, got: $got" >&2; exit 1; }
echo "bun $got"
