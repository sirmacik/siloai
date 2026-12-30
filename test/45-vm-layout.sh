#!/usr/bin/env bash
# 45-vm-layout.sh — offline checks of ticket-129: the layered EROFS + VMDK disk, project
# homes in silo-vm.sh, the guest launcher options, bootable.sh intermediates and zstd output, the browser bridge.
lt="$(mktemp -d)"; T_TMP+=("$lt"); unset SILOAI_VM_LAYOUT SILOAI_VARIANT

# --- silo-core layered_disk: GPT, GRUB embedding, VMDK extents ---------------------------------------------------
mkdir -p "$lt/asm/in" "$lt/asm/layers"
python3 - "$lt/asm/in" "$lt/asm/layers" <<'PY'
import sys
from pathlib import Path
src, layers = Path(sys.argv[1]), Path(sys.argv[2])
boot = bytearray(512); boot[0:2] = b"\xeb\x63"; boot[0x5c:0x64] = b"\x01" + bytes(7); boot[0x66:0x68] = b"\xeb\x05"
boot[0x1fe:0x200] = b"\x55\xaa"
(src / "boot.img").write_bytes(bytes(boot))
(src / "core.img").write_bytes(b"CORE" + bytes(1200))
(src / "boot.ext4").write_bytes(b"BOOTFS" + bytes((1 << 20) - 6))
(src / "vmlinuz").write_bytes(b"KERNEL" * 1000)
(src / "initrd.img").write_bytes(b"INITRD" * 3000)
for i, size in enumerate((4096, 8192, 4096)):
    (layers / f"{i}.erofs").write_bytes(bytes([65 + i]) * size)
PY
lt_asm() {
  "$REPO/dist/silo-core" layered_disk assemble --out "$lt/asm/out" --boot-fs "$lt/asm/in/boot.ext4" \
    --boot-img "$lt/asm/in/boot.img" --core-img "$lt/asm/in/core.img" --kernel "$lt/asm/in/vmlinuz" \
    --initrd "$lt/asm/in/initrd.img" --cmdline "root=PARTLABEL=silo-boot ro console=ttyS0 silo.layers=3" "$@"
}
lt_asm --layer "sha256:$(printf '0%.0s' {1..64})=$lt/asm/layers/0.erofs" \
       --layer "sha256:$(printf '1%.0s' {1..64})=$lt/asm/layers/1.erofs" \
       --layer "sha256:$(printf '2%.0s' {1..64})=$lt/asm/layers/2.erofs" >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq "layered disk: assemble exits 0" "0" "$lt_rc"
assert "layered disk: manifest and extents check" "$REPO/dist/silo-core" layered_disk check "$lt/asm/out"
lt_desc="$(cat "$lt/asm/out/disk.vmdk" 2>/dev/null)"
assert_contains "layered disk: VMDK head extent" "$lt_desc" 'RW 6144 FLAT "head.img" 0'
assert_contains "layered disk: VMDK layer extent is the shared layer file" "$lt_desc" 'RW 16 FLAT "../layers/1.erofs" 0'
assert_contains "layered disk: VMDK tail extent" "$lt_desc" 'RW 33 FLAT "tail.img" 0'
lt_layout="$(python3 - "$lt/asm/out" <<'PY'
import struct, sys, zlib
from pathlib import Path
out = Path(sys.argv[1]); head = (out / "head.img").read_bytes(); tail = (out / "tail.img").read_bytes()
hdr = head[512:1024]; crc = struct.unpack_from("<I", hdr, 16)[0]
check = bytearray(hdr[:92]); check[16:20] = bytes(4)
entries = head[1024:1024 + 16384]
names = []
for i in range(128):
    e = entries[i * 128:(i + 1) * 128]
    if e[:16] == bytes(16):
        continue
    first, last = struct.unpack_from("<QQ", e, 32)
    names.append(f"{e[56:128].decode('utf-16-le').rstrip(chr(0))}:{first}-{last}")
print("names=" + ",".join(names))
print("hdrcrc=" + str(crc == zlib.crc32(bytes(check)) & 0xFFFFFFFF))
print("entcrc=" + str(struct.unpack_from("<I", hdr, 88)[0] == zlib.crc32(entries) & 0xFFFFFFFF))
print("backup=" + str(tail[:16384] == entries and tail[16384:16392] == b"EFI PART"))
print("kernel_sector=" + str(struct.unpack_from("<Q", head, 0x5c)[0]))
print("drive_check=" + head[0x66:0x68].hex() + " sig=" + head[0x1fe:0x200].hex() + " pmbr=" + hex(head[0x1c2]))
core = head[2048 * 512:2048 * 512 + 512]
print("core=" + core[:4].decode() + " blocklist=%d/%d/%x" % struct.unpack_from("<QHH", core, 0x1f4))
print("bootfs=" + head[4096 * 512:4096 * 512 + 6].decode())
PY
)"
assert_contains "layered disk: GPT partitions and labels" "$lt_layout" \
  "names=silo-bios:2048-4095,silo-boot:4096-6143,silo-l000:6144-6151,silo-l001:6152-6167,silo-l002:6168-6175"
assert_contains "layered disk: GPT header CRC" "$lt_layout" "hdrcrc=True"
assert_contains "layered disk: GPT entries CRC" "$lt_layout" "entcrc=True"
assert_contains "layered disk: backup GPT in the tail" "$lt_layout" "backup=True"
assert_contains "layered disk: boot.img points at core.img" "$lt_layout" "kernel_sector=2048"
assert_contains "layered disk: hard-disk drive check, signature, protective MBR" "$lt_layout" "drive_check=9090 sig=55aa pmbr=0xee"
assert_contains "layered disk: core.img blocklist covers the rest of core.img" "$lt_layout" "core=CORE blocklist=2049/2/820"
assert_contains "layered disk: boot filesystem at partition 2" "$lt_layout" "bootfs=BOOTFS"
if have_cmd qemu-img; then
  assert_contains "layered disk: qemu-img reads the descriptor" "$(qemu-img info "$lt/asm/out/disk.vmdk" 2>&1)" "(3179008 bytes)"
  qemu-img convert -O raw "$lt/asm/out/disk.vmdk" "$lt/asm/raw" 2>/dev/null
  # WHY: pipefail-safe: dd writes a single 512-byte block before head can read any bytes.
  assert_eq "layered disk: layer bytes at their partition" "BBBB" "$(dd if="$lt/asm/raw" bs=512 skip=6152 count=1 2>/dev/null | head -c 4)"
  if have_cmd sfdisk; then
    assert_contains "layered disk: sfdisk accepts the GPT" "$(sfdisk --dump "$lt/asm/raw" 2>&1)" 'name="silo-l002"'
  fi
else
  skip "layered disk: qemu-img checks" "no qemu-img"
fi
head -c 1000 /dev/zero > "$lt/asm/layers/odd.erofs"
lt_asm --layer "sha256:$(printf '3%.0s' {1..64})=$lt/asm/layers/odd.erofs" >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq       "layered disk: a layer that is not whole sectors exits 2" "2" "$lt_rc"
lt_many=(); for _ in $(seq 1 101); do lt_many+=( --layer "sha256:$(printf '4%.0s' {1..64})=$lt/asm/layers/0.erofs" ); done
lt_asm "${lt_many[@]}" >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq       "layered disk: more than 100 layers exits 2" "2" "$lt_rc"
assert_contains "layered disk: layer limit message" "$(cat "$lt/asm/err")" "at most 100"
# direct kernel boot (ticket-130): kernel and initramfs beside the disk, SHA256 in the manifest
assert_eq "layered boot: manifest records the kernel SHA256" "$(sha256sum "$lt/asm/in/vmlinuz" | cut -d' ' -f1)" \
  "$(jq -r .boot.kernel.sha256 "$lt/asm/out/manifest.json" 2>/dev/null)"
assert_eq "layered boot: manifest records the initramfs SHA256" "$(sha256sum "$lt/asm/in/initrd.img" | cut -d' ' -f1)" \
  "$(jq -r .boot.initrd.sha256 "$lt/asm/out/manifest.json" 2>/dev/null)"
assert_eq "layered boot: kernel copied beside the disk" "$(sha256sum < "$lt/asm/in/vmlinuz")" "$(sha256sum < "$lt/asm/out/vmlinuz" 2>/dev/null)"
assert_eq "layered boot: boot prints kernel, initramfs and command line" \
  "$(cd "$lt/asm/out" && pwd -P)/vmlinuz|$(cd "$lt/asm/out" && pwd -P)/initrd.img|root=PARTLABEL=silo-boot ro console=ttyS0 silo.layers=3" \
  "$("$REPO/dist/silo-core" layered_disk boot "$lt/asm/out" --arch amd64 2>&1 | tr '\t' '|')"
"$REPO/dist/silo-core" layered_disk boot "$lt/asm/out" --arch arm64 >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq       "layered boot: another architecture's image is refused" "2" "$lt_rc"
assert_contains "layered boot: architecture refusal names both" "$(cat "$lt/asm/err")" "is a amd64 image, not arm64"
cp -R "$lt/asm/out" "$lt/asm/tamper"
printf 'x' >> "$lt/asm/tamper/initrd.img"
"$REPO/dist/silo-core" layered_disk boot "$lt/asm/tamper" --arch amd64 >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq       "layered boot: a changed initramfs fails the SHA256 check" "2" "$lt_rc"
assert_contains "layered boot: SHA256 refusal names the file" "$(cat "$lt/asm/err")" "initrd.img: SHA256 does not match"
jq '.version = 1 | del(.boot)' "$lt/asm/out/manifest.json" > "$lt/asm/tamper/manifest.json"
"$REPO/dist/silo-core" layered_disk check "$lt/asm/tamper" >/dev/null 2>"$lt/asm/err"; lt_rc=$?
assert_eq       "layered boot: a version 1 artifact is refused" "2" "$lt_rc"
assert_contains "layered boot: version 1 refusal says rebuild" "$(cat "$lt/asm/err")" "rebuild it: ./bootable.sh --layout layered"
"$REPO/dist/silo-core" layered_disk assemble --out "$lt/asm/arm" --boot-fs "$lt/asm/in/boot.ext4" \
  --kernel "$lt/asm/in/vmlinuz" --initrd "$lt/asm/in/initrd.img" --arch arm64 \
  --cmdline "root=PARTLABEL=silo-boot ro console=ttyAMA0 silo.layers=1" \
  --layer "sha256:$(printf '0%.0s' {1..64})=$lt/asm/layers/0.erofs" >/dev/null 2>&1; lt_rc=$?
assert_eq       "layered boot: arm64 assembles without GRUB" "0" "$lt_rc"
assert_contains "layered boot: arm64 boots through -kernel with the arm64 console" \
  "$("$REPO/dist/silo-core" layered_disk boot "$lt/asm/arm" --arch arm64 2>&1)" "console=ttyAMA0"
assert_eq       "layered boot: arm64 head has a protective MBR and no boot code" "0000 55aa" \
  "$(python3 -c 'import sys; h=open(sys.argv[1],"rb").read(512); print(h[0:2].hex(), h[510:512].hex())' "$lt/asm/arm/head.img")"
"$REPO/dist/silo-core" layered_disk assemble --out "$lt/asm/bad" --boot-fs "$lt/asm/in/boot.ext4" \
  --boot-img "$lt/asm/in/boot.img" --kernel "$lt/asm/in/vmlinuz" --initrd "$lt/asm/in/initrd.img" --cmdline x \
  --layer "sha256:$(printf '0%.0s' {1..64})=$lt/asm/layers/0.erofs" >/dev/null 2>&1; lt_rc=$?
