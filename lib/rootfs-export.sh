#!/usr/bin/env bash
# rootfs-export.sh — shared container-to-tarball export for rootfs.sh, bootable.sh and qcow2.sh.
# Source after lib/common.sh.

# siloai_gzip_tool — pigz when installed, else gzip; used both to write and to test a tarball.
siloai_gzip_tool() {
  if command -v pigz >/dev/null 2>&1; then echo pigz; else echo gzip; fi
}

# siloai_export_rootfs <runtime> <image> <arch> <tarball>
# Exports the image filesystem as a gzip tarball and publishes it only after it validates.
siloai_export_rootfs() {
  local rt="$1" image="$2" arch="$3" tarball="$4" compressor
  compressor="$(siloai_gzip_tool)"
  # WARN: callers use `siloai_export_rootfs ... || ...`, which disables errexit even inside this
  # subshell, so every step checks its own status. The EXIT trap removes the created container and
  # the partial file on success, failure or kill; a previous tarball is replaced only by a valid one.
  (
    part="$(dirname "$tarball")/.$(basename "$tarball").partial"
    cid=""
    trap '{ [ -n "$cid" ] && "$rt" rm -f "$cid" >/dev/null 2>&1; } || true; rm -f "$part"' EXIT
    cid="$("$rt" create --platform "linux/$arch" "$image")" || exit 1
    [ -n "$cid" ] || exit 1
    "$rt" export "$cid" | "$compressor" -c > "$part"
    statuses=("${PIPESTATUS[@]}")
    [ "${statuses[0]}" = 0 ] && [ "${statuses[1]}" = 0 ] || exit 1
    "$compressor" -t "$part" || exit 1
    mv -f "$part" "$tarball" || exit 1
  )
}
