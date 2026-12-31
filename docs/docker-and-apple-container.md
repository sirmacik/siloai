# Running `siloai` with Docker, Podman, and Apple `container`

`silo` runs on **Podman** and **Docker** on Linux, and on macOS via **Docker Desktop** (default) or **podman machine**. Apple's `container` runtime is not supported yet; see [Apple `container`: not supported yet](#apple-container-not-supported-yet). For the macOS setup guide, see [macOS](macos.md).

- [Runtime selection and differences](#runtime-selection-and-differences)
- [Docker](#docker)
- [podman machine (macOS)](#b-podman-machine-macos)
- [Transporting an arm64 image from Linux/amd64 to macOS](#transporting-an-arm64-image-from-linuxamd64-to-macos)
- [arm64 emulation on amd64](#arm64-emulation-on-amd64)
- [Apple `container`: not supported yet](#apple-container-not-supported-yet)

## Runtime selection and differences

`siloai_runtime` (`lib/common.sh`) selects the container runtime in this order:

1. `$SILOAI_RUNTIME` (`podman` or `docker`).
2. `container_runtime = "podman" | "docker"` under `[defaults]` in `~/.config/siloai/config.toml` (`bootstrap.sh` records the runtime it used).
3. First installed binary on `PATH`: `podman`, then `docker`.

Setting `SILOAI_RUNTIME=container` or `container_runtime = "container"` exits `2` with a link to [Apple `container`: not supported yet](#apple-container-not-supported-yet); `container` is never auto-detected. Note that the config key is `container_runtime` (`[defaults].runtime` selects between `container` and `vm`).

| Concern | Podman | Docker Engine (Linux) | Docker Desktop (macOS) |
|---|---|---|---|
| UID mapping | `--userns=keep-id:uid=1000,gid=1000` | `--user=$(id -u):$(id -g)` | `--user=1000:1000` |
| `tmpfs` home owner (`home: none`) | `U` | `uid=$(id -u),gid=$(id -g)` | `uid=1000,gid=1000` |
| Host gateway | `host.containers.internal` | `host.docker.internal` (+ `--add-host …:host-gateway`) | `host.docker.internal` |
| `network: gateway` (host Unix socket) | Supported on Linux | Supported on Linux | Refused (exit `2`) |
| Local multi-arch manifest | `--manifest` (local) | Requires `buildx --push` to a registry | Same |
| Image builder | Buildah | Active buildx builder with `docker` driver | Same (`desktop-linux`) |

Docker and Podman maintain separate image stores and volumes. Build images in the runtime you launch with. Images are per-architecture (`amd64` on x86_64, `arm64` on Apple Silicon): `siloai-<distro>:latest` (public base), `siloai-org-<org>-<distro>:latest` (organisation layer), or a custom layer image ([Building Images](building-images.md)).

## Docker

### Building images

```bash
SILOAI_RUNTIME=docker ./build.sh                       # siloai-debian:latest (host arch)
SILOAI_RUNTIME=docker ./build.sh --distro tumbleweed   # siloai-tumbleweed:latest
SILOAI_RUNTIME=docker org/build.sh --org acme --distro debian --from <org-dir>
```

- **Multi-arch blocked:** `build.sh --multiarch` stops under Docker because `docker buildx` cannot keep a local multi-arch manifest without `--push` to a registry. Use Podman for local manifests.
- **Builder preflight:** `build.sh`, `org/build.sh`, `silo build`, and `silo browser build` inspect the active buildx builder and refuse any driver other than `docker` (exit `2`), because only the `docker` driver loads built stages into the local image store for subsequent `FROM` layers. Set `SILOAI_DOCKER_BUILDER=<name>` (for example `desktop-linux` or `default`) to pass `--builder <name>` per command without changing your global buildx setting (`silo` never runs `docker buildx use`).
- **Context:** set `SILOAI_DOCKER_CONTEXT=<name>` to export `DOCKER_CONTEXT` for `silo`'s Docker commands without altering your default Docker context (`silo` never runs `docker context use`).

### Running containers

```bash
SILOAI_RUNTIME=docker ./run.sh claude                  # or: SILOAI_RUNTIME=docker silo c
SILOAI_RUNTIME=docker SILOAI_DRYRUN=1 ./run.sh claude  # print the resolved docker run command
```

Set `container_runtime = "docker"` in `[defaults]` to make Docker the default.

### Docker Desktop

`silo` detects Docker Desktop once per launch via `docker info --format '{{.OperatingSystem}}'` (override with `SILOAI_DOCKER_DESKTOP=1|0`):

- Containers run with `--user=1000:1000` so bind mounts via VirtioFS remain writable alongside `/opt/npm-global` (owned by UID `1000` inside the image). Verify host file ownership with macOS checklist step M4 ([macOS](macos.md#docker-desktop-m1m12)).
- `network: gateway` is refused because host Unix sockets do not reliably cross VM file sharing.
- `silo` shares the Docker Desktop engine peacefully: it manages only `siloai-*`, `silo-*`, and `silo-browser-*` names and never prunes unrelated resources or mutates contexts/builders.

## B. podman machine (macOS)

`podman machine` runs a Linux VM with its own image store and volumes, completely separate from Docker Desktop. Your project tree and unpacked release must sit inside a directory mounted into the machine (typically `$HOME`). Launch with `SILOAI_RUNTIME=podman` or set `container_runtime = "podman"`.

Because macOS `podman` is a **remote** client, it does not accept `--default-mounts-file` or `--env-host`, which local Linux Podman uses to block host `containers.conf` and `mounts.conf` defaults in `scoped` and `project` profiles ([Security and Tiers](security-and-tiers.md#runtime-host-defaults-podman)).

`silo` treats Podman as remote on macOS and whenever `CONTAINER_HOST` or `CONTAINER_CONNECTION` is set (override with `SILOAI_PODMAN_REMOTE=1|0`):

- Both flags are omitted on launches, the browser sidecar (which still clears its environment with `--unsetenv-all`), and `silo build`.
- Instead, `silo` inspects the machine's configuration once per launch or build via `podman machine ssh` and refuses (exit `2`) if any `containers.conf` sets `env_host = true` or non-empty `mounts`, or if any `mounts.conf` entry points to an existing path in the machine.
- If `podman machine ssh` fails (for example a stopped machine or a non-machine `CONTAINER_HOST`), `silo` refuses the launch. After verifying the remote host configuration manually, set `SILOAI_PODMAN_REMOTE_TRUST_CONFIG=1` to bypass the SSH probe.

## Transporting an arm64 image from Linux/amd64 to macOS

The recommended path on macOS is building natively with `bootstrap.sh`. To reuse an image built on a Linux `amd64` host under emulation:

```bash
# 1. Build an arm64 image on Linux/amd64 (requires qemu-user-static)
./build.sh --distro debian --arch arm64
podman tag siloai-debian:latest siloai-debian-arm64:latest

# 2. Export to a portable archive
podman save --format docker-archive -o siloai-debian-arm64.tar siloai-debian-arm64:latest

# 3. Copy to macOS and load into the active runtime
docker load -i siloai-debian-arm64.tar        # Docker Desktop
podman load -i siloai-debian-arm64.tar        # podman machine
docker tag siloai-debian-arm64:latest siloai-debian:latest
```

Use a dedicated single-arch `…-arm64` tag rather than `--multiarch`: Podman cannot export a non-host architecture from a local manifest list without a registry. Because `io.siloai.stage.*` labels reference local stage images on the build host, build organisation and project images directly on the Mac.

## arm64 emulation on amd64

Functional `arm64` testing on an `amd64` Linux host uses QEMU emulation:

- **Containers:** `qemu-user-static` + `binfmt_misc` run `podman run --platform linux/arm64 siloai-debian:latest …` transparently (`uname -m` reports `aarch64`).
- **VMs:** `qemu-system-aarch64 -machine virt -accel tcg -cpu max` boots an `arm64` kernel under full-system TCG emulation (functional, but slow).

## Apple `container`: not supported yet

`silo` refuses Apple's [`container`](https://github.com/apple/container) runtime: `SILOAI_RUNTIME=container` or `container_runtime = "container"` exits `2` pointing to this section, `silo build` refuses it, and `siloai_runtime` never auto-detects it. Use Docker Desktop or `podman machine` on macOS ([macOS](macos.md)).

Based on Apple `container` **1.7.1** (targeting macOS 26; macOS 15 is discouraged upstream), the following gaps block support:

| Requirement in `silo` | Where used | Apple `container` 1.7.1 status | Work needed |
|---|---|---|---|
| Stage image IDs | `build.sh` `--iidfile` per stage | `build` has no `--iidfile` | Tag stages temporarily and parse `container image inspect` JSON, or wait for `--iidfile` |
| Local stage images in `FROM` | Base, org, and project `FROM` chains | Builder runs in a BuildKit container; local store visibility undocumented | Verify local store visibility or require a local registry |
| Build cache & pull policy | `--pull`, cache mounts | `--pull` is a boolean switch; no `--cache-from/--cache-to` | Map pull policy like Docker; verify `RUN --mount=type=cache` |
| Builder resources | Multistage builds (Node, AWS CLI) | Builder defaults to 2 CPUs / 2048 MB | Pass `-c` / `-m` |
| Label & format queries | `image inspect --format …` | `inspect` prints JSON only with no `--format` flag | Add a JSON-parsing adapter at every inspect call site |
| Corporate CA for pulls | Registry pulls behind TLS proxies | Forwarded SSL env variable support still open upstream ([container#1021](https://github.com/apple/container/pull/1021)) | Wait for an upstream release and document the variable |
| Bind-mount UID mapping | `.silo-home` and workspace writable as UID `1000` | No keep-id mapping documented; volume examples show root ownership | Measure UID `1000` writes and host ownership |
| `--network=none` & shared sidecar namespace | Offline variants and `browser: true` | Neither exists; `network create --internal` is macOS 26 only | Per-launch internal network for `none`; redesign sidecar networking |
| Host gateway | `*_URL` localhost rewrite | Not built in; requires `sudo container system dns create` (`host.container.internal`) | Add setup step and gateway hostname in `siloai_host_gateway` |
| Hardening | `--security-opt=no-new-privileges`, `--cap-drop=ALL`, `--read-only` | No `--security-opt`; `--read-only-path` is experimental | Decide whether VM isolation replaces `no-new-privileges` |
| Memory release | Long agent sessions | Partial memory ballooning; freed RAM not returned to host | Document periodic restarts |
| Security baseline | Build context symlink safety | Symlink-swap fix landed in 1.6.0 | Require `container` 1.7.1 or later |

Adding support requires: pinning a release (`>= 1.7.1`), building a JSON inspect adapter and temporary-tag stage promotion, verifying local `FROM` resolution and UID `1000` bind-mount ownership, designing macOS 26 internal networking and sidecar sharing, wiring the host-gateway DNS step, settling the hardening policy, supporting corporate pull CAs once released, and replacing the refusal checks in `lib/common.sh`, `core/internal/projecthome/plan.go`, and the runner/variant tests.