assert_eq       "layered boot: --boot-img without --core-img exits 2" "2" "$lt_rc"

printf 'x' >> "$lt/asm/layers/1.erofs"
"$REPO/dist/silo-core" layered_disk check "$lt/asm/out" >/dev/null 2>&1; lt_rc=$?
assert_eq "layered disk: check refuses a changed layer file" "2" "$lt_rc"

# saved-image listing (podman save --format docker-dir --uncompressed)
mkdir -p "$lt/saved"
python3 - "$lt/saved" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1]); a, b, c = "a" * 64, "b" * 64, "c" * 64
(d / c).write_text(json.dumps({"rootfs": {"diff_ids": [f"sha256:{a}", f"sha256:{b}"]}}))
t = "application/vnd.docker.image.rootfs.diff.tar"
(d / "manifest.json").write_text(json.dumps({"config": {"digest": f"sha256:{c}"},
                                             "layers": [{"mediaType": t, "digest": f"sha256:{a}"},
                                                        {"mediaType": t, "digest": f"sha256:{b}"}]}))
PY
assert_eq "layered disk: saved layers bottom first" "$(printf 'a%.0s' {1..64}) $(printf 'b%.0s' {1..64})" \
  "$("$REPO/dist/silo-core" layered_disk layers "$lt/saved" | jq -r '[.[].path] | join(" ")')"
sed -i 's/diff.tar/diff.tar.gzip/' "$lt/saved/manifest.json"
"$REPO/dist/silo-core" layered_disk layers "$lt/saved" >/dev/null 2>&1; lt_rc=$?
assert_eq "layered disk: compressed layers are refused" "2" "$lt_rc"

# --- lib/vm-disks.sh + silo-core seed_disk: the portable seed disk keeps virt-customize's order (ticket-130) ---------
mkdir -p "$lt/seed/bin" "$lt/seed/src/.claude/sub" "$lt/seed/x"
printf 'ssh-ed25519 AAAATEST user@host\n' > "$lt/seed/key.pub"
printf '{"k":1}\n' > "$lt/seed/src/.claude/sub/settings.json"; chmod 640 "$lt/seed/src/.claude/sub/settings.json"
ln -s sub/settings.json "$lt/seed/src/.claude/link"
for gb in guestfish virt-customize virt-make-fs guestmount; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/guestfs"\nexit 1\n' "$gb" "$lt/seed" > "$lt/seed/bin/$gb"
done
chmod +x "$lt/seed/bin/"*
PATH="$lt/seed/bin:$PATH" bash -c '. "$1/lib/vm-disks.sh"; siloai_vm_layered_seed "$2/x" "$2/seed.img" \
  --run-command "rm -rf /home/dev; install -d /home/dev" --copy-in "$2/src/.claude:/home/dev" --mkdir /opt/x \
  --ssh-inject "dev:file:$2/key.pub" --run-command "chown -R dev:dev /home/dev"' _ "$REPO" "$lt/seed"; lt_rc=$?
assert_eq "layered seed: exits 0" "0" "$lt_rc"
assert    "layered seed: no libguestfs tool runs" test ! -e "$lt/seed/guestfs"
assert_eq "layered seed: the seed disk is 0600" "600" "$(stat -c %a "$lt/seed/seed.img" 2>/dev/null)"
assert_eq "layered seed: the seed disk is whole sectors" "0" "$(( $(stat -c %s "$lt/seed/seed.img" 2>/dev/null || echo 1) % 512 ))"
assert    "layered seed: the host copy of seed.sh is removed" test ! -e "$lt/seed/x/seed.sh"
lt_members="$("$REPO/dist/silo-core" seed_disk list "$lt/seed/seed.img" 2>&1)"
assert_contains "layered seed: seed.sh root-only" "$lt_members" "-rwx------ 0:0 seed.sh"
assert_contains "layered seed: per-launch nonce root-only" "$lt_members" "-rw------- 0:0 nonce"
assert_contains "layered seed: copy step directory 0755 (cp -a gives DEST its mode)" "$lt_members" "drwxr-xr-x 0:0 files/1"
assert_contains "layered seed: copied file keeps its mode, owned by root" "$lt_members" "-rw-r----- 0:0 files/1/.claude/sub/settings.json"
assert_contains "layered seed: symlink kept" "$lt_members" "lrwxrwxrwx 0:0 files/1/.claude/link"
mkdir -p "$lt/seed/unpack"
tar -x --no-same-owner -f "$lt/seed/seed.img" -C "$lt/seed/unpack" 2>"$lt/seed/tar.err"; lt_rc=$?
assert_eq "layered seed: GNU tar reads the raw disk" "0:" "$lt_rc:$(cat "$lt/seed/tar.err")"
lt_seed="$(cat "$lt/seed/unpack/seed.sh" 2>/dev/null)"
lt_order="$(grep -n 'rm\\ -rf\|cp -a\|chown\\ -R' "$lt/seed/unpack/seed.sh" 2>/dev/null | cut -d: -f1 | tr '\n' ' ')"
assert_eq       "layered seed: removal, copy, chown keep their order" "3 4 9 " "$lt_order"
assert_contains "layered seed: copy waits in the root-only staging dir" "$lt_seed" "cp -a -- /var/lib/siloai-seed/files/1/. /home/dev/"
assert_contains "layered seed: key appended for the user" "$lt_seed" "ssh-ed25519\\ AAAATEST\\ user@host"
assert_eq       "layered seed: copied content intact" '{"k":1}' "$(cat "$lt/seed/unpack/files/1/.claude/link" 2>/dev/null)"
assert "layered seed: script is bash-valid" bash -n "$lt/seed/unpack/seed.sh"
PATH="$lt/seed/bin:$PATH" bash -c '. "$1/lib/vm-disks.sh"; siloai_vm_layered_seed "$2/x" "$2/u.img" --selinux-relabel x' _ "$REPO" "$lt/seed" 2>/dev/null; lt_rc=$?
assert_eq "layered seed: an unsupported virt-customize op exits 2" "2" "$lt_rc"
"$REPO/dist/silo-core" seed_disk build --out "$lt/seed/bad.img" --script "$lt/seed/key.pub" --file "../1=$lt/seed/key.pub" >/dev/null 2>&1; lt_rc=$?
assert_eq "layered seed: a non-numeric copy step exits 2" "2" "$lt_rc"
assert    "layered seed: a refused build leaves no partial disk" test ! -e "$lt/seed/bad.img" -a ! -e "$lt/seed/.bad.img.partial"

# the guest side: siloai-launch-seed.service waits for the seed disk named on the kernel command line, and the
# launch-seed script unpacks it root-only, runs seed.sh and removes the unpacked copy
lt_unit="$(bash -c '. "$1"; bootable_layered_seed_unit' _ "$REPO/lib/bootable/common.sh")"
assert_contains "launch-seed unit: active only with silo.seed=1" "$lt_unit" "ConditionKernelCommandLine=silo.seed=1"
assert_absent   "launch-seed unit: no device dependency that could skip FailureAction" "$lt_unit" "Requires="
lt_dropin="$(bash -c '. "$1"; bootable_layered_ssh_dropin; echo "${BOOTABLE_LAYERED_SSH_UNITS[*]}"' _ "$REPO/lib/bootable/common.sh")"
assert_contains "launch-seed: sshd requires the seed unit" "$lt_dropin" "Requires=siloai-launch-seed.service"
assert_contains "launch-seed: sshd starts after the seed unit" "$lt_dropin" "After=siloai-launch-seed.service"
assert_eq       "launch-seed: only the sshd daemon units get the drop-in (a socket after the seed is a cycle)" "ssh.service sshd.service ssh@.service sshd@.service" "$(printf %s "$lt_dropin" | tail -1)"
assert_contains "launch-seed unit: runs before sshd" "$lt_unit" "Before=ssh.service sshd.service"
assert_contains "launch-seed unit: a failed seed powers the guest off" "$lt_unit" "FailureAction=poweroff-force"
lt_gs="$lt/seed/guest"; mkdir -p "$lt_gs"
bash -c '. "$1"; bootable_layered_seed_script' _ "$REPO/lib/bootable/common.sh" \
  | sed -e "s#/dev/disk/by-id/virtio-siloseed#$lt_gs/seed.img#" -e "s#/var/lib/siloai-seed#$lt_gs/unpacked#" \
        -e "s#> /dev/console#>> $lt_gs/console#" -e "s#/sys/block/#$lt_gs/sys/#" -e 's/ -o root -g root//' > "$lt_gs/launch-seed"
assert "launch-seed script: bash-valid" bash -n "$lt_gs/launch-seed"
mkdir -p "$lt_gs/sys"
lt_nonce=0123456789abcdef0123456789abcdef
printf 'echo "ran $(stat -c %%a %q)" > %q\n' "$lt_gs/unpacked" "$lt_gs/marker" > "$lt_gs/seed.sh"
"$REPO/dist/silo-core" seed_disk build --out "$lt_gs/seed.img" --script "$lt_gs/seed.sh" --nonce "$lt_nonce" >/dev/null
bash "$lt_gs/launch-seed"; lt_rc=$?
assert_eq "launch-seed script: exits 0" "0" "$lt_rc"
assert_eq "launch-seed script: seed.sh ran from a 0700 directory" "ran 700" "$(cat "$lt_gs/marker" 2>/dev/null)"
assert    "launch-seed script: the unpacked seed is removed" test ! -e "$lt_gs/unpacked"
assert_eq "launch-seed script: the launch nonce is printed on its own line once applied" "siloai-seed-consumed $lt_nonce" "$(grep -v '^$' "$lt_gs/console" 2>/dev/null)"
# the seed device stays in /sys/block: the unit waits, then fails (FailureAction powers the guest off before sshd)
: > "$lt_gs/console"; mkdir "$lt_gs/sys/seed.img"
SILOAI_SEED_DETACH_WAIT=3 bash "$lt_gs/launch-seed" 2>"$lt_gs/err"; lt_rc=$?
assert_eq       "launch-seed script: a seed device never detached fails the unit" "1" "$lt_rc"
assert_contains "launch-seed script: the attached device is named" "$(cat "$lt_gs/err")" "seed device seed.img is still attached"
assert_contains "launch-seed script: the marker came before the wait" "$(cat "$lt_gs/console")" "siloai-seed-consumed $lt_nonce"
assert          "launch-seed script: nothing unpacked left while waiting for the detach" test ! -e "$lt_gs/unpacked"
: > "$lt_gs/console"
( sleep 2; rmdir "$lt_gs/sys/seed.img" ) &
SILOAI_SEED_DETACH_WAIT=100 bash "$lt_gs/launch-seed" 2>/dev/null; lt_rc=$?
wait
assert_eq       "launch-seed script: a seed device detached during the wait passes" "0" "$lt_rc"
assert          "launch-seed script: the marker is repeated while the device stays attached (a mangled copy is not the last chance)" \
  test "$(grep -c "^siloai-seed-consumed $lt_nonce\$" "$lt_gs/console")" -ge 2
