#!/bin/sh
# initramfs-tools init-bottom script for the layered layout (ticket-129). Installed by the Debian provider as
# /etc/initramfs-tools/scripts/init-bottom/siloai-layered; a no-op unless the kernel command line has
# silo.layers=<count>. Replaces the mounted boot partition at ${rootmnt} with an overlayfs root: the
# EROFS partitions silo-l000 (bottom) .. silo-l<count-1> (top) as lowers and the per-launch ext4 disk
# (virtio serial siloupper) as upper.
# WARN: the layer mounts live under /run/siloai-layers, which initramfs-tools moves into the new root.
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "${1:-}" in prereqs) prereqs; exit 0 ;; esac

layers=""
for arg in $(cat /proc/cmdline); do
  case "$arg" in silo.layers=*) layers="${arg#silo.layers=}" ;; esac
done
[ -n "$layers" ] || exit 0
. /scripts/functions

fail() { panic "siloai-layered: $*"; exit 1; }
# WHY: guest monotonic markers (/proc/uptime in the kernel log) attribute boot time; they never gate the mounts.
trace_mark() {
  _ts=""
  if [ -r /proc/uptime ]; then IFS=' ' read -r _ts _ </proc/uptime || true; fi
  if [ -w /dev/kmsg ]; then printf '<%s>siloai-trace %s up=%s\n' "${2:-6}" "$1" "$_ts" >/dev/kmsg 2>/dev/null || true; fi
  if [ -d /run ] && [ -w /run ]; then printf '%s\t%s\n' "${_ts:-0}" "$1" >>/run/siloai-boot-trace 2>/dev/null || true; fi
}
case "$layers" in ''|*[!0-9]*) fail "bad silo.layers=$layers" ;; esac
[ "$layers" -ge 1 ] && [ "$layers" -le 100 ] || fail "silo.layers=$layers is out of range"
modprobe -q erofs || true
modprobe -q overlay || true

# WARN: POSIX sh has no locals; the counter must not reuse the layer loop's variable names.
wait_dev() {
  _wait=0
  while [ ! -b "$1" ] && [ "$_wait" -lt 100 ]; do sleep 0.1; _wait=$((_wait + 1)); done
  [ -b "$1" ]
}

trace_mark "layered-start layers=$layers"
base=/run/siloai-layers
umount "${rootmnt}" || fail "cannot unmount the boot partition from ${rootmnt}"
mkdir -p "$base/u"
lower=""
i=0
trace_mark "erofs-loop-start layers=$layers"
while [ "$i" -lt "$layers" ]; do
  n="$(printf '%03d' "$i")"
  dev="/dev/disk/by-partlabel/silo-l$n"
  wait_dev "$dev" || fail "missing layer partition silo-l$n"
  mkdir -p "$base/$i"
  mount -t erofs -o ro "$dev" "$base/$i" || fail "cannot mount layer silo-l$n"
  trace_mark "erofs-mount-$n" 7
  lower="$i${lower:+:$lower}"
  i=$((i + 1))
done
trace_mark "erofs-loop-done layers=$layers"
upper=/dev/disk/by-id/virtio-siloupper
wait_dev "$upper" || fail "missing the writable upper disk (virtio serial siloupper)"
trace_mark "upper-dev-ready"
mount -t ext4 -o rw "$upper" "$base/u" || fail "cannot mount the upper disk"
trace_mark "upper-mounted"
mkdir -p "$base/u/upper" "$base/u/work"
# WARN: klibc mount and fsconfig cap individual option strings at ~256 bytes; relative paths from $base
# keep lowerdir/upperdir/workdir well under the limit across 25+ layers.
(
  cd "$base" || fail "cannot enter $base"
  mount -t overlay -o "lowerdir=$lower,upperdir=u/upper,workdir=u/work" overlay "${rootmnt}"
) || fail "cannot mount the overlay root"
trace_mark "overlay-mounted"
exit 0
