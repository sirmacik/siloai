# VMs and Disk Artifacts

Every Debian, Fedora, or openSUSE Tumbleweed image can be exported as a rootfs tarball, a non-bootable QCOW2 filesystem disk, or a self-booting VM artifact that `silo-vm.sh` boots under QEMU on Linux.

- [Artifact pipeline](#artifact-pipeline)
- [Building artifacts](#building-artifacts)
- [Layered VM layout (`--layout layered`)](#layered-vm-layout---layout-layered)
- [Fedora and Tumbleweed commands](#fedora-and-tumbleweed-commands)
- [The VM runner (`silo-vm.sh`)](#the-vm-runner-silo-vmsh)
- [Inspecting a built disk](#inspecting-a-built-disk)
- [Guest boot trace](#guest-boot-trace)

## Artifact pipeline

```text
image ──[rootfs.sh]─────────────────────→ rootfs-<arch>.tar.gz ──[qcow2.sh]──→ <image>-<arch>.qcow2
image ──[bootable.sh]───────────────────→ <image>-bootable-<arch>.qcow2      (ext4 golden)
image ──[bootable.sh --layout layered]──→ <image>-bootable-<arch>.layered/ + layers/<diffID>-lz4hc.erofs
```

All outputs write into `dist/` (override with `SILOAI_DIST`). Exports are atomic (written to `.partial`, verified with `pigz -t` or `gzip -t`, then renamed) and record source `image_id` provenance in a `.meta` file so stale artifacts rebuild automatically when the source image changes.

| Distro | Base container | Rootfs | Non-bootable QCOW2 | Bootable amd64 | Bootable arm64 |
|---|---|---|---|---|---|
| Debian Trixie | Supported | Supported | Supported | Supported | Supported |
| Fedora | Supported | Supported | Supported | Supported | Supported |
| openSUSE Tumbleweed | Supported | Supported | Supported | Supported | Supported |

When `SILOAI_LAYER=custom` is set, the artifact scripts select the matching distro's custom image without falling back to another distro.

## Building artifacts

### `rootfs.sh`

```bash
./rootfs.sh                    # host arch -> dist/rootfs-<arch>.tar.gz
./rootfs.sh --arch arm64       # specific arch (export needs no QEMU emulation)
./rootfs.sh --arch all         # amd64 + arm64
```

### `qcow2.sh`

```bash
./qcow2.sh [--arch arm64] [--force] [--image REF]
```

Builds `dist/<image>-<arch>.qcow2` from the rootfs using rootless `virt-make-fs` (`guestfs-tools`), re-exporting the rootfs automatically if provenance is stale.

### `bootable.sh`

```bash
./bootable.sh [--arch host|amd64|arm64] [--size +2G] [--layout ext4|layered] [--keep-rootfs] [--browser]
```

Builds a self-booting VM artifact. `Containerfile.bootable` dispatches via `/etc/os-release` to a Debian, Fedora, or Tumbleweed provider that installs the kernel, bootloader, `sshd`, and DHCP networking, strips package caches, logs, and man/info pages, and lays out the disk:

- **amd64:** MBR + ext4, BIOS GRUB (`grub-pc`), serial console `ttyS0`.
- **arm64:** GPT + FAT ESP + ext4 root, UEFI GRUB (`/EFI/BOOT/BOOTAA64.EFI` generated inside the arm64 container, disk assembled with `guestfish`), serial console `ttyAMA0`.

Intermediate rootfs tarballs and uncompressed disks live in a private `dist/.bootable-*` work directory removed on completion (`--keep-rootfs` preserves `rootfs-bootable-<image>-<arch>.tar.gz`). The published ext4 golden is compressed with `qemu-img convert -c -o compression_type=zstd` (falling back to `zlib` if unsupported), and `virt-customize` runs with `--no-network`.

`--size` accepts `+NG`/`+NM`/`+NT` (headroom over rootfs, default `+2G`) or `NG` (total disk size) consistently across architectures. On arm64, `bootable.sh` calculates the minimum GPT size (uncompressed rootfs + 768 MiB for ESP and ext4 overhead + headroom) and exits `2` if an explicit absolute size is too small.

## Layered VM layout (`--layout layered`)

Supported on **Debian** (`amd64` and `arm64`, requires rootless Podman; Fedora and Tumbleweed use `dracut` and currently use `--layout ext4`). Instead of repacking a monolithic ext4 golden on every rebuild:

- `podman save --format docker-dir --uncompressed` extracts each OCI layer and converts it inside the bootable image into a read-only EROFS image (`mkfs.erofs --tar=f --aufs -zlz4hc`) stored by `diffID` in `dist/layers/`. Unchanged layers are reused byte-for-byte; unreferenced layers are pruned.
- `silo-core layered_disk` composes a GPT disk (`disk.vmdk` with FLAT extents, max 100 layers) from `head.img` (protective MBR, BIOS boot partition, `silo-boot` ext4 partition, GRUB on amd64), layer partitions `silo-l000`+, and `tail.img` (backup GPT).
- `vmlinuz`, `initrd.img`, and `manifest.json` (layout version 2, recording kernel/initrd SHA-256 digests, architecture, and kernel command line) sit beside `disk.vmdk` for direct kernel boot. `silo-core layered_disk check` and `boot` verify extents and digests before launch.
- `upper.qcow2` is an empty writable ext4 upper template containing `siloai-launch-seed.service` and `/usr/local/lib/siloai/launch-seed`. When booted with `silo.seed=1`, the service waits up to 30 s for the read-only seed disk (`virtio` serial `siloseed`), unpacks it into root-only `/var/lib/siloai-seed`, checks the per-launch nonce, runs `seed.sh`, deletes the unpacked copy, emits `siloai-seed-consumed <nonce>` on the serial console, and waits up to 120 s for the host to hot-unplug the seed device. Any failure powers the guest off. Drop-ins on `ssh.service`/`sshd.service` ensure `sshd` starts only after the seed succeeds and detaches.
- `scripts/init-bottom/siloai-layered` in the Debian initramfs mounts the EROFS layers as read-only `overlayfs` lowers under the writable `siloupper` disk when `silo.layers=<n>` is passed.

`--size` sets the upper disk size; `--browser` adds the in-VM browser layer on either layout.

## Fedora and Tumbleweed commands

```bash
./build.sh --distro fedora --arch amd64
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./rootfs.sh --arch amd64
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./qcow2.sh --arch amd64
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./bootable.sh --arch amd64
SILOAI_DISTRO=fedora SILOAI_LAYER=base ./silo-vm.sh claude
```

Replace `fedora` with `tumbleweed` (or `amd64` with `arm64`) as needed. On an `amd64` host, `arm64` VMs run under QEMU TCG with edk2 firmware (`-bios` for compact images, `pflash` for 64 MiB images).

## The VM runner (`silo-vm.sh`)

`silo vm <agent>` (or `svm<letter>` / `silo-vm-<agent>`) boots a fresh per-call overlay on the selected distro's golden artifact, configures SSH and workspace mounts, waits for `sshd`, and connects you to the agent.

- **Layout selection (`SILOAI_VM_LAYOUT=auto|ext4|layered`):** `auto` (default) uses a layered artifact if present, otherwise the ext4 golden. Only the ext4 layout runs `virt-customize`.
- **Layered launch (no `libguestfs`):** verifies kernel/initrd SHA-256 via `silo-core layered_disk boot`, boots QEMU directly with `-kernel`, `-initrd`, and `-append "<cmdline> silo.seed=1"` (no bootloader, no UEFI firmware needed on arm64), and attaches `disk.vmdk` read-only, a per-call `overlay.qcow2` backed by `upper.qcow2`, and a per-call read-only pax-tar seed disk (`silo-core seed_disk`, `0600`). Before any SSH attempt, `silo-vm.sh` waits (`SILOAI_VM_SEED_TIMEOUT`, default `180` s) for `siloai-seed-consumed <nonce>`, deletes the host seed file, and hot-unplugs the seed device over QMP (`device_del`, confirmed by `DEVICE_DELETED` within `SILOAI_VM_SEED_DETACH_TIMEOUT`, default `30` s; HMP `drive_del` fallback closes the descriptor and aborts the launch if the guest stalls). Forwarded env vars and `GH_TOKEN` are never placed on the seed disk; they transfer after boot in a `0600` file over `scp`.
- **Architecture and CPU:** uses `qemu-system-x86_64` or `qemu-system-aarch64 -machine virt`, KVM with `-cpu host` when host and guest architectures match (so AVX-dependent binaries like Bun/Claude work), or TCG `-cpu max` when cross-arch.
- **Workspace sharing (`SILOAI_VM_SHARE=auto|virtiofs|9p`):** defaults to `virtiofs` when `virtiofsd` is installed (recommended for agent workloads), else `9p`.
- **Resources:** tune via `SILOAI_VM_MEM` (MiB) and `SILOAI_VM_CPUS` (or `[defaults].vm_mem` / `vm_cpus`).
- **Event-driven readiness:** `silo-core vm_wait` monitors the `virtiofsd` socket, QEMU's hostfwd port, and the console log (inotify on Linux), probes for an `SSH-` banner after seed detach, and retries SSH with 50–500 ms backoff within `SILOAI_VM_SSH_TIMEOUT` (default `180` s), aborting immediately if QEMU exits.
- **Environment and auth:** follows the active data profile ([Security and Tiers](security-and-tiers.md#environment-passthrough-and-secret-redaction)). Rewritten `*_URL` localhost values point to the QEMU gateway `10.0.2.2`; values transfer in a `0600` file over `scp`, never on SSH `argv`.
- **Isolated tier (`silo x vm <agent>`):** injects only the ephemeral SSH key — no config, no secrets, and no workspace share.
- **Project trees:** uses the `project` data profile, shares the workspace (or `workspace: snapshot` copy) at its host path, shares `.silo-home/` as a second `virtiofs`/`9p` share (`home`, or ephemeral for `home: none`), places the non-hardened SSH key in root-owned `/etc/ssh/siloai-keys/dev` (nothing written to `.silo-home/`), and respects variant `harden` and `network` settings. VMs boot the golden for `silo.yaml`'s `distro` (overridable via `SILOAI_IMAGE` or `[defaults].image`); `.silo/Containerfile` and `silo.yaml` `image:` apply to containers only.
- **Browser (`browser: true`, `SILOAI_VM_BROWSER=auto|sidecar|image`):** exposes CDP on `127.0.0.1:9222` and Playwright MCP on `127.0.0.1:8931` inside the guest so seeded MCP configs work unchanged:
  - `sidecar` (default when Podman or Docker is installed): starts the host browser sidecar and relays both ports via `silo-core vm_browser_bridge` over `0600` sockets and `ssh -R`.
  - `image`: uses `bootable.sh --browser` (Chromium + `@playwright/mcp` under locked-down `silo-browser.service` inside the guest).
- **Persistent sessions:** see [The `silo` Command](silo.md#persistent-sessions). Helper PIDs (`virtiofsd`, browser bridges) are tracked in the VM registry entry and cleaned up on exit or `silo stop`.

## Inspecting a built disk

```bash
qemu-img info dist/siloai-debian-bootable-amd64.qcow2

# Manual boot test (amd64)
qemu-system-x86_64 -m 2048 \
  -drive file=dist/siloai-debian-bootable-amd64.qcow2,format=qcow2,if=virtio -nographic
```

## Guest boot trace

Layered Debian guests log monotonic uptime markers (`siloai-trace <event> up=<seconds>`) to `dmesg` (and `/run/siloai-boot-trace` for userspace stages) so boot latency can be profiled per stage. Add `printk.time=1` or `systemd.log_level=info systemd.log_target=kmsg` to inspect timing on the serial console.

| Event | Source |
|---|---|
| `init-top-start`, `udev-settled` | initramfs `init-top` udev trigger and settle hooks |
| `layered-start`, `erofs-loop-start`, `erofs-loop-done`, `upper-dev-ready`, `upper-mounted`, `overlay-mounted` | `lib/bootable/layered-init-bottom.sh` |
| `erofs-mount-NNN` | per-layer EROFS mount (debug log level; visible in `dmesg`) |
| `switch-root` | initramfs `init-bottom` hook just before root switch |
| `seed-start`, `seed-disk-ready`, `seed-unpacked`, `seed-applied`, `seed-detached` | guest seed unit (when `silo.seed=1`) |
| `ssh-listening` | `ExecStartPost` drop-in on `ssh.service`/`sshd.service` (last pre-SSH marker) |

Markers are best-effort and never gate a mount or seed step.