printf 'touch %q\n' "$lt_gs/ran-nononce" > "$lt_gs/seed.sh"
"$REPO/dist/silo-core" seed_disk build --out "$lt_gs/seed.img" --script "$lt_gs/seed.sh" >/dev/null
bash "$lt_gs/launch-seed" 2>"$lt_gs/err"; lt_rc=$?
assert_eq       "launch-seed script: a seed without the launch nonce fails the unit" "1" "$lt_rc"
assert          "launch-seed script: seed.sh does not run without the launch nonce" test ! -e "$lt_gs/ran-nononce"
"$REPO/dist/silo-core" seed_disk build --out "$lt_gs/x.img" --script "$lt_gs/seed.sh" --nonce XYZ >/dev/null 2>&1; lt_rc=$?
assert_eq       "layered seed: a malformed nonce is refused" "2" "$lt_rc"
printf 'exit 3\n' > "$lt_gs/seed.sh"
"$REPO/dist/silo-core" seed_disk build --out "$lt_gs/seed.img" --script "$lt_gs/seed.sh" --nonce "$lt_nonce" >/dev/null
bash "$lt_gs/launch-seed" 2>/dev/null; lt_rc=$?
assert_eq "launch-seed script: a failing seed.sh fails the unit" "3" "$lt_rc"
assert    "launch-seed script: removed after a failure too" test ! -e "$lt_gs/unpacked"
mv "$lt_gs/seed.img" "$lt_gs/seed.keep"
SILOAI_SEED_WAIT=2 bash "$lt_gs/launch-seed" 2>"$lt_gs/err"; lt_rc=$?
assert_eq       "launch-seed script: a missing seed disk fails the unit" "1" "$lt_rc"
assert_contains "launch-seed script: missing disk is named" "$(cat "$lt_gs/err")" "silo.seed=1 but no seed disk"
head -c 4096 /dev/urandom > "$lt_gs/seed.img"
bash "$lt_gs/launch-seed" 2>/dev/null; lt_rc=$?
assert          "launch-seed script: an invalid seed disk fails the unit" test "$lt_rc" != 0
assert          "launch-seed script: nothing left after an invalid seed" test ! -e "$lt_gs/unpacked"

# --- silo-vm.sh: layout selection, layered and project launches against stubs ----------------------------------
vl="$lt/vm"; mkdir -p "$vl/bin" "$vl/dist" "$vl/home" "$vl/proj" "$vl/log"
lt_arch="$(siloai_arch)"
: > "$vl/dist/siloai-debian-bootable-$lt_arch.qcow2"
cp -R "$lt/asm/out" "$vl/dist/siloai-debian-bootable-$lt_arch.layered"; cp -R "$lt/asm/layers" "$vl/dist/layers"
head -c 8192 /dev/zero | tr '\0' B > "$vl/dist/layers/1.erofs"
# WHY: the QEMU stub keeps a copy of the seed disk and its path, so the checks can read what the guest would get
# and whether the host copy outlived the seed handshake. qmp_fake.py plays the guest's console marker and QMP.
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  cat > "$vl/bin/$vb" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$VMT_LOG/qemu"
for a; do case "$a" in file=*/seed.img,*) f="${a#file=}"; f="${f%%,*}"; cp "$f" "$VMT_LOG/seed.copy"; echo "$f" > "$VMT_LOG/seed.path" ;; esac; done
python3 "$VMT_QMP_FAKE" "$@"
exec sleep 30
EOF
done
export VMT_QMP_FAKE="$REPO/test/fixtures/qmp_fake.py"
printf '#!/bin/sh\necho "virt-customize $*" >> "$VMT_LOG/calls"\n' > "$vl/bin/virt-customize"
for gb in guestfish virt-make-fs guestmount; do
  printf '#!/bin/sh\necho "%s $*" >> "$VMT_LOG/calls"\nexit 1\n' "$gb" > "$vl/bin/$gb"
done
printf '#!/bin/sh\necho "qemu-img $*" >> "$VMT_LOG/calls"\ncase "$1" in info) [ -z "${VMT_LOCKED:-}" ] || exit 1; exit 0 ;; esac\nout=""; for a; do case "$a" in /*.qcow2|/*.partial) out="$a" ;; esac; done\n[ -z "$out" ] || : > "$out"\n' > "$vl/bin/qemu-img"
printf '#!/bin/sh\nexit 1\n' > "$vl/bin/gh"
cat > "$vl/bin/virtiofsd" <<'EOF'
#!/bin/sh
echo "virtiofsd $*" >> "$VMT_LOG/calls"
for a; do case "$a" in --socket-path=*) s="${a#--socket-path=}" ;; esac; done
exec python3 -c 'import socket,sys,time; x=socket.socket(socket.AF_UNIX); x.bind(sys.argv[1]); time.sleep(30)' "$s"
EOF
cat > "$vl/bin/ssh" <<'SSH'
#!/bin/sh
for a; do last="$a"; done
[ "$last" = true ] || printf '%s\n' "$last" >> "$VMT_LOG/ssh"
echo "$last" >> "$VMT_LOG/ssh.any"
[ ! -s "$VMT_LOG/seed.path" ] || [ ! -e "$(cat "$VMT_LOG/seed.path")" ] || echo left >> "$VMT_LOG/seed.left"
[ ! -s "$VMT_LOG/seed.path" ] || grep -q '"device_del"' "$VMT_LOG/qmp" 2>/dev/null || echo "$last" >> "$VMT_LOG/ssh.early"
case "$last" in *"systemctl cat silo-browser"*) [ -z "${VMT_NO_BROWSER_UNIT:-}" ] || exit 1 ;; esac
exit 0
SSH
# scp: uploads are logged
cat > "$vl/bin/scp" <<'SCP'
#!/bin/sh
src=""; dst=""; for a; do src="$dst"; dst="$a"; done
printf 'upload %s %s\n' "$src" "$dst" >> "$VMT_LOG/scp"
SCP
chmod +x "$vl/bin/"*
# vl_seed — the members and seed.sh of the seed disk the last launch handed to QEMU
vl_seed() {
  [ -f "$vl/log/seed.copy" ] || return 0
  "$REPO/dist/silo-core" seed_disk list "$vl/log/seed.copy"
  tar -xOf "$vl/log/seed.copy" seed.sh
}
vl_run() {
  local dir="$1"; shift
  rm -f "$vl/log/"*
  (cd "$dir" && env -u SILOAI_DATA_PROFILE PATH="$vl/bin:$PATH" VMT_LOG="$vl/log" HOME="$vl/home" \
     SILOAI_DIST="$vl/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_VM_EXEC=true SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs "$@" \
     timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vl/log/err")
}
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "never"
EOF
assert_contains "vm layout: auto picks the layered artifact" \
  "$(cd "$vl/proj" && SILOAI_DRYRUN=1 SILOAI_DIST="$vl/dist" SILOAI_IMAGE=siloai-debian:latest "$REPO/silo-vm.sh" claude 2>&1)" \
  "silo-vm: layout=layered disk=$vl/dist/siloai-debian-bootable-$lt_arch.layered/disk.vmdk"
assert_contains "vm layout: SILOAI_VM_LAYOUT=ext4 keeps the golden qcow2" \
  "$(cd "$vl/proj" && SILOAI_DRYRUN=1 SILOAI_VM_LAYOUT=ext4 SILOAI_DIST="$vl/dist" SILOAI_IMAGE=siloai-debian:latest "$REPO/silo-vm.sh" claude 2>&1)" \
  "silo-vm: layout=ext4 disk=$vl/dist/siloai-debian-bootable-$lt_arch.qcow2"
(cd "$vl/proj" && SILOAI_DRYRUN=1 SILOAI_VM_LAYOUT=btrfs SILOAI_IMAGE=siloai-debian:latest "$REPO/silo-vm.sh" claude >/dev/null 2>&1); lt_rc=$?
assert_eq "vm layout: a bad SILOAI_VM_LAYOUT exits 2" "2" "$lt_rc"

vl_run "$vl/proj"; lt_rc=$?
lt_qemu="$(cat "$vl/log/qemu" 2>/dev/null)"; lt_calls="$(cat "$vl/log/calls" 2>/dev/null)"
assert_eq       "vm layered: stub launch exits 0" "0" "$lt_rc"
lt_ld="$vl/dist/siloai-debian-bootable-$lt_arch.layered"; lt_ldp="$(cd "$lt_ld" && pwd -P)"
assert_contains "vm layered: VMDK attached read-only, no bootindex" "$lt_qemu" \
  "-drive file=$lt_ld/disk.vmdk,format=vmdk,if=none,id=boot0,readonly=on -device virtio-blk-pci,drive=boot0 "
assert_absent   "vm layered: no disk boots through the BIOS" "$lt_qemu" "bootindex"
assert_contains "vm layered: direct kernel boot with the seed flag" "$lt_qemu" \
  "-kernel $lt_ldp/vmlinuz -initrd $lt_ldp/initrd.img -append root=PARTLABEL=silo-boot ro console=ttyS0 silo.layers=3 silo.seed=1 "
assert_contains "vm layered: seed disk attached read-only as virtio serial siloseed" "$lt_qemu" \
  "/seed.img,format=raw,if=none,id=seed0,readonly=on -device virtio-blk-pci,drive=seed0,id=seed0dev,serial=siloseed"
assert          "vm layered: the host seed disk is gone before the first ssh attempt" test ! -e "$vl/log/seed.left"
assert          "vm layered: no ssh attempt before the seed device_del" test ! -e "$vl/log/ssh.early"
assert          "vm layered: ssh is tried after the detach" test -s "$vl/log/ssh.any"
assert_contains "vm layered: QMP socket for the seed detach" "$lt_qemu" "-qmp unix:"
assert_contains "vm layered: the seed device has an id for hot-unplug" "$lt_qemu" "-device virtio-blk-pci,drive=seed0,id=seed0dev,serial=siloseed "
lt_qmp="$(cat "$vl/log/qmp" 2>/dev/null)"
assert_contains "vm layered: the seed device is hot-unplugged over QMP" "$lt_qmp" '"execute": "device_del", "arguments": {"id": "seed0dev"}'
assert_absent   "vm layered: a released device needs no drive_del" "$lt_qmp" "drive_del"
assert_contains "vm layered: the detach is checked with query-block" "$lt_qmp" '"execute": "query-block"'
assert_contains "vm layered: the launch waited for the guest's seed marker" "$(cat "$vl/log/err")" "waiting for the guest to consume the seed disk"
# query-block after device_del, in the shapes real QEMU returns: an empty backend ("device": "", no "inserted") holds
# no seed bytes and passes; a still-inserted medium, or a guest that never releases the device, stops the launch.
VMT_QMP_STATE=empty vl_run "$vl/proj"; lt_rc=$?
assert_eq       "vm layered: an empty seed backend left in query-block counts as detached" "0" "$lt_rc"
assert          "vm layered: empty backend: no ssh attempt before the detach" test ! -e "$vl/log/ssh.early"
VMT_QMP_STATE=inserted vl_run "$vl/proj"; lt_rc=$?
assert_eq       "vm layered: a seed medium still inserted stops the launch" "1" "$lt_rc"
assert_contains "vm layered: the stuck seed is named" "$(cat "$vl/log/err")" "could not detach the seed disk"
assert_contains "vm layered: the inserted seed is reported" "$(cat "$vl/log/err")" "seed drive seed0"
assert          "vm layered: no ssh attempt at all after a failed seed detach (inserted)" test ! -e "$vl/log/ssh.any"
VMT_QMP_STATE=noack SILOAI_VM_SEED_DETACH_TIMEOUT=1 vl_run "$vl/proj"; lt_rc=$?
assert_eq       "vm layered: a guest that never releases the seed stops the launch" "1" "$lt_rc"
assert_contains "vm layered: the unreleased seed is named" "$(cat "$vl/log/err")" "did not release seed device seed0dev"
assert_contains "vm layered: QEMU's seed descriptor is closed anyway" "$(cat "$vl/log/qmp" 2>/dev/null)" '"command-line": "drive_del seed0"'
assert          "vm layered: no ssh attempt at all after an unreleased seed" test ! -e "$vl/log/ssh.any"
VMT_NO_SEED_MARKER=1 SILOAI_VM_SEED_TIMEOUT=1 vl_run "$vl/proj"; lt_rc=$?
assert_eq       "vm layered: a guest that never reports the seed consumed stops the launch" "1" "$lt_rc"
assert_contains "vm layered: the missing seed marker is named" "$(cat "$vl/log/err")" "never consumed the seed disk"
assert          "vm layered: no detach and no ssh attempt without the seed marker" test ! -e "$vl/log/qmp" -a ! -e "$vl/log/ssh.any"
vl_run "$vl/proj" >/dev/null
lt_seedv="$(vl_seed)"
assert_contains "vm layered: the guest launcher is on the seed disk" "$lt_seedv" "/silo-vm-run"
assert_contains "vm layered: the ssh key is injected by seed.sh" "$lt_seedv" "authorized_keys"
assert_contains "vm layered: per-launch upper is the qcow2 overlay disk" "$lt_qemu" "format=qcow2,if=none,id=upper0 -device virtio-blk-pci,drive=upper0,serial=siloupper"
assert_contains "vm layered: upper backed by the upper template" "$lt_calls" \
  "qemu-img create -q -f qcow2 -b $vl/dist/siloai-debian-bootable-$lt_arch.layered/upper.qcow2 -F qcow2"
