#!/usr/bin/env bash
# 20-uv.sh — uv + uvx into /usr/local/bin from the pinned upstream release archive. Stable layer.
# WHY (ticket-137): the astral.sh installer script ran unpinned as root; the release archive is pinned by
# version and sha256 per arch and cached by hash (dl_cached), so no unverified code runs in the build.
# WARN: bump UV_VERSION and both hashes together (the .sha256 files next to each release archive).
set -euo pipefail
. "$(dirname "$0")/common.sh"

UV_VERSION=0.13.10
m="$(siloai_uname_m)"
case "$m" in
  x86_64)  sha=bf65ac1a0af10f92c522d91ac096c7c0a39657647b155577e7836c2cbbb4526c ;;
  aarch64) sha=14590f644805a6234ffe071154340669e38137f38e60aa9629690119704107d2 ;;
  *) echo "siloai: no pinned uv for $m" >&2; exit 1 ;;
esac
name="uv-$m-unknown-linux-gnu"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
dl_cached "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$name.tar.gz" "$tmp/uv.tar.gz" "$sha"
tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
install -m 0755 "$tmp/$name/uv" "$tmp/$name/uvx" /usr/local/bin/

got="$(uv --version)"
case "$got" in "uv $UV_VERSION"|"uv $UV_VERSION "*) ;; *) echo "siloai: expected uv $UV_VERSION, got: $got" >&2; exit 1 ;; esac
echo "$got"
uvx --version >/dev/null 2>&1 || siloai_warn "uvx not resolvable after uv install"
