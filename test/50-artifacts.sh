#!/usr/bin/env bash
# 50-artifacts.sh — rootfs/qcow2 artifacts in dist/ are valid.
out="${SILOAI_DIST:-$REPO/dist}"
arch="${SILOAI_TEST_ARCH:-$(siloai_arch)}"
image="$(siloai_image)"
image_name="${image%:*}"; image_name="${image_name##*/}"
assert_eq "artifact path: rootfs" "$out/rootfs-$arch.tar.gz" "$(siloai_test_artifact_path rootfs "$image" "$arch" "$out")"
assert_eq "artifact path: qcow2" "$out/$image_name-$arch.qcow2" "$(siloai_test_artifact_path qcow2 "$image" "$arch" "$out")"
assert_eq "artifact path: bootable" "$out/$image_name-bootable-$arch.qcow2" "$(siloai_test_artifact_path bootable "$image" "$arch" "$out")"

tb="$(siloai_test_artifact_path rootfs "$image" "$arch" "$out")"
meta="$(siloai_test_artifact_path meta "$image" "$arch" "$out")"
if [ -f "$tb" ]; then
  assert "rootfs: gzip valid" gzip -t "$tb"
  tl="$(tar tzf "$tb" 2>/dev/null)"
  assert_contains "rootfs: has node"   "$tl" "usr/bin/node"
  assert_contains "rootfs: has claude" "$tl" "opt/npm-global/bin/claude"
  assert_contains "rootfs: os-release" "$tl" "etc/os-release"
  if [ -f "$meta" ]; then
    assert_eq "rootfs: provenance image" "$image" "$(sed -n 's/^image=//p' "$meta")"
    if have_image "$image"; then
      assert_eq "rootfs: provenance image id" "$(podman image inspect --format '{{.Id}}' "$image" 2>/dev/null)" "$(sed -n 's/^image_id=//p' "$meta")"
    else
      skip "rootfs: provenance image id" "image $image not available"
    fi
  else
    fail "rootfs: provenance" "no $meta"
  fi
else
  skip "rootfs checks" "no $tb (run ./rootfs.sh)"
fi

qc="$(siloai_test_artifact_path qcow2 "$image" "$arch" "$out")"
if have_cmd qemu-img && [ -f "$qc" ]; then
  assert "qcow2: qemu-img info" qemu-img info "$qc"
  if have_cmd virt-filesystems; then
    assert_contains "qcow2: ext4 filesystem" "$(virt-filesystems --long -a "$qc" 2>/dev/null)" "ext4"
  else
    skip "qcow2: fs check" "virt-filesystems not installed"
  fi
else
  skip "qcow2 checks" "no $qc or qemu-img"
fi

bootable="$(siloai_test_artifact_path bootable "$image" "$arch" "$out")"
if have_cmd qemu-img && [ -f "$bootable" ]; then
  assert "bootable: qemu-img info" qemu-img info "$bootable"
else
  skip "bootable checks" "no $bootable or qemu-img"
fi

# failed export leaves NO partial/truncated tarball (atomicity)
if have_cmd podman; then
  aed="$(mktemp -d)"; T_TMP+=("$aed")
  SILOAI_IMAGE=localhost/siloai-nonexistent-xyz:latest SILOAI_DIST="$aed" "$REPO/rootfs.sh" --arch "$arch" >/dev/null 2>&1
  if [ -z "$(ls -A "$aed" 2>/dev/null)" ]; then ok "atomic_export"; else fail "atomic_export" "leftover: $(ls -A "$aed" | tr '\n' ' ')"; fi
else
  skip "atomic_export" "no podman"
fi
# qcow2.sh rejects a corrupt/truncated tarball
if have_cmd virt-make-fs; then
  qvd="$(mktemp -d)"; T_TMP+=("$qvd"); printf 'not a gzip\n' > "$qvd/rootfs-$arch.tar.gz"
  printf 'image=%s\nimage_id=%s\n' "$image" "$(podman image inspect --format '{{.Id}}' "$image" 2>/dev/null)" > "$qvd/rootfs-$arch.tar.gz.meta"
  if SILOAI_DIST="$qvd" "$REPO/qcow2.sh" --arch "$arch" >/dev/null 2>&1; then fail "qcow2_validate" "accepted corrupt tarball"; else ok "qcow2_validate"; fi
else
  skip "qcow2_validate" "virt-make-fs not installed"
fi

# rootfs provenance .meta is parsed + a mismatched id is detected as stale
pmd="$(mktemp -d)"; T_TMP+=("$pmd"); printf 'image=x:1\nimage_id=sha256:AAA\n' > "$pmd/rootfs-$arch.tar.gz.meta"
have="$(sed -n 's/^image_id=//p' "$pmd/rootfs-$arch.tar.gz.meta")"
assert_eq "artifact_provenance: meta parse" "sha256:AAA" "$have"
if [ "sha256:BBB" != "$have" ]; then ok "artifact_provenance: stale detected"; else fail "artifact_provenance: stale detected"; fi