assert_absent   "vm layered: no libguestfs tool runs at launch" "$lt_calls" "guestfish"
assert_absent   "vm layered: virt-customize is not used" "$lt_calls" "virt-customize"
cp -R "$lt_ld" "$vl/tampered"; printf 'x' >> "$lt_ld/vmlinuz"
vl_run "$vl/proj"; lt_rc=$?
assert_eq       "vm layered: a changed kernel stops the launch" "1" "$lt_rc"
assert_contains "vm layered: changed kernel says rebuild" "$(cat "$vl/log/err")" "incomplete or changed"
assert_absent   "vm layered: no QEMU after a failed SHA256 check" "$(cat "$vl/log/qemu" 2>/dev/null)" "-kernel"
mv "$lt_ld" "$vl/tampered.bad"; mv "$vl/tampered" "$lt_ld"
SILOAI_VM_LAYOUT=ext4 vl_run "$vl/proj"
assert_contains "vm ext4: virt-customize runs without the appliance network" "$(cat "$vl/log/calls" 2>/dev/null)" "virt-customize --no-network -a"
clr_cfg

# project tree: shared home + workspace, cd into the launch dir; no /nix disk or devShell (adr-012)
mkdir -p "$vl/trees/a/.silo" "$vl/trees/a/app/sub" "$vl/trees/b/.silo" "$vl/trees/b/app"
for tr in a b; do
  printf 'version: 1\n' > "$vl/trees/$tr/.silo/silo.yaml"; chmod 600 "$vl/trees/$tr/.silo/silo.yaml"
  git -C "$vl/trees/$tr/app" init -q 2>/dev/null
done
vl_run "$vl/trees/a/app/sub"; lt_rc=$?
lt_ssh="$(cat "$vl/log/ssh" 2>/dev/null)"; lt_calls="$(cat "$vl/log/calls" 2>/dev/null)"; lt_qemu="$(cat "$vl/log/qemu" 2>/dev/null)"
assert_eq       "vm project: stub launch exits 0" "0" "$lt_rc"
assert_contains "vm project: workspace shared at its host path" "$lt_ssh" "--share virtiofs --workdir $vl/trees/a/app "
assert_contains "vm project: starts in the launch directory" "$lt_ssh" "--cd $vl/trees/a/app/sub"
assert_contains "vm project: home shared at /home/dev" "$lt_ssh" "--home-share virtiofs"
assert_contains "vm project: scoped HOME/XDG in the guest" "$lt_ssh" "--scoped"
assert_absent   "vm project: no Nix options reach the guest launcher" "$lt_ssh" "--nix"
assert_absent   "vm project: no /nix disk attached" "$lt_qemu" "serial=silonix"
assert_absent   "vm project: no silo-nix-env staged" "$(vl_seed)" "silo-nix-env"
assert_contains "vm project: the root-owned key file is on the seed disk" "$(vl_seed)" "files/2/dev"
assert_contains "vm project: virtiofsd shares the workspace" "$lt_calls" "--shared-dir $vl/trees/a/app"
assert_contains "vm project: virtiofsd shares the project home" "$lt_calls" "--shared-dir $vl/trees/a/.silo-home"
assert_contains "vm project: home share tagged home" "$lt_qemu" "chardev=vfs1,tag=home"
assert          "vm project: the home was prepared on the host" test -d "$vl/trees/a/.silo-home"
assert_absent   "vm project: no key written into the project home" "$(ls -A "$vl/trees/a/.silo-home" 2>/dev/null)" ".ssh"
assert_absent   "vm project: no secret env file under the shared home" "$lt_ssh" "--env-file /home/dev/"
vl_run "$vl/trees/b/app"; lt_rc=$?
assert_eq       "vm project: another tree launches" "0" "$lt_rc"
assert_contains "vm project: another tree shares its own workspace" "$(cat "$vl/log/ssh" 2>/dev/null)" "--workdir $vl/trees/b/app "
printf 'version: 1\nnix: off\n' > "$vl/trees/a/.silo/silo.yaml"
vl_run "$vl/trees/a/app"; lt_rc=$?
assert_eq       "vm project: a removed nix key is refused" "2" "$lt_rc"
assert_contains "vm project: the refusal names adr-012" "$(cat "$vl/log/err")" "removed (adr-012)"
printf 'version: 1\nhome: none\n' > "$vl/trees/a/.silo/silo.yaml"
vl_run "$vl/trees/a/app"
assert_absent   "vm project: home: none shares no home" "$(cat "$vl/log/ssh" 2>/dev/null)" "--home-share"
printf 'version: 1\nvariants:\n  locked:\n    harden: true\n    network: none\n' > "$vl/trees/a/.silo/silo.yaml"
SILOAI_VARIANT=locked vl_run "$vl/trees/a/app"; lt_rc=$?
if [ "$lt_rc" = 0 ]; then
  lt_ssh="$(cat "$vl/log/ssh" 2>/dev/null)"
  assert_contains "vm project variant: hardened control user and strict shares" "$lt_ssh" "--strict"
  assert_contains "vm project variant: hardened drop to dev" "$lt_ssh" "--harden --preserve"
  assert_contains "vm project variant: network restricted" "$(cat "$vl/log/qemu" 2>/dev/null)" "restrict=on"
  lt_seedv="$(vl_seed)"
  assert_contains "vm project variant: the per-launch host key travels on the seed disk" "$lt_seedv" "-rw------- 0:0 files/1/ssh_host_ed25519_key"
  assert_contains "vm project variant: sshd admits only the control user" "$lt_seedv" 'AllowUsers\ silo-control'
  assert_absent   "vm project variant: no libguestfs tool runs" "$(cat "$vl/log/calls" 2>/dev/null)" "guestfish"
else
  assert_contains "vm project variant: hardening refused only for a host reason" "$(cat "$vl/log/err")" "hardening"
fi
printf 'version: 1\nbrowser: true\n' > "$vl/trees/a/.silo/silo.yaml"
(cd "$vl/trees/a/app" && SILOAI_DRYRUN=1 env -u SILOAI_DATA_PROFILE HOME="$vl/home" "$REPO/silo-vm.sh" claude >"$vl/log/out" 2>&1); lt_rc=$?
assert_eq       "vm project browser: planned for the VM runtime (Option A)" "0" "$lt_rc"
assert_contains "vm project browser: bridged over ssh -R" "$(cat "$vl/log/out")" "over ssh -R 127.0.0.1:9222 and 127.0.0.1:8931"
(cd "$vl/trees/a/app" && SILOAI_DRYRUN=1 SILOAI_VM_BROWSER=image env -u SILOAI_DATA_PROFILE HOME="$vl/home" "$REPO/silo-vm.sh" claude >"$vl/log/out" 2>&1); lt_rc=$?
assert_eq       "vm project browser: Option B selectable" "0" "$lt_rc"
assert_contains "vm project browser: Option B uses the in-VM browser" "$(cat "$vl/log/out")" "browser in the VM image (silo-browser.service"
(cd "$vl/trees/a/app" && SILOAI_DRYRUN=1 SILOAI_VM_BROWSER=chrome env -u SILOAI_DATA_PROFILE HOME="$vl/home" "$REPO/silo-vm.sh" claude >/dev/null 2>&1); lt_rc=$?
assert_eq       "vm project browser: bad SILOAI_VM_BROWSER exits 2" "2" "$lt_rc"
SILOAI_VM_BROWSER=image VMT_NO_BROWSER_UNIT=1 vl_run "$vl/trees/a/app"; lt_rc=$?
assert_eq       "vm project browser: Option B on an image without the browser exits 2" "2" "$lt_rc"
assert_contains "vm project browser: Option B missing browser is explained" "$(cat "$vl/log/err")" "rebuild it with ./bootable.sh --browser"
assert_contains "project_home: plan accepts the vm runtime" \
  "$("$REPO/dist/silo-core" project_home plan --start "$vl/trees/b/app" --home "$vl/home" --runtime vm 2>&1)" '"runtime": "vm"'

# A-F1: a stale socket or pipe in a project home cache no longer stops a VM launch; the flagged cache directories
# reach the guest launcher as --home-mask on the fresh launch and are masked again on a reconnect. The QEMU stub keeps
# a qemu argv so the registry trusts the kept VM.
mkdir -p "$vl/binp" "$vl/trees/c/.silo" "$vl/trees/c/app" "$vl/trees/c/.silo-home/.cache/fifo" "$vl/trees/c/.silo-home/.cache/sock"
cp "$vl/bin/"* "$vl/binp/"
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  printf '#!/usr/bin/env bash\npython3 "$VMT_QMP_FAKE" "$@"\nexec -a "$0" python3 -c "import time; time.sleep(120)" "$@"\n' > "$vl/binp/$vb"
done
cat > "$vl/binp/ssh" <<'SSH'
#!/bin/sh
for a; do last="$a"; done
[ "$last" = true ] || printf '%s\n' "$last" >> "$VMT_LOG/ssh"
case "$last" in *"--masks-only"*) [ -z "${VMT_MASK_FAIL:-}" ] || exit 2 ;; esac
exit 0
SSH
chmod +x "$vl/binp/"*
printf 'version: 1\n' > "$vl/trees/c/.silo/silo.yaml"; chmod 600 "$vl/trees/c/.silo/silo.yaml"
git -C "$vl/trees/c/app" init -q 2>/dev/null
chmod 700 "$vl/trees/c/.silo-home"; mkfifo "$vl/trees/c/.silo-home/.cache/fifo/p"
(cd "$vl/trees/c/.silo-home/.cache/sock" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("s")')
mk_cfg <<'EOF2'
[defaults]
persist = "always"
EOF2
vlp_run() {
  rm -f "$vl/log/"*
  (cd "$vl/trees/c/app" && env -u SILOAI_DATA_PROFILE PATH="$vl/binp:$PATH" VMT_LOG="$vl/log" HOME="$vl/home" \
     XDG_STATE_HOME="$vl/state" SILOAI_DIST="$vl/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_VM_EXEC=true \
     SILOAI_VM_EXEC_KEEP=1 SILOAI_QEMU_ACCEL=tcg SILOAI_VM_SHARE=virtiofs "$@" \
     timeout 60 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$vl/log/err")
}
vlp_masks="--home-mask .cache/fifo --home-mask .cache/sock"
vlp_run; lt_rc=$?
assert_eq       "vm project masks: a stale pipe and socket in a home cache do not stop the launch" "0" "$lt_rc"
assert_contains "vm project masks: the fresh launch passes the masks to the guest launcher" "$(cat "$vl/log/ssh" 2>/dev/null)" \
  "--home-share virtiofs $vlp_masks "
assert_contains "vm project masks: the masks are reported" "$(cat "$vl/log/err")" "hiding ~/.cache/sock from the agent"
# WHY: a project launch resolves persist=never (lib/launch.sh), so the reconnect branch is reached only through a
# copy of the launcher whose persist policy keeps project VMs; the masking it proves is unchanged.
vlp_repo="$lt/repo-persist"; mkdir -p "$vlp_repo"
tar -C "$REPO" --exclude=./dist --exclude=./.git -cf - . | tar -C "$vlp_repo" -xf -
mkdir -p "$vlp_repo/dist"
cp "$REPO/dist/"silo-core{,.contract} "$vlp_repo/dist/"
assert_contains "vm project masks: the launcher still has the scoped|project persist line to rewrite" "$(cat "$vlp_repo/lib/launch.sh")" \
  'scoped|project) LAUNCH_PERSIST=never; return 0 ;; esac'
sed -i 's/^  case "${DATA_PROFILE:-legacy}" in scoped|project) LAUNCH_PERSIST=never; return 0 ;; esac$/  case "${DATA_PROFILE:-legacy}" in scoped) LAUNCH_PERSIST=never; return 0 ;; esac/' "$vlp_repo/lib/launch.sh"
assert_absent   "vm project masks: the test copy keeps project VMs" "$(cat "$vlp_repo/lib/launch.sh")" "scoped|project) LAUNCH_PERSIST=never"
REPO="$vlp_repo" vlp_run; lt_rc=$?
assert_eq       "vm project masks: a kept project VM launches" "0" "$lt_rc"
assert_contains "vm project masks: the kept VM launch passes the masks" "$(cat "$vl/log/ssh" 2>/dev/null)" "--home-share virtiofs $vlp_masks "
REPO="$vlp_repo" vlp_run; lt_rc=$?
assert_contains "vm project masks: the live VM is reconnected" "$(cat "$vl/log/err")" "reconnecting to live"
assert_eq       "vm project masks: the reconnect exits 0" "0" "$lt_rc"
assert_contains "vm project masks: the reconnect masks the caches again" "$(cat "$vl/log/ssh" 2>/dev/null)" \
  "/opt/siloai/bin/silo-vm-run --masks-only $vlp_masks"
assert_eq       "vm project masks: the masks precede the reconnected command" "--masks-only" \
  "$(grep -oE -- '--masks-only|cd [^ ]+' "$vl/log/ssh" | sed -n '1p')"
REPO="$vlp_repo" vlp_run VMT_MASK_FAIL=1; lt_rc=$?
assert_eq       "vm project masks: a reconnect whose masks fail exits 2" "2" "$lt_rc"
assert_absent   "vm project masks: no command runs in a VM whose masks failed" "$(cat "$vl/log/ssh" 2>/dev/null)" "cd "
vlp_reg="$(ls "$vl/state/siloai/vms/"*.json 2>/dev/null | sed -n '1p')"
if [ -n "$vlp_reg" ]; then
  vlp_dir="$(dirname "$(siloai_reg_get "$vlp_reg" overlay)")"
  bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; XDG_STATE_HOME="$2" siloai_vm_stop_file "$3"' _ "$REPO" "$vl/state" "$vlp_reg" >/dev/null 2>&1
  case "$vlp_dir" in /tmp/siloai-vm.?*) rm -rf "$vlp_dir" ;; esac
fi
clr_cfg

# --- guest launcher: home share, start dir, no devShell wrapper -------------------------------------------------
gl="$lt/guest"; mkdir -p "$gl/bin" "$gl/wd/sub"
printf '%s\n' '#!/bin/bash' 'printf "sudo %s\n" "$*" >> "$GL_LOG"' 'case "$1" in --preserve-env=*) shift ;; esac' \
  'case "$1" in mkdir|mount) exit 0 ;; esac' 'exec "$@"' > "$gl/bin/sudo"
printf '%s\n' '#!/bin/bash' 'printf "tmux %s|pwd=%s\n" "$*" "$PWD" >> "$GL_LOG"' > "$gl/bin/tmux"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$gl/bin/mountpoint"
printf '%s\n' '#!/bin/sh' '[ -n "${GL_MOUNTED:-}" ] || exec /usr/bin/findmnt "$@"' 'exit 0' > "$gl/bin/findmnt"
chmod +x "$gl/bin/"*
(cd / && GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --scoped --share virtiofs \
  --workdir "$gl/wd" --cd "$gl/wd/sub" --home-share virtiofs --tmux claude -- claude x)
gl_log="$(cat "$gl/log" 2>/dev/null)"
assert_contains "silo-vm-run: mounts the project home" "$gl_log" "sudo mount -t virtiofs home /home/dev"
assert_contains "silo-vm-run: starts in --cd" "$gl_log" "|pwd=$gl/wd/sub"
assert_contains "silo-vm-run: the agent starts directly in tmux" "$gl_log" "tmux new -A -s claude claude x"
# A-F1: the guest launcher mounts an empty tmpfs over each --home-mask after the home share, before the agent
# starts; --masks-only applies them alone (a reconnect); a mask that leaves the home is refused.
printf '%s\n' '#!/bin/sh' 'echo 1000' > "$gl/bin/id"
# WHY: GL_REALPATH=deny stands in for the control user, who cannot search the dev-owned 0700 home (EACCES) while
# sudo can; GL_REALPATH=fail fails realpath even under sudo, and GL_STAT_ERR is the error stat then reports.
printf '%s\n' '#!/bin/sh' 'for a; do last="$a"; done' \
  'case "${GL_REALPATH:-}" in' \
  '  deny) [ -n "${GL_ROOT:-}" ] || { echo "realpath: $last: Permission denied" >&2; exit 1; } ;;' \
  '  fail) echo "realpath: $last: failed" >&2; exit 1 ;;' \
  'esac' 'echo "$last"' > "$gl/bin/realpath"
printf '%s\n' '#!/bin/sh' '[ -n "${GL_STAT_ERR:-}" ] || exec /usr/bin/stat "$@"' 'for a; do last="$a"; done' \
  'echo "stat: cannot statx $last: $GL_STAT_ERR" >&2' 'exit 1' > "$gl/bin/stat"
printf '%s\n' '#!/bin/bash' 'printf "sudo %s\n" "$*" >> "$GL_LOG"' 'case "$1" in --preserve-env=*) shift ;; esac' \
  'case "$1" in mkdir|mount) exit 0 ;; esac' 'case "${2:-}" in --mount-mask) exit 0 ;; esac' 'GL_ROOT=1 exec "$@"' > "$gl/bin/sudo"
gl_mask() { printf 'sudo %s --mount-mask /home/dev/%s rw,nosuid,nodev,size=4g,mode=0700,uid=1000,gid=1000' \
  "$(readlink -f "$REPO/rootfs/opt/siloai/bin/silo-vm-run")" "$1"; }
chmod +x "$gl/bin/id" "$gl/bin/realpath" "$gl/bin/stat"
: > "$gl/log"
(cd / && GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --scoped --share virtiofs \
  --workdir "$gl/wd" --home-share virtiofs --home-mask .cache/sock --tmux claude -- claude x)
gl_log="$(cat "$gl/log" 2>/dev/null)"
assert_contains "silo-vm-run: a home mask is an empty tmpfs over the cache" "$gl_log" \
  "$(gl_mask .cache/sock)"
assert_eq       "silo-vm-run: the mask follows the home share and precedes the agent" \
  "sudo mount -t virtiofs home /home/dev|--mount-mask|tmux new" \
  "$(grep -oE '^(sudo mount -t virtiofs home /home/dev|sudo [^ ]+ --mount-mask|tmux new)' "$gl/log" | sed 's/^sudo [^ ]* --mount-mask$/--mount-mask/' | paste -sd '|')"
: > "$gl/log"
(cd / && GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --masks-only --home-mask .cache/fifo); lt_rc=$?
assert_eq       "silo-vm-run: --masks-only exits 0" "0" "$lt_rc"
assert_eq       "silo-vm-run: --masks-only only mounts the masks" \
  "$(gl_mask .cache/fifo)" "$(grep -e '^sudo mount' -e '--mount-mask' "$gl/log")"
: > "$gl/log"
(cd / && GL_REALPATH=deny GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --masks-only --home-mask .cache/sock); lt_rc=$?
assert_eq       "silo-vm-run: a mask the control user cannot see exits 0" "0" "$lt_rc"
assert_eq       "silo-vm-run: a mask the control user cannot see is still mounted" \
  "$(gl_mask .cache/sock)" "$(grep -e '^sudo mount' -e '--mount-mask' "$gl/log")"
: > "$gl/log"
(cd / && GL_REALPATH=fail GL_STAT_ERR="No such file or directory" GL_LOG="$gl/log" PATH="$gl/bin:$PATH" \
  "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --masks-only --home-mask .cache/gone); lt_rc=$?
assert_eq       "silo-vm-run: an absent mask target (ENOENT) is skipped" "0|" "$lt_rc|$(grep -e '^sudo mount' -e '--mount-mask' "$gl/log")"
: > "$gl/log"
(cd / && GL_REALPATH=fail GL_STAT_ERR="Permission denied" GL_LOG="$gl/log" PATH="$gl/bin:$PATH" \
  "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --masks-only --home-mask .cache/sock 2>/dev/null); lt_rc=$?
assert_eq       "silo-vm-run: a mask even sudo cannot inspect stops the launch" "2|" "$lt_rc|$(grep -e '^sudo mount' -e '--mount-mask' "$gl/log")"
(cd / && GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --masks-only --home-mask ../etc >/dev/null 2>&1); lt_rc=$?
assert_eq       "silo-vm-run: a mask outside the home is refused" "2" "$lt_rc"

# A-F1 round 2: mount visibility in one real mount namespace (unshare -Urm stands in for the guest, where sshd
# sessions, the tmux server and the agent share the initial namespace). An agent already running through the
# launcher sees the cache, a separate --masks-only process (a reconnect's ssh session) masks it, and the same
# agent then sees an empty tmpfs; the host copy keeps its contents. A fresh launch masks before the agent starts.
gn="$lt/guestns"; mkdir -p "$gn/bin" "$gn/race" "$gn/rename" "$gn/home/.cache/sock" "$gn/home/.cache/fifo" "$gn/home/.cache/keep" \
  "$gn/home/.cache/race" "$gn/home/.cache/renamed" "$gn/home/.cache/ctl$(printf '\r\v\f')dir"
mkfifo "$gn/home/.cache/fifo/p"; echo kept > "$gn/home/.cache/keep/f"; ln -s /etc "$gn/home/.cache/link"
(cd "$gn/home/.cache/sock" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("s")')
printf '%s\n' '#!/bin/sh' 'case "$1" in --preserve-env=*) shift ;; esac' 'exec "$@"' > "$gn/bin/sudo"
printf '%s\n' '#!/bin/sh' 'echo 0' > "$gn/bin/id"
# WHY: the race realpath validates the mask, then swaps it for a symlink to /etc before the mount, as a workload
# writing its own home can between the launcher's check and its privileged mount.
printf '%s\n' '#!/bin/sh' "out=\"\$($(command -v realpath) \"\$@\")\" || exit \$?" 'for a; do t="$a"; done' \
  'mv "$t" "$t.moved" && ln -s /etc "$t"' 'printf "%s\n" "$out"' > "$gn/race/realpath"
# WHY: the rename mount moves the checked directory away after the descriptor check and leaves a fresh, empty
# directory at the path, so the tmpfs lands on the moved directory and the requested path stays uncovered.
printf '%s\n' '#!/bin/sh' 'for a; do t="$a"; done' 'd="$(readlink "$t")"' 'mv "$d" "$d.moved" && mkdir "$d"' \
  "exec $(command -v mount) \"\$@\"" > "$gn/rename/mount"
chmod +x "$gn/bin/sudo" "$gn/bin/id" "$gn/race/realpath" "$gn/rename/mount"
cat > "$gn/guest.sh" <<'GUEST'
#!/usr/bin/env bash
set -u
launcher="$1" GN="$2"; export GN PATH="$GN/bin:$PATH"
mount -t tmpfs tmpfs /home && mkdir /home/dev && mount --bind "$GN/home" /home/dev || exit 90
view='{ ls -A /home/dev/.cache/sock | tr "\n" " "; echo "|$(ls -A /home/dev/.cache/fifo | tr "\n" " ")|$(findmnt -rn -o FSTYPE --mountpoint /home/dev/.cache/sock)|$(ls -A /home/dev/.cache/keep)"; }'
case "$3" in
  reconnect)
    "$launcher" --scoped --command -- "$view > \"\$GN/before\"; while [ ! -e \"\$GN/go\" ]; do sleep 0.05; done; $view > \"\$GN/after\"" &
    agent=$!
    for _ in $(seq 1 100); do [ -s "$GN/before" ] && break; sleep 0.05; done
    "$launcher" --masks-only --home-mask .cache/fifo --home-mask .cache/sock; echo "masks_rc=$?" > "$GN/masks"
    touch "$GN/go"; wait "$agent" ;;
  fresh)
    "$launcher" --scoped --home-share virtiofs --home-mask .cache/fifo --home-mask .cache/sock --command -- "$view > \"\$GN/fresh\"" ;;
  symlink)
    "$launcher" --masks-only --home-mask .cache/link 2>/dev/null; echo "link_rc=$?|$(findmnt -rn -o FSTYPE --mountpoint /etc)" > "$GN/link" ;;
  race)
    PATH="$GN/race:$PATH" "$launcher" --masks-only --home-mask .cache/race 2>"$GN/race.err"
    echo "race_rc=$?|$(findmnt -rn -o FSTYPE --mountpoint /etc)|$(findmnt -rn -o FSTYPE --mountpoint /home/dev/.cache/race.moved)" > "$GN/race.out" ;;
  fifo)
    timeout 5 "$launcher" --mount-mask /home/dev/.cache/fifo/p rw,size=1m 2>"$GN/fifo.err"; echo "fifo_rc=$?" > "$GN/fifo.out" ;;
  ctl)
    "$launcher" --masks-only --home-mask ".cache/ctl$(printf '\r\v\f')dir" 2>"$GN/ctl.err"
    echo "ctl_rc=$?|$(stat -f -c %T "/home/dev/.cache/ctl$(printf '\r\v\f')dir")" > "$GN/ctl.out" ;;
  rename)
    PATH="$GN/rename:$PATH" "$launcher" --masks-only --home-mask .cache/renamed 2>"$GN/rename.err"
    echo "rename_rc=$?|$(findmnt -rn -o FSTYPE --mountpoint /home/dev/.cache/renamed)" > "$GN/rename.out" ;;
esac
GUEST
chmod +x "$gn/guest.sh"
if unshare -Urm --propagation private true 2>/dev/null; then
  # WHY: the namespace hides the host /home (and a checkout under it) behind its own tmpfs.
  gn_l="$gn/silo-vm-run"; cp "$REPO/rootfs/opt/siloai/bin/silo-vm-run" "$gn_l"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" reconnect
  assert_eq "silo-vm-run ns: the running agent sees the stale cache before the reconnect" "s |p ||f" "$(cat "$gn/before" 2>/dev/null)"
  assert_eq "silo-vm-run ns: the separate --masks-only process succeeds" "masks_rc=0" "$(cat "$gn/masks" 2>/dev/null)"
  assert_eq "silo-vm-run ns: the same running agent then sees empty tmpfs mounts" "||tmpfs|f" "$(cat "$gn/after" 2>/dev/null)"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" fresh
  assert_eq "silo-vm-run ns: a fresh launch's agent starts with the caches masked" "||tmpfs|f" "$(cat "$gn/fresh" 2>/dev/null)"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" symlink
  assert_eq "silo-vm-run ns: a symlinked mask is refused and /etc stays uncovered" "link_rc=2|" "$(cat "$gn/link" 2>/dev/null)"
  assert    "silo-vm-run ns: the host copy of the cache is untouched" \
    bash -c 'test -S "$1/home/.cache/sock/s" && test -p "$1/home/.cache/fifo/p"' _ "$gn"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" race
  assert_eq "silo-vm-run ns: a mask swapped for a symlink after its check is refused; /etc stays uncovered" "race_rc=2||" \
    "$(cat "$gn/race.out" 2>/dev/null)"
  assert_contains "silo-vm-run ns: the changed mask is reported" "$(cat "$gn/race.err" 2>/dev/null)" "changed after it was checked"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" fifo
  assert_eq "silo-vm-run ns: a mask target swapped for a FIFO fails at once instead of blocking" "fifo_rc=2" \
    "$(cat "$gn/fifo.out" 2>/dev/null)"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" rename
  assert_eq "silo-vm-run ns: a mask renamed away after its descriptor check is refused, not reported as hidden" \
    "rename_rc=2|" "$(cat "$gn/rename.out" 2>/dev/null)"
  assert_contains "silo-vm-run ns: the renamed mask is reported" "$(cat "$gn/rename.err" 2>/dev/null)" "changed after it was checked"
  timeout 30 unshare -Urm --propagation private "$gn/guest.sh" "$gn_l" "$gn" ctl
  assert_eq "silo-vm-run ns: a mask whose name holds CR, VT and FF is hidden" "ctl_rc=0|tmpfs" "$(cat "$gn/ctl.out" 2>/dev/null)"
else
  skip "silo-vm-run ns: mask visibility in a mount namespace" "unprivileged user namespaces are unavailable"
fi
(cd / && GL_LOG="$gl/log" PATH="$gl/bin:$PATH" "$REPO/rootfs/opt/siloai/bin/silo-vm-run" --nix "$gl/wd" --tmux pi -- pi >/dev/null 2>&1); lt_rc=$?
assert_eq       "silo-vm-run: the removed --nix option is refused" "2" "$lt_rc"

# --- bootable.sh: no retained tarball, zstd golden, layered preconditions ----------------------------------------
bb="$lt/boot"; mkdir -p "$bb/bin" "$bb/dist"
head -c 4096 /dev/zero > "$bb/rootfs.tar"
cat > "$bb/bin/podman" <<EOF
#!/bin/sh
case "\$1" in
  create) echo cid ;;
  export) cat $(printf %q "$bb/rootfs.tar") ;;
  run) case " \$* " in *" provider-id "*) echo debian ;; esac ;;
esac
exit 0
EOF
printf '#!/bin/sh\necho "virt-make-fs $*" >> "%s/calls"\nfor a; do last="$a"; done; : > "$last"\n' "$bb" > "$bb/bin/virt-make-fs"
printf '#!/bin/sh\necho "virt-customize $*" >> "%s/calls"\n' "$bb" > "$bb/bin/virt-customize"
printf '#!/bin/sh\necho "qemu-img $*" >> "%s/calls"\n[ "$1" != info ] || exit 0\nout=""; for a; do case "$a" in /*.qcow2|/*.partial) out="$a" ;; esac; done\n[ -z "$out" ] || : > "$out"\n' "$bb" > "$bb/bin/qemu-img"
chmod +x "$bb/bin/"*
bb_run() {
  rm -f "$bb/calls"
  PATH="$bb/bin:$PATH" SILOAI_RUNTIME=podman SILOAI_DIST="$bb/dist" SILOAI_IMAGE=siloai-debian:latest \
    "$REPO/bootable.sh" "$@" >/dev/null 2>"$bb/err"
}
printf 'stale' > "$bb/dist/rootfs-bootable-siloai-debian-amd64.tar.gz"
bb_run --arch amd64; lt_rc=$?
assert_eq       "bootable: amd64 build against stubs exits 0" "0" "$lt_rc"
assert          "bootable: golden published" test -f "$bb/dist/siloai-debian-bootable-amd64.qcow2"
assert          "bootable: no rootfs tarball retained" test ! -e "$bb/dist/rootfs-bootable-siloai-debian-amd64.tar.gz"
assert_contains "bootable: stale retained tarball reported" "$(cat "$bb/err")" "retained by an earlier build"
assert_eq       "bootable: no work dir or partial left" "siloai-debian-bootable-amd64.qcow2" "$(ls -A "$bb/dist")"
assert_contains "bootable: golden written zstd-compressed" "$(cat "$bb/calls")" "qemu-img convert -O qcow2 -c -o compression_type=zstd"
assert_contains "bootable: BIOS install without the appliance network" "$(cat "$bb/calls")" "virt-customize --no-network -a"
bb_run --arch amd64 --keep-rootfs
assert          "bootable: --keep-rootfs keeps the tarball" test -s "$bb/dist/rootfs-bootable-siloai-debian-amd64.tar.gz"
rm -f "$bb/dist/rootfs-bootable-siloai-debian-amd64.tar.gz"
bb_run --arch arm64 --layout layered; lt_rc=$?
assert_eq       "bootable: layered arm64 passes the preconditions (direct kernel boot, ticket-130)" "0" "$([ "$lt_rc" != 2 ] && echo 0 || echo 2)"
bb_run --arch amd64 --layout layered --size +4G; lt_rc=$?
assert_eq       "bootable: layered --size +4G is the upper size and is accepted" "0" "$([ "$lt_rc" != 2 ] && echo 0 || echo 2)"
PATH="$bb/bin:$PATH" SILOAI_RUNTIME=docker SILOAI_DIST="$bb/dist" SILOAI_IMAGE=siloai-debian:latest \
  "$REPO/bootable.sh" --arch amd64 --layout layered >/dev/null 2>"$bb/err"; lt_rc=$?
assert_eq       "bootable: layered needs rootless podman" "2" "$lt_rc"
bb_run --layout zfs; lt_rc=$?
assert_eq       "bootable: bad --layout exits 2" "2" "$lt_rc"

# bootable_trim keeps package databases and licences
tr_root="$lt/trim"; mkdir -p "$tr_root/var/cache/apt/archives" "$tr_root/var/lib/apt/lists/partial" "$tr_root/var/log/apt" \
  "$tr_root/usr/share/doc/pkg" "$tr_root/usr/share/man/man1" "$tr_root/var/lib/dpkg" "$tr_root/tmp"
touch "$tr_root/var/cache/apt/archives/x.deb" "$tr_root/var/lib/apt/lists/x_Packages" "$tr_root/var/log/apt/term.log" \
  "$tr_root/usr/share/doc/pkg/copyright" "$tr_root/usr/share/doc/pkg/changelog.gz" "$tr_root/usr/share/man/man1/x.1.gz" \
  "$tr_root/var/lib/dpkg/status" "$tr_root/tmp/junk"
BOOTABLE_ROOT="$tr_root" bash -c '. "$1"; bootable_trim' _ "$REPO/lib/bootable/common.sh"
assert_eq "bootable trim: caches, lists, logs, man pages and tmp removed" "" \
  "$(cd "$tr_root" && ls var/cache/apt/archives/x.deb var/lib/apt/lists/x_Packages var/log/apt/term.log usr/share/man/man1 tmp/junk usr/share/doc/pkg/changelog.gz 2>/dev/null)"
assert "bootable trim: dpkg status and copyright kept" test -f "$tr_root/var/lib/dpkg/status" -a -f "$tr_root/usr/share/doc/pkg/copyright"
assert "bootable trim: log and list dirs kept" test -d "$tr_root/var/log/apt" -a -d "$tr_root/var/lib/apt/lists/partial"
assert "layered initramfs hook: shell-valid" sh -n "$REPO/lib/bootable/layered-init-bottom.sh"
assert_eq "layered initramfs hook: no-op without silo.layers=" "0" \
  "$(sh -c 'cat() { echo "root=/dev/vda1 ro"; }; . "$1"' _ "$REPO/lib/bootable/layered-init-bottom.sh" >/dev/null 2>&1; echo $?)"
for tr_m in layered-start erofs-loop-start erofs-loop-done upper-dev-ready upper-mounted overlay-mounted; do
  assert_contains "layered initramfs hook: trace marker $tr_m" "$(cat "$REPO/lib/bootable/layered-init-bottom.sh")" "trace_mark \"$tr_m"
done
assert_contains "layered initramfs hook: erofs and overlay stay read-only layers" "$(cat "$REPO/lib/bootable/layered-init-bottom.sh")" 'mount -t erofs -o ro "$dev"'
# WHY: the markers must not reorder the seed steps: applied is traced right before the nonce marker, detach wait comes last.
tr_seed="$(bash -c '. "$1"; bootable_layered_seed_script' _ "$REPO/lib/bootable/common.sh")"
assert_eq "launch-seed script: trace markers in boot order" "seed-start seed-disk-ready seed-unpacked seed-applied seed-detached" \
  "$(printf '%s\n' "$tr_seed" | sed -n 's/^trace \(seed-[a-z-]*\)$/\1/p' | tr '\n' ' ' | sed 's/ $//')"
assert_eq "launch-seed script: seed-applied precedes the nonce marker" "1" \
  "$(printf '%s\n' "$tr_seed" | awk '/^trace seed-applied/{a=NR} /^marker$/{c=NR} END{print (a>0 && c==a+1)?1:0}')"
tr_hook="$lt/trace-hook"; mkdir -p "$tr_hook"
bash -c '. "$1"; bootable_initramfs_trace_hook udev udev-settled "$2"' _ "$REPO/lib/bootable/common.sh" "$tr_hook/h"
assert "initramfs trace hook: shell-valid" sh -n "$tr_hook/h"
assert_eq "initramfs trace hook: reports its prereq and exits 0" "udev" "$(sh "$tr_hook/h" prereqs)"
assert_contains "layered initramfs: switch-root marker hook is installed after the udev and layered scripts" "$(cat "$REPO/lib/bootable/common.sh")" '"udev siloai-layered" switch-root'
assert_contains "initramfs trace hook: names its event" "$(cat "$tr_hook/h")" "udev-settled"

# ticket-191: the sshd drop-in logs ssh-listening after sshd is ready (ExecStartPost), without gating sshd
tr_ssh="$(bash -c '. "$1"; bootable_layered_ssh_trace_dropin; echo "${BOOTABLE_LAYERED_SSH_TRACE_UNITS[*]}"' _ "$REPO/lib/bootable/common.sh")"
assert_contains "ssh trace drop-in: runs after sshd is ready" "$tr_ssh" "ExecStartPost=-/bin/sh -c"
assert_eq "ssh trace drop-in: only the daemon units, not per-connection ones" "ssh.service sshd.service" "$(printf %s "$tr_ssh" | tail -1)"
tr_cmd="$(printf %s "$tr_ssh" | sed -n "s/^ExecStartPost=-\/bin\/sh -c '\(.*\)'\$/\1/p" | sed -e 's/%%/%/g' -e 's/\$\$/$/g' -e "s#/run/siloai-boot-trace#$tr_hook/boot-trace#" -e "s#>/dev/kmsg#>$tr_hook/kmsg#g")"
sh -c "$tr_cmd"; tr_rc=$?
assert_eq "ssh trace drop-in: command exits 0" "0" "$tr_rc"
assert "ssh trace drop-in: kernel-log line has the uptime" grep -Eq '^<6>siloai-trace ssh-listening up=[0-9.]+$' "$tr_hook/kmsg"
assert "ssh trace drop-in: /run trace line has the uptime" grep -Eq '^[0-9.]+	ssh-listening$' "$tr_hook/boot-trace"
tr_cmd="$(printf %s "$tr_cmd" | sed -e "s#>$tr_hook/kmsg#>/nonexistent/kmsg#" -e "s#>>$tr_hook/boot-trace#>>/nonexistent/trace#")"
sh -c "$tr_cmd"; tr_rc=$?
assert_eq "ssh trace drop-in: an unwritable log never fails sshd" "0" "$tr_rc"

# --- browser bridge: one relay per connection, bytes both ways --------------------------------------------------
br="$lt/bridge"; mkdir -p "$br/bin"
cat > "$br/bin/fakert" <<'EOF'
#!/bin/sh
# exec -i <container> node -e <relay> <port>: relay stdin/stdout to the test echo server instead
exec python3 -c 'import os,socket,sys,threading
s=socket.create_connection(("127.0.0.1", int(os.environ["BR_PORT"])))
def up():
    while (d := sys.stdin.buffer.read1(65536)): s.sendall(d)
    s.shutdown(socket.SHUT_WR)
threading.Thread(target=up, daemon=True).start()
while (d := s.recv(65536)): sys.stdout.buffer.write(d); sys.stdout.buffer.flush()'
EOF
chmod +x "$br/bin/fakert"
br_out="$(python3 - "$REPO/dist/silo-core" "$br" <<'PY'
import os, socket, subprocess, sys, threading, time
bridge, d = sys.argv[1], sys.argv[2]
echo = socket.socket(); echo.bind(("127.0.0.1", 0)); echo.listen(4)
def serve():
    while True:
        c, _ = echo.accept()
        c.sendall(c.recv(100).upper()); c.close()
threading.Thread(target=serve, daemon=True).start()
env = dict(os.environ, BR_PORT=str(echo.getsockname()[1]))
sock = os.path.join(d, "b.sock")
p = subprocess.Popen([bridge, "vm_browser_bridge", "--runtime", os.path.join(d, "bin/fakert"), "--container", "c1",
                      "--port", "9222", "--socket", sock], env=env)
try:
    for _ in range(50):
        if os.path.exists(sock): break
        time.sleep(0.1)
    print("mode=%o" % (os.stat(sock).st_mode & 0o777))
    for word in (b"ping", b"pong"):
        c = socket.socket(socket.AF_UNIX); c.connect(sock); c.sendall(word); c.shutdown(socket.SHUT_WR)
        c.settimeout(10); print("reply=" + c.recv(100).decode()); c.close()
finally:
    p.kill()
    p.wait()
PY
)"
assert_contains "browser bridge: socket is owner-only" "$br_out" "mode=600"
assert_contains "browser bridge: relays a connection" "$br_out" "reply=PING"
assert_contains "browser bridge: one relay per connection" "$br_out" "reply=PONG"
# ticket-166: past --max-connections a connection is closed at once; a relay that cannot start closes its
# connection and frees its slot
cp "$br/bin/fakert" "$br/bin/flaky"
br_out="$(python3 - "$REPO/dist/silo-core" "$br" <<'PY'
import os, socket, subprocess, sys, threading, time
bridge, d = sys.argv[1], sys.argv[2]
echo = socket.socket(); echo.bind(("127.0.0.1", 0)); echo.listen(8)
def serve():
    while True:
        c, _ = echo.accept()
        threading.Thread(target=lambda c=c: (c.sendall(c.recv(100).upper()), c.close()), daemon=True).start()
threading.Thread(target=serve, daemon=True).start()
env = dict(os.environ, BR_PORT=str(echo.getsockname()[1]))
def start(runtime, name):
    sock = os.path.join(d, name)
    p = subprocess.Popen([bridge, "vm_browser_bridge", "--runtime", os.path.join(d, "bin", runtime), "--container", "c1",
                          "--port", "9222", "--socket", sock, "--max-connections", "2"], env=env,
                         stderr=subprocess.DEVNULL)
    for _ in range(50):
        if os.path.exists(sock): break
        time.sleep(0.1)
    return p, sock
def connect(sock):
    c = socket.socket(socket.AF_UNIX); c.connect(sock); c.settimeout(10); return c
def reply(c, word):
    try:
        c.sendall(word); c.shutdown(socket.SHUT_WR)
        return c.recv(100).decode() or "closed"
    except (BrokenPipeError, ConnectionResetError): return "closed"
    finally: c.close()
p, sock = start("fakert", "limit.sock")
try:
    held = [connect(sock), connect(sock)]
    time.sleep(1)
    print("over-limit=" + reply(connect(sock), b"three"))
    print("held=" + reply(held[0], b"one"))
    time.sleep(1)
    print("freed=" + reply(connect(sock), b"four"))
    held[1].close()
finally:
    p.kill()
    p.wait()
p, sock = start("flaky", "flaky.sock")
try:
    os.unlink(os.path.join(d, "bin/flaky"))
    print("failed=" + ",".join(reply(connect(sock), b"x") for _ in range(3)))
    os.symlink("fakert", os.path.join(d, "bin/flaky"))
    print("recovered=" + reply(connect(sock), b"five"))
finally:
    p.kill()
    p.wait()
PY
)"
assert_contains "browser bridge: a connection past the limit is closed" "$br_out" "over-limit=closed"
assert_contains "browser bridge: connections within the limit relay" "$br_out" "held=ONE"
assert_contains "browser bridge: a finished connection frees its slot" "$br_out" "freed=FOUR"
assert_contains "browser bridge: a relay that cannot start closes the connection" "$br_out" "failed=closed,closed,closed"
assert_contains "browser bridge: failed relays free their slots" "$br_out" "recovered=FIVE"
"$REPO/dist/silo-core" vm_browser_bridge --runtime "$br/bin/fakert" --container c1 --port 22 --socket "$br/x.sock" >/dev/null 2>&1; lt_rc=$?
assert_eq "browser bridge: only the CDP and MCP ports" "2" "$lt_rc"

# --- registry: helper processes of a persistent session are reaped on stop and by GC -----------------------
rg="$lt/reg"; mkdir -p "$rg/regdir" "$rg/run/siloai-vm.helpers"
chmod 700 "$rg/run/siloai-vm.helpers"
"$REPO/dist/silo-core" vm_browser_bridge --runtime /bin/false --container fixture --port 9222 \
  --socket "$rg/run/siloai-vm.helpers/browser-9222.sock" & rg_helper=$!
"$REPO/dist/silo-core" vm_browser_bridge --runtime /bin/false --container fixture --port 8931 \
  --socket "$rg/run/siloai-vm.helpers/browser-8931.sock" & rg_go_helper=$!
sleep 0.1
sleep 300 & rg_other=$!
printf '{"qemu_pid":999999,"overlay":"%s/overlay.qcow2","vfsd_pid":"","helper_pids":"%s %s %s"}\n' \
  "$rg/run/siloai-vm.helpers" "$rg_helper" "$rg_go_helper" "$rg_other" > "$rg/regdir/k1.json"
SILOAI_VM_ORPHAN_AGE=999999999 bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"
  R="$2"; siloai_vm_regdir() { echo "$R"; }; siloai_vm_gc' _ "$REPO" "$rg/regdir" 2>/dev/null
sleep 0.3
assert "vm registry: GC of a dead VM stops its recorded helper" bash -c "! kill -0 $rg_helper 2>/dev/null"
assert "vm registry: GC of a dead VM stops its recorded Go bridge" bash -c "! kill -0 $rg_go_helper 2>/dev/null"
kill "$rg_go_helper" 2>/dev/null; wait "$rg_go_helper" 2>/dev/null
assert "vm registry: a recorded pid now used by an unrelated process is left alone" kill -0 "$rg_other"
assert "vm registry: GC drops the dead entry" test ! -e "$rg/regdir/k1.json"
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ virtiofsd "--socket-path=$rg/run/siloai-vm.helpers/vfs-home.sock" & rg_helper=$!
bash -c 'n="$1"; shift; exec -a "$n" python3 -c "import time; time.sleep(300)" "$@"' _ qemu-system-x86_64 -drive "file=$rg/run/siloai-vm.helpers/overlay.qcow2,format=qcow2" & rg_qemu=$!
printf '{"qemu_pid":%s,"overlay":"%s/overlay.qcow2","vfsd_pid":"","helper_pids":"%s"}\n' \
  "$rg_qemu" "$rg/run/siloai-vm.helpers" "$rg_helper" > "$rg/regdir/k2.json"
bash -c '. "$1/lib/common.sh"; . "$1/lib/vm-registry.sh"; R="$2"; siloai_vm_regdir() { echo "$R"; }; siloai_vm_stop_file "$2/k2.json"' \
  _ "$REPO" "$rg/regdir" >/dev/null 2>&1
sleep 0.3
assert "vm registry: silo stop stops the home virtiofsd helper" bash -c "! kill -0 $rg_helper 2>/dev/null"
assert "vm registry: silo stop stops qemu" bash -c "! kill -0 $rg_qemu 2>/dev/null"
kill "$rg_other" 2>/dev/null; wait "$rg_other" "$rg_helper" "$rg_qemu" 2>/dev/null
assert_contains "vm registry: silo-vm.sh records the helper pids" "$(cat "$REPO/lib/vm-session.sh")" 'helper_pids: $helper_pids'

# WHY: verify bounded vm-boot.sh readiness waits preserve port-race retry, dropped-guest handling, timeouts, and cleanup.
rb="$lt/readiness"; mkdir -p "$rb/bin" "$rb/log"
cp "$vl/bin/"* "$rb/bin/"
printf '#!/bin/sh\ncase "$1" in info) exit 0 ;; esac\nout=""; for a; do case "$a" in /*.qcow2|/*.partial) out="$a" ;; esac; done\n[ -z "$out" ] || { : > "$out"; dirname "$out" >> "$VMT_LOG/tmpdirs"; }\n' > "$rb/bin/qemu-img"
for vb in qemu-system-x86_64 qemu-system-aarch64; do
  cat > "$rb/bin/$vb" <<'QEMU'
#!/bin/sh
count_file="$VMT_LOG/qemu.count"
n=0; [ -f "$count_file" ] && read -r n < "$count_file"
n=$((n + 1)); echo "$n" > "$count_file"
case "${VMT_QEMU_MODE:-ok}" in
  race-once)
    if [ "$n" = 1 ]; then
      echo "qemu: -netdev user: Could not set up host forwarding rule 'tcp:127.0.0.1:0-:22'" >&2
      exit 1
    fi
    ;;
  race-all)
    echo "qemu: Address already in use" >&2
    exit 1
    ;;
  drop-before-seed)
    sleep 0.03
    exit 1
    ;;
  drop-after-detach)
    python3 "$VMT_QMP_FAKE" "$@"
    for _ in $(seq 1 100); do
      grep -q '"query-block"' "$VMT_LOG/qmp" 2>/dev/null && break
      sleep 0.02
    done
    sleep 0.05
    exit 1
    ;;
esac
python3 "$VMT_QMP_FAKE" "$@"
exec sleep 30
QEMU
done
cat > "$rb/bin/virtiofsd" <<'VFSD'
#!/bin/sh
if [ "${VMT_VFSD_FAIL:-0}" = 1 ]; then
  echo "sandbox failed" >&2
  exit 1
fi
for a; do case "$a" in --socket-path=*) s="${a#--socket-path=}" ;; esac; done
exec python3 -c 'import socket,sys,time; x=socket.socket(socket.AF_UNIX); x.bind(sys.argv[1]); time.sleep(30)' "$s"
VFSD
cat > "$rb/bin/ssh" <<'SSH'
#!/bin/sh
for a; do last="$a"; done
echo "$last" >> "$VMT_LOG/ssh.any"
if [ "${VMT_SSH_FAIL:-0}" = 1 ]; then exit 255; fi
exit 0
SSH
chmod +x "$rb/bin/"*
rb_run() {
  rm -f "$rb/log/"*
  (cd "$vl/proj" && env -u SILOAI_DATA_PROFILE PATH="$rb/bin:$PATH" VMT_LOG="$rb/log" HOME="$vl/home" \
     SILOAI_DIST="$vl/dist" SILOAI_IMAGE=siloai-debian:latest SILOAI_VM_EXEC=true SILOAI_QEMU_ACCEL=tcg \
     SILOAI_VM_SHARE=virtiofs "$@" \
     timeout 30 "$REPO/silo-vm.sh" claude </dev/null >/dev/null 2>"$rb/log/err")
}
rb_clean() {
  local d
  [ -f "$rb/log/tmpdirs" ] || return 0
  while IFS= read -r d; do [ ! -e "$d" ] || return 1; done < "$rb/log/tmpdirs"
}
mk_cfg <<'EOF'
[defaults]
data_profile = "legacy"
persist = "never"
EOF
VMT_QEMU_MODE=race-once rb_run; lt_rc=$?
assert_eq       "vm readiness: port race retries and succeeds on try 2" "0|2" "$lt_rc|$(cat "$rb/log/qemu.count" 2>/dev/null)"
assert_contains "vm readiness: port race retry is reported" "$(cat "$rb/log/err")" "was raced — retrying with a new port"
assert          "vm readiness: port race retry cleans up session dir" rb_clean
VMT_QEMU_MODE=race-all rb_run; lt_rc=$?
assert_eq       "vm readiness: 3 port races fail with exit 1" "1|3" "$lt_rc|$(cat "$rb/log/qemu.count" 2>/dev/null)"
assert_contains "vm readiness: 3 port races explain exhaustion" "$(cat "$rb/log/err")" "couldn't get a free SSH port after 3 tries"
assert          "vm readiness: 3 port races clean up session dir" rb_clean
VMT_QEMU_MODE=drop-before-seed rb_run; lt_rc=$?
assert_eq       "vm readiness: guest exit before seed marker fails" "1" "$lt_rc"
assert_contains "vm readiness: guest exit before seed marker is reported" "$(cat "$rb/log/err")" "VM exited before it consumed the seed disk"
assert          "vm readiness: no QMP or SSH after early guest exit" test ! -e "$rb/log/qmp" -a ! -e "$rb/log/ssh.any"
assert          "vm readiness: early guest exit cleans up session dir" rb_clean
VMT_QEMU_MODE=drop-after-detach VMT_SSH_FAIL=1 rb_run; lt_rc=$?
assert_eq       "vm readiness: guest exit during SSH wait fails" "1" "$lt_rc"
assert_contains "vm readiness: guest exit during SSH wait is reported" "$(cat "$rb/log/err")" "VM exited early"
assert          "vm readiness: guest exit during SSH wait cleans up session dir" rb_clean
VMT_QEMU_MODE=ok VMT_SSH_FAIL=1 SILOAI_VM_SSH_TIMEOUT=1 rb_run; lt_rc=$?
assert_eq       "vm readiness: SSH timeout exits 1" "1" "$lt_rc"
assert_contains "vm readiness: SSH timeout is reported" "$(cat "$rb/log/err")" "sshd never came up"
assert          "vm readiness: SSH timeout cleans up session dir" rb_clean
mk_cfg <<'EOF'
[defaults]
data_profile = "scoped"
data_harden = true
persist = "never"
EOF
VMT_VFSD_FAIL=1 rb_run; lt_rc=$?
assert_eq       "vm readiness: hardened virtiofsd crash exits 2" "2" "$lt_rc"
assert_contains "vm readiness: hardened virtiofsd crash refuses fallback" "$(cat "$rb/log/err")" "virtiofs namespace sandbox could not start"
assert          "vm readiness: hardened virtiofsd crash cleans up session dir" rb_clean
clr_cfg
unset -f rb_run rb_clean

# WHY: without a matching silo-core, lib/core.sh routes vm_wait to the shell fallback; it must keep the Go exit codes.
rw="$lt/wait-shell"; mkdir -p "$rw"
rw_wait() { (. "$REPO/lib/vm-boot.sh"; siloai_vm_wait_shell "$@"); echo $?; }
printf 'boot\nsiloai-seed-consumed n1\n' > "$rw/console.log"
sleep 30 & rw_pid=$!
assert_eq "vm wait shell: file-match finds the nonce" "0" "$(rw_wait file-match --path "$rw/console.log" --needle "siloai-seed-consumed n1" --pid "$rw_pid" --timeout 1)"
assert_eq "vm wait shell: file-match times out" "1" "$(rw_wait file-match --path "$rw/console.log" --needle "siloai-seed-consumed n2" --pid "$rw_pid" --timeout 0)"
assert_eq "vm wait shell: empty needle is a usage error" "2" "$(rw_wait file-match --path "$rw/console.log" --needle "" --timeout 1)"
assert_eq "vm wait shell: missing socket times out" "1" "$(rw_wait socket --path "$rw/none.sock" --pid "$rw_pid" --timeout 0)"
assert_eq "vm wait shell: boot settles on console output" "0" "$(rw_wait boot --pid "$rw_pid" --port 22 --console "$rw/console.log" --timeout 1)"
assert_eq "vm wait shell: ssh-banner defers to ssh" "5" "$(rw_wait ssh-banner --host 127.0.0.1 --port 22 --pid "$rw_pid" --timeout 1)"
# WHY (ticket-192): kernel text inside a copy of the marker must not hide a later intact copy, and no mangled, prefix or forged nonce may match.
rw_n=0123456789abcdef0123456789abcdef
printf 'siloai-seed-consumed 01234567[    5.1 cfg80211: Loading regulatory.db]\n89abcdef0123456789abcdef\nsiloai-seed-consumed %s\n' "$rw_n" > "$rw/mangled.log"
assert_eq "vm wait shell: an intact copy after a mangled one matches" "0" "$(rw_wait file-match --path "$rw/mangled.log" --needle "siloai-seed-consumed $rw_n" --pid "$rw_pid" --timeout 1)"
printf 'siloai-seed-consumed 01234567[    5.1 cfg80211: x]\n89abcdef0123456789abcdef\nsiloai-seed-consumed %s\n' "${rw_n:0:31}" > "$rw/forged.log"
assert_eq "vm wait shell: mangled and prefix-only nonces never match" "1" "$(rw_wait file-match --path "$rw/forged.log" --needle "siloai-seed-consumed $rw_n" --pid "$rw_pid" --timeout 0)"
kill "$rw_pid" 2>/dev/null; wait "$rw_pid" 2>/dev/null
assert_eq "vm wait shell: a dead watched pid exits 3" "3" "$(rw_wait file-match --path "$rw/console.log" --needle "never" --pid "$rw_pid" --timeout 5)"
assert_eq "vm wait shell: pidfile times out" "1" "$(rw_wait pidfile --path "$rw/none.pid" --timeout 0)"
unset -f rw_wait


